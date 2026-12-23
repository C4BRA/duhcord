import Foundation
import Network

public enum GatewayEvent: Sendable {
    case ready(ReadyEvent)
    case resumed
    case guildCreate(Guild)
    case guildUpdate(Guild)
    case guildDelete(Snowflake)
    case guildMemberListUpdate(GuildMemberListUpdate)
    case guildEmojisUpdate(GuildEmojisUpdateEvent)
    case userGuildSettingsUpdate(UserGuildSettings)
    case channelCreate(Channel)
    case channelUpdate(Channel)
    case channelDelete(Channel)
    case channelRecipientAdd(ChannelRecipientEvent)
    case channelRecipientRemove(ChannelRecipientEvent)
    case channelPinsUpdate(ChannelPinsUpdateEvent)
    case threadCreate(Channel)
    case threadUpdate(Channel)
    case threadDelete(ThreadDeleteEvent)
    case threadListSync(ThreadListSyncEvent)
    case guildMemberUpdate(GuildMemberUpdateEvent)
    case guildMemberRemove(GuildMemberRemoveEvent)
    case guildRoleCreate(GuildRoleEvent)
    case guildRoleUpdate(GuildRoleEvent)
    case guildRoleDelete(GuildRoleDeleteEvent)
    case messageCreate(Message)
    case messageUpdate(MessageUpdate)
    case messageDelete(MessageDelete)
    case messageDeleteBulk(MessageDeleteBulk)
    case messageReactionAdd(ReactionEvent)
    case messageReactionRemove(ReactionEvent)
    case messageReactionRemoveAll(ReactionRemoveAllEvent)
    case messageReactionRemoveEmoji(ReactionRemoveEmojiEvent)
    case messagePollVoteAdd(PollVoteEvent)
    case messagePollVoteRemove(PollVoteEvent)
    case messageAck(MessageAck)
    case channelUnreadUpdate(ChannelUnreadUpdate)
    case typingStart(TypingStart)
    case voiceStateUpdate(VoiceState)
    case voiceServerUpdate(VoiceServerUpdate)
    case guildMembersChunk(GuildMembersChunk)
    /// Someone's status or activities changed.
    case presenceUpdate(Presence)
    case relationshipAdd(Relationship)
    case relationshipUpdate(Relationship)
    case relationshipRemove(RelationshipRemoveEvent)
    case userNoteUpdate(UserNoteUpdateEvent)
    case callCreate(DMCallEvent)
    case callUpdate(DMCallEvent)
    case callDelete(DMCallDeleteEvent)
    case guildBanAdd(GuildBanEvent)
    case guildBanRemove(GuildBanEvent)
    case streamCreate(StreamCreateEvent)
    case streamUpdate(StreamUpdateEvent)
    case streamServerUpdate(StreamServerUpdateEvent)
    case streamDelete(StreamDeleteEvent)
}

@MainActor
public protocol GatewayClientDelegate: AnyObject {
    func gateway(_ gateway: GatewayClient, didReceive event: GatewayEvent)
    func gateway(_ gateway: GatewayClient, didChangeState state: GatewayClient.State)
}

