import AppKit
import DuhcordCore
import DuhcordVoiceKit

/// Joins and leaves voice channels.
///
/// The main gateway arranges the call (our voice state and the voice server to use). The call itself runs in the
/// voice helper, a separate sandboxed process that gets only that call's voice token, never the account token.
/// The helper is started on join and let go on leave, so nothing voice-related runs between calls.
@MainActor
final class VoiceController: NSObject, DuhcordVoiceClientProtocol {
    enum Status: Equatable {
        case idle
        case connecting
        case connected(endToEndEncrypted: Bool)
    }

    enum StreamStatus: Equatable {
        case idle
        case connecting(streamKey: String, isHosting: Bool)
        case live(streamKey: String, isHosting: Bool, endToEndEncrypted: Bool)

        var streamKey: String? {
            switch self {
            case .idle: return nil
            case .connecting(let k, _), .live(let k, _, _): return k
            }
        }

        var isHosting: Bool {
            switch self {
            case .idle: return false
            case .connecting(_, let h), .live(_, let h, _): return h
            }
        }
    }

    private(set) var status: Status = .idle
    private(set) var streamStatus: StreamStatus = .idle
    private(set) var guildID: Snowflake?
    private(set) var channelID: Snowflake?
    private(set) var muted = false
    private(set) var deafened = false
    /// Muted or deafened by a moderator. Our microphone or speakers stay off while it lasts.
    private(set) var serverMuted = false
    private(set) var serverDeafened = false
    /// Who is talking right now, including us.
    private(set) var speaking: Set<Snowflake> = []

    /// Status, mute or speaking changed.
    var onChange: (() -> Void)?
    /// Something the user should know about, such as a call that ended on its own.
    var onProblem: ((_ title: String, _ detail: String) -> Void)?
    /// New connection details, about once a second while `statsWanted` is on.
    var onStats: ((VoiceStats) -> Void)?
    /// Go Live screen share status & decoded remote H.264 frames (`V-06`).
    var onStreamChange: (() -> Void)?
    var onStreamVideoFrame: ((_ streamKey: String, _ annexB: Data, _ timestamp: UInt32, _ isKeyframe: Bool) -> Void)?
    /// Sandbox-safe mic test level callback (`0...1`) while Settings → Voice mic test is running.
    private var onMicTestLevel: ((Float) -> Void)?
    private var micTestActive = false
    private(set) var latestStats: VoiceStats?

    /// Whether the helper should measure and send connection details: only while the details panel is open.
    var statsWanted = false {
        didSet {
            guard statsWanted != oldValue, connection != nil else { return }
            helper?.setStatsWanted(statsWanted)
        }
    }

    private let session: DiscordSession
    private var connection: NSXPCConnection?
    private var connectionID: UUID?
    private var voiceSessionID: String?
    private var server: VoiceServerUpdate?
    private var joinTimer: Timer?
    /// One audio update per turn, so dragging a volume slider doesn't send a message for every pixel.
    private var audioPushScheduled = false
    /// Whether Push-to-Talk hotkey is currently held down (`V-03`).
    private var pttActive = false
    // Go Live stream negotiation state (`V-06`)
    private var pendingStreamKey: String?
    private var pendingStreamIsHosting = false
    private var pendingStreamRTCServerID: Snowflake?
    private var pendingStreamServer: StreamServerUpdateEvent?
    private var pendingStreamConfig: (width: Int, height: Int, fps: Int) = (1280, 720, 30)
    private var streamJoinTimer: Timer?
    /// Discord doesn't answer a join it won't allow (no permission, channel full), so give up after this.
    private static let joinTimeout: TimeInterval = 15

    init(session: DiscordSession) {
        self.session = session
        super.init()
        session.onOwnVoiceState = { [weak self] state in self?.ownVoiceStateChanged(state) }
        session.onVoiceServer = { [weak self] update in self?.voiceServerChanged(update) }
        session.onStreamCreate = { [weak self] ev in self?.streamCreated(ev) }
        session.onStreamServerUpdate = { [weak self] ev in self?.streamServerUpdated(ev) }
        session.onStreamDelete = { [weak self] ev in self?.streamDeleted(ev) }
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged(_:)), name: Settings.didChange, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    var isInCall: Bool { status != .idle }

    /// What the helper should do: our own choices plus a moderator's.
    private var effectiveDeafened: Bool { deafened || serverDeafened }
    private var effectiveMuted: Bool { muted || serverMuted || effectiveDeafened }

