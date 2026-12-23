import Darwin
import Foundation

public enum RESTError: Error, LocalizedError {
    case unauthorized
    case forbidden
    case http(status: Int, message: String?)
    case invalidResponse
    case captchaRequired

    public var errorDescription: String? {
        switch self {
        case .unauthorized: return "Your token was rejected. Please log in again."
        case .forbidden: return "You don't have access to that."
        case .http(let status, let message): return message ?? "Discord returned an error (HTTP \(status))."
        case .invalidResponse: return "Discord sent an unexpected response."
        case .captchaRequired: return "Discord asked for a captcha, which Duhcord can't show. Wait a while and try again."
        }
    }
}

/// The handful of REST endpoints we call. Everything else comes over the gateway.
public actor RESTClient {
    /// nil only for the logged-out client used to finish QR login.
    private let token: String?
    private let session: URLSession
    private let decoder = makeDiscordDecoder()

    public init(token: String?, session: URLSession = SecureSession.shared.session) {
        self.token = token
        self.session = session
    }

    /// Up to `limit` messages, newest first, optionally older than `before`, newer than `after`, or centered `around`.
    public func messages(in channelID: Snowflake, before: Snowflake? = nil, after: Snowflake? = nil,
                         around: Snowflake? = nil, limit: Int = 50) async throws -> [Message] {
        var query = [URLQueryItem(name: "limit", value: String(min(max(limit, 1), 100)))]
        if let before { query.append(URLQueryItem(name: "before", value: before)) }
        if let after { query.append(URLQueryItem(name: "after", value: after)) }
        if let around { query.append(URLQueryItem(name: "around", value: around)) }
        let data = try await request("GET", "/channels/\(channelID)/messages", query: query)
        return try decoder.decode(LossyArray<Message>.self, from: data).elements
    }

    /// Marks a channel manually unread starting before `messageID` (caller passes the preceding cursor ID).
    public func markUnread(channelID: Snowflake, messageID: Snowflake) async throws {
        _ = try await request("POST", "/channels/\(channelID)/messages/\(messageID)/ack",
                              body: ["manual": true, "mention_count": 0] as [String: Any])
    }

    /// Forwards `sourceMessageID` from `sourceChannelID` into `targetChannelID` (`message_reference.type = 1`).
    public func forwardMessage(_ sourceMessageID: Snowflake, from sourceChannelID: Snowflake,
                               to targetChannelID: Snowflake, nonce: String) async throws {
        let body: [String: Any] = [
            "content": "",
            "nonce": nonce,
            "tts": false,
            "flags": 0,
            "message_reference": [
                "type": 1,
                "message_id": sourceMessageID,
                "channel_id": sourceChannelID,
            ] as [String: Any],
        ]
        _ = try await request("POST", "/channels/\(targetChannelID)/messages", body: body)
    }

    // MARK: - Polls (`M-16`)

    /// Sets the current user's selected poll answer IDs via Discord's `PUT .../answers/@me` endpoint.
    public func setPollAnswers(_ answerIDs: [Int], on messageID: Snowflake, in channelID: Snowflake) async throws {
        _ = try await request("PUT", "/channels/\(channelID)/polls/\(messageID)/answers/@me",
                              body: ["answer_ids": answerIDs])
    }

    // MARK: - Server & DM Search (`M-07`)

    public func searchMessages(guildID: Snowflake?, channelID: Snowflake?, content: String?,
                               authorID: Snowflake? = nil, inChannelID: Snowflake? = nil,
                               has: String? = nil, pinned: Bool? = nil,
                               offset: Int = 0) async throws -> MessageSearchResult {
        var query: [URLQueryItem] = []
        if let content, !content.isEmpty { query.append(URLQueryItem(name: "content", value: content)) }
        if let authorID, !authorID.isEmpty { query.append(URLQueryItem(name: "author_id", value: authorID)) }
        if let inChannelID, !inChannelID.isEmpty { query.append(URLQueryItem(name: "channel_id", value: inChannelID)) }
        if let has, !has.isEmpty { query.append(URLQueryItem(name: "has", value: has)) }
        if let pinned { query.append(URLQueryItem(name: "pinned", value: pinned ? "true" : "false")) }
        if offset > 0 { query.append(URLQueryItem(name: "offset", value: String(offset))) }
        let path: String
        if let guildID {
            path = "/guilds/\(guildID)/messages/search"
        } else if let channelID {
            path = "/channels/\(channelID)/messages/search"
        } else {
            throw RESTError.invalidResponse
        }
        let data = try await request("GET", path, query: query, retryOnAccepted: true)
        return try decoder.decode(MessageSearchResult.self, from: data)
    }

    // MARK: - Threads (`C-02`)

    public func createThread(fromMessage messageID: Snowflake, in channelID: Snowflake, name: String,
                             autoArchiveDuration: Int = 1440) async throws -> Channel {
        let body: [String: Any] = ["name": name, "auto_archive_duration": autoArchiveDuration]
        let data = try await request("POST", "/channels/\(channelID)/messages/\(messageID)/threads", body: body)
        return try decoder.decode(Channel.self, from: data)
    }

    public func createThread(in channelID: Snowflake, name: String, isPrivate: Bool = false,
                             autoArchiveDuration: Int = 1440) async throws -> Channel {
        let body: [String: Any] = [
            "name": name,
            "type": isPrivate ? ChannelKind.privateThread.rawValue : ChannelKind.publicThread.rawValue,
            "auto_archive_duration": autoArchiveDuration,
        ]
        let data = try await request("POST", "/channels/\(channelID)/threads", body: body)
        return try decoder.decode(Channel.self, from: data)
    }

    public func joinThread(_ threadID: Snowflake) async throws {
        _ = try await request("PUT", "/channels/\(threadID)/thread-members/@me")
    }

    public func leaveThread(_ threadID: Snowflake) async throws {
        _ = try await request("DELETE", "/channels/\(threadID)/thread-members/@me")
    }

    public func archivedThreads(in channelID: Snowflake, isPrivate: Bool = false) async throws -> [Channel] {
        struct Response: Decodable { let threads: LossyArray<Channel> }
        let segment = isPrivate ? "private" : "public"
        let data = try await request("GET", "/channels/\(channelID)/threads/archived/\(segment)")
        return try decoder.decode(Response.self, from: data).threads.elements
    }

    /// Creates a new post (thread with starter message) inside a Forum (`15`) or Media (`16`) channel (`C-05`).
    public func createForumPost(in channelID: Snowflake, title: String, content: String,
                                appliedTags: [Snowflake] = [], autoArchiveDuration: Int = 1440) async throws -> Channel {
        var body: [String: Any] = [
            "name": title,
            "auto_archive_duration": autoArchiveDuration,
            "message": ["content": content] as [String: Any],
        ]
        if !appliedTags.isEmpty { body["applied_tags"] = appliedTags }
        let data = try await request("POST", "/channels/\(channelID)/threads", body: body)
        return try decoder.decode(Channel.self, from: data)
    }

    // MARK: - Server Create / Join Invites (`C-03`) & Mutes (`C-01`)

    public func createGuild(name: String, iconDataURI: String? = nil) async throws -> Guild {
        var body: [String: Any] = ["name": name]
        if let iconDataURI { body["icon"] = iconDataURI }
        let data = try await request("POST", "/guilds", body: body)
        return try decoder.decode(Guild.self, from: data)
    }

    public func fetchInvite(code: String) async throws -> InvitePreview {
        let encoded = Self.encodeEmojiPath(code)
        let query = [
            URLQueryItem(name: "with_counts", value: "true"),
            URLQueryItem(name: "with_expiration", value: "true"),
        ]
        let data = try await request("GET", "/invites/\(encoded)", query: query)
        return try decoder.decode(InvitePreview.self, from: data)
    }

    public func acceptInvite(code: String) async throws -> InvitePreview {
        let encoded = Self.encodeEmojiPath(code)
        let data = try await request("POST", "/invites/\(encoded)", body: [:] as [String: Any])
        return try decoder.decode(InvitePreview.self, from: data)
    }

    /// Updates mute / notification overrides for a server (`guildID`) or specific channel override (`C-01`).
    public func updateUserGuildSettings(guildID: Snowflake, muted: Bool? = nil, muteUntil: String?? = nil,
                                        messageNotifications: Int? = nil, suppressEveryone: Bool? = nil,
                                        suppressRoles: Bool? = nil, hideMutedChannels: Bool? = nil,
                                        channelOverride: (id: Snowflake, muted: Bool?, muteUntil: String??,
                                                          messageNotifications: Int?)? = nil) async throws -> UserGuildSettings {
        var body: [String: Any] = [:]
        if let muted { body["muted"] = muted }
        if let muteUntil {
            if let iso = muteUntil {
                body["mute_config"] = ["end_time": iso, "selected_time_window": -1] as [String: Any]
            } else {
                body["mute_config"] = NSNull()
            }
        }
        if let messageNotifications { body["message_notifications"] = messageNotifications }
        if let suppressEveryone { body["suppress_everyone"] = suppressEveryone }
        if let suppressRoles { body["suppress_roles"] = suppressRoles }
        if let hideMutedChannels { body["hide_muted_channels"] = hideMutedChannels }
        if let ch = channelOverride {
            var ov: [String: Any] = [:]
            if let m = ch.muted { ov["muted"] = m }
            if let mu = ch.muteUntil {
                if let iso = mu {
                    ov["mute_config"] = ["end_time": iso, "selected_time_window": -1] as [String: Any]
                } else {
                    ov["mute_config"] = NSNull()
                }
            }
            if let notif = ch.messageNotifications { ov["message_notifications"] = notif }
            body["channel_overrides"] = [ch.id: ov]
        }
        let data = try await request("PATCH", "/users/@me/guilds/\(guildID)/settings", body: body)
        return try decoder.decode(UserGuildSettings.self, from: data)
    }

    /// Pinned messages in `channelID` (up to 50).
    public func pins(in channelID: Snowflake) async throws -> [Message] {
        let data = try await request("GET", "/channels/\(channelID)/pins")
        return try decoder.decode(LossyArray<Message>.self, from: data).elements
    }

    public func pinMessage(_ messageID: Snowflake, in channelID: Snowflake) async throws {
        _ = try await request("PUT", "/channels/\(channelID)/pins/\(messageID)")
    }

    public func unpinMessage(_ messageID: Snowflake, in channelID: Snowflake) async throws {
        _ = try await request("DELETE", "/channels/\(channelID)/pins/\(messageID)")
    }

    public struct CloudAttachmentDescriptor: Sendable {
        public let id: Int
        public let filename: String
        public let fileSize: Int

        public init(id: Int, filename: String, fileSize: Int) {
            self.id = id
            self.filename = filename
            self.fileSize = fileSize
        }
    }

    public struct CloudAttachmentSlot: Decodable, Sendable {
        public let id: Int
        public let uploadUrl: String
        public let uploadFilename: String
    }

    public struct SentAttachmentRef: Decodable, Sendable {
        public let id: Snowflake
        public let filename: String
        public let url: String
    }

    public struct SentMessageInfo: Decodable, Sendable {
        public let id: Snowflake
        public let attachments: [SentAttachmentRef]
    }

    /// Sends a message with optional attachments and optional reply target, returning the created message ID.
    @discardableResult
    public func sendMessage(_ content: String, to channelID: Snowflake, nonce: String,
                            files: [UploadFile] = [], replyToMessageID: Snowflake? = nil,
                            mentionRepliedUser: Bool = true) async throws -> Snowflake? {
        try await sendMessageReturningInfo(content, to: channelID, nonce: nonce, files: files,
                                           replyToMessageID: replyToMessageID,
                                           mentionRepliedUser: mentionRepliedUser)?.id
    }

    /// Sends a message (multipart when files are present) and returns the created message ID + attachment refs.
    public func sendMessageReturningInfo(_ content: String, to channelID: Snowflake, nonce: String,
                                         files: [UploadFile] = [], replyToMessageID: Snowflake? = nil,
                                         mentionRepliedUser: Bool = true) async throws -> SentMessageInfo? {
        var body: [String: Any] = ["content": content, "nonce": nonce, "tts": false, "flags": 0]
        if let replyToMessageID {
            body["message_reference"] = [
                "type": 0,
                "message_id": replyToMessageID,
                "channel_id": channelID,
                "fail_if_not_exists": false,
            ] as [String: Any]
            body["allowed_mentions"] = [
                "parse": ["users", "roles", "everyone"],
                "replied_user": mentionRepliedUser,
            ] as [String: Any]
        }
        let response: Data
        if files.isEmpty {
            response = try await request("POST", "/channels/\(channelID)/messages", body: body)
        } else {
            body["attachments"] = files.enumerated().map {
                ["id": $0.offset, "filename": Multipart.sanitizeFilename($0.element.name)] as [String: Any]
            }
            let multipart = try Multipart(json: try JSONSerialization.data(withJSONObject: body), files: files)
            defer { try? FileManager.default.removeItem(at: multipart.fileURL) }
            response = try await request("POST", "/channels/\(channelID)/messages",
                                         uploadFile: (url: multipart.fileURL, contentType: multipart.contentType))
        }
        return try? decoder.decode(SentMessageInfo.self, from: response)
    }

    /// Step 1 of Discord's official cloud attachment upload flow (`POST /channels/{id}/attachments`).
    public func allocateAttachments(in channelID: Snowflake,
                                    files: [CloudAttachmentDescriptor]) async throws -> [CloudAttachmentSlot] {
        struct Response: Decodable { let attachments: [CloudAttachmentSlot] }
        let payload: [[String: Any]] = files.map {
            [
                "id": $0.id,
                "filename": Multipart.sanitizeFilename($0.filename),
                "file_size": $0.fileSize,
            ]
        }
        let data = try await request("POST", "/channels/\(channelID)/attachments", body: ["files": payload])
        return try decoder.decode(Response.self, from: data).attachments
    }

    /// Step 2: stream-PUTs an encrypted chunk file directly to Discord's signed GCS URL using `SecureSession.upload`
    /// (Apple System roots only, strict host allowlist, ZERO Discord Authorization token).
    public func uploadToCloudSlot(_ slot: CloudAttachmentSlot, fileURL: URL,
                                  contentType: String = "application/octet-stream") async throws {
        guard let url = URL(string: slot.uploadUrl),
              url.scheme == "https",
              url.user == nil, url.password == nil, url.port == nil,
              SecureSession.isUploadHost(url.host) else {
            throw RESTError.invalidResponse
        }
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.timeoutInterval = 300
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        let (_, response) = try await SecureSession.upload.session.upload(for: req, fromFile: fileURL)
        guard let http = response as? HTTPURLResponse else { throw RESTError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw RESTError.http(status: http.statusCode, message: "Cloud upload failed (HTTP \(http.statusCode)).")
        }
    }

    /// Step 3: sends the tiny JSON message referencing previously uploaded GCS filenames.
    public func sendMessageWithCloudAttachments(
        _ content: String,
        to channelID: Snowflake,
        nonce: String,
        uploaded: [(id: Int, filename: String, uploadedFilename: String)]
    ) async throws -> SentMessageInfo {
        let body: [String: Any] = [
            "content": content,
            "nonce": nonce,
            "tts": false,
            "flags": 0,
            "attachments": uploaded.map {
                [
                    "id": String($0.id),
                    "filename": Multipart.sanitizeFilename($0.filename),
                    "uploaded_filename": $0.uploadedFilename,
                ] as [String: Any]
            },
        ]
        let response = try await request("POST", "/channels/\(channelID)/messages", body: body)
        return try decoder.decode(SentMessageInfo.self, from: response)
    }

    /// Edits one of our messages: new text (nil leaves it), keeping only the attachments listed (the rest are
    /// deleted from Discord).
    public func editMessage(_ messageID: Snowflake, in channelID: Snowflake, content: String?,
                            keepingAttachments attachmentIDs: [Snowflake]) async throws {
        var body: [String: Any] = ["attachments": attachmentIDs.map { ["id": $0] }]
        if let content { body["content"] = content }
        _ = try await request("PATCH", "/channels/\(channelID)/messages/\(messageID)", body: body)
    }

    public func deleteMessage(_ messageID: Snowflake, in channelID: Snowflake) async throws {
        _ = try await request("DELETE", "/channels/\(channelID)/messages/\(messageID)")
    }

    // MARK: - Reactions

    private static func encodeEmojiPath(_ apiIdentifier: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%+")
        return apiIdentifier.addingPercentEncoding(withAllowedCharacters: allowed) ?? apiIdentifier
    }

    public func addReaction(_ emoji: ReactionEmoji, to messageID: Snowflake, in channelID: Snowflake) async throws {
        let encoded = Self.encodeEmojiPath(emoji.apiIdentifier)
        _ = try await request("PUT", "/channels/\(channelID)/messages/\(messageID)/reactions/\(encoded)/@me")
    }

    public func removeReaction(_ emoji: ReactionEmoji, from messageID: Snowflake, in channelID: Snowflake) async throws {
        let encoded = Self.encodeEmojiPath(emoji.apiIdentifier)
        _ = try await request("DELETE", "/channels/\(channelID)/messages/\(messageID)/reactions/\(encoded)/@me")
    }

    public func reactionUsers(_ emoji: ReactionEmoji, on messageID: Snowflake, in channelID: Snowflake,
                              limit: Int = 50) async throws -> [User] {
        let encoded = Self.encodeEmojiPath(emoji.apiIdentifier)
        let query = [URLQueryItem(name: "limit", value: String(min(max(limit, 1), 100)))]
        let data = try await request("GET", "/channels/\(channelID)/messages/\(messageID)/reactions/\(encoded)", query: query)
        return try decoder.decode(LossyArray<User>.self, from: data).elements
    }

    // MARK: - Servers, Channels, Permissions & Invites

    public func updateGuild(_ guildID: Snowflake, name: String? = nil, description: String?? = nil,
                            iconDataURI: String?? = nil, verificationLevel: Int? = nil,
                            defaultMessageNotifications: Int? = nil, explicitContentFilter: Int? = nil,
                            systemChannelID: Snowflake?? = nil, afkChannelID: Snowflake?? = nil,
                            afkTimeout: Int? = nil) async throws -> Guild {
        var body: [String: Any] = [:]
        if let name { body["name"] = name }
        if let description { body["description"] = description as Any? ?? NSNull() }
        if let iconDataURI { body["icon"] = iconDataURI as Any? ?? NSNull() }
        if let verificationLevel { body["verification_level"] = verificationLevel }
        if let defaultMessageNotifications { body["default_message_notifications"] = defaultMessageNotifications }
        if let explicitContentFilter { body["explicit_content_filter"] = explicitContentFilter }
        if let systemChannelID { body["system_channel_id"] = systemChannelID as Any? ?? NSNull() }
        if let afkChannelID { body["afk_channel_id"] = afkChannelID as Any? ?? NSNull() }
        if let afkTimeout { body["afk_timeout"] = afkTimeout }
        let data = try await request("PATCH", "/guilds/\(guildID)", body: body)
        return try decoder.decode(Guild.self, from: data)
    }

    public func leaveGuild(_ guildID: Snowflake) async throws {
        _ = try await request("DELETE", "/users/@me/guilds/\(guildID)", body: ["lurking": false])
    }

    public func updateMyNickname(in guildID: Snowflake, nick: String?) async throws {
        let trimmed = nick?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value: Any = (trimmed?.isEmpty == false) ? trimmed! : NSNull()
        _ = try await request("PATCH", "/guilds/\(guildID)/members/@me", body: ["nick": value])
    }

    public func createChannel(in guildID: Snowflake, name: String, type: Int, parentID: Snowflake? = nil,
                              topic: String? = nil, permissionOverwrites: [PermissionOverwrite]? = nil) async throws -> Channel {
        var body: [String: Any] = ["name": name, "type": type]
        if let parentID { body["parent_id"] = parentID }
        if let topic, !topic.isEmpty { body["topic"] = topic }
        if let permissionOverwrites, !permissionOverwrites.isEmpty {
            body["permission_overwrites"] = permissionOverwrites.map {
                ["id": $0.id, "type": $0.type, "allow": $0.allow, "deny": $0.deny] as [String: Any]
            }
        }
        let data = try await request("POST", "/guilds/\(guildID)/channels", body: body)
        return try decoder.decode(Channel.self, from: data)
    }

    public func updateChannel(_ channelID: Snowflake, name: String? = nil, topic: String?? = nil,
                              nsfw: Bool? = nil, rateLimitPerUser: Int? = nil, bitrate: Int? = nil,
                              userLimit: Int? = nil, parentID: Snowflake?? = nil) async throws -> Channel {
        var body: [String: Any] = [:]
        if let name { body["name"] = name }
        if let topic { body["topic"] = topic as Any? ?? NSNull() }
        if let nsfw { body["nsfw"] = nsfw }
        if let rateLimitPerUser { body["rate_limit_per_user"] = rateLimitPerUser }
        if let bitrate { body["bitrate"] = bitrate }
        if let userLimit { body["user_limit"] = userLimit }
        if let parentID { body["parent_id"] = parentID as Any? ?? NSNull() }
        let data = try await request("PATCH", "/channels/\(channelID)", body: body)
        return try decoder.decode(Channel.self, from: data)
    }

    public func deleteChannel(_ channelID: Snowflake) async throws {
        _ = try await request("DELETE", "/channels/\(channelID)")
    }

    public struct ChannelPositionUpdate: Sendable {
        public let id: Snowflake
        public let position: Int
        public let parentID: Snowflake??
        public let lockPermissions: Bool?

        public init(id: Snowflake, position: Int, parentID: Snowflake?? = nil, lockPermissions: Bool? = nil) {
            self.id = id
            self.position = position
            self.parentID = parentID
            self.lockPermissions = lockPermissions
        }
    }

    /// Reorders channels/categories in a single batched Discord REST call (`PATCH /guilds/{id}/channels`).
    public func reorderChannels(in guildID: Snowflake, updates: [ChannelPositionUpdate]) async throws {
        guard !updates.isEmpty else { return }
        let payload: [[String: Any]] = updates.map { item in
            var dict: [String: Any] = ["id": item.id, "position": item.position]
            if let parentID = item.parentID {
                dict["parent_id"] = parentID as Any? ?? NSNull()
            }
            if let lockPermissions = item.lockPermissions {
                dict["lock_permissions"] = lockPermissions
            }
            return dict
        }
        _ = try await request("PATCH", "/guilds/\(guildID)/channels", body: payload)
    }

    public func putChannelOverwrite(_ overwrite: PermissionOverwrite, in channelID: Snowflake) async throws {
        let body: [String: Any] = [
            "allow": overwrite.allow,
            "deny": overwrite.deny,
            "type": overwrite.type,
        ]
        _ = try await request("PUT", "/channels/\(channelID)/permissions/\(overwrite.id)", body: body)
    }

    public func deleteChannelOverwrite(_ overwriteID: Snowflake, in channelID: Snowflake) async throws {
        _ = try await request("DELETE", "/channels/\(channelID)/permissions/\(overwriteID)")
    }

    public func createInvite(in channelID: Snowflake, maxAge: Int = 604_800, maxUses: Int = 0,
                             temporary: Bool = false) async throws -> Invite {
        let body: [String: Any] = [
            "max_age": maxAge,
            "max_uses": maxUses,
            "temporary": temporary,
            "unique": false,
        ]
        let data = try await request("POST", "/channels/\(channelID)/invites", body: body)
        return try decoder.decode(Invite.self, from: data)
    }

    public func guildInvites(in guildID: Snowflake) async throws -> [Invite] {
        let data = try await request("GET", "/guilds/\(guildID)/invites")
        return try decoder.decode(LossyArray<Invite>.self, from: data).elements
    }

    public func channelInvites(in channelID: Snowflake) async throws -> [Invite] {
        let data = try await request("GET", "/channels/\(channelID)/invites")
        return try decoder.decode(LossyArray<Invite>.self, from: data).elements
    }

    public func deleteInvite(code: String) async throws {
        let encoded = Self.encodeEmojiPath(code)
        _ = try await request("DELETE", "/invites/\(encoded)")
    }

    /// Fresh links for attachments whose signed links have expired (Discord's links last about a day).
    public func refreshAttachmentURLs(_ urls: [String]) async throws -> [String: String] {
        struct Response: Decodable {
            struct Pair: Decodable { let original: String; let refreshed: String }
            let refreshedUrls: [Pair]
        }
        let data = try await request("POST", "/attachments/refresh-urls", body: ["attachment_urls": urls])
        let pairs = try decoder.decode(Response.self, from: data).refreshedUrls
        return Dictionary(pairs.map { ($0.original, $0.refreshed) }, uniquingKeysWith: { first, _ in first })
    }

    /// Batched (50 URLs/call) + 12-hour in-memory cached attachment URL refresh to avoid redundant REST traffic.
    public func refreshAttachmentURLsCached(_ urls: [String]) async throws -> [String: String] {
        let now = Date()
        var resolved: [String: String] = [:]
        var missing: [String] = []
        var seen = Set<String>()
        for url in urls where seen.insert(url).inserted {
            if let hit = refreshedURLCache[url], hit.expiresAt > now {
                resolved[url] = hit.refreshed
            } else {
                missing.append(url)
            }
        }
        guard !missing.isEmpty else { return resolved }
        let expiry = now.addingTimeInterval(12 * 3600)
        for start in stride(from: 0, to: missing.count, by: 50) {
            let batch = Array(missing[start..<min(start + 50, missing.count)])
            let refreshed = try await refreshAttachmentURLs(batch)
            for (orig, fresh) in refreshed {
                refreshedURLCache[orig] = (fresh, expiry)
                resolved[orig] = fresh
            }
        }
        if refreshedURLCache.count > 2048 {
            refreshedURLCache = refreshedURLCache.filter { $0.value.expiresAt > now }
        }
        return resolved
    }

    /// Marks a channel as read up to `messageID`.
    public func ack(channelID: Snowflake, messageID: Snowflake) async throws {
        _ = try await request("POST", "/channels/\(channelID)/messages/\(messageID)/ack", body: ["token": NSNull()])
    }

    /// Marks several channels read in one request, as the official client's "Mark as Read" on a server does.
    public func ackBulk(_ acks: [(channelID: Snowflake, messageID: Snowflake)]) async throws {
        guard !acks.isEmpty else { return }
        let states = acks.map { ["channel_id": $0.channelID, "message_id": $0.messageID, "read_state_type": 0] as [String: Any] }
        _ = try await request("POST", "/read-states/ack-bulk", body: ["read_states": states])
    }

    /// Shows "… is typing" to others in the channel for about 10 seconds.
    public func sendTyping(channelID: Snowflake) async throws {
        _ = try await request("POST", "/channels/\(channelID)/typing")
    }

    /// Someone's profile, as the official client loads it for its profile popout: with mutual servers and
    /// friends, and their server profile when `guildID` is given.
    public func profile(of userID: Snowflake, guildID: Snowflake?) async throws -> UserProfile {
        var query = [
            URLQueryItem(name: "type", value: "popout"),
            URLQueryItem(name: "with_mutual_guilds", value: "true"),
            URLQueryItem(name: "with_mutual_friends", value: "true"),
            URLQueryItem(name: "with_mutual_friends_count", value: "true"),
        ]
        if let guildID { query.append(URLQueryItem(name: "guild_id", value: guildID)) }
        let data = try await request("GET", "/users/\(userID)/profile", query: query)
        return try decoder.decode(UserProfile.self, from: data)
    }

    /// Names and icons for games and apps; unknown IDs are left out.
    public func applications(_ ids: [Snowflake]) async throws -> [PartialApplication] {
        guard !ids.isEmpty else { return [] }
        let query = ids.map { URLQueryItem(name: "application_ids", value: $0) }
        let data = try await request("GET", "/applications/public", query: query)
        return try decoder.decode(LossyArray<PartialApplication>.self, from: data).elements
    }

    /// The DM channel with someone, created if there isn't one yet.
    public func openDM(with userID: Snowflake) async throws -> Channel {
        let data = try await request("POST", "/users/@me/channels", body: ["recipients": [userID]])
        return try decoder.decode(Channel.self, from: data)
    }

    // MARK: - Friends & Relationships (`S-01`), Profile Editors (`S-02`), Group DMs (`S-04`), Notes (`S-05`), Mentions (`S-06`)

    /// Sends a friend request by Discord username (e.g. `"alice"` or `"alice#0001"`).
    public func sendFriendRequest(username: String) async throws {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw RESTError.http(status: 400, message: "Enter a Discord username.")
        }
        let parts = trimmed.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let handle = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !handle.isEmpty else {
            throw RESTError.http(status: 400, message: "Enter a valid Discord username.")
        }
        var body: [String: Any] = ["username": handle]
        if parts.count == 2 {
            let disc = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !disc.isEmpty && disc != "0" {
                body["discriminator"] = disc
            } else {
                body["discriminator"] = NSNull()
            }
        } else {
            body["discriminator"] = NSNull()
        }
        _ = try await request("POST", "/users/@me/relationships", body: body)
    }

    /// Accepts an incoming friend request or sends a friend request by user ID (`PUT /users/@me/relationships/{id}`).
    public func acceptFriendRequest(userID: Snowflake) async throws {
        _ = try await request("PUT", "/users/@me/relationships/\(userID)", body: [:] as [String: Any])
    }

    /// Blocks a user (`type = 2`).
    public func blockUser(userID: Snowflake) async throws {
        _ = try await request("PUT", "/users/@me/relationships/\(userID)", body: ["type": 2])
    }

    /// Removes a friend, declines/cancels a friend request, or unblocks a user.
    public func removeRelationship(userID: Snowflake) async throws {
        _ = try await request("DELETE", "/users/@me/relationships/\(userID)")
    }

    /// Saves or clears a private note about `userID` (`S-05`).
    public func setUserNote(_ note: String, for userID: Snowflake) async throws {
        _ = try await request("PUT", "/users/@me/notes/\(userID)", body: ["note": note])
    }

    /// Fetches recent mentions across all servers (`S-06`).
    public func recentMentions(limit: Int = 25, roles: Bool = true, everyone: Bool = true) async throws -> [Message] {
        let query = [
            URLQueryItem(name: "limit", value: String(min(max(limit, 1), 100))),
            URLQueryItem(name: "roles", value: roles ? "true" : "false"),
            URLQueryItem(name: "everyone", value: everyone ? "true" : "false"),
        ]
        let data = try await request("GET", "/users/@me/mentions", query: query)
        return try decoder.decode(LossyArray<Message>.self, from: data).elements
    }

    /// Updates global display name and/or avatar (`S-02`).
    public func updateCurrentUser(globalName: String?? = nil, avatarDataURI: String?? = nil) async throws -> User {
        var body: [String: Any] = [:]
        if let globalName { body["global_name"] = globalName as Any? ?? NSNull() }
        if let avatarDataURI { body["avatar"] = avatarDataURI as Any? ?? NSNull() }
        let data = try await request("PATCH", "/users/@me", body: body)
        return try decoder.decode(User.self, from: data)
    }

    /// Updates global bio and pronouns (`S-02`).
    public func updateCurrentProfile(bio: String? = nil, pronouns: String? = nil) async throws {
        var body: [String: Any] = [:]
        if let bio { body["bio"] = bio }
        if let pronouns { body["pronouns"] = pronouns }
        _ = try await request("PATCH", "/users/@me/profile", body: body)
    }

    /// Updates per-server nickname and optional per-server bio (`S-02`).
    public func updateMyGuildProfile(in guildID: Snowflake, nick: String?? = nil, bio: String? = nil) async throws {
        var body: [String: Any] = [:]
        if let nick { body["nick"] = nick as Any? ?? NSNull() }
        if let bio { body["bio"] = bio }
        _ = try await request("PATCH", "/guilds/\(guildID)/members/@me", body: body)
    }

    /// Creates a new Group DM with the given friend user IDs (`S-04`).
    public func createGroupDM(recipientIDs: [Snowflake]) async throws -> Channel {
        let data = try await request("POST", "/users/@me/channels", body: ["recipients": recipientIDs])
        return try decoder.decode(Channel.self, from: data)
    }

    public func addGroupDMRecipient(channelID: Snowflake, userID: Snowflake) async throws {
        _ = try await request("PUT", "/channels/\(channelID)/recipients/\(userID)")
    }

    public func removeGroupDMRecipient(channelID: Snowflake, userID: Snowflake) async throws {
        _ = try await request("DELETE", "/channels/\(channelID)/recipients/\(userID)")
    }

    public func renameGroupDM(channelID: Snowflake, name: String?) async throws -> Channel {
        let val: Any = (name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? name!.trimmingCharacters(in: .whitespacesAndNewlines) : NSNull()
        let data = try await request("PATCH", "/channels/\(channelID)", body: ["name": val])
        return try decoder.decode(Channel.self, from: data)
    }

    /// Closes a DM or leaves a Group DM (`S-04`).
    public func closeDM(channelID: Snowflake) async throws {
        _ = try await request("DELETE", "/channels/\(channelID)")
    }

    // MARK: - Roles (`A-02`), Members & Moderation (`A-03`), Bans (`A-05`), Audit Log (`A-07`), Voice Mod (`V-04`), DM Calls (`V-02`)

    public func createRole(in guildID: Snowflake, name: String, permissions: UInt64 = 0, color: Int = 0,
                           hoist: Bool = false, mentionable: Bool = false) async throws -> Role {
        let body: [String: Any] = [
            "name": name,
            "permissions": String(permissions),
            "color": color,
            "hoist": hoist,
            "mentionable": mentionable,
        ]
        let data = try await request("POST", "/guilds/\(guildID)/roles", body: body)
        return try decoder.decode(Role.self, from: data)
    }

    public func updateRole(_ roleID: Snowflake, in guildID: Snowflake, name: String? = nil,
                           permissions: UInt64? = nil, color: Int? = nil, hoist: Bool? = nil,
                           mentionable: Bool? = nil) async throws -> Role {
        var body: [String: Any] = [:]
        if let name { body["name"] = name }
        if let permissions { body["permissions"] = String(permissions) }
        if let color { body["color"] = color }
        if let hoist { body["hoist"] = hoist }
        if let mentionable { body["mentionable"] = mentionable }
        let data = try await request("PATCH", "/guilds/\(guildID)/roles/\(roleID)", body: body)
        return try decoder.decode(Role.self, from: data)
    }

    public func deleteRole(_ roleID: Snowflake, in guildID: Snowflake) async throws {
        _ = try await request("DELETE", "/guilds/\(guildID)/roles/\(roleID)")
    }

    private struct MemberSearchResponse: Decodable {
        struct Entry: Decodable { let member: Member }
        let members: LossyArray<Entry>
    }

    public func guildMembers(in guildID: Snowflake, limit: Int = 100, after: Snowflake? = nil) async throws -> [Member] {
        var body: [String: Any] = ["limit": min(max(limit, 1), 1000)]
        if let after {
            body["after"] = ["user_id": after]
        }
        let data = try await request("POST", "/guilds/\(guildID)/members-search", body: body, retryOnAccepted: true)
        return try decoder.decode(MemberSearchResponse.self, from: data).members.elements.map(\.member)
    }

    public func searchGuildMembers(in guildID: Snowflake, query: String, limit: Int = 50) async throws -> [Member] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return try await guildMembers(in: guildID, limit: limit)
        }
        let body: [String: Any] = [
            "limit": min(max(limit, 1), 100),
            "or_query": [
                "usernames": ["or_query": [trimmed]],
                "nick": ["or_query": [trimmed]],
            ] as [String: Any],
        ]
        let data = try await request("POST", "/guilds/\(guildID)/members-search", body: body, retryOnAccepted: true)
        return try decoder.decode(MemberSearchResponse.self, from: data).members.elements.map(\.member)
    }

    public func updateMember(_ userID: Snowflake, in guildID: Snowflake, nick: String?? = nil,
                             roles: [Snowflake]? = nil, mute: Bool? = nil, deaf: Bool? = nil,
                             voiceChannelID: Snowflake?? = nil, timeoutUntilISO: String?? = nil) async throws {
        var body: [String: Any] = [:]
        if let nick { body["nick"] = nick as Any? ?? NSNull() }
        if let roles { body["roles"] = roles }
        if let mute { body["mute"] = mute }
        if let deaf { body["deaf"] = deaf }
        if let voiceChannelID { body["channel_id"] = voiceChannelID as Any? ?? NSNull() }
        if let timeoutUntilISO { body["communication_disabled_until"] = timeoutUntilISO as Any? ?? NSNull() }
        _ = try await request("PATCH", "/guilds/\(guildID)/members/\(userID)", body: body)
    }

    public func kickMember(_ userID: Snowflake, from guildID: Snowflake) async throws {
        _ = try await request("DELETE", "/guilds/\(guildID)/members/\(userID)")
    }

    public func banMember(_ userID: Snowflake, from guildID: Snowflake, deleteMessageSeconds: Int = 0) async throws {
        _ = try await request("PUT", "/guilds/\(guildID)/bans/\(userID)",
                              body: ["delete_message_seconds": min(max(deleteMessageSeconds, 0), 604_800)])
    }

    public func guildBans(in guildID: Snowflake, limit: Int = 100) async throws -> [GuildBan] {
        let query = [URLQueryItem(name: "limit", value: String(min(max(limit, 1), 1000)))]
        let data = try await request("GET", "/guilds/\(guildID)/bans", query: query)
        return try decoder.decode(LossyArray<GuildBan>.self, from: data).elements
    }

    public func unbanMember(_ userID: Snowflake, from guildID: Snowflake) async throws {
        _ = try await request("DELETE", "/guilds/\(guildID)/bans/\(userID)")
    }

    public func auditLog(in guildID: Snowflake, actionType: Int? = nil, userID: Snowflake? = nil,
                         limit: Int = 50) async throws -> AuditLog {
        var query = [URLQueryItem(name: "limit", value: String(min(max(limit, 1), 100)))]
        if let actionType { query.append(URLQueryItem(name: "action_type", value: String(actionType))) }
        if let userID { query.append(URLQueryItem(name: "user_id", value: userID)) }
        let data = try await request("GET", "/guilds/\(guildID)/audit-logs", query: query)
        return try decoder.decode(AuditLog.self, from: data)
    }

    /// Rings recipients to start or alert a DM / Group DM voice call (`V-02`).
    public func ringCall(in channelID: Snowflake, recipients: [Snowflake]? = nil) async throws {
        let body: [String: Any] = ["recipients": recipients as Any? ?? NSNull()]
        _ = try await request("POST", "/channels/\(channelID)/call/ring", body: body)
    }

    public func stopRingingCall(in channelID: Snowflake, recipients: [Snowflake]? = nil) async throws {
        let body: [String: Any] = ["recipients": recipients as Any? ?? NSNull()]
        _ = try await request("POST", "/channels/\(channelID)/call/stop-ringing", body: body)
    }

    // MARK: - Data Discord collects

    /// Turns off every data-collection and marketing setting Discord offers on the account: the same switches as
    /// the official app's Settings → Data & Privacy, Privacy & Safety and Notifications → Emails.
    /// - Consents: "use data to improve Discord" (usage statistics) and "use data to personalise my experience".
    /// - Account settings: screen-reader tracking, detecting accounts on other platforms (Steam and the like),
    ///   showing the current game, contact sync, phone-number friend finding, and being found by phone or email.
    /// - Emails: recommendations and events, tips, and product announcements.
    public func limitDataCollection() async throws {
        _ = try await request("POST", "/users/@me/consent", body: ["grant": [String](), "revoke": ["usage_statistics", "personalization"]])
        _ = try await request("PATCH", "/users/@me/settings", body: [
            "allow_accessibility_detection": false,
            "detect_platform_accounts": false,
            "show_current_game": false,
            "contact_sync_enabled": false,
            "native_phone_integration_enabled": false,
            "friend_discovery_flags": 0,
        ])
        _ = try await request("PATCH", "/users/@me/email-settings", body: ["settings": ["categories": [
            "recommendations_and_events": false,
            "tips": false,
            "updates_and_announcements": false,
        ]]])
    }

    /// The account's status and custom status as Discord stores them.
    public func accountStatusAndCustom() async throws -> (status: String, customStatus: CustomStatusSetting?) {
        struct Body: Decodable {
            let status: String?
            let customStatus: CustomStatusSetting?
        }
        let data = try await request("GET", "/users/@me/settings")
        let decoded = try? decoder.decode(Body.self, from: data)
        return (Self.knownAccountStatus(decoded?.status) ?? "online", decoded?.customStatus)
    }

    /// The account's status as Discord stores it: online, idle, dnd or invisible. Anything else counts as online.
    public func accountStatus() async throws -> String {
        try await accountStatusAndCustom().status
    }

    /// Sets only the status. The body is that one field, so the rest of the account's settings stay as they are.
    public func setAccountStatus(_ status: String) async throws {
        guard let status = Self.knownAccountStatus(status) else { return }
        _ = try await request("PATCH", "/users/@me/settings", body: ["status": status])
    }

    /// Sets or clears the account's custom status (`text`, `emoji_name`, `emoji_id`, `expires_at`).
    public func setCustomStatus(_ customStatus: CustomStatusSetting?) async throws {
        let payload: Any
        if let customStatus, !customStatus.isEmpty {
            var dict: [String: Any] = [:]
            if let text = customStatus.text, !text.isEmpty { dict["text"] = text }
            if let emojiName = customStatus.emojiName, !emojiName.isEmpty { dict["emoji_name"] = emojiName }
            if let emojiId = customStatus.emojiId, !emojiId.isEmpty { dict["emoji_id"] = emojiId }
            dict["expires_at"] = customStatus.expiresAt as Any? ?? NSNull()
            payload = dict
        } else {
            payload = NSNull()
        }
        _ = try await request("PATCH", "/users/@me/settings", body: ["custom_status": payload])
    }

    private static func knownAccountStatus(_ status: String?) -> String? {
        switch status {
        case "online", "idle", "dnd", "invisible": return status
        default: return nil
        }
    }

    /// Invalidates the token on Discord's side, so a copy of it is useless afterwards.
    public func logout() async throws {
        _ = try await request("POST", "/auth/logout", body: ["provider": NSNull(), "voip_provider": NSNull()])
    }

    /// Final step of QR login: swaps the ticket from the remote-auth gateway for the encrypted token.
    public func exchangeRemoteAuthTicket(_ ticket: String) async throws -> String {
        struct Response: Decodable { let encryptedToken: String }
        let data = try await request("POST", "/users/@me/remote-auth/login", body: ["ticket": ticket])
        return try decoder.decode(Response.self, from: data).encryptedToken
    }

    // MARK: - Plumbing

    private struct RateLimited: Decodable {
        let retryAfter: Double
        let global: Bool?
    }
    /// How many sends a bucket may still make, and when that count resets.
    private struct BucketSlot {
        var remaining: Int
        var resetAt: Date
    }
    private var routeToBucket: [String: String] = [:]
    private var bucketSlots: [String: BucketSlot] = [:]
    private var messageSlots: [Snowflake: BucketSlot] = [:]
    private var globalResetAt: Date?
    /// Circuit-breaker set when Discord asks for a captcha; blocks automated/batched sends until cleared or expired.
    private var captchaCooldownUntil: Date?
    private var refreshedURLCache: [String: (refreshed: String, expiresAt: Date)] = [:]
    private struct ErrorBody: Decodable {
        let message: String?
        let captchaKey: [String]?
    }

    /// Whether the captcha circuit-breaker is currently active.
    public var isCaptchaCoolingDown: Bool {
        guard let until = captchaCooldownUntil else { return false }
        return until.timeIntervalSinceNow > 0
    }

    public func clearCaptchaCooldown() {
        captchaCooldownUntil = nil
    }

    /// Builds a Discord API URL preserving already percent-encoded path segments (such as Unicode reaction emoji).
    public static func buildURL(path: String, query: [URLQueryItem] = []) -> URL? {
        guard var components = URLComponents(url: ClientIdentity.apiBase, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let base = components.percentEncodedPath.hasSuffix("/")
            ? String(components.percentEncodedPath.dropLast())
            : components.percentEncodedPath
        components.percentEncodedPath = trimmed.isEmpty ? base : "\(base)/\(trimmed)"
        if !query.isEmpty { components.queryItems = query }
        return components.url
    }

    private func majorParameter(for path: String) -> String {
        let parts = path.split(separator: "/").map(String.init)
        if parts.count >= 2, (parts[0] == "channels" || parts[0] == "guilds") {
            return "\(parts[0]):\(parts[1])"
        }
        return "global"
    }

    private func routeKey(method: String, path: String) -> String {
        let parts = path.split(separator: "/").map(String.init)
        if parts.count >= 2, (parts[0] == "channels" || parts[0] == "guilds") {
            let suffix = parts.dropFirst(2).map { $0.allSatisfy(\.isNumber) ? ":id" : $0 }.joined(separator: "/")
            return "\(method):\(parts[0])/\(parts[1])/\(suffix)"
        }
        return "\(method):\(path)"
    }

    private func waitForRouteBucket(_ route: String) async throws {
        var wait: TimeInterval = globalResetAt?.timeIntervalSinceNow ?? 0
        if let bucket = routeToBucket[route], let slot = bucketSlots[bucket], slot.remaining <= 0 {
            wait = max(wait, slot.resetAt.timeIntervalSinceNow)
        }
        let clamped = min(max(wait, 0), 60)
        guard clamped > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
    }

    private func request(_ method: String, _ path: String, query: [URLQueryItem] = [], body: Any? = nil,
                         uploadFile: (url: URL, contentType: String)? = nil,
                         retryOnAccepted: Bool = false, attempt: Int = 0) async throws -> Data {
        let route = routeKey(method: method, path: path)
        try await waitForRouteBucket(route)
        guard let url = Self.buildURL(path: path, query: query) else {
            throw RESTError.invalidResponse
        }

        var req = URLRequest(url: url)
        req.httpMethod = method
        if uploadFile != nil { req.timeoutInterval = 300 }
        if let token { req.setValue(token, forHTTPHeaderField: "Authorization") }
        req.setValue(ClientIdentity.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(ClientIdentity.superPropertiesHeader, forHTTPHeaderField: "X-Super-Properties")
        req.setValue(ClientIdentity.locale, forHTTPHeaderField: "X-Discord-Locale")
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        } else if let uploadFile {
            req.setValue(uploadFile.contentType, forHTTPHeaderField: "Content-Type")
        }

        let (data, response) = try await transfer(req, from: uploadFile?.url)
        guard let http = response as? HTTPURLResponse else { throw RESTError.invalidResponse }
        rememberRateLimit(http, method: method, path: path, route: route, body: data)

        switch http.statusCode {
        case 202 where retryOnAccepted && attempt < 4:
            let wait = (try? decoder.decode(RateLimited.self, from: data).retryAfter) ?? 1.5
            try await Task.sleep(nanoseconds: UInt64(min(max(wait, 0.5), 10) * 1_000_000_000))
            return try await request(
                method, path, query: query, body: body, uploadFile: uploadFile,
                retryOnAccepted: true, attempt: attempt + 1)
        case 200..<300:
            return data
        case 401:
            throw RESTError.unauthorized
        case 403:
            throw RESTError.forbidden
        case 429 where attempt < 3:
            // Honor Discord JSON retry_after, then HTTP Retry-After header (Cloudflare non-JSON 429s).
            let jsonRetry = try? decoder.decode(RateLimited.self, from: data).retryAfter
            let headerRetry = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
            let wait = jsonRetry ?? headerRetry ?? Double(2 << attempt)
            // Clamped so a bogus value can't overflow the sleep or stall a request for hours.
            try await Task.sleep(nanoseconds: UInt64(min(max(wait, 0.2), 60) * 1_000_000_000))
            return try await request(
                method, path, query: query, body: body, uploadFile: uploadFile,
                retryOnAccepted: retryOnAccepted, attempt: attempt + 1)
        default:
            let body = try? decoder.decode(ErrorBody.self, from: data)
            if body?.captchaKey != nil {
                captchaCooldownUntil = Date().addingTimeInterval(120)
                throw RESTError.captchaRequired
            }
            throw RESTError.http(status: http.statusCode, message: body?.message)
        }
    }

    private func transfer(_ request: URLRequest, from file: URL?) async throws -> (Data, URLResponse) {
        if let file { return try await session.upload(for: request, fromFile: file) }
        return try await session.data(for: request)
    }

    /// Waits out a message bucket that is already empty, and a global limit, before another send.
    /// Immediately fails closed with `captchaRequired` if the circuit-breaker tripped.
    public func waitForMessageSlot(in channelID: Snowflake) async throws {
        if isCaptchaCoolingDown { throw RESTError.captchaRequired }
        let channelWait = messageSlots[channelID].map { slot -> TimeInterval in
            guard slot.remaining <= 0 else { return 0 }
            return slot.resetAt.timeIntervalSinceNow
        } ?? 0
        let globalWait = globalResetAt?.timeIntervalSinceNow ?? 0
        let wait = min(max(channelWait, globalWait, 0), 60)
        guard wait > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
    }

    /// Tracks Discord's rate-limit buckets (`X-RateLimit-Bucket`, per-channel message slot, and global backoff).
    private func rememberRateLimit(_ http: HTTPURLResponse, method: String, path: String, route: String, body: Data) {
        let now = Date()
        if let remaining = http.value(forHTTPHeaderField: "X-RateLimit-Remaining").flatMap(Int.init),
           let resetAfter = http.value(forHTTPHeaderField: "X-RateLimit-Reset-After").flatMap(Double.init) {
            let slot = BucketSlot(remaining: remaining, resetAt: now.addingTimeInterval(resetAfter))
            if let bucket = http.value(forHTTPHeaderField: "X-RateLimit-Bucket"), !bucket.isEmpty {
                let scopedBucket = "\(bucket):\(majorParameter(for: path))"
                routeToBucket[route] = scopedBucket
                bucketSlots[scopedBucket] = slot
            }
            let parts = path.split(separator: "/").map(String.init)
            if method == "POST", parts.count == 3, parts[0] == "channels", parts[2] == "messages" {
                messageSlots[parts[1]] = slot
            }
        }
        let limited = try? decoder.decode(RateLimited.self, from: body)
        if limited?.global == true, let retry = limited?.retryAfter {
            globalResetAt = now.addingTimeInterval(retry)
        }
    }
}