/// The Discord gateway connection: a WebSocket that streams events to us.
///
/// All internal state lives on a private serial queue. Delegate callbacks are delivered on the main queue.
// Gateway protocol state is confined to its private serial queue.
public final class GatewayClient: NSObject, @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case disconnected
        case connecting
        case connected
        /// A routine reconnect (Discord asked for one, or the socket dropped once). Happens silently.
        case reconnecting
        /// Couldn't reach Discord. We keep retrying in the background.
        case unreachable
        /// The token was rejected. We will not reconnect.
        case authenticationFailed
        /// Discord closed the connection with a code that means reconnecting won't help.
        case closed(code: Int)
    }

    private enum Op {
        static let dispatch = 0
        static let heartbeat = 1
        static let identify = 2
        static let presenceUpdate = 3
        static let resume = 6
        static let reconnect = 7
        static let invalidSession = 9
        static let hello = 10
        static let heartbeatAck = 11
        static let voiceStateUpdate = 4
        static let requestGuildMembers = 8
        static let streamCreate = 18
        static let streamDelete = 19
        static let streamWatch = 20
        static let streamSetPaused = 22
        static let guildSubscriptionsBulk = 37
    }

    /// Close codes after which reconnecting is pointless.
    /// Cap on one decompressed message. The largest READY is tens of MB; this stops a decompression bomb.
    static let maxMessageSize = 128 * 1024 * 1024
    private static let fatalCloseCodes: Set<Int> = [4004, 4010, 4011, 4012, 4013, 4014]

    @MainActor public weak var delegate: GatewayClientDelegate?

    private let token: String
    private var initialStatus: String
    private let queue = DispatchQueue(label: "duhcord.gateway")
    private let decoder = makeDiscordDecoder()
    private let session = SecureSession.shared.session

    private var task: URLSessionWebSocketTask?
    /// Decompresses the current socket's stream; replaced with every new socket.
    private var inflater: ZlibStream?
    private var heartbeatTimer: DispatchSourceTimer?
    private var awaitingAck = false
    private var sequence: Int?
    private var sessionID: String?
    private var resumeURL: URL?
    /// Reconnect attempts since the last successful READY/RESUMED. One quiet retry precedes background backoff.
    private var reconnectAttempt = 0
    private var reconnectWorkItem: DispatchWorkItem?
    private var pathMonitor: NWPathMonitor?
    private var state: State = .disconnected
    private var stopped = false

    /// Where to reconnect: the resume address while a session can be resumed, else the main gateway.
    private var reconnectURL: URL { (sessionID != nil ? resumeURL : nil) ?? ClientIdentity.gatewayURL }

    static func reconnectDelay(attempt: Int, random: Double) -> TimeInterval {
        min(60, pow(2, Double(attempt))) * (0.5 + 0.5 * random)
    }

    public init(token: String, initialStatus: String = "online") {
        self.token = token
        self.initialStatus = initialStatus
        super.init()
    }

    public func connect() {
        queue.async {
            self.stopped = false
            self.reconnectAttempt = 0
            self.startPathMonitor()
            self.open(url: ClientIdentity.gatewayURL)
            self.publish(state: .connecting)
        }
    }

    /// Tries again after `unreachable`, resuming the previous session if Discord still has it.
    public func retry() {
        queue.async { self.retryNow() }
    }

    public func disconnect() {
        queue.async {
            self.stopped = true
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            self.pathMonitor?.cancel()
            self.pathMonitor = nil
            self.teardown(closeCode: .normalClosure)
            self.sessionID = nil
            self.sequence = nil
            self.publish(state: .disconnected)
        }
    }

    /// Tells Discord we are looking at a guild so it sends us that guild's live events. Large guilds don't
    /// stream messages to user accounts until this is sent.
    ///
    /// Uses opcode 37 (bulk guild subscriptions), as the official client does; opcode 14 is deprecated.
    /// `typing` must be true or Discord ignores the subscription for very large guilds. Only the fields
    /// listed are changed on Discord's side; threads, activities and member updates stay off.
    public func subscribe(toGuild guildID: Snowflake) {
        queue.async { self.send(Self.subscriptionPayload(guildID: guildID)) }
    }

    /// Subscribes to live guild events plus a channel's member-list ranges (e.g. `[[0, 99]]`) via Opcode 37.
    public func subscribe(toGuild guildID: Snowflake, channelID: Snowflake, ranges: [[Int]] = [[0, 99]]) {
        queue.async {
            self.send(Self.subscriptionPayload(guildID: guildID, channelID: channelID, ranges: ranges))
        }
    }

    /// Updates our live presence status and optional custom status over Gateway Opcode 3.
    public func updatePresence(status: String, customStatus: CustomStatusSetting? = nil) {
        queue.async {
            self.initialStatus = status
            var activities: [[String: Any]] = []
            if let custom = customStatus, !custom.isEmpty {
                var act: [String: Any] = ["name": "Custom Status", "type": 4]
                if let text = custom.text, !text.isEmpty { act["state"] = text }
                if let emojiName = custom.emojiName, !emojiName.isEmpty {
                    var emoji: [String: Any] = ["name": emojiName]
                    if let id = custom.emojiId { emoji["id"] = id }
                    act["emoji"] = emoji
                }
                activities.append(act)
            }
            self.send([
                "op": Op.presenceUpdate,
                "d": [
                    "status": status,
                    "since": 0,
                    "activities": activities,
                    "afk": false,
                ] as [String: Any],
            ])
        }
    }

    /// Joins, moves between or (with a nil channel) leaves voice channels (guild or DM when `guildID` is nil).
    public func updateVoiceState(guildID: Snowflake?, channelID: Snowflake?, selfMute: Bool, selfDeaf: Bool) {
        queue.async {
            self.send([
                "op": Op.voiceStateUpdate,
                "d": [
                    "guild_id": guildID.map { $0 as Any } ?? NSNull(),
                    "channel_id": channelID.map { $0 as Any } ?? NSNull(),
                    "self_mute": selfMute,
                    "self_deaf": selfDeaf,
                    "self_video": false,
                ] as [String: Any],
            ])
        }
    }

    // MARK: - Go Live Screen Sharing (`V-06`)

    public func createStream(guildID: Snowflake?, channelID: Snowflake, preferredRegion: String? = nil) {
        queue.async {
            let type = (guildID?.isEmpty == false) ? "guild" : "call"
            self.send([
                "op": Op.streamCreate,
                "d": [
                    "type": type,
                    "guild_id": guildID.map { $0 as Any } ?? NSNull(),
                    "channel_id": channelID,
                    "preferred_region": preferredRegion.map { $0 as Any } ?? NSNull(),
                ] as [String: Any],
            ])
        }
    }

    public func deleteStream(streamKey: String) {
        queue.async {
            self.send(["op": Op.streamDelete, "d": ["stream_key": streamKey]])
        }
    }

    public func watchStream(streamKey: String) {
        queue.async {
            self.send(["op": Op.streamWatch, "d": ["stream_key": streamKey]])
        }
    }

    public func setStreamPaused(streamKey: String, paused: Bool) {
        queue.async {
            self.send(["op": Op.streamSetPaused, "d": ["stream_key": streamKey, "paused": paused] as [String: Any]])
        }
    }

    /// Asks for specific members (at most 100), as the official client does to show names it hasn't seen.
    public func requestMembers(guildID: Snowflake, userIDs: [Snowflake], presences: Bool = false) {
        queue.async {
            self.send([
                "op": Op.requestGuildMembers,
                "d": ["guild_id": guildID, "user_ids": Array(userIDs.prefix(100)), "presences": presences] as [String: Any],
            ])
        }
    }

    static func subscriptionPayload(guildID: Snowflake, channelID: Snowflake? = nil,
                                    ranges: [[Int]]? = nil) -> [String: Any] {
        let withMembers = channelID != nil && ranges?.isEmpty == false
        var options: [String: Any] = [
            "typing": true,
            "threads": withMembers,
            "activities": withMembers,
            "member_updates": withMembers,
        ]
        if let channelID, let ranges, !ranges.isEmpty {
            options["channels"] = [channelID: ranges]
        }
        return [
            "op": Op.guildSubscriptionsBulk,
            "d": ["subscriptions": [guildID: options]] as [String: Any],
        ]
    }

    // MARK: - Connection lifecycle

    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, path.status == .satisfied, self.state == .unreachable else { return }
            self.retryNow()
        }
        pathMonitor = monitor
        monitor.start(queue: queue)
    }

    private func retryNow() {
        guard !stopped else { return }
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        reconnectAttempt = 0
        open(url: reconnectURL)
        publish(state: .connecting)
    }

    private func open(url: URL) {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        teardown(closeCode: .goingAway)
        var request = URLRequest(url: url)
        request.setValue(ClientIdentity.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://discord.com", forHTTPHeaderField: "Origin")
        let task = session.webSocketTask(with: request)
        // READY for a user account can be several megabytes, even compressed.
        task.maximumMessageSize = 64 * 1024 * 1024
        inflater = ZlibStream(maxMessageSize: Self.maxMessageSize)
        self.task = task
        task.resume()
        receive(on: task)
    }

    private func teardown(closeCode: URLSessionWebSocketTask.CloseCode) {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        awaitingAck = false
        task?.cancel(with: closeCode, reason: nil)
        task = nil
        inflater = nil
    }

    private func scheduleReconnect(closeCode: Int?) {
        guard !stopped else { return }
        if let closeCode {
            if Self.fatalCloseCodes.contains(closeCode) {
                stopped = true
                teardown(closeCode: .normalClosure)
                // 4004: the token was rejected.
                publish(state: closeCode == 4004 ? .authenticationFailed : .closed(code: closeCode))
                return
            }
            // These codes invalidate the session, so we must identify from scratch.
            if closeCode == 4007 || closeCode == 4009 {
                sessionID = nil
                sequence = nil
            }
        }

        teardown(closeCode: .goingAway)
        // Discord routinely asks clients to reconnect, so allow one quiet attempt before showing the offline bar.
        if reconnectAttempt == 0 {
            reconnectAttempt = 1
            publish(state: .reconnecting)
            scheduleReconnect(after: Double.random(in: 1...3))
            return
        }
        publish(state: .unreachable)
        let delay = Self.reconnectDelay(attempt: reconnectAttempt, random: Double.random(in: 0...1))
        reconnectAttempt += 1
        scheduleReconnect(after: delay)
    }

    private func scheduleReconnect(after delay: TimeInterval) {
        guard !stopped else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped, self.task == nil else { return }
            self.reconnectWorkItem = nil
            self.open(url: self.reconnectURL)
        }
        reconnectWorkItem?.cancel()
        reconnectWorkItem = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - Receiving

    private func receive(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                // Ignore callbacks from a socket we have already replaced.
                guard task === self.task else { return }
                switch result {
                case .success(let message):
                    switch message {
                    case .string(let text):
                        self.handle(Data(text.utf8))
                    case .data(let data):
                        // Compressed frames. A stream that fails to decompress can't be picked up mid-way,
                        // so drop the socket and resume on a fresh one.
                        do {
                            guard let inflater = self.inflater else { throw ZlibStream.Failure.corrupt }
                            if let message = try inflater.push(data) { self.handle(message) }
                        } catch {
                            #if DEBUG
                            print("[gateway] couldn't decompress: \(error)")
                            #endif
                            self.scheduleReconnect(closeCode: nil)
                            return
                        }
                    @unknown default:
                        break
                    }
                    self.receive(on: task)
                case .failure:
                    let code = task.closeCode == .invalid ? nil : task.closeCode.rawValue
                    self.scheduleReconnect(closeCode: code)
                }
            }
        }
    }

    /// One gateway frame, parsed once: op/s/t are read, then `d` is decoded as the type `t` calls for.
    /// Event types Duhcord doesn't use never have their `d` decoded.
    private struct Payload: Decodable {
        let op: Int
        let s: Int?
        let event: GatewayEvent?
        let heartbeatInterval: Double?
        let resumable: Bool?

        private enum Keys: String, CodingKey { case op, s, t, d }
        private struct Hello: Decodable { let heartbeatInterval: Double }
        private struct Deleted: Decodable { let id: Snowflake }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            // Locals rather than the properties, so the helper below doesn't capture self before init finishes.
            let opcode = try c.decode(Int.self, forKey: .op)
            op = opcode
            s = try c.decodeIfPresent(Int.self, forKey: .s)
            let type = try c.decodeIfPresent(String.self, forKey: .t)

            func d<T: Decodable>(_: T.Type) -> T? {
                do {
                    return try c.decode(T.self, forKey: .d)
                } catch {
                    #if DEBUG
                    print("[gateway] failed to decode \(type ?? "op \(opcode)"): \(error)")
                    #endif
                    return nil
                }
            }

            heartbeatInterval = opcode == Op.hello ? d(Hello.self)?.heartbeatInterval : nil
            resumable = opcode == Op.invalidSession ? d(Bool.self) : nil
            switch opcode == Op.dispatch ? (type ?? "") : "" {
            case "READY": event = d(ReadyEvent.self).map { .ready($0) }
            case "RESUMED": event = .resumed
            case "GUILD_CREATE": event = d(Guild.self).map { .guildCreate($0) }
            case "GUILD_UPDATE": event = d(Guild.self).map { .guildUpdate($0) }
            case "GUILD_DELETE": event = d(Deleted.self).map { .guildDelete($0.id) }
            case "GUILD_MEMBER_LIST_UPDATE": event = d(GuildMemberListUpdate.self).map { .guildMemberListUpdate($0) }
            case "GUILD_EMOJIS_UPDATE": event = d(GuildEmojisUpdateEvent.self).map { .guildEmojisUpdate($0) }
            case "USER_GUILD_SETTINGS_UPDATE": event = d(UserGuildSettings.self).map { .userGuildSettingsUpdate($0) }
            case "CHANNEL_CREATE": event = d(Channel.self).map { .channelCreate($0) }
            case "CHANNEL_UPDATE": event = d(Channel.self).map { .channelUpdate($0) }
            case "CHANNEL_DELETE": event = d(Channel.self).map { .channelDelete($0) }
            case "MESSAGE_CREATE": event = d(Message.self).map { .messageCreate($0) }
            case "MESSAGE_UPDATE": event = d(MessageUpdate.self).map { .messageUpdate($0) }
            case "MESSAGE_DELETE": event = d(MessageDelete.self).map { .messageDelete($0) }
            case "MESSAGE_DELETE_BULK": event = d(MessageDeleteBulk.self).map { .messageDeleteBulk($0) }
            case "MESSAGE_REACTION_ADD": event = d(ReactionEvent.self).map { .messageReactionAdd($0) }
            case "MESSAGE_REACTION_REMOVE": event = d(ReactionEvent.self).map { .messageReactionRemove($0) }
            case "MESSAGE_REACTION_REMOVE_ALL": event = d(ReactionRemoveAllEvent.self).map { .messageReactionRemoveAll($0) }
            case "MESSAGE_REACTION_REMOVE_EMOJI": event = d(ReactionRemoveEmojiEvent.self).map { .messageReactionRemoveEmoji($0) }
            case "MESSAGE_POLL_VOTE_ADD": event = d(PollVoteEvent.self).map { .messagePollVoteAdd($0) }
            case "MESSAGE_POLL_VOTE_REMOVE": event = d(PollVoteEvent.self).map { .messagePollVoteRemove($0) }
            case "MESSAGE_ACK": event = d(MessageAck.self).map { .messageAck($0) }
            case "TYPING_START": event = d(TypingStart.self).map { .typingStart($0) }
            case "CHANNEL_UNREAD_UPDATE": event = d(ChannelUnreadUpdate.self).map { .channelUnreadUpdate($0) }
            case "CHANNEL_RECIPIENT_ADD": event = d(ChannelRecipientEvent.self).map { .channelRecipientAdd($0) }
            case "CHANNEL_RECIPIENT_REMOVE": event = d(ChannelRecipientEvent.self).map { .channelRecipientRemove($0) }
            case "CHANNEL_PINS_UPDATE": event = d(ChannelPinsUpdateEvent.self).map { .channelPinsUpdate($0) }
            case "THREAD_CREATE": event = d(Channel.self).map { .threadCreate($0) }
            case "THREAD_UPDATE": event = d(Channel.self).map { .threadUpdate($0) }
            case "THREAD_DELETE": event = d(ThreadDeleteEvent.self).map { .threadDelete($0) }
            case "THREAD_LIST_SYNC": event = d(ThreadListSyncEvent.self).map { .threadListSync($0) }
            case "GUILD_MEMBER_UPDATE": event = d(GuildMemberUpdateEvent.self).map { .guildMemberUpdate($0) }
            case "GUILD_MEMBER_REMOVE": event = d(GuildMemberRemoveEvent.self).map { .guildMemberRemove($0) }
            case "GUILD_ROLE_CREATE": event = d(GuildRoleEvent.self).map { .guildRoleCreate($0) }
            case "GUILD_ROLE_UPDATE": event = d(GuildRoleEvent.self).map { .guildRoleUpdate($0) }
            case "GUILD_ROLE_DELETE": event = d(GuildRoleDeleteEvent.self).map { .guildRoleDelete($0) }
            case "VOICE_STATE_UPDATE": event = d(VoiceState.self).map { .voiceStateUpdate($0) }
            case "VOICE_SERVER_UPDATE": event = d(VoiceServerUpdate.self).map { .voiceServerUpdate($0) }
            case "GUILD_MEMBERS_CHUNK": event = d(GuildMembersChunk.self).map { .guildMembersChunk($0) }
            case "PRESENCE_UPDATE": event = d(RawPresence.self).map { .presenceUpdate($0.presence) }
            case "RELATIONSHIP_ADD": event = d(Relationship.self).map { .relationshipAdd($0) }
            case "RELATIONSHIP_UPDATE": event = d(Relationship.self).map { .relationshipUpdate($0) }
            case "RELATIONSHIP_REMOVE": event = d(RelationshipRemoveEvent.self).map { .relationshipRemove($0) }
            case "USER_NOTE_UPDATE": event = d(UserNoteUpdateEvent.self).map { .userNoteUpdate($0) }
            case "CALL_CREATE": event = d(DMCallEvent.self).map { .callCreate($0) }
            case "CALL_UPDATE": event = d(DMCallEvent.self).map { .callUpdate($0) }
            case "CALL_DELETE": event = d(DMCallDeleteEvent.self).map { .callDelete($0) }
            case "GUILD_BAN_ADD": event = d(GuildBanEvent.self).map { .guildBanAdd($0) }
            case "GUILD_BAN_REMOVE": event = d(GuildBanEvent.self).map { .guildBanRemove($0) }
            case "STREAM_CREATE": event = d(StreamCreateEvent.self).map { .streamCreate($0) }
            case "STREAM_UPDATE": event = d(StreamUpdateEvent.self).map { .streamUpdate($0) }
            case "STREAM_SERVER_UPDATE": event = d(StreamServerUpdateEvent.self).map { .streamServerUpdate($0) }
            case "STREAM_DELETE": event = d(StreamDeleteEvent.self).map { .streamDelete($0) }
            default: event = nil
            }
        }
    }

    private func handle(_ data: Data) {
        guard let payload = try? decoder.decode(Payload.self, from: data) else { return }
        if let s = payload.s { sequence = s }

        switch payload.op {
        case Op.hello:
            guard let interval = payload.heartbeatInterval else { return }
            startHeartbeat(intervalMS: interval)
            if let sessionID, let sequence {
                sendResume(sessionID: sessionID, sequence: sequence)
            } else {
                sendIdentify()
            }
        case Op.heartbeat:
            sendHeartbeat()
        case Op.heartbeatAck:
            awaitingAck = false
        case Op.reconnect:
            // Discord itself asked, so it's reachable: this doesn't count against the one quiet attempt.
            reconnectAttempt = 0
            scheduleReconnect(closeCode: nil)
        case Op.invalidSession:
            if payload.resumable != true {
                sessionID = nil
                sequence = nil
            }
            reconnectAttempt = 0
            scheduleReconnect(closeCode: nil)
        case Op.dispatch:
            if let event = payload.event { dispatch(event) }
        default:
            break
        }
    }

    private func dispatch(_ event: GatewayEvent) {
        switch event {
        case .ready(let ready):
            sessionID = ready.sessionId
            // The resume URL comes from the server and our token is sent to it, so only accept Discord hosts.
            if let urlString = ready.resumeGatewayUrl, let url = URL(string: urlString + ClientIdentity.gatewayQuery),
               url.scheme == "wss", SecureSession.isAllowed(host: url.host) {
                resumeURL = url
            } else {
                resumeURL = nil
            }
            reconnectAttempt = 0
            publish(state: .connected)
        case .resumed:
            reconnectAttempt = 0
            publish(state: .connected)
        default:
            break
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.gateway(self, didReceive: event)
        }
    }

    // MARK: - Sending

    private func send(_ payload: [String: Any]) {
        guard let task,
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { _ in }
    }

    private func sendIdentify() {
        let payload: [String: Any] = [
            "op": Op.identify,
            "d": [
                "token": token,
                "properties": ClientIdentity.properties,
                "presence": [
                    "status": initialStatus,
                    "since": 0,
                    "activities": [] as [Any],
                    "afk": false,
                ] as [String: Any],
                "compress": false,
            ] as [String: Any],
        ]
        send(payload)
    }

    private func sendResume(sessionID: String, sequence: Int) {
        send([
            "op": Op.resume,
            "d": ["token": token, "session_id": sessionID, "seq": sequence] as [String: Any],
        ])
    }

    private func sendHeartbeat() {
        let d: Any = sequence ?? NSNull()
        send(["op": Op.heartbeat, "d": d])
    }

    private func startHeartbeat(intervalMS: Double) {
        heartbeatTimer?.cancel()
        // Clamped: a nonsensical value from the server must not be able to trap the timer.
        let interval = min(max(intervalMS / 1000, 1), 300)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // Discord asks for a random delay before the first heartbeat.
        timer.schedule(deadline: .now() + interval * Double.random(in: 0...1), repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if self.awaitingAck {
                // No ack since the last beat: the connection is dead even if the socket hasn't noticed.
                self.scheduleReconnect(closeCode: nil)
                return
            }
            self.awaitingAck = true
            self.sendHeartbeat()
        }
        heartbeatTimer = timer
        timer.resume()
    }

    private func publish(state: State) {
        guard self.state != state else { return }
        self.state = state
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.gateway(self, didChangeState: state)
        }
    }
}