    // MARK: - Actions

    func join(_ channel: Channel) {
        guard let guildID = channel.guildId, channel.id != channelID else { return }
        stopMicTest()
        if isInCall {
            stopStream()
            endHelperCall()
        }
        self.guildID = guildID
        channelID = channel.id
        voiceSessionID = nil
        server = nil
        status = .connecting
        speaking = []
        serverMuted = false
        serverDeafened = false
        session.updateVoiceState(guildID: guildID, channelID: channel.id, muted: muted || deafened, deafened: deafened)
        startJoinTimer()
        onChange?()
    }

    /// Joins or initiates a DM or Group DM voice call (`V-02`).
    func joinDMCall(channelID targetChannelID: Snowflake, ring: Bool = false) {
        guard targetChannelID != channelID else { return }
        stopMicTest()
        if isInCall {
            stopStream()
            endHelperCall()
        }
        self.guildID = nil
        self.channelID = targetChannelID
        voiceSessionID = nil
        server = nil
        status = .connecting
        speaking = []
        serverMuted = false
        serverDeafened = false
        session.updateVoiceState(guildID: nil, channelID: targetChannelID, muted: muted || deafened, deafened: deafened)
        if ring {
            Task { try? await session.rest.ringCall(in: targetChannelID) }
        }
        startJoinTimer()
        onChange?()
    }

    /// Starts sandbox-safe microphone level monitoring inside `DuhcordVoice.xpc` (no `audio-input` needed in main app).
    func startMicTest(inputDeviceUID: String?, onLevel: @escaping (Float) -> Void) {
        onMicTestLevel = onLevel
        micTestActive = true
        helper?.startMicTest(inputDeviceUID)
    }

    func stopMicTest() {
        let wasActive = micTestActive
        micTestActive = false
        onMicTestLevel = nil
        guard wasActive, connection != nil else { return }
        helper?.stopMicTest()
        if !isInCall {
            endHelperCall()
        }
    }

    func setPeerVolume(_ userID: Snowflake, volume: Float) {
        Settings.setPeerVolume(volume, for: userID)
    }

    func setPushToTalkActive(_ active: Bool) {
        guard pttActive != active else { return }
        pttActive = active
        pushAudioSettings()
    }

    // MARK: - Go Live Screen Sharing (`V-06`)

    func startHostingStream(width: Int, height: Int, fps: Int) {
        guard isInCall, let channelID, let me = session.store.me else { return }
        stopStream()
        let key = StreamKey(guildID: guildID, channelID: channelID, userID: me.id).rawValue
        pendingStreamKey = key
        pendingStreamIsHosting = true
        pendingStreamRTCServerID = nil
        pendingStreamServer = nil
        pendingStreamConfig = (width, height, fps)
        streamStatus = .connecting(streamKey: key, isHosting: true)
        startStreamJoinTimer(for: key)
        session.createStream(guildID: guildID, channelID: channelID)
        onStreamChange?()
    }

    func watchStream(streamKey: String) {
        guard isInCall else { return }
        stopStream()
        pendingStreamKey = streamKey
        pendingStreamIsHosting = false
        pendingStreamRTCServerID = session.store.activeStreams[streamKey]?.rtcServerID
        pendingStreamServer = nil
        streamStatus = .connecting(streamKey: streamKey, isHosting: false)
        startStreamJoinTimer(for: streamKey)
        session.watchStream(streamKey: streamKey)
        onStreamChange?()
    }

    func sendStreamVideoFrame(_ annexB: Data, timestamp: UInt32, isKeyframe: Bool) {
        guard case .live(_, true, _) = streamStatus, connection != nil else { return }
        helper?.sendStreamVideoFrame(annexB, timestamp: timestamp, isKeyframe: isKeyframe)
    }

    func setStreamPaused(_ paused: Bool) {
        guard let key = streamStatus.streamKey else { return }
        session.setStreamPaused(streamKey: key, paused: paused)
    }

    func stopStream() {
        streamJoinTimer?.invalidate()
        streamJoinTimer = nil
        let key = streamStatus.streamKey ?? pendingStreamKey
        pendingStreamKey = nil
        pendingStreamRTCServerID = nil
        pendingStreamServer = nil
        if let key {
            session.deleteStream(streamKey: key)
        }
        if connection != nil {
            helper?.leaveStream()
        }
        if streamStatus != .idle {
            streamStatus = .idle
            onStreamChange?()
        }
    }