/// A file uploaded with a message.
public struct UploadFile: Sendable {
    public let name: String
    public let data: Data
    public let contentType: String

    public init(name: String, data: Data, contentType: String) {
        self.name = name
        self.data = data
        self.contentType = contentType
    }
}

/// A multipart/form-data body: the message as `payload_json`, then the files as `files[0]`, `files[1]`…
public struct Multipart {
    public let fileURL: URL
    public let contentType: String

    static func sanitizeFilename(_ name: String) -> String {
        let cleaned = name.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar != "\"" && scalar != "\\" && scalar != "/" && scalar != "\u{7F}"
        }
        let result = String(String.UnicodeScalarView(cleaned))
        return result.isEmpty ? "file.bin" : result
    }

    public static func removeLeftovers(in directory: URL = FileManager.default.temporaryDirectory) {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ) else { return }
        for url in urls {
            let name = url.lastPathComponent
            guard name.hasPrefix("duhcord-upload-"), name.hasSuffix(".multipart"),
                  name.count > "duhcord-upload-.multipart".count,
                  let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    init(json: Data, files: [UploadFile], boundary: String = "duhcord-" + UUID().uuidString) throws {
        let directory = FileManager.default.temporaryDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent("duhcord-upload-\(UUID().uuidString).multipart")
        let fd = open(fileURL.path, O_CREAT | O_EXCL | O_RDWR, mode_t(S_IRUSR | S_IWUSR))
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        do {
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            func line(_ text: String) throws {
                try handle.write(contentsOf: Data((text + "\r\n").utf8))
            }
            try line("--" + boundary)
            try line("Content-Disposition: form-data; name=\"payload_json\"")
            try line("Content-Type: application/json")
            try line("")
            try handle.write(contentsOf: json)
            try line("")
            for (index, file) in files.enumerated() {
                let safeName = Self.sanitizeFilename(file.name)
                try line("--" + boundary)
                try line("Content-Disposition: form-data; name=\"files[\(index)]\"; "
                         + "filename=\"\(safeName)\"")
                try line("Content-Type: " + file.contentType)
                try line("")
                try handle.write(contentsOf: file.data)
                try line("")
            }
            try line("--" + boundary + "--")
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
            throw error
        }
        self.fileURL = fileURL
        contentType = "multipart/form-data; boundary=" + boundary
    }
}
