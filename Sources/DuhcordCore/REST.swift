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

    /// Up to `limit` messages, newest first, optionally older than `before` or newer than `after`.
    public func messages(in channelID: Snowflake, before: Snowflake? = nil, after: Snowflake? = nil,
                         limit: Int = 50) async throws -> [Message] {
        var query = [URLQueryItem(name: "limit", value: String(min(max(limit, 1), 100)))]
        if let before { query.append(URLQueryItem(name: "before", value: before)) }
        if let after { query.append(URLQueryItem(name: "after", value: after)) }
        let data = try await request("GET", "/channels/\(channelID)/messages", query: query)
        return try decoder.decode(LossyArray<Message>.self, from: data).elements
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

    /// Sends a message with optional attachments and returns the created message ID when present.
    @discardableResult
    public func sendMessage(_ content: String, to channelID: Snowflake, nonce: String,
                            files: [UploadFile] = []) async throws -> Snowflake? {
        try await sendMessageReturningInfo(content, to: channelID, nonce: nonce, files: files)?.id
    }

    /// Sends a message (multipart when files are present) and returns the created message ID + attachment refs.
    public func sendMessageReturningInfo(_ content: String, to channelID: Snowflake, nonce: String,
                                         files: [UploadFile] = []) async throws -> SentMessageInfo? {
        var body: [String: Any] = ["content": content, "nonce": nonce, "tts": false, "flags": 0]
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

    /// The account's status as Discord stores it: online, idle, dnd or invisible. Anything else counts as online.
    public func accountStatus() async throws -> String {
        struct Body: Decodable { let status: String? }
        let data = try await request("GET", "/users/@me/settings")
        let status = (try? decoder.decode(Body.self, from: data))?.status
        return Self.knownAccountStatus(status) ?? "online"
    }

    /// Sets only the status. The body is that one field, so the rest of the account's settings stay as they are.
    public func setAccountStatus(_ status: String) async throws {
        guard let status = Self.knownAccountStatus(status) else { return }
        _ = try await request("PATCH", "/users/@me/settings", body: ["status": status])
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

    private func request(_ method: String, _ path: String, query: [URLQueryItem] = [], body: [String: Any]? = nil,
                         uploadFile: (url: URL, contentType: String)? = nil, attempt: Int = 0) async throws -> Data {
        let route = routeKey(method: method, path: path)
        try await waitForRouteBucket(route)
        var components = URLComponents(url: ClientIdentity.apiBase.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }

        var req = URLRequest(url: components.url!)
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
                method, path, query: query, body: body, uploadFile: uploadFile, attempt: attempt + 1)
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
                routeToBucket[route] = bucket
                bucketSlots[bucket] = slot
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
