import AVFoundation
import DuhcordCore
import DuhcordVoiceKit
import Foundation
import Network

/// One voice call: the voice gateway WebSocket, the UDP audio socket, end-to-end encryption and the audio engine.
/// Everything runs on `queue`.
// Call state is confined to the serial queue passed at initialization.
final class VoiceCall: @unchecked Sendable {
    /// 300 ms of quiet ends speaking after VAD drops below threshold.
    private static let hangoverFrames = 15
    /// Someone shows as speaking for this long after their last non-silent frame.
    private static let speakingHold: UInt64 = 400_000_000

    var onEvent: ((VoiceEvent) -> Void)?

    private let request: VoiceJoinRequest
    private let queue: DispatchQueue
    private var muted: Bool
    private var deafened: Bool
    private var stopped = false

    // Voice gateway
    private var socket: URLSessionWebSocketTask?
    private var heartbeat: DispatchSourceTimer?
    private var awaitingAck = false
    private var lastSequence = -1
    private var resuming = false
    private var resumeAttempted = false
    /// Round trips measured from heartbeat acknowledgements: when (uptime nanoseconds) and how long (ms).
    private var pings: [(time: UInt64, milliseconds: Double)] = []

    // UDP
    private var udp: NWConnection?
    private var timers: [DispatchSourceTimer] = []
    private var protocolSelected = false
    private var keepAliveCounter: UInt32 = 0
    private var ssrc: UInt32 = 0
    private var mode: TransportCipher.Mode?
    private var cipher: TransportCipher?

    // Media
    private var dave: Dave?
    private let audio = AudioIO()
    private let encoder = OpusEncoder()
    private var decoders: [UInt32: OpusDecoder] = [:]
    private var users: [UInt32: String] = [:]
    private var lastPacketSequence: [UInt32: UInt16] = [:]
    private var sendSequence = UInt16.random(in: 0 ... .max)
    private var sendTimestamp = UInt32.random(in: 0 ... .max)
    private var sendNonce: UInt32 = 0
    private var talking = false
    private var quietFrames = 0
    private var microphoneAllowed = false
    /// Capture, playback and the devices. Volume is not part of it: a volume change must not restart the engine.
    private var audioRun: AudioRun?
    private var audioSettings: VoiceAudioSettings
    private var hotPlugWorkItem: DispatchWorkItem?

    private struct AudioRun: Equatable {
        var capture: Bool
        var playback: Bool
        var inputUID: String?
        var outputUID: String?
        var voiceProcessing: Bool
    }

    // Diagnostics: counts only, logged every 10 seconds while they change.
    private struct Stats: Equatable {
        var received = 0, unknownSender = 0, unreadable = 0, undecryptable = 0, played = 0
        var spoken = 0, sent = 0, notEncrypted = 0, lost = 0
    }
    private var stats = Stats()
    private var loggedStats = Stats()
    /// Sends `VoiceEvent.stats` every second while the app's details panel is open.
    private var statsTimer: DispatchSourceTimer?

    // Reporting
    private var connected = false
    private var encrypted = false
    private var reportedEncryption: Bool?
    private var heard: [String: UInt64] = [:]
    private var reportedSpeakers: [String] = []

    init(request: VoiceJoinRequest, queue: DispatchQueue) {
        self.request = request
        self.queue = queue
        muted = request.muted
        deafened = request.deafened
        audioSettings = request.audio
        audio.onFrame = { [weak self] frame in
            guard let self else { return }
            self.queue.async { self.captured(frame) }
        }
        audio.onDevicesChanged = { [weak self] in
            guard let self else { return }
            self.scheduleHotPlugRebuild()
        }
        audio.startMonitoringDevices(on: queue)
    }