    private func startStreamJoinTimer(for key: String) {
        streamJoinTimer?.invalidate()
        streamJoinTimer = Timer.scheduledTimer(withTimeInterval: Self.joinTimeout, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.pendingStreamKey == key,
                      case .connecting(let activeKey, _) = self.streamStatus, activeKey == key else { return }
                self.stopStream()
                self.onProblem?("Couldn't connect to the stream", "The stream didn't respond in time or may have ended.")
            }
        }
    }

    private func streamCreated(_ ev: StreamCreateEvent) {
        guard ev.streamKey == pendingStreamKey else { return }
        pendingStreamRTCServerID = ev.rtcServerId
        startHelperStreamIfReady()
    }

    private func streamServerUpdated(_ ev: StreamServerUpdateEvent) {
        guard ev.streamKey == pendingStreamKey else { return }
        pendingStreamServer = ev
        startHelperStreamIfReady()
    }

    private func streamDeleted(_ ev: StreamDeleteEvent) {
        guard ev.streamKey == (streamStatus.streamKey ?? pendingStreamKey) else { return }
        streamJoinTimer?.invalidate()
        streamJoinTimer = nil
        pendingStreamKey = nil
        pendingStreamRTCServerID = nil
        pendingStreamServer = nil
        if connection != nil {
            helper?.leaveStream()
        }
        streamStatus = .idle
        onStreamChange?()
    }

    private func startHelperStreamIfReady() {
        guard let key = pendingStreamKey,
              let rtcServerID = pendingStreamRTCServerID,
              let server = pendingStreamServer,
              let endpoint = server.endpoint,
              let channelID,
              let voiceSessionID,
              let me = session.store.me else { return }
        pendingStreamServer = nil
        let req = StreamJoinRequest(
            streamKey: key, rtcServerID: rtcServerID, channelID: channelID,
            userID: me.id, sessionID: voiceSessionID, token: server.token, endpoint: endpoint,
            isHosting: pendingStreamIsHosting,
            width: pendingStreamConfig.width, height: pendingStreamConfig.height, fps: pendingStreamConfig.fps
        )
        guard let data = try? JSONEncoder().encode(req) else { return }
        helper?.joinStream(data)
    }

    func leave() {
        guard isInCall else { return }
        stopStream()
        if voiceIsOnThisDevice {
            session.updateVoiceState(guildID: guildID, channelID: nil, muted: false, deafened: false)
        }
        endHelperCall()
        reset()
    }

    private var voiceIsOnThisDevice: Bool {
        let mine: VoiceState?
        if let guildID {
            mine = session.store.myVoiceState(in: guildID)
        } else if let channelID {
            mine = session.store.myDMVoiceState(in: channelID)
        } else {
            return true
        }
        guard let mine else { return true }
        return mine.sessionId == nil || mine.sessionId == session.sessionID
    }

    func toggleMute() {
        if deafened {
            // Unmuting while deafened undeafens too, like Discord.
            deafened = false
            muted = false
        } else {
            muted.toggle()
        }
        applyMuteState()
    }

    func toggleDeafen() {
        deafened.toggle()
        applyMuteState()
    }

    private func applyMuteState() {
        if isInCall, let channelID {
            session.updateVoiceState(guildID: guildID, channelID: channelID, muted: muted || deafened, deafened: deafened)
            updateHelperMuteState()
        }
        onChange?()
    }

    /// Only a running helper needs telling; a call that hasn't started yet picks the state up when it does.
    private func updateHelperMuteState() {
        guard connection != nil else { return }
        helper?.setMuted(effectiveMuted, deafened: effectiveDeafened)
    }

    @objc private func settingsChanged(_ notification: Notification) {
        guard let key = notification.userInfo?[Settings.keyInfo] as? String, Settings.audioKeys.contains(key) else { return }
        guard !audioPushScheduled else { return }
        audioPushScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.audioPushScheduled = false
            self.pushAudioSettings()
        }
    }

    /// The helper is only started for a call, so a device change while idle is saved and used on the next join.
    private func pushAudioSettings() {
        guard connection != nil, let data = try? JSONEncoder().encode(currentAudioSettings()) else { return }
        helper?.setAudio(data)
    }

    private func currentAudioSettings() -> VoiceAudioSettings {
        VoiceAudioSettings(
            inputDeviceUID: Settings.inputDeviceUID,
            outputDeviceUID: Settings.outputDeviceUID,
            inputVolume: Float(Settings.inputVolume),
            outputVolume: Float(Settings.outputVolume),
            peerVolumes: Settings.peerVolumes,
            vadThreshold: Float(Settings.vadThreshold),
            pushToTalk: Settings.pushToTalk,
            pushToTalkActive: pttActive,
            voiceProcessing: Settings.voiceProcessing
        )
    }

    // MARK: - Main gateway

    private func ownVoiceStateChanged(_ state: VoiceState) {
        guard isInCall else { return }
        if let guildID {
            guard state.guildId == guildID else { return }
        } else {
            guard state.guildId == nil, state.channelId == channelID || state.channelId == nil else { return }
        }
        if let sessionID = state.sessionId, let ours = session.sessionID, sessionID != ours {
            // We joined voice on another device; Discord moved the call there. Don't send a leave from here.
            endHelperCall()
            reset()
            onProblem?("Voice moved to another device", "You joined a voice channel on another device, so the call continues there.")
            return
        }
        guard let newChannel = state.channelId else {
            // Ignore stale leave echo while we're still awaiting our initial join voice state.
            if status == .connecting && voiceSessionID == nil { return }
            // A moderator took us out of the channel.
            stopStream()
            endHelperCall()
            reset()
            onProblem?("You were disconnected from voice", "A moderator removed you from the voice channel.")
            return
        }
        // Moved by a moderator: stop any stream in the old channel and restart voice in the new channel.
        if let oldChannel = channelID, oldChannel != newChannel {
            stopStream()
        }
        channelID = newChannel
        voiceSessionID = state.sessionId
        if serverMuted != state.mute || serverDeafened != state.deaf {
            serverMuted = state.mute
            serverDeafened = state.deaf
            updateHelperMuteState()
            onChange?()
        }
        startHelperCallIfReady()
        startHelperStreamIfReady()
    }

    private func voiceServerChanged(_ update: VoiceServerUpdate) {
        guard isInCall else { return }
        if let guildID {
            guard update.guildId == guildID else { return }
        } else {
            guard update.guildId == nil && (update.channelId == nil || update.channelId == channelID) else { return }
        }
        server = update
        if update.endpoint == nil, status != .connecting {
            status = .connecting
            onChange?()
        }
        startHelperCallIfReady()
    }

    /// Both halves are needed: our voice session ID and the voice server. They can arrive in either order.
    private func startHelperCallIfReady() {
        guard let channelID, let voiceSessionID, let server, let endpoint = server.endpoint,
              let me = session.store.me else { return }
        self.server = nil
        joinTimer?.invalidate()
        joinTimer = nil
        let serverID = guildID ?? channelID
        let request = VoiceJoinRequest(guildID: serverID, channelID: channelID, userID: me.id, sessionID: voiceSessionID,
                                       token: server.token, endpoint: endpoint, muted: effectiveMuted, deafened: effectiveDeafened,
                                       audio: currentAudioSettings())
        guard let data = try? JSONEncoder().encode(request) else { return }
        status = .connecting
        onChange?()
        helper?.join(data)
        if statsWanted { helper?.setStatsWanted(true) }
    }

    private func startJoinTimer() {
        joinTimer?.invalidate()
        joinTimer = Timer.scheduledTimer(withTimeInterval: Self.joinTimeout, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isInCall, self.connection == nil else { return }
                self.leave()
                self.onProblem?("Couldn't join the voice channel", "You may not have permission to join it, or it may be full.")
            }
        }
    }

    private func reset() {
        joinTimer?.invalidate()
        joinTimer = nil
        streamJoinTimer?.invalidate()
        streamJoinTimer = nil
        serverMuted = false
        serverDeafened = false
        status = .idle
        guildID = nil
        channelID = nil
        voiceSessionID = nil
        server = nil
        speaking = []
        latestStats = nil
        pendingStreamKey = nil
        pendingStreamRTCServerID = nil
        pendingStreamServer = nil
        if streamStatus != .idle {
            streamStatus = .idle
            onStreamChange?()
        }
        onChange?()
    }

    // MARK: - Voice helper

    private var helper: DuhcordVoiceProtocol? {
        if connection == nil {
            let connection = NSXPCConnection(serviceName: VoiceKit.serviceName)
            connection.remoteObjectInterface = NSXPCInterface(with: DuhcordVoiceProtocol.self)
            connection.exportedInterface = NSXPCInterface(with: DuhcordVoiceClientProtocol.self)
            connection.exportedObject = self
            let connectionID = UUID()
            self.connectionID = connectionID
            let lost: () -> Void = { [weak self] in
                Task { @MainActor in self?.helperLost(connectionID) }
            }
            connection.invalidationHandler = lost
            connection.interruptionHandler = lost
            connection.resume()
            self.connection = connection
        }
        let connectionID = self.connectionID
        return connection?.remoteObjectProxyWithErrorHandler { [weak self] _ in
            guard let connectionID else { return }
            Task { @MainActor in self?.helperLost(connectionID) }
        } as? DuhcordVoiceProtocol
    }

    private func endHelperCall() {
        guard let connection else { return }
        self.connection = nil
        connectionID = nil
        (connection.remoteObjectProxy as? DuhcordVoiceProtocol)?.leave()
        // Letting go of the connection lets macOS stop the helper.
        connection.invalidate()
    }

    private func helperLost(_ connectionID: UUID) {
        // Only the current helper matters; one we let go of on purpose is expected to disappear.
        guard connectionID == self.connectionID, let lostConnection = connection else { return }
        connection = nil
        self.connectionID = nil
        // An interrupted connection is still alive; let go of it so it (and us, its exported object) can go.
        lostConnection.invalidate()
        guard isInCall else { return }
        leave()
        onProblem?("Voice stopped unexpectedly", "Join the channel again to reconnect.")
    }

    /// From the helper, on an XPC thread.
    nonisolated func voiceEvent(_ data: Data) {
        guard let event = try? JSONDecoder().decode(VoiceEvent.self, from: data) else { return }
        Task { @MainActor [weak self] in self?.handle(event) }
    }

    /// Direct binary H.264 video frame from the helper (no JSON/Base64 overhead).
    nonisolated func streamVideoFrame(_ streamKey: String, annexB: Data, timestamp: UInt32, isKeyframe: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.isInCall, self.streamStatus.streamKey == streamKey else { return }
            self.onStreamVideoFrame?(streamKey, annexB, timestamp, isKeyframe)
        }
    }

    private func handle(_ event: VoiceEvent) {
        if case .micTestLevel(let level) = event {
            if micTestActive { onMicTestLevel?(level) }
            return
        }
        if case .microphoneDenied = event, micTestActive, !isInCall {
            stopMicTest()
            onProblem?("Duhcord can't use the microphone",
                       "Allow it in System Settings → Privacy & Security → Microphone, then try again.")
            return
        }
        guard isInCall else { return }
        switch event {
        case .connecting:
            status = .connecting
        case .connected(let encrypted):
            status = .connected(endToEndEncrypted: encrypted)
        case .speaking(let userIDs):
            speaking = Set(userIDs)
        case .stats(let stats):
            latestStats = stats
            onStats?(stats)
            return
        case .micTestLevel:
            return
        case .microphoneDenied:
            onProblem?("Duhcord can't use the microphone", "Others in the call can't hear you. "
                       + "Allow it in System Settings → Privacy & Security → Microphone, then rejoin the channel.")
        case .ended(let reason):
            connection?.invalidate()
            connection = nil
            connectionID = nil
            leave()
            if let reason { onProblem?("The call ended", reason) }
            return
        case .streamConnecting(let streamKey, let isHosting):
            guard streamKey == pendingStreamKey || streamKey == streamStatus.streamKey else { return }
            streamStatus = .connecting(streamKey: streamKey, isHosting: isHosting)
            onStreamChange?()
            return
        case .streamConnected(let streamKey, let isHosting, let e2ee):
            guard streamKey == pendingStreamKey || streamKey == streamStatus.streamKey else { return }
            streamJoinTimer?.invalidate()
            streamJoinTimer = nil
            streamStatus = .live(streamKey: streamKey, isHosting: isHosting, endToEndEncrypted: e2ee)
            onStreamChange?()
            return
        case .streamEnded(let streamKey, let reason):
            if streamStatus.streamKey == streamKey || pendingStreamKey == streamKey {
                streamJoinTimer?.invalidate()
                streamJoinTimer = nil
                pendingStreamKey = nil
                pendingStreamRTCServerID = nil
                pendingStreamServer = nil
                streamStatus = .idle
                onStreamChange?()
                if let reason { onProblem?("Stream ended", reason) }
            }
            return
        }
        onChange?()
    }
}