    private func scheduleHotPlugRebuild() {
        guard connected, !stopped else { return }
        hotPlugWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.connected, !self.stopped else { return }
            self.audioRun = nil
            self.runAudio()
        }
        hotPlugWorkItem = item
        queue.asyncAfter(deadline: .now() + 0.3, execute: item)
    }

    func start() {
        onEvent?(.connecting)
        guard let dave = Dave(selfUserID: request.userID, groupID: UInt64(request.channelID) ?? 0) else {
            stop(reason: "Couldn't set up end-to-end encryption.")
            return
        }
        dave.sendJSON = { [weak self] op, data in self?.sendJSON(op: op, data) }
        dave.sendBinary = { [weak self] op, payload in self?.sendBinary(op, payload) }
        dave.onEncryptionChange = { [weak self] on in
            self?.encrypted = on
            self?.reportConnected()
        }
        self.dave = dave
        checkMicrophone()
        openSocket()
    }

    func setMuted(_ muted: Bool, deafened: Bool) {
        // Nothing is received while deafened; forget where everyone was so the gap doesn't count as loss.
        if deafened, !self.deafened { lastPacketSequence.removeAll() }
        self.muted = muted
        self.deafened = deafened
        if talking, muted || deafened { stopTalking() }
        runAudio()
    }

    /// A new device or voice-processing toggle rebuilds the engine. Volume, per-user gain, VAD & PTT apply in place.
    func setAudio(_ settings: VoiceAudioSettings) {
        let engineChanged = settings.inputDeviceUID != audioSettings.inputDeviceUID
            || settings.outputDeviceUID != audioSettings.outputDeviceUID
            || settings.voiceProcessing != audioSettings.voiceProcessing
        audioSettings = settings
        audio.setOutputVolume(settings.outputVolume)
        if settings.pushToTalk && !settings.pushToTalkActive && talking {
            stopTalking()
        }
        guard engineChanged else { return }
        audioRun = nil
        runAudio()
    }

    func stop(reason: String?, report: Bool = true) {
        guard !stopped else { return }
        stopped = true
        heartbeat?.cancel()
        statsTimer?.cancel()
        timers.forEach { $0.cancel() }
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        udp?.cancel()
        udp = nil
        hotPlugWorkItem?.cancel()
        hotPlugWorkItem = nil
        audio.stopMonitoringDevices()
        audio.stop()
        dave = nil
        if report { onEvent?(.ended(reason: reason)) }
    }

    // MARK: - Voice gateway

    private func openSocket() {
        // The voice server address comes from Discord's main gateway; only Discord's voice hosts are accepted,
        // and SecureSession.voice enforces the same again for the connection itself.
        guard let url = URL(string: "wss://\(request.endpoint)/?v=8"), SecureSession.isVoiceHost(url.host) else {
            stop(reason: "Discord sent an unexpected voice server.")
            return
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.setValue(ClientIdentity.userAgent, forHTTPHeaderField: "User-Agent")
        let task = SecureSession.voice.session.webSocketTask(with: urlRequest)
        task.maximumMessageSize = 1 << 20
        socket = task
        task.resume()
        receive(on: task)
    }

    private func receive(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard task === self.socket, !self.stopped else { return }
                switch result {
                case .success(.string(let text)):
                    self.handleJSON(Data(text.utf8))
                case .success(.data(let data)):
                    self.handleBinary([UInt8](data))
                case .success:
                    break
                case .failure:
                    self.socketClosed(code: task.closeCode == .invalid ? nil : task.closeCode.rawValue)
                    return
                }
                self.receive(on: task)
            }
        }
    }

    private func socketClosed(code: Int?) {
        heartbeat?.cancel()
        heartbeat = nil
        socket = nil
        switch code {
        case 4014?: stop(reason: "Disconnected from the voice channel.")
        case 4006?, 4009?: stop(reason: "The voice session expired.")
        case 4021?: stop(reason: "Discord is rate limiting voice connections. Try again in a moment.")
        case 4022?: stop(reason: "The call ended.")
        case let code? where (4000..<5000).contains(code) && code != 4015:
            stop(reason: "The voice server closed the connection (code \(code)).")
        default:
            // A network blip or a voice server restart: resume once, keeping audio and UDP running.
            guard connected, !resumeAttempted else {
                stop(reason: "Lost the connection to the voice server.")
                return
            }
            resumeAttempted = true
            resuming = true
            queue.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, !self.stopped else { return }
                self.openSocket()
            }
        }
    }

    private func handleJSON(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let op = Self.int(json["op"]) else { return }
        if let sequence = Self.int(json["seq"]) { lastSequence = sequence }
        let d = json["d"] as? [String: Any] ?? [:]
        if op != 3, op != 6, op != 5 {
            // Opcodes and DAVE transition numbers only; never payload contents.
            let detail = ["transition_id", "protocol_version", "epoch", "dave_protocol_version", "mode"]
                .compactMap { key in d[key].map { "\(key)=\($0)" } }.joined(separator: " ")
            voiceLog.notice("voice gateway op \(op, privacy: .public) \(detail, privacy: .public)")
        }

        switch op {
        case 8: // Hello
            startHeartbeat(milliseconds: Double(Self.int(d["heartbeat_interval"]) ?? 41_250))
            if resuming {
                sendJSON(op: 7, ["server_id": request.guildID, "session_id": request.sessionID, "token": request.token,
                                 "seq_ack": lastSequence])
            } else {
                sendJSON(op: 0, ["server_id": request.guildID, "user_id": request.userID, "session_id": request.sessionID,
                                 "token": request.token, "max_dave_protocol_version": Int(Dave.maxProtocolVersion)])
            }
        case 2: // Ready
            ready(d)
        case 4: // Session description
            sessionDescription(d)
        case 6: // Heartbeat ACK: echoes the time we sent, which gives the round trip
            awaitingAck = false
            if let sent = (d["t"] as? NSNumber)?.doubleValue {
                let milliseconds = Date().timeIntervalSince1970 * 1000 - sent
                if (0..<60_000).contains(milliseconds) { recordPing(milliseconds) }
            }
        case 9: // Resumed
            resuming = false
            resumeAttempted = false
        case 5: // Speaking: tells us whose audio an SSRC carries
            if let userID = d["user_id"] as? String, let ssrc = Self.int(d["ssrc"]) {
                users[UInt32(truncatingIfNeeded: ssrc)] = userID
            }
        case 11: // Clients connect
            dave?.clientsConnected(d["user_ids"] as? [String] ?? [])
        case 13: // Client disconnect
            if let userID = d["user_id"] as? String { clientLeft(userID) }
        case 21:
            if let id = Self.uint16(d["transition_id"]), let version = Self.uint16(d["protocol_version"]) {
                dave?.prepareTransition(id: id, version: version)
            }
        case 22:
            if let id = Self.uint16(d["transition_id"]) { dave?.executeTransition(id: id) }
        case 24:
            if let epoch = Self.int(d["epoch"]), let version = Self.uint16(d["protocol_version"]) {
                dave?.prepareEpoch(epoch, version: version)
            }
        default:
            break
        }
    }

    private func handleBinary(_ bytes: [UInt8]) {
        guard let message = VoiceBinaryMessage(bytes) else { return }
        lastSequence = Int(message.sequence)
        voiceLog.notice("voice gateway binary op \(message.opcode, privacy: .public) (\(message.payload.count, privacy: .public) bytes)")
        switch message.opcode {
        case 25: dave?.externalSender(message.payload)
        case 27: dave?.proposals(message.payload)
        case 29: if let t = message.transition { dave?.announceCommit(transitionID: t.id, commit: t.body) }
        case 30: if let t = message.transition { dave?.welcome(transitionID: t.id, welcome: t.body) }
        default: break
        }
    }

    private func ready(_ d: [String: Any]) {
        guard let ssrc = Self.int(d["ssrc"]), let ip = d["ip"] as? String, let port = Self.uint16(d["port"]),
              let modes = d["modes"] as? [String] else {
            stop(reason: "The voice server sent an unexpected reply.")
            return
        }
        guard let mode = TransportCipher.Mode.preferred(from: modes) else {
            stop(reason: "The voice server offered no encryption Duhcord supports.")
            return
        }
        // Discord gives an IP address here; nothing to resolve, so nothing to redirect.
        guard IPv4Address(ip) != nil || IPv6Address(ip) != nil, let endpointPort = NWEndpoint.Port(rawValue: port) else {
            stop(reason: "The voice server sent an invalid address.")
            return
        }
        self.ssrc = UInt32(truncatingIfNeeded: ssrc)
        self.mode = mode
        dave?.assignSSRC(self.ssrc)
        openUDP(host: NWEndpoint.Host(ip), port: endpointPort)
    }

    private func sessionDescription(_ d: [String: Any]) {
        let keyBytes = (d["secret_key"] as? [Any] ?? []).compactMap { value -> UInt8? in
            Self.int(value).map { UInt8(truncatingIfNeeded: $0) }
        }
        guard let name = d["mode"] as? String, let mode = TransportCipher.Mode(rawValue: name),
              let cipher = TransportCipher(mode: mode, secretKey: keyBytes) else {
            stop(reason: "The voice server sent an unexpected session.")
            return
        }
        self.cipher = cipher
        dave?.protocolSelected(version: Self.uint16(d["dave_protocol_version"]) ?? 0)
        connected = true
        runAudio()
        startSpeakingReports()
        startStatsLog()
        reportConnected()
    }

    private func clientLeft(_ userID: String) {
        dave?.clientDisconnected(userID)
        for (ssrc, user) in users where user == userID {
            users[ssrc] = nil
            decoders[ssrc] = nil
            lastPacketSequence[ssrc] = nil
            audio.mixer.remove(ssrc)
        }
        heard[userID] = nil
    }

    private func startHeartbeat(milliseconds: Double) {
        heartbeat?.cancel()
        awaitingAck = false
        let interval = min(max(milliseconds / 1000, 1), 60)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if self.awaitingAck {
                // No answer to the last heartbeat: the connection is dead. Closing it leads to a resume.
                self.socket?.cancel(with: .goingAway, reason: nil)
                return
            }
            self.awaitingAck = true
            self.sendJSON(op: 3, ["t": Int(Date().timeIntervalSince1970 * 1000), "seq_ack": self.lastSequence])
        }
        heartbeat = timer
        timer.resume()
    }

    private func sendJSON(op: Int, _ d: [String: Any]) {
        guard let socket, let data = try? JSONSerialization.data(withJSONObject: ["op": op, "d": d]),
              let text = String(data: data, encoding: .utf8) else { return }
        socket.send(.string(text)) { _ in }
    }

    private func sendBinary(_ op: UInt8, _ payload: [UInt8]) {
        socket?.send(.data(VoiceBinaryMessage.outgoing(opcode: op, payload: payload))) { _ in }
    }

    // MARK: - UDP

    private func openUDP(host: NWEndpoint.Host, port: NWEndpoint.Port) {
        let connection = NWConnection(host: host, port: port, using: .udp)
        udp = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, connection === self.udp else { return }
            switch state {
            case .ready: self.discoverAddress()
            case .failed: self.stop(reason: "Couldn't reach the voice server.")
            default: break
            }
        }
        connection.start(queue: queue)
        receiveUDP(on: connection)
    }

    /// Asks the voice server which address and port it sees us on, then tells the voice gateway.
    private func discoverAddress() {
        let request = IPDiscovery.request(ssrc: ssrc)
        // UDP can drop packets: ask up to three times, and give up after five seconds.
        for attempt in 0..<3 {
            schedule(after: Double(attempt), repeating: nil) { [weak self] in
                guard let self, !self.protocolSelected else { return }
                self.udp?.send(content: Data(request), completion: .idempotent)
            }
        }
        schedule(after: 5, repeating: nil) { [weak self] in
            guard let self, !self.protocolSelected else { return }
            self.stop(reason: "The voice server didn't answer.")
        }
    }

    private func receiveUDP(on connection: NWConnection) {
        connection.receiveMessage { [weak self, weak connection] data, _, _, error in
            guard let self, let connection, connection === self.udp, !self.stopped else { return }
            if let data { self.udpPacket([UInt8](data)) }
            if error == nil {
                self.receiveUDP(on: connection)
            } else {
                switch connection.state {
                case .cancelled, .failed: break
                default: self.receiveUDP(on: connection)
                }
            }
        }
    }

    private func udpPacket(_ bytes: [UInt8]) {
        guard let cipher else {
            guard !protocolSelected, let mode, let discovered = IPDiscovery.parse(bytes) else { return }
            protocolSelected = true
            sendJSON(op: 1, ["protocol": "udp",
                             "data": ["address": discovered.address, "port": Int(discovered.port), "mode": mode.rawValue] as [String: Any]])
            startKeepAlive()
            return
        }
        guard !deafened else { return }
        // Ignore multiplexed RTCP packets (RFC 5761 payload types 72...76) before stats accounting.
        if bytes.count >= 2, (72...76).contains(bytes[1] & 0x7F) { return }
        stats.received += 1
        guard let packet = RTP.open(bytes, cipher: cipher) else {
            stats.unreadable += 1
            return
        }
        guard let userID = users[packet.ssrc] else {
            stats.unknownSender += 1
            return
        }
        // Drop duplicates and stragglers before decryption, but only advance lastPacketSequence after DAVE
        // verifies the frame so a replayed/unauthenticated packet can't jump the sequence window forward.
        let step: Int16?
        if let last = lastPacketSequence[packet.ssrc] {
            let delta = Int16(bitPattern: packet.sequence &- last)
            if delta <= 0 { return }
            step = delta
        } else {
            step = nil
        }

        guard let frame = dave?.decrypt(packet.payload, from: userID) else {
            stats.undecryptable += 1
            return
        }
        if let step { stats.lost += Int(step) - 1 }
        lastPacketSequence[packet.ssrc] = packet.sequence
        stats.played += 1
        if frame != Opus.silence { heard[userID] = DispatchTime.now().uptimeNanoseconds }
        let decoder: OpusDecoder
        if let existing = decoders[packet.ssrc] {
            decoder = existing
        } else {
            guard let created = OpusDecoder() else { return }
            decoders[packet.ssrc] = created
            decoder = created
        }
        let peerGain = audioSettings.volume(forPeer: userID)
        if peerGain <= 0.0001 { return }
        if var pcm = decoder.decode(frame) {
            if abs(peerGain - 1.0) > 0.001 {
                for idx in pcm.indices {
                    pcm[idx] = max(-1.0, min(1.0, pcm[idx] * peerGain))
                }
            }
            audio.mixer.push(pcm, for: packet.ssrc)
        }
    }

    /// Keeps the NAT mapping open while we're quiet, so other people's audio keeps reaching us.
    private func startKeepAlive() {
        schedule(after: 5, repeating: 5) { [weak self] in
            guard let self, let udp = self.udp else { return }
            self.keepAliveCounter &+= 1
            var packet = [UInt8](repeating: 0, count: 8)
            withUnsafeBytes(of: self.keepAliveCounter.littleEndian) { packet.replaceSubrange(0..<4, with: $0) }
            udp.send(content: Data(packet), completion: .idempotent)
        }
    }

    private func schedule(after delay: Double, repeating interval: Double?, _ action: @escaping @Sendable () -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        if let interval {
            timer.schedule(deadline: .now() + delay, repeating: interval)
        } else {
            timer.schedule(deadline: .now() + delay)
        }
        timer.setEventHandler(handler: action)
        timers.append(timer)
        timer.resume()
    }

    // MARK: - Microphone and sending

    private func checkMicrophone() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            voiceLog.notice("microphone allowed")
            microphoneAllowed = true
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                guard let self else { return }
                self.queue.async {
                    voiceLog.notice("microphone request answered: \(granted, privacy: .public)")
                    self.microphoneAllowed = granted
                    if !granted { self.onEvent?(.microphoneDenied) }
                    self.runAudio()
                }
            }
        default:
            voiceLog.notice("microphone denied by macOS settings")
            onEvent?(.microphoneDenied)
        }
    }

    /// Starts, rebuilds or stops the audio engine to match mute, deafen and the microphone permission.
    private func runAudio() {
        guard connected, !stopped else { return }
        let capture = microphoneAllowed && !muted && !deafened
        let playback = !deafened
        let next = AudioRun(capture: capture, playback: playback, inputUID: audioSettings.inputDeviceUID,
                            outputUID: audioSettings.outputDeviceUID, voiceProcessing: audioSettings.voiceProcessing)
        if audioRun == next { return }
        audioRun = next
        voiceLog.notice("audio: microphone \(capture, privacy: .public), speakers \(playback, privacy: .public)")
        let volume = audioSettings.outputVolume
        do {
            try audio.run(capture: capture, playback: playback, inputUID: next.inputUID, outputUID: next.outputUID,
                          outputVolume: volume, voiceProcessing: next.voiceProcessing)
        } catch {
            voiceLog.error("audio engine failed: \(error.localizedDescription, privacy: .public)")
            if capture, (try? audio.run(capture: false, playback: playback, inputUID: next.inputUID,
                                        outputUID: next.outputUID, outputVolume: volume, voiceProcessing: next.voiceProcessing)) != nil {
                audioRun?.capture = false
                return
            }
            if (try? audio.run(capture: false, playback: playback, inputUID: nil, outputUID: nil, outputVolume: volume,
                               voiceProcessing: next.voiceProcessing)) != nil {
                audioRun = AudioRun(capture: false, playback: playback, inputUID: nil, outputUID: nil,
                                    voiceProcessing: next.voiceProcessing)
            } else {
                audioRun = nil
            }
        }
    }

    private func captured(_ frame: [Float]) {
        guard connected, !stopped else { return }
        // RTP timestamps follow real time, including the gaps while we're quiet.
        defer { sendTimestamp &+= UInt32(Opus.frameSize) }
        guard !muted, !deafened, cipher != nil else { return }

        var samples = frame
        let gain = audioSettings.inputVolume
        if gain != 1 {
            for index in samples.indices { samples[index] *= gain }
        }
        let level = (samples.reduce(0) { $0 + $1 * $1 } / Float(max(samples.count, 1))).squareRoot()
        let activeVoice: Bool
        if audioSettings.pushToTalk {
            activeVoice = audioSettings.pushToTalkActive
        } else {
            activeVoice = level > audioSettings.vadThreshold
        }
        if activeVoice {
            quietFrames = 0
            if !talking {
                talking = true
                sendJSON(op: 5, ["speaking": 1, "delay": 0, "ssrc": Int(ssrc)])
            }
        } else if talking {
            quietFrames += 1
            if audioSettings.pushToTalk || quietFrames > Self.hangoverFrames {
                stopTalking()
                return
            }
        }
        guard talking, let opus = encoder?.encode(samples) else { return }
        stats.spoken += 1
        sendAudio(opus)
    }

    private func stopTalking() {
        talking = false
        // Five silence frames with advancing timestamps stop other clients from smoothing over the gap with made-up audio.
        for _ in 0..<5 {
            sendAudio(Opus.silence)
            sendTimestamp &+= UInt32(Opus.frameSize)
        }
        sendJSON(op: 5, ["speaking": 0, "delay": 0, "ssrc": Int(ssrc)])
    }

    private func sendAudio(_ opus: [UInt8]) {
        // No end-to-end key yet means nothing is sent, rather than sending without it.
        guard let cipher, let udp else { return }
        guard encrypted, let sealed = dave?.encrypt(opus, ssrc: ssrc) else {
            stats.notEncrypted += 1
            return
        }
        guard let packet = try? RTP.seal(sealed, sequence: sendSequence, timestamp: sendTimestamp, ssrc: ssrc,
                                         nonce: sendNonce, cipher: cipher) else { return }
        stats.sent += 1
        sendSequence &+= 1
        sendNonce &+= 1
        udp.send(content: Data(packet), completion: .idempotent)
    }

    // MARK: - Reporting

    private func reportConnected() {
        guard connected, !stopped, reportedEncryption != encrypted else { return }
        reportedEncryption = encrypted
        onEvent?(.connected(endToEndEncrypted: encrypted))
    }

    private func startStatsLog() {
        schedule(after: 10, repeating: 10) { [weak self] in
            guard let self, self.stats != self.loggedStats else { return }
            self.loggedStats = self.stats
            let s = self.stats
            voiceLog.notice("""
            audio totals: received \(s.received, privacy: .public), unreadable \(s.unreadable, privacy: .public), \
            unknown sender \(s.unknownSender, privacy: .public), undecryptable \(s.undecryptable, privacy: .public), \
            played \(s.played, privacy: .public); spoke \(s.spoken, privacy: .public) frames, sent \(s.sent, privacy: .public), \
            held back (no end-to-end key) \(s.notEncrypted, privacy: .public); e2ee \(self.encrypted, privacy: .public)
            """)
        }
    }

    func setStatsWanted(_ wanted: Bool) {
        statsTimer?.cancel()
        statsTimer = nil
        guard wanted, !stopped else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1)
        timer.setEventHandler { [weak self] in self?.reportStats() }
        statsTimer = timer
        timer.resume()
    }

    private func recordPing(_ milliseconds: Double) {
        let now = DispatchTime.now().uptimeNanoseconds
        pings.append((now, milliseconds))
        pings.removeAll { now - $0.time > 300_000_000_000 }
    }

    private func reportStats() {
        guard connected, !stopped else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        // "c-ord12-816a989c.discord.media:443" → "c-ord12-816a989c"
        let server = String(request.endpoint.prefix { $0 != "." && $0 != ":" })
        let transport: String
        switch mode {
        case .aes256GCM?: transport = "AES-256-GCM"
        case .xChaCha20Poly1305?: transport = "XChaCha20-Poly1305"
        case nil: transport = "None"
        }
        onEvent?(.stats(VoiceStats(
            server: server,
            pings: pings.map { .init(age: Double(now - $0.time) / 1e9, milliseconds: $0.milliseconds) },
            packetsReceived: stats.received - stats.unreadable, packetsLost: stats.lost, packetsSent: stats.sent,
            unreadable: stats.unreadable, undecryptable: stats.undecryptable, endToEndEncrypted: encrypted,
            transport: transport, daveProtocolVersion: Int(dave?.protocolVersion ?? 0), privacyCode: dave?.privacyCode,
            microphone: AudioDevices.name(forUID: audioSettings.inputDeviceUID) ?? AudioDevices.defaultInputName,
            output: AudioDevices.name(forUID: audioSettings.outputDeviceUID) ?? AudioDevices.defaultOutputName)))
    }

    private func startSpeakingReports() {
        schedule(after: 0.2, repeating: 0.2) { [weak self] in
            guard let self else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            self.heard = self.heard.filter { now - $0.value < Self.speakingHold }
            var speakers = Array(self.heard.keys)
            if self.talking { speakers.append(self.request.userID) }
            speakers.sort()
            guard speakers != self.reportedSpeakers else { return }
            self.reportedSpeakers = speakers
            self.onEvent?(.speaking(speakers))
        }
    }

    // MARK: - JSON helpers

    private static func int(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue }

    private static func uint16(_ value: Any?) -> UInt16? { int(value).flatMap { UInt16(exactly: $0) } }
}
