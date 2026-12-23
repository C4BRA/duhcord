import Foundation
import os

/// Discord IDs are 64-bit integers sent as strings.
public typealias Snowflake = String

extension Snowflake {
    /// Numeric value for ordering. IDs grow over time, so a larger ID is newer.
    public var snowflakeValue: UInt64 { UInt64(self) ?? 0 }
}

/// Decoder used for everything Discord sends us.
public func makeDiscordDecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return decoder
}

public struct User: Decodable, Hashable, Sendable {
    public struct PrimaryGuild: Decodable, Hashable, Sendable {
        public let identityGuildId: Snowflake?
        public let identityEnabled: Bool?
        public let tag: String?
        public let badge: String?
    }

    public struct Nameplate: Decodable, Hashable, Sendable {
        public let asset: String?
        public let label: String?
        public let palette: String?
    }

    public struct Collectibles: Decodable, Hashable, Sendable {
        public let nameplate: Nameplate?
    }

    public let id: Snowflake
    public let username: String
    public let globalName: String?
    public let avatar: String?
    public let bot: Bool?
    /// "0" for accounts on the new username system; older accounts still have a four-digit tag.
    public let discriminator: String?
    public let primaryGuild: PrimaryGuild?
    public let clan: PrimaryGuild?
    public let collectibles: Collectibles?

    public init(id: Snowflake, username: String, globalName: String? = nil, avatar: String? = nil, bot: Bool? = nil,
                discriminator: String? = nil, primaryGuild: PrimaryGuild? = nil, clan: PrimaryGuild? = nil,
                collectibles: Collectibles? = nil) {
        self.id = id
        self.username = username
        self.globalName = globalName
        self.avatar = avatar
        self.bot = bot
        self.discriminator = discriminator
        self.primaryGuild = primaryGuild
        self.clan = clan
        self.collectibles = collectibles
    }

    public var displayName: String {
        if let globalName, !globalName.isEmpty { return globalName }
        return username
    }

    /// The user's displayed guild/clan tag pill (e.g. "NDA", "Ape") if enabled.
    public var guildTag: PrimaryGuild? {
        let candidate = primaryGuild ?? clan
        guard let candidate, candidate.identityEnabled != false,
              let tag = candidate.tag, !tag.isEmpty else { return nil }
        return candidate
    }
}

public struct PermissionOverwrite: Decodable, Hashable, Sendable {
    public let id: Snowflake
    /// 0 = role, 1 = member.
    public let type: Int
    public let allow: String
    public let deny: String

    public init(id: Snowflake, type: Int, allow: String, deny: String) {
        self.id = id
        self.type = type
        self.allow = allow
        self.deny = deny
    }
}

public enum ChannelKind: Int, Sendable {
    case text = 0
    case dm = 1
    case voice = 2
    case groupDM = 3
    case category = 4
    case announcement = 5
    case announcementThread = 10
    case publicThread = 11
    case privateThread = 12
    case stage = 13
    case directory = 14
    case forum = 15
    case media = 16
}

public struct ForumTag: Decodable, Hashable, Sendable {
    public let id: Snowflake
    public let name: String
    public let moderated: Bool?
    public let emojiId: Snowflake?
    public let emojiName: String?

    public init(id: Snowflake, name: String, moderated: Bool? = nil, emojiId: Snowflake? = nil, emojiName: String? = nil) {
        self.id = id
        self.name = name
        self.moderated = moderated
        self.emojiId = emojiId
        self.emojiName = emojiName
    }
}

public struct Channel: Decodable, Hashable, Sendable {
    public let id: Snowflake
    public let type: Int
    public var guildId: Snowflake?
    public let name: String?
    public let position: Int?
    public let parentId: Snowflake?
    public var lastMessageId: Snowflake?
    public var recipients: [User]?
    public var permissionOverwrites: [PermissionOverwrite]?
    public let topic: String?
    /// Owner of a Group DM (`type == 3`) or creator of a thread.
    public let ownerId: Snowflake?
    /// Slowmode cooldown in seconds (`rate_limit_per_user`).
    public let rateLimitPerUser: Int?
    public let nsfw: Bool?
    public let bitrate: Int?
    public let userLimit: Int?
    public let defaultAutoArchiveDuration: Int?
    public let icon: String?
    public let messageCount: Int?
    public let totalMessageSent: Int?
    public let threadMetadata: ThreadMetadata?
    public let availableTags: [ForumTag]?
    public let appliedTags: [Snowflake]?
    public let defaultForumLayout: Int?

    public struct ThreadMetadata: Decodable, Hashable, Sendable {
        public let archived: Bool?
        public let locked: Bool?
        public let autoArchiveDuration: Int?
        public let archiveTimestamp: String?
    }

    public init(id: Snowflake, type: Int, guildId: Snowflake? = nil, name: String? = nil, position: Int? = nil,
                parentId: Snowflake? = nil, lastMessageId: Snowflake? = nil, recipients: [User]? = nil,
                permissionOverwrites: [PermissionOverwrite]? = nil, topic: String? = nil,
                ownerId: Snowflake? = nil, rateLimitPerUser: Int? = nil, nsfw: Bool? = nil,
                bitrate: Int? = nil, userLimit: Int? = nil, defaultAutoArchiveDuration: Int? = nil,
                icon: String? = nil, messageCount: Int? = nil, totalMessageSent: Int? = nil,
                threadMetadata: ThreadMetadata? = nil, availableTags: [ForumTag]? = nil,
                appliedTags: [Snowflake]? = nil, defaultForumLayout: Int? = nil) {
        self.id = id
        self.type = type
        self.guildId = guildId
        self.name = name
        self.position = position
        self.parentId = parentId
        self.lastMessageId = lastMessageId
        self.recipients = recipients
        self.permissionOverwrites = permissionOverwrites
        self.topic = topic
        self.ownerId = ownerId
        self.rateLimitPerUser = rateLimitPerUser
        self.nsfw = nsfw
        self.bitrate = bitrate
        self.userLimit = userLimit
        self.defaultAutoArchiveDuration = defaultAutoArchiveDuration
        self.icon = icon
        self.messageCount = messageCount
        self.totalMessageSent = totalMessageSent
        self.threadMetadata = threadMetadata
        self.availableTags = availableTags
        self.appliedTags = appliedTags
        self.defaultForumLayout = defaultForumLayout
    }

    public var kind: ChannelKind? { ChannelKind(rawValue: type) }

    public var isPrivate: Bool { kind == .dm || kind == .groupDM }

    public var isThread: Bool {
        kind == .announcementThread || kind == .publicThread || kind == .privateThread
    }

    /// Forum (`15`) or Media (`16`) channels displaying threaded posts (`C-05`).
    public var isForumOrMedia: Bool { kind == .forum || kind == .media }

    /// Channels we can show and type into directly.
    public var isTextLike: Bool { kind == .text || kind == .announcement || isThread }

    /// Voice channels we can join. Stage channels work differently and aren't supported.
    public var isVoice: Bool { kind == .voice }

    public var displayName: String {
        if let name, !name.isEmpty { return name }
        if let recipients, !recipients.isEmpty {
            return recipients.map(\.displayName).joined(separator: ", ")
        }
        return "Unnamed"
    }
}

public struct Role: Decodable, Hashable, Sendable {
    public let id: Snowflake
    public let permissions: String
    public let name: String
    /// Higher is more senior; the @everyone role is 0.
    public let position: Int
    /// The role's colour, 0 for none.
    public let color: Int
    public let hoist: Bool
    public let mentionable: Bool
    public let managed: Bool
    public let icon: String?
    public let unicodeEmoji: String?

    private enum CodingKeys: String, CodingKey {
        case id, permissions, name, position, color, colors, hoist, mentionable, managed, icon, unicodeEmoji
    }
    private struct Colors: Decodable { let primaryColor: Int? }

    public init(id: Snowflake, permissions: String, name: String = "", position: Int = 0, color: Int = 0,
                hoist: Bool = false, mentionable: Bool = false, managed: Bool = false,
                icon: String? = nil, unicodeEmoji: String? = nil) {
        self.id = id
        self.permissions = permissions
        self.name = name
        self.position = position
        self.color = color
        self.hoist = hoist
        self.mentionable = mentionable
        self.managed = managed
        self.icon = icon
        self.unicodeEmoji = unicodeEmoji
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Snowflake.self, forKey: .id)
        permissions = try c.decode(String.self, forKey: .permissions)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        position = (try? c.decodeIfPresent(Int.self, forKey: .position)) ?? 0
        // "colors" replaced "color"; older payloads only have the latter.
        let primary = (try? c.decodeIfPresent(Colors.self, forKey: .colors))?.primaryColor
        color = primary ?? (try? c.decodeIfPresent(Int.self, forKey: .color)) ?? 0
        hoist = (try? c.decodeIfPresent(Bool.self, forKey: .hoist)) ?? false
        mentionable = (try? c.decodeIfPresent(Bool.self, forKey: .mentionable)) ?? false
        managed = (try? c.decodeIfPresent(Bool.self, forKey: .managed)) ?? false
        icon = try? c.decodeIfPresent(String.self, forKey: .icon)
        unicodeEmoji = try? c.decodeIfPresent(String.self, forKey: .unicodeEmoji)
    }
}

public struct Member: Decodable, Hashable, Sendable {
    public let user: User?
    public let userId: Snowflake?
    public let roles: [Snowflake]
    public let nick: String?
    public let avatar: String?
    public let banner: String?
    public let joinedAt: String?
    public let premiumSince: String?
    public let communicationDisabledUntil: String?

    public init(user: User? = nil, userId: Snowflake? = nil, roles: [Snowflake] = [], nick: String? = nil,
                avatar: String? = nil, banner: String? = nil, joinedAt: String? = nil,
                premiumSince: String? = nil, communicationDisabledUntil: String? = nil) {
        self.user = user
        self.userId = userId
        self.roles = roles
        self.nick = nick
        self.avatar = avatar
        self.banner = banner
        self.joinedAt = joinedAt
        self.premiumSince = premiumSince
        self.communicationDisabledUntil = communicationDisabledUntil
    }

    public var resolvedUserId: Snowflake? { user?.id ?? userId }
}

public struct GuildEmoji: Decodable, Hashable, Sendable {
    public let id: Snowflake
    public let name: String
    public let animated: Bool?
    public let available: Bool?
    public let requireColons: Bool?

    public init(id: Snowflake, name: String, animated: Bool? = nil, available: Bool? = true, requireColons: Bool? = true) {
        self.id = id
        self.name = name
        self.animated = animated
        self.available = available
        self.requireColons = requireColons
    }

    /// Markup string inserted into chat messages (`<:name:id>` or `<a:name:id>`).
    public var markup: String {
        animated == true ? "<a:\(name):\(id)>" : "<:\(name):\(id)>"
    }

    public var asReactionEmoji: ReactionEmoji {
        ReactionEmoji(id: id, name: name, animated: animated)
    }
}

public struct Guild: Decodable, Hashable, Sendable {
    public let id: Snowflake
    public var name: String
    public var icon: String?
    public var banner: String?
    public var description: String?
    public var ownerId: Snowflake?
    public var verificationLevel: Int?
    public var defaultMessageNotifications: Int?
    public var explicitContentFilter: Int?
    public var afkChannelId: Snowflake?
    public var afkTimeout: Int?
    public var systemChannelId: Snowflake?
    public var premiumTier: Int?
    public var premiumSubscriptionCount: Int?
    public var vanityUrlCode: String?
    public var roles: [Role]
    public var emojis: [GuildEmoji]
    public var channels: [Channel]
    public var threads: [Channel]
    public let members: [Member]
    public let unavailable: Bool
    /// Who is in which voice channel right now.
    public let voiceStates: [VoiceState]
    /// Statuses and activities of members who are online, as sent when the server loads.
    /// The store moves these into its own table and empties this, so they aren't kept twice.
    public internal(set) var presences: [Presence]

    private enum CodingKeys: String, CodingKey {
        case id, name, icon, banner, description, ownerId, verificationLevel, defaultMessageNotifications,
             explicitContentFilter, afkChannelId, afkTimeout, systemChannelId, premiumTier,
             premiumSubscriptionCount, vanityUrlCode, roles, emojis, channels, threads, members, unavailable,
             properties, voiceStates, presences
    }

    private enum PropertyKeys: String, CodingKey {
        case name, icon, banner, description, ownerId, verificationLevel, defaultMessageNotifications,
             explicitContentFilter, afkChannelId, afkTimeout, systemChannelId, premiumTier,
             premiumSubscriptionCount, vanityUrlCode
    }

    public init(id: Snowflake, name: String, icon: String? = nil, banner: String? = nil, description: String? = nil,
                ownerId: Snowflake? = nil, verificationLevel: Int? = nil, defaultMessageNotifications: Int? = nil,
                explicitContentFilter: Int? = nil, afkChannelId: Snowflake? = nil, afkTimeout: Int? = nil,
                systemChannelId: Snowflake? = nil, premiumTier: Int? = nil, premiumSubscriptionCount: Int? = nil,
                vanityUrlCode: String? = nil, roles: [Role] = [], emojis: [GuildEmoji] = [], channels: [Channel] = [],
                threads: [Channel] = [], members: [Member] = [], unavailable: Bool = false, voiceStates: [VoiceState] = [],
                presences: [Presence] = []) {
        self.id = id
        self.name = name
        self.icon = icon
        self.banner = banner
        self.description = description
        self.ownerId = ownerId
        self.verificationLevel = verificationLevel
        self.defaultMessageNotifications = defaultMessageNotifications
        self.explicitContentFilter = explicitContentFilter
        self.afkChannelId = afkChannelId
        self.afkTimeout = afkTimeout
        self.systemChannelId = systemChannelId
        self.premiumTier = premiumTier
        self.premiumSubscriptionCount = premiumSubscriptionCount
        self.vanityUrlCode = vanityUrlCode
        self.roles = roles
        self.emojis = emojis
        self.channels = channels
        self.threads = threads
        self.members = members
        self.unavailable = unavailable
        self.voiceStates = voiceStates
        self.presences = presences
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Snowflake.self, forKey: .id)
        // Newer gateway payloads nest guild properties under "properties"; older ones and REST keep them at the top.
        let props = try? c.nestedContainer(keyedBy: PropertyKeys.self, forKey: .properties)
        name = (try? props?.decode(String.self, forKey: .name)) ?? (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        icon = (try? props?.decodeIfPresent(String.self, forKey: .icon)) ?? (try? c.decodeIfPresent(String.self, forKey: .icon))
        banner = (try? props?.decodeIfPresent(String.self, forKey: .banner)) ?? (try? c.decodeIfPresent(String.self, forKey: .banner))
        description = (try? props?.decodeIfPresent(String.self, forKey: .description)) ?? (try? c.decodeIfPresent(String.self, forKey: .description))
        ownerId = (try? props?.decodeIfPresent(Snowflake.self, forKey: .ownerId)) ?? (try? c.decodeIfPresent(Snowflake.self, forKey: .ownerId))
        verificationLevel = (try? props?.decodeIfPresent(Int.self, forKey: .verificationLevel)) ?? (try? c.decodeIfPresent(Int.self, forKey: .verificationLevel))
        defaultMessageNotifications = (try? props?.decodeIfPresent(Int.self, forKey: .defaultMessageNotifications)) ?? (try? c.decodeIfPresent(Int.self, forKey: .defaultMessageNotifications))
        explicitContentFilter = (try? props?.decodeIfPresent(Int.self, forKey: .explicitContentFilter)) ?? (try? c.decodeIfPresent(Int.self, forKey: .explicitContentFilter))
        afkChannelId = (try? props?.decodeIfPresent(Snowflake.self, forKey: .afkChannelId)) ?? (try? c.decodeIfPresent(Snowflake.self, forKey: .afkChannelId))
        afkTimeout = (try? props?.decodeIfPresent(Int.self, forKey: .afkTimeout)) ?? (try? c.decodeIfPresent(Int.self, forKey: .afkTimeout))
        systemChannelId = (try? props?.decodeIfPresent(Snowflake.self, forKey: .systemChannelId)) ?? (try? c.decodeIfPresent(Snowflake.self, forKey: .systemChannelId))
        premiumTier = (try? props?.decodeIfPresent(Int.self, forKey: .premiumTier)) ?? (try? c.decodeIfPresent(Int.self, forKey: .premiumTier))
        premiumSubscriptionCount = (try? props?.decodeIfPresent(Int.self, forKey: .premiumSubscriptionCount)) ?? (try? c.decodeIfPresent(Int.self, forKey: .premiumSubscriptionCount))
        vanityUrlCode = (try? props?.decodeIfPresent(String.self, forKey: .vanityUrlCode)) ?? (try? c.decodeIfPresent(String.self, forKey: .vanityUrlCode))
        roles = try c.decodeIfPresent([Role].self, forKey: .roles) ?? []
        emojis = (try? c.decodeIfPresent(LossyArray<GuildEmoji>.self, forKey: .emojis))?.elements ?? []
        members = try c.decodeIfPresent([Member].self, forKey: .members) ?? []
        unavailable = try c.decodeIfPresent(Bool.self, forKey: .unavailable) ?? false
        let decodedChannels = (try? c.decodeIfPresent(LossyArray<Channel>.self, forKey: .channels))?.elements ?? []
        let decodedThreads = (try? c.decodeIfPresent(LossyArray<Channel>.self, forKey: .threads))?.elements ?? []
        let guildID = id
        channels = decodedChannels.map { var ch = $0; ch.guildId = guildID; return ch }
        threads = decodedThreads.map { var ch = $0; ch.guildId = guildID; return ch }
        voiceStates = (try? c.decodeIfPresent(LossyArray<VoiceState>.self, forKey: .voiceStates))?.elements ?? []
        presences = ((try? c.decodeIfPresent(LossyArray<RawPresence>.self, forKey: .presences))?.elements ?? []).map(\.presence)
    }
}

/// Someone's place in a voice channel. `channelId` is nil when they left.
public struct VoiceState: Decodable, Hashable, Sendable {
    public let guildId: Snowflake?
    public let channelId: Snowflake?
    public let userId: Snowflake
    public let sessionId: String?
    public let member: Member?
    public let selfMute: Bool
    public let selfDeaf: Bool
    public let selfStream: Bool
    public let selfVideo: Bool
    /// Muted or deafened by a moderator.
    public let mute: Bool
    public let deaf: Bool

    private enum CodingKeys: String, CodingKey {
        case guildId, channelId, userId, sessionId, member, selfMute, selfDeaf, selfStream, selfVideo, mute, deaf
    }

    public init(guildId: Snowflake?, channelId: Snowflake?, userId: Snowflake, sessionId: String? = nil, member: Member? = nil,
                selfMute: Bool = false, selfDeaf: Bool = false, selfStream: Bool = false, selfVideo: Bool = false,
                mute: Bool = false, deaf: Bool = false) {
        self.guildId = guildId
        self.channelId = channelId
        self.userId = userId
        self.sessionId = sessionId
        self.member = member
        self.selfMute = selfMute
        self.selfDeaf = selfDeaf
        self.selfStream = selfStream
        self.selfVideo = selfVideo
        self.mute = mute
        self.deaf = deaf
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guildId = try c.decodeIfPresent(Snowflake.self, forKey: .guildId)
        channelId = try c.decodeIfPresent(Snowflake.self, forKey: .channelId)
        userId = try c.decode(Snowflake.self, forKey: .userId)
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId)
        // A member object we can't read shouldn't hide that the person is in the channel.
        member = try? c.decodeIfPresent(Member.self, forKey: .member)
        selfMute = try c.decodeIfPresent(Bool.self, forKey: .selfMute) ?? false
        selfDeaf = try c.decodeIfPresent(Bool.self, forKey: .selfDeaf) ?? false
        selfStream = try c.decodeIfPresent(Bool.self, forKey: .selfStream) ?? false
        selfVideo = try c.decodeIfPresent(Bool.self, forKey: .selfVideo) ?? false
        mute = try c.decodeIfPresent(Bool.self, forKey: .mute) ?? false
        deaf = try c.decodeIfPresent(Bool.self, forKey: .deaf) ?? false
    }

    /// Server nickname, else the account's display name.
    public var displayName: String? { member?.displayName }
}

/// Where to connect for voice in a guild or DM call. `endpoint` is nil while Discord picks a server.
public struct VoiceServerUpdate: Decodable, Sendable {
    public let token: String
    public let guildId: Snowflake?
    public let channelId: Snowflake?
    public let endpoint: String?
}

public struct Attachment: Decodable, Hashable, Sendable {
    public let id: Snowflake
    public let filename: String
    public let url: String
    /// Discord's media proxy copy, which can be resized on request.
    public let proxyUrl: String?
    public let size: Int?
    public let contentType: String?
    public let width: Int?
    public let height: Int?
    public let description: String?
    public let durationSecs: Double?
    public let waveform: String?

    public init(id: Snowflake, filename: String, url: String, proxyUrl: String? = nil, size: Int? = nil,
                contentType: String? = nil, width: Int? = nil, height: Int? = nil,
                description: String? = nil, durationSecs: Double? = nil, waveform: String? = nil) {
        self.id = id
        self.filename = filename
        self.url = url
        self.proxyUrl = proxyUrl
        self.size = size
        self.contentType = contentType
        self.width = width
        self.height = height
        self.description = description
        self.durationSecs = durationSecs
        self.waveform = waveform
    }

    public var isImage: Bool { (contentType ?? "").hasPrefix("image/") && width != nil && height != nil }
    public var isGIF: Bool { contentType == "image/gif" }
    /// Videos macOS can play (MP4 and QuickTime). WebM and others stay links.
    public var isPlayableVideo: Bool {
        ["video/mp4", "video/quicktime", "video/x-m4v"].contains(contentType ?? "") && width != nil && height != nil
    }
    /// Playable audio clips or Discord voice messages.
    public var isPlayableAudio: Bool {
        let ct = (contentType ?? "").lowercased()
        let ext = (filename as NSString).pathExtension.lowercased()
        if ct.hasPrefix("audio/") { return true }
        return ["mp3", "m4a", "wav", "aac", "ogg", "flac", "aiff"].contains(ext)
    }
    public var isVoiceMessage: Bool { waveform != nil && durationSecs != nil }
    /// Discord hides attachments named SPOILER_… until clicked.
    public var isSpoiler: Bool { filename.hasPrefix("SPOILER_") }
}

/// An image, thumbnail or video inside an embed. `proxyUrl` is Discord's re-encoding proxy.
public struct EmbedMedia: Decodable, Hashable, Sendable {
    public let url: String?
    public let proxyUrl: String?
    public let width: Int?
    public let height: Int?

    public init(url: String?, proxyUrl: String?, width: Int?, height: Int?) {
        self.url = url
        self.proxyUrl = proxyUrl
        self.width = width
        self.height = height
    }
}

public struct EmbedField: Decodable, Hashable, Sendable {
    public let name: String
    public let value: String
    public let inline: Bool?
}

/// A link preview or rich card. Discord builds these on its servers and sends them inside the message,
/// so showing the text costs nothing extra; only images are ever fetched, and only from Discord's proxy.
public struct Embed: Decodable, Hashable, Sendable {
    public struct Named: Decodable, Hashable, Sendable {
        public let name: String?
        public let url: String?
    }

    public struct Footer: Decodable, Hashable, Sendable {
        public let text: String
    }

    public let type: String?
    public let title: String?
    public let description: String?
    public let url: String?
    public let color: Int?
    public let author: Named?
    public let provider: Named?
    public let footer: Footer?
    public let fields: [EmbedField]?
    public let thumbnail: EmbedMedia?
    public let image: EmbedMedia?
    public let video: EmbedMedia?

    public init(type: String? = "rich", title: String? = nil, description: String? = nil, url: String? = nil,
                color: Int? = nil, author: Named? = nil, provider: Named? = nil, footer: Footer? = nil,
                fields: [EmbedField]? = nil, thumbnail: EmbedMedia? = nil, image: EmbedMedia? = nil, video: EmbedMedia? = nil) {
        self.type = type
        self.title = title
        self.description = description
        self.url = url
        self.color = color
        self.author = author
        self.provider = provider
        self.footer = footer
        self.fields = fields
        self.thumbnail = thumbnail
        self.image = image
        self.video = video
    }

    /// A video Duhcord can stream itself: one Discord proxies (Tenor/Giphy GIFs, direct video links).
    /// YouTube and similar players have no such stream and open in the browser instead.
    public var playableVideoURL: String? {
        guard let proxy = video?.proxyUrl, let url = URL(string: proxy), MediaRequest.isAllowedVideoURL(url) else { return nil }
        return proxy
    }

    /// A bare image or GIF link, which Discord shows as just the picture.
    public var isMediaOnly: Bool { type == "image" || type == "gifv" }
    public var isVideo: Bool { type == "gifv" || type == "video" || video != nil }
    public var hasText: Bool {
        [title, description, author?.name, provider?.name, footer?.text].contains { !($0 ?? "").isEmpty } || !(fields ?? []).isEmpty
    }
}

/// The message a reply points at. Kept shallow so replies can't nest forever.
public struct ReferencedMessage: Decodable, Hashable, Sendable {
    public let id: Snowflake
    public let author: User
    /// Replaced for display when it's a private message (see MessagesViewController).
    public var content: String
}

public struct MessageReference: Decodable, Hashable, Sendable {
    public let type: Int?
    public let messageId: Snowflake?
    public let channelId: Snowflake?
    public let guildId: Snowflake?

    public init(type: Int? = nil, messageId: Snowflake? = nil, channelId: Snowflake? = nil, guildId: Snowflake? = nil) {
        self.type = type
        self.messageId = messageId
        self.channelId = channelId
        self.guildId = guildId
    }
}

public struct ReactionEmoji: Decodable, Hashable, Sendable {
    public let id: Snowflake?
    public let name: String?
    public let animated: Bool?

    public init(id: Snowflake? = nil, name: String? = nil, animated: Bool? = nil) {
        self.id = id
        self.name = name
        self.animated = animated
    }

    /// URL path token for Discord's reaction REST endpoints (`name:id` for custom emoji, raw Unicode otherwise).
    public var apiIdentifier: String {
        if let id, !id.isEmpty {
            return "\(name ?? "_"):\(id)"
        }
        return name ?? ""
    }

    public var displayLabel: String {
        if id != nil { return ":\(name ?? "emoji"):" }
        return name ?? "?"
    }

    /// Stable identity key for matching reaction events.
    public var key: String {
        if let id, !id.isEmpty { return "id:\(id)" }
        return "u:\(name ?? "")"
    }
}

public struct Reaction: Decodable, Hashable, Sendable {
    public var count: Int
    public var me: Bool
    public let emoji: ReactionEmoji

    public init(count: Int, me: Bool, emoji: ReactionEmoji) {
        self.count = count
        self.me = me
        self.emoji = emoji
    }

    private enum CodingKeys: String, CodingKey { case count, me, emoji }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        count = (try? c.decode(Int.self, forKey: .count)) ?? 1
        me = (try? c.decodeIfPresent(Bool.self, forKey: .me)) ?? false
        emoji = try c.decode(ReactionEmoji.self, forKey: .emoji)
    }
}

public struct Poll: Decodable, Equatable, Sendable {
    public struct Media: Decodable, Equatable, Sendable {
        public let text: String?
        public let emoji: ReactionEmoji?
    }

    public struct Answer: Decodable, Equatable, Sendable {
        public let answerId: Int
        public let pollMedia: Media
    }

    public struct AnswerCount: Decodable, Equatable, Sendable {
        public let id: Int
        public var count: Int
        public var meVoted: Bool

        public init(id: Int, count: Int, meVoted: Bool) {
            self.id = id
            self.count = count
            self.meVoted = meVoted
        }
    }

    public struct Results: Decodable, Equatable, Sendable {
        public let isFinalized: Bool?
        public var answerCounts: [AnswerCount]
    }

    public let question: Media
    public let answers: [Answer]
    public let expiry: String?
    public let allowMultiselect: Bool?
    public var results: Results?

    public var totalVotes: Int {
        (results?.answerCounts ?? []).reduce(0) { $0 + $1.count }
    }

    public var isExpired: Bool {
        if results?.isFinalized == true { return true }
        if let expiry, let date = DiscordDate.parse(expiry) { return date < Date() }
        return false
    }
}

public struct MessageSnapshot: Decodable, Equatable, Sendable {
    public struct Inner: Decodable, Equatable, Sendable {
        public let type: Int?
        public let content: String?
        public let timestamp: String?
        public let editedTimestamp: String?
        public let attachments: [Attachment]?
        public let embeds: [Embed]?
    }

    public let message: Inner
}

public struct MessageCall: Decodable, Equatable, Sendable {
    public let participants: [Snowflake]?
    public let endedTimestamp: String?
}

public struct Message: Decodable, Equatable, Sendable {
    public let id: Snowflake
    public let channelId: Snowflake
    public let type: Int?
    public let flags: Int?
    public let author: User
    public var content: String
    /// When it was sent, parsed once at decode time rather than every time rows are grouped.
    public let date: Date?
    public var editedTimestamp: String?
    public var pinned: Bool?
    public var attachments: [Attachment]
    public var embeds: [Embed]
    public var reactions: [Reaction]
    public var poll: Poll?
    public let messageSnapshots: [MessageSnapshot]?
    public let thread: Channel?
    public let call: MessageCall?
    public let mentions: [User]?
    public let mentionRoles: [Snowflake]?
    public let mentionEveryone: Bool?
    public let messageReference: MessageReference?
    public var referencedMessage: ReferencedMessage?
    public let member: Member?
    public let hit: Bool?
    /// Bumped by the store whenever an edit, reaction, poll vote or late link preview changes the message.
    public internal(set) var revision = 0

    public var isVoiceMessage: Bool {
        ((flags ?? 0) & (1 << 13)) != 0 || attachments.contains(where: \.isVoiceMessage)
    }

    public var isForwarded: Bool {
        messageReference?.type == 1 || !(messageSnapshots ?? []).isEmpty
    }

    public init(id: Snowflake, channelId: Snowflake, type: Int? = 0, flags: Int? = nil, author: User, content: String,
                timestamp: String, editedTimestamp: String? = nil, pinned: Bool? = nil, attachments: [Attachment] = [],
                embeds: [Embed] = [], reactions: [Reaction] = [], poll: Poll? = nil,
                messageSnapshots: [MessageSnapshot]? = nil, thread: Channel? = nil, call: MessageCall? = nil,
                mentions: [User]? = nil, mentionRoles: [Snowflake]? = nil, mentionEveryone: Bool? = nil,
                messageReference: MessageReference? = nil, referencedMessage: ReferencedMessage? = nil,
                member: Member? = nil, hit: Bool? = nil) {
        self.id = id
        self.channelId = channelId
        self.type = type
        self.flags = flags
        self.author = author
        self.content = content
        date = DiscordDate.parse(timestamp)
        self.editedTimestamp = editedTimestamp
        self.pinned = pinned
        self.attachments = attachments
        self.embeds = embeds
        self.reactions = reactions
        self.poll = poll
        self.messageSnapshots = messageSnapshots
        self.thread = thread
        self.call = call
        self.mentions = mentions
        self.mentionRoles = mentionRoles
        self.mentionEveryone = mentionEveryone
        self.messageReference = messageReference
        self.referencedMessage = referencedMessage
        self.member = member
        self.hit = hit
    }

    private enum CodingKeys: String, CodingKey {
        case id, channelId, type, flags, author, content, timestamp, editedTimestamp, pinned, attachments, embeds,
             reactions, poll, messageSnapshots, thread, call, mentions, mentionRoles, mentionEveryone,
             messageReference, referencedMessage, member, hit
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Snowflake.self, forKey: .id)
        channelId = try c.decode(Snowflake.self, forKey: .channelId)
        type = try? c.decodeIfPresent(Int.self, forKey: .type)
        flags = try? c.decodeIfPresent(Int.self, forKey: .flags)
        author = try c.decode(User.self, forKey: .author)
        content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        date = try c.decodeIfPresent(String.self, forKey: .timestamp).flatMap(DiscordDate.parse)
        editedTimestamp = try c.decodeIfPresent(String.self, forKey: .editedTimestamp)
        pinned = try? c.decodeIfPresent(Bool.self, forKey: .pinned)
        attachments = (try? c.decodeIfPresent(LossyArray<Attachment>.self, forKey: .attachments))?.elements ?? []
        embeds = (try? c.decodeIfPresent(LossyArray<Embed>.self, forKey: .embeds))?.elements ?? []
        reactions = (try? c.decodeIfPresent(LossyArray<Reaction>.self, forKey: .reactions))?.elements ?? []
        poll = try? c.decodeIfPresent(Poll.self, forKey: .poll)
        messageSnapshots = (try? c.decodeIfPresent(LossyArray<MessageSnapshot>.self, forKey: .messageSnapshots))?.elements
        thread = try? c.decodeIfPresent(Channel.self, forKey: .thread)
        call = try? c.decodeIfPresent(MessageCall.self, forKey: .call)
        mentions = try c.decodeIfPresent([User].self, forKey: .mentions)
        mentionRoles = try? c.decodeIfPresent([Snowflake].self, forKey: .mentionRoles)
        mentionEveryone = try c.decodeIfPresent(Bool.self, forKey: .mentionEveryone)
        messageReference = try? c.decodeIfPresent(MessageReference.self, forKey: .messageReference)
        referencedMessage = try? c.decodeIfPresent(ReferencedMessage.self, forKey: .referencedMessage)
        member = try? c.decodeIfPresent(Member.self, forKey: .member)
        hit = try? c.decodeIfPresent(Bool.self, forKey: .hit)
    }
}

/// MESSAGE_UPDATE can carry only the changed fields.
public struct MessageUpdate: Decodable, Sendable {
    public let id: Snowflake
    public let channelId: Snowflake
    public let content: String?
    public let editedTimestamp: String?
    public let pinned: Bool?
    public let attachments: [Attachment]?
    /// Discord fetches link previews after the message is sent and delivers them as an update.
    public let embeds: [Embed]?
    public let poll: Poll?
}

/// Someone started typing. Discord repeats it every ~8–10 seconds while they keep going.
public struct TypingStart: Decodable, Sendable {
    public struct Member: Decodable, Sendable {
        public let user: User?
        public let nick: String?
    }

    public let channelId: Snowflake
    public let userId: Snowflake
    public let member: Member?
}

public struct MessageDelete: Decodable, Sendable {
    public let id: Snowflake
    public let channelId: Snowflake
}

public struct MessageDeleteBulk: Decodable, Sendable {
    public let ids: [Snowflake]
    public let channelId: Snowflake
}

public struct MessageAck: Decodable, Sendable {
    public let channelId: Snowflake
    public let messageId: Snowflake
    public let mentionCount: Int?
}

/// Members we asked for by ID (gateway op 8).
public struct GuildMembersChunk: Decodable, Sendable {
    public let guildId: Snowflake
    public let members: [Member]
    /// Only when asked for; offline members aren't listed.
    public let presences: [Presence]

    private enum CodingKeys: String, CodingKey { case guildId, members, presences }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guildId = try c.decode(Snowflake.self, forKey: .guildId)
        members = (try? c.decodeIfPresent(LossyArray<Member>.self, forKey: .members))?.elements ?? []
        presences = ((try? c.decodeIfPresent(LossyArray<RawPresence>.self, forKey: .presences))?.elements ?? []).map(\.presence)
    }
}

extension Member {
    /// Server nickname, else the account's display name.
    public var displayName: String? {
        if let nick, !nick.isEmpty { return nick }
        return user?.displayName
    }
}

/// Sent periodically for servers we aren't subscribed to (large servers we haven't opened), so their
/// unread markers stay right without receiving every message.
public struct ChannelUnreadUpdate: Decodable, Sendable {
    public struct Entry: Decodable, Sendable {
        public let id: Snowflake
        public let lastMessageId: Snowflake?
    }

    public let guildId: Snowflake
    public let channelUnreadUpdates: [Entry]
}

public struct ReadState: Decodable, Hashable, Sendable {
    public let id: Snowflake
    public var lastMessageId: Snowflake?
    public var mentionCount: Int?

    public init(id: Snowflake, lastMessageId: Snowflake?, mentionCount: Int? = nil) {
        self.id = id
        self.lastMessageId = lastMessageId
        self.mentionCount = mentionCount
    }

    private enum CodingKeys: String, CodingKey { case id, lastMessageId, mentionCount }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Snowflake.self, forKey: .id)
        // Some read states store the last message ID as a number.
        if let s = try? c.decodeIfPresent(String.self, forKey: .lastMessageId) {
            lastMessageId = s
        } else if let n = try? c.decodeIfPresent(UInt64.self, forKey: .lastMessageId) {
            lastMessageId = String(n)
        } else {
            lastMessageId = nil
        }
        mentionCount = try c.decodeIfPresent(Int.self, forKey: .mentionCount)
    }
}

public struct ReadyEvent: Decodable, Sendable {
    public let user: User
    /// The account's Nitro tier (0: none), which sets how large an upload may be.
    public let premiumType: Int?
    public let sessionId: String
    public let resumeGatewayUrl: String?
    public let guilds: [Guild]
    public let privateChannels: [Channel]
    public let readStates: [ReadState]
    /// Our own member object for each guild, in the same order as `guilds`.
    public let mergedMembers: [[Member]]?
    /// Friends who are online and what they're doing.
    public let presences: [Presence]
    /// Per-server & per-channel mute and notification overrides.
    public let userGuildSettings: [UserGuildSettings]
    /// Friends, incoming/outgoing requests, and blocked users (`S-01`).
    public let relationships: [Relationship]
    /// Private per-user notes (`userID` → note text) (`S-05`).
    public let notes: [Snowflake: String]
    /// Decoded server folders & custom ordering from `user_settings_proto` (`C-04`).
    public let guildFolders: [GuildFolder]

    private enum CodingKeys: String, CodingKey {
        case user, sessionId, resumeGatewayUrl, guilds, privateChannels, readState, mergedMembers, users, presences,
             userGuildSettings, relationships, notes, userSettingsProto
    }

    private struct ReadStateContainer: Decodable { let entries: [ReadState] }
    private struct UserGuildSettingsContainer: Decodable { let entries: [UserGuildSettings] }
    private struct PremiumUser: Decodable { let premiumType: Int? }

    /// DM channels sometimes list recipients only by ID.
    private struct RawPrivateChannel: Decodable {
        let id: Snowflake
        let type: Int
        let name: String?
        let ownerId: Snowflake?
        let lastMessageId: Snowflake?
        let recipients: [User]?
        let recipientIds: [Snowflake]?
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        user = try c.decode(User.self, forKey: .user)
        premiumType = (try? c.decode(PremiumUser.self, forKey: .user))?.premiumType
        sessionId = try c.decode(String.self, forKey: .sessionId)
        resumeGatewayUrl = try c.decodeIfPresent(String.self, forKey: .resumeGatewayUrl)
        guilds = (try? c.decodeIfPresent(LossyArray<Guild>.self, forKey: .guilds))?.elements ?? []
        mergedMembers = try? c.decodeIfPresent([[Member]].self, forKey: .mergedMembers)
        presences = ((try? c.decodeIfPresent(LossyArray<RawPresence>.self, forKey: .presences))?.elements ?? []).map(\.presence)
        // Users referenced by ID elsewhere in READY (DM recipients); only needed to fill those in.
        let users = (try? c.decodeIfPresent([User].self, forKey: .users)) ?? []
        let usersByID = Dictionary(users.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let raw = (try? c.decodeIfPresent(LossyArray<RawPrivateChannel>.self, forKey: .privateChannels))?.elements ?? []
        privateChannels = raw.map { r in
            let recipients = r.recipients ?? (r.recipientIds ?? []).compactMap { usersByID[$0] }
            return Channel(id: r.id, type: r.type, name: r.name, lastMessageId: r.lastMessageId,
                           recipients: recipients, ownerId: r.ownerId)
        }

        if let list = try? c.decodeIfPresent([ReadState].self, forKey: .readState) {
            readStates = list
        } else if let container = try? c.decodeIfPresent(ReadStateContainer.self, forKey: .readState) {
            readStates = container.entries
        } else {
            readStates = []
        }

        if let list = try? c.decodeIfPresent(LossyArray<UserGuildSettings>.self, forKey: .userGuildSettings)?.elements {
            userGuildSettings = list
        } else if let container = try? c.decodeIfPresent(UserGuildSettingsContainer.self, forKey: .userGuildSettings) {
            userGuildSettings = container.entries
        } else {
            userGuildSettings = []
        }

        let rawRelationships = (try? c.decodeIfPresent(LossyArray<RawRelationship>.self, forKey: .relationships))?.elements ?? []
        relationships = rawRelationships.map { r in
            Relationship(id: r.id, type: r.type, nickname: r.nickname, user: r.user ?? usersByID[r.id])
        }
        notes = (try? c.decodeIfPresent([Snowflake: String].self, forKey: .notes)) ?? [:]
        if let protoBase64 = try? c.decodeIfPresent(String.self, forKey: .userSettingsProto),
           let protoData = Data(base64Encoded: protoBase64) {
            guildFolders = PreloadedUserSettingsDecoder.decodeGuildFolders(from: protoData)
        } else {
            guildFolders = []
        }
    }

    private struct RawRelationship: Decodable {
        let id: Snowflake
        let type: Int
        let nickname: String?
        let user: User?
    }
}

public struct MuteConfig: Decodable, Hashable, Sendable {
    public let endTime: String?
    public let selectedTimeWindow: Int?

    public var isCurrentlyMuted: Bool {
        guard let endTime, !endTime.isEmpty else { return true }
        if let date = DiscordDate.parse(endTime) { return date > Date() }
        return true
    }
}

public struct ChannelNotificationOverride: Decodable, Hashable, Sendable {
    public let channelId: Snowflake
    /// 0 = all messages, 1 = only @mentions, 2 = nothing, 3 = inherit guild default.
    public let messageNotifications: Int?
    public let muted: Bool?
    public let muteConfig: MuteConfig?

    public var isCurrentlyMuted: Bool {
        guard muted == true else { return false }
        return muteConfig?.isCurrentlyMuted ?? true
    }
}

public struct UserGuildSettings: Decodable, Hashable, Sendable {
    /// Guild ID, or nil for global DM overrides.
    public let guildId: Snowflake?
    public let muted: Bool?
    public let muteConfig: MuteConfig?
    public let messageNotifications: Int?
    public let suppressEveryone: Bool?
    public let suppressRoles: Bool?
    public let hideMutedChannels: Bool?
    public let channelOverrides: [ChannelNotificationOverride]

    private enum CodingKeys: String, CodingKey {
        case guildId, muted, muteConfig, messageNotifications, suppressEveryone, suppressRoles,
             hideMutedChannels, channelOverrides
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guildId = try? c.decodeIfPresent(Snowflake.self, forKey: .guildId)
        muted = try? c.decodeIfPresent(Bool.self, forKey: .muted)
        muteConfig = try? c.decodeIfPresent(MuteConfig.self, forKey: .muteConfig)
        messageNotifications = try? c.decodeIfPresent(Int.self, forKey: .messageNotifications)
        suppressEveryone = try? c.decodeIfPresent(Bool.self, forKey: .suppressEveryone)
        suppressRoles = try? c.decodeIfPresent(Bool.self, forKey: .suppressRoles)
        hideMutedChannels = try? c.decodeIfPresent(Bool.self, forKey: .hideMutedChannels)
        channelOverrides = (try? c.decodeIfPresent(LossyArray<ChannelNotificationOverride>.self, forKey: .channelOverrides))?.elements ?? []
    }

    public var isCurrentlyMuted: Bool {
        guard muted == true else { return false }
        return muteConfig?.isCurrentlyMuted ?? true
    }
}

public struct GuildEmojisUpdateEvent: Decodable, Sendable {
    public let guildId: Snowflake
    public let emojis: [GuildEmoji]
}

public struct PollVoteEvent: Decodable, Sendable {
    public let userId: Snowflake
    public let channelId: Snowflake
    public let messageId: Snowflake
    public let guildId: Snowflake?
    public let answerId: Int
}

public struct InvitePreview: Decodable, Hashable, Sendable {
    public struct PartialGuild: Decodable, Hashable, Sendable {
        public let id: Snowflake
        public let name: String
        public let icon: String?
        public let description: String?
    }

    public let code: String
    public let guild: PartialGuild?
    public let channel: Invite.PartialChannel?
    public let inviter: User?
    public let approximateMemberCount: Int?
    public let approximatePresenceCount: Int?
    public let expiresAt: String?
}

public struct MessageSearchResult: Decodable, Sendable {
    public let totalResults: Int
    public let messages: [[Message]]

    private enum CodingKeys: String, CodingKey { case totalResults, messages }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        totalResults = (try? c.decode(Int.self, forKey: .totalResults)) ?? 0
        let raw = (try? c.decodeIfPresent(LossyArray<LossyArray<Message>>.self, forKey: .messages))?.elements ?? []
        messages = raw.map(\.elements)
    }

    /// The primary hit message from each context group (preferring Discord's `hit: true` marker).
    public var hits: [Message] {
        messages.compactMap { group in
            group.first(where: { $0.hit == true }) ?? group.first
        }
    }
}

public struct ChannelRecipientEvent: Decodable, Sendable {
    public let channelId: Snowflake
    public let user: User
}

public struct GuildMemberUpdateEvent: Decodable, Sendable {
    public let guildId: Snowflake
    public let roles: [Snowflake]
    public let user: User
    public let nick: String?
    public let avatar: String?
    public let premiumSince: String?
    public let communicationDisabledUntil: String?
}

public struct GuildMemberRemoveEvent: Decodable, Sendable {
    public let guildId: Snowflake
    public let user: User
}

public struct ReactionEvent: Decodable, Sendable {
    public let userId: Snowflake
    public let channelId: Snowflake
    public let messageId: Snowflake
    public let guildId: Snowflake?
    public let emoji: ReactionEmoji
}

public struct ReactionRemoveAllEvent: Decodable, Sendable {
    public let channelId: Snowflake
    public let messageId: Snowflake
    public let guildId: Snowflake?
}

public struct ReactionRemoveEmojiEvent: Decodable, Sendable {
    public let channelId: Snowflake
    public let messageId: Snowflake
    public let guildId: Snowflake?
    public let emoji: ReactionEmoji
}

public struct Invite: Decodable, Hashable, Sendable {
    public struct PartialChannel: Decodable, Hashable, Sendable {
        public let id: Snowflake
        public let name: String?
        public let type: Int?
    }

    public let code: String
    public let channel: PartialChannel?
    public let inviter: User?
    public let uses: Int?
    public let maxUses: Int?
    public let maxAge: Int?
    public let temporary: Bool?
    public let createdAt: String?
    public let expiresAt: String?

    public var urlString: String { "https://discord.gg/\(code)" }
}

public struct CustomStatusSetting: Codable, Equatable, Sendable {
    public var text: String?
    public var emojiName: String?
    public var emojiId: Snowflake?
    public var expiresAt: String?

    public init(text: String? = nil, emojiName: String? = nil, emojiId: Snowflake? = nil, expiresAt: String? = nil) {
        self.text = text
        self.emojiName = emojiName
        self.emojiId = emojiId
        self.expiresAt = expiresAt
    }

    public var isEmpty: Bool {
        (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (emojiName ?? "").isEmpty
    }

    public var displayText: String {
        [emojiName.flatMap { $0.isEmpty ? nil : $0 }, text.flatMap { $0.isEmpty ? nil : $0 }]
            .compactMap { $0 }
            .joined(separator: " ")
    }
}

public struct GuildRoleEvent: Decodable, Sendable {
    public let guildId: Snowflake
    public let role: Role

    public init(guildId: Snowflake, role: Role) {
        self.guildId = guildId
        self.role = role
    }
}

public struct GuildRoleDeleteEvent: Decodable, Sendable {
    public let guildId: Snowflake
    public let roleId: Snowflake

    public init(guildId: Snowflake, roleId: Snowflake) {
        self.guildId = guildId
        self.roleId = roleId
    }
}

public struct ChannelPinsUpdateEvent: Decodable, Sendable {
    public let guildId: Snowflake?
    public let channelId: Snowflake
    public let lastPinTimestamp: String?
}

public struct ThreadListSyncEvent: Decodable, Sendable {
    public let guildId: Snowflake
    public let channelIds: [Snowflake]?
    public let threads: [Channel]

    private enum CodingKeys: String, CodingKey { case guildId, channelIds, threads }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guildId = try c.decode(Snowflake.self, forKey: .guildId)
        channelIds = try? c.decodeIfPresent([Snowflake].self, forKey: .channelIds)
        threads = (try? c.decodeIfPresent(LossyArray<Channel>.self, forKey: .threads))?.elements ?? []
    }
}

public struct ThreadDeleteEvent: Decodable, Sendable {
    public let id: Snowflake
    public let guildId: Snowflake?
    public let parentId: Snowflake?
}

// MARK: - Wave 3 Models (Relationships, Notes, Bans, Audit Log, Calls, Server Folders)

/// Discord social relationship: 1 = Friend, 2 = Blocked, 3 = Pending Incoming, 4 = Pending Outgoing (`S-01`).
public struct Relationship: Decodable, Equatable, Sendable {
    public enum Kind: Int, Sendable {
        case friend = 1
        case blocked = 2
        case pendingIncoming = 3
        case pendingOutgoing = 4
        case unknown = 0
    }

    public let id: Snowflake
    public let type: Int
    public let nickname: String?
    public let user: User?

    public var kind: Kind { Kind(rawValue: type) ?? .unknown }

    public init(id: Snowflake, type: Int, nickname: String? = nil, user: User? = nil) {
        self.id = id
        self.type = type
        self.nickname = nickname
        self.user = user
    }
}

public struct RelationshipRemoveEvent: Decodable, Sendable {
    public let id: Snowflake
    public let type: Int?
}

public struct UserNoteUpdateEvent: Decodable, Sendable {
    public let id: Snowflake
    public let note: String?
}

public struct GuildBan: Decodable, Equatable, Sendable {
    public let reason: String?
    public let user: User
}

public struct GuildBanEvent: Decodable, Sendable {
    public let guildId: Snowflake
    public let user: User
}

/// Discord Audit Log response (`A-07`).
public struct AuditLog: Decodable, Sendable {
    public let users: [User]
    public let auditLogEntries: [AuditLogEntry]

    private enum CodingKeys: String, CodingKey { case users, auditLogEntries }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        users = (try? c.decodeIfPresent(LossyArray<User>.self, forKey: .users))?.elements ?? []
        auditLogEntries = (try? c.decodeIfPresent(LossyArray<AuditLogEntry>.self, forKey: .auditLogEntries))?.elements ?? []
    }
}

public struct AuditLogEntry: Decodable, Equatable, Sendable {
    public let id: Snowflake
    public let targetId: Snowflake?
    public let userId: Snowflake?
    public let actionType: Int
    public let reason: String?
    public let changes: [AuditLogChange]

    private enum CodingKeys: String, CodingKey { case id, targetId, userId, actionType, reason, changes }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Snowflake.self, forKey: .id)
        targetId = try? c.decodeIfPresent(Snowflake.self, forKey: .targetId)
        userId = try? c.decodeIfPresent(Snowflake.self, forKey: .userId)
        actionType = (try? c.decode(Int.self, forKey: .actionType)) ?? 0
        reason = try? c.decodeIfPresent(String.self, forKey: .reason)
        changes = (try? c.decodeIfPresent(LossyArray<AuditLogChange>.self, forKey: .changes))?.elements ?? []
    }

    public var date: Date {
        let ms = (id.snowflakeValue >> 22) + 1_420_070_400_000
        return Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    }

    public var actionDescription: String {
        switch actionType {
        case 1: return "Updated Server Settings"
        case 10: return "Created Channel"
        case 11: return "Updated Channel"
        case 12: return "Deleted Channel"
        case 13: return "Created Channel Overwrite"
        case 14: return "Updated Channel Overwrite"
        case 15: return "Deleted Channel Overwrite"
        case 20: return "Kicked Member"
        case 21: return "Pruned Members"
        case 22: return "Banned Member"
        case 23: return "Unbanned Member"
        case 24: return "Updated Member"
        case 25: return "Updated Member Roles"
        case 26: return "Moved Member in Voice"
        case 27: return "Disconnected Member from Voice"
        case 28: return "Added Bot"
        case 30: return "Created Role"
        case 31: return "Updated Role"
        case 32: return "Deleted Role"
        case 40: return "Created Invite"
        case 41: return "Updated Invite"
        case 42: return "Deleted Invite"
        case 50: return "Created Webhook"
        case 51: return "Updated Webhook"
        case 52: return "Deleted Webhook"
        case 60: return "Created Emoji"
        case 61: return "Updated Emoji"
        case 62: return "Deleted Emoji"
        case 72: return "Deleted Message"
        case 73: return "Bulk Deleted Messages"
        case 74: return "Pinned Message"
        case 75: return "Unpinned Message"
        case 110: return "Created Thread"
        case 111: return "Updated Thread"
        case 112: return "Deleted Thread"
        default: return "Action #\(actionType)"
        }
    }
}

public struct AuditLogChange: Decodable, Equatable, Sendable {
    public let key: String
    public let summaryValue: String?

    private enum CodingKeys: String, CodingKey { case key, newValue }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        if let str = try? c.decode(String.self, forKey: .newValue) {
            summaryValue = str
        } else if let num = try? c.decode(Int.self, forKey: .newValue) {
            summaryValue = String(num)
        } else if let b = try? c.decode(Bool.self, forKey: .newValue) {
            summaryValue = b ? "true" : "false"
        } else {
            summaryValue = nil
        }
    }
}

/// Active DM or Group DM voice call state (`V-02`).
public struct DMCallEvent: Decodable, Equatable, Sendable {
    public let channelId: Snowflake
    public var messageId: Snowflake?
    public var region: String?
    public var ringing: [Snowflake]?
    public var voiceStates: [VoiceState]?

    private enum CodingKeys: String, CodingKey { case channelId, messageId, region, ringing, voiceStates }

    public init(channelId: Snowflake, messageId: Snowflake? = nil, region: String? = nil,
                ringing: [Snowflake]? = nil, voiceStates: [VoiceState]? = nil) {
        self.channelId = channelId
        self.messageId = messageId
        self.region = region
        self.ringing = ringing
        self.voiceStates = voiceStates
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        channelId = try c.decode(Snowflake.self, forKey: .channelId)
        messageId = try? c.decodeIfPresent(Snowflake.self, forKey: .messageId)
        region = try? c.decodeIfPresent(String.self, forKey: .region)
        ringing = try? c.decodeIfPresent([Snowflake].self, forKey: .ringing)
        voiceStates = (try? c.decodeIfPresent(LossyArray<VoiceState>.self, forKey: .voiceStates))?.elements
    }
}

public struct DMCallDeleteEvent: Decodable, Sendable {
    public let channelId: Snowflake
}

// MARK: - Go Live Screen Sharing (`V-06`)

/// Parses and formats Discord Go Live stream keys (`guild:{guildId}:{channelId}:{userId}` or `call:{channelId}:{userId}`).
public struct StreamKey: Hashable, Sendable {
    public enum Kind: String, Sendable {
        case guild
        case call
    }

    public let kind: Kind
    public let guildID: Snowflake?
    public let channelID: Snowflake
    public let userID: Snowflake

    public var rawValue: String {
        switch kind {
        case .guild: return "guild:\(guildID ?? ""):\(channelID):\(userID)"
        case .call: return "call:\(channelID):\(userID)"
        }
    }

    public init(guildID: Snowflake?, channelID: Snowflake, userID: Snowflake) {
        if let guildID, !guildID.isEmpty {
            self.kind = .guild
            self.guildID = guildID
        } else {
            self.kind = .call
            self.guildID = nil
        }
        self.channelID = channelID
        self.userID = userID
    }

    public init?(rawValue: String) {
        let parts = rawValue.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        if parts.count == 4, parts[0] == "guild", !parts[1].isEmpty, !parts[2].isEmpty, !parts[3].isEmpty {
            self.kind = .guild
            self.guildID = parts[1]
            self.channelID = parts[2]
            self.userID = parts[3]
        } else if parts.count == 3, parts[0] == "call", !parts[1].isEmpty, !parts[2].isEmpty {
            self.kind = .call
            self.guildID = nil
            self.channelID = parts[1]
            self.userID = parts[2]
        } else {
            return nil
        }
    }
}

public struct StreamCreateEvent: Decodable, Equatable, Sendable {
    public let streamKey: String
    public let rtcServerId: Snowflake
    public let region: String?
    public let viewerIds: [Snowflake]?
    public let paused: Bool?
}

public struct StreamUpdateEvent: Decodable, Equatable, Sendable {
    public let streamKey: String
    public let region: String?
    public let viewerIds: [Snowflake]?
    public let paused: Bool?
}

public struct StreamServerUpdateEvent: Decodable, Equatable, Sendable {
    public let streamKey: String
    public let token: String
    public let endpoint: String?
}

public struct StreamDeleteEvent: Decodable, Equatable, Sendable {
    public let streamKey: String
    public let reason: String?
    public let unavailable: Bool?
}

public struct ActiveStream: Equatable, Sendable {
    public let streamKey: String
    public let rtcServerID: Snowflake
    public let region: String?
    public var viewerIDs: [Snowflake]
    public var paused: Bool

    public init(streamKey: String, rtcServerID: Snowflake, region: String?, viewerIDs: [Snowflake] = [], paused: Bool = false) {
        self.streamKey = streamKey
        self.rtcServerID = rtcServerID
        self.region = region
        self.viewerIDs = viewerIDs
        self.paused = paused
    }
}

/// Server folder parsed from Discord's `PreloadedUserSettings` protobuf (`C-04`).
public struct GuildFolder: Equatable, Sendable {
    public let id: Int64?
    public let guildIDs: [Snowflake]
    public let name: String?
    public let color: Int?

    public init(id: Int64? = nil, guildIDs: [Snowflake], name: String? = nil, color: Int? = nil) {
        self.id = id
        self.guildIDs = guildIDs
        self.name = name
        self.color = color
    }
}

/// Minimal zero-dependency protobuf wire-format decoder for `PreloadedUserSettings.guild_folders` (field 14).
public enum PreloadedUserSettingsDecoder {
    public static func decodeGuildFolders(from data: Data) -> [GuildFolder] {
        var folders: [GuildFolder] = []
        let bytes = [UInt8](data)
        var i = 0
        while i < bytes.count {
            guard let tag = readVarint(bytes, &i) else { break }
            let field = tag >> 3
            let wire = tag & 0x7
            if field == 14 && wire == 2 {
                guard let slice = readLengthDelimited(bytes, &i) else { break }
                folders.append(contentsOf: decodeGuildFoldersMessage(slice))
            } else if !skipField(wire: wire, bytes: bytes, index: &i) {
                break
            }
        }
        return folders
    }

    private static func decodeGuildFoldersMessage(_ bytes: [UInt8]) -> [GuildFolder] {
        var out: [GuildFolder] = []
        var i = 0
        while i < bytes.count {
            guard let tag = readVarint(bytes, &i) else { break }
            let field = tag >> 3
            let wire = tag & 0x7
            if field == 1 && wire == 2 {
                guard let slice = readLengthDelimited(bytes, &i) else { break }
                if let folder = decodeOneFolder(slice) { out.append(folder) }
            } else if !skipField(wire: wire, bytes: bytes, index: &i) {
                break
            }
        }
        return out
    }

    private static func decodeOneFolder(_ bytes: [UInt8]) -> GuildFolder? {
        var guildIDs: [Snowflake] = []
        var id: Int64?
        var name: String?
        var color: Int?
        var i = 0
        while i < bytes.count {
            guard let tag = readVarint(bytes, &i) else { return nil }
            let field = tag >> 3
            let wire = tag & 0x7
            switch (field, wire) {
            case (1, 1): // fixed64 single guild_id
                guard let v = readFixed64(bytes, &i) else { return nil }
                guildIDs.append(String(v))
            case (1, 2): // packed repeated fixed64 guild_ids
                guard let packed = readLengthDelimited(bytes, &i) else { return nil }
                var p = 0
                while p + 8 <= packed.count {
                    guard let v = readFixed64(packed, &p) else { return nil }
                    guildIDs.append(String(v))
                }
            case (2, 2): // Int64Value id
                guard let wrap = readLengthDelimited(bytes, &i) else { return nil }
                id = readWrapperInt64(wrap)
            case (3, 2): // StringValue name
                guard let wrap = readLengthDelimited(bytes, &i) else { return nil }
                name = readWrapperString(wrap)
            case (4, 2): // UInt64Value color
                guard let wrap = readLengthDelimited(bytes, &i) else { return nil }
                if let v = readWrapperUInt64(wrap) {
                    color = Int(exactly: v)
                }
            default:
                if !skipField(wire: wire, bytes: bytes, index: &i) { return nil }
            }
        }
        guard !guildIDs.isEmpty else { return nil }
        return GuildFolder(id: id, guildIDs: guildIDs, name: name, color: color)
    }

    private static func readWrapperInt64(_ bytes: [UInt8]) -> Int64? {
        var value: Int64 = 0
        var i = 0
        while i < bytes.count {
            guard let tag = readVarint(bytes, &i) else { return nil }
            if (tag >> 3) == 1 && (tag & 0x7) == 0 {
                guard let v = readVarint(bytes, &i) else { return nil }
                value = Int64(bitPattern: v)
            } else if !skipField(wire: tag & 0x7, bytes: bytes, index: &i) {
                return nil
            }
        }
        return value
    }

    private static func readWrapperUInt64(_ bytes: [UInt8]) -> UInt64? {
        var value: UInt64 = 0
        var i = 0
        while i < bytes.count {
            guard let tag = readVarint(bytes, &i) else { return nil }
            if (tag >> 3) == 1 && (tag & 0x7) == 0 {
                guard let v = readVarint(bytes, &i) else { return nil }
                value = v
            } else if !skipField(wire: tag & 0x7, bytes: bytes, index: &i) {
                return nil
            }
        }
        return value
    }

    private static func readWrapperString(_ bytes: [UInt8]) -> String? {
        var value = ""
        var i = 0
        while i < bytes.count {
            guard let tag = readVarint(bytes, &i) else { return nil }
            if (tag >> 3) == 1 && (tag & 0x7) == 2 {
                guard let s = readLengthDelimited(bytes, &i),
                      let decoded = String(bytes: s, encoding: .utf8) else { return nil }
                value = decoded
            } else if !skipField(wire: tag & 0x7, bytes: bytes, index: &i) {
                return nil
            }
        }
        return value
    }

    private static func readVarint(_ bytes: [UInt8], _ i: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while i < bytes.count && shift < 64 {
            let b = bytes[i]
            i += 1
            result |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 { return result }
            shift += 7
        }
        return nil
    }

    private static func readFixed64(_ bytes: [UInt8], _ i: inout Int) -> UInt64? {
        guard i + 8 <= bytes.count else { return nil }
        var v: UInt64 = 0
        for shift in 0..<8 {
            v |= UInt64(bytes[i + shift]) << UInt64(shift * 8)
        }
        i += 8
        return v
    }

    private static func readLengthDelimited(_ bytes: [UInt8], _ i: inout Int) -> [UInt8]? {
        guard let len64 = readVarint(bytes, &i), len64 <= UInt64(bytes.count - i) else { return nil }
        let len = Int(len64)
        let slice = Array(bytes[i..<(i + len)])
        i += len
        return slice
    }

    private static func skipField(wire: UInt64, bytes: [UInt8], index i: inout Int) -> Bool {
        switch wire {
        case 0: return readVarint(bytes, &i) != nil
        case 1: guard i + 8 <= bytes.count else { return false }; i += 8; return true
        case 2: return readLengthDelimited(bytes, &i) != nil
        case 5: guard i + 4 <= bytes.count else { return false }; i += 4; return true
        default: return false
        }
    }
}

/// Decodes an array, skipping elements that fail instead of failing the whole array.
struct LossyArray<Element: Decodable>: Decodable {
    let elements: [Element]

    private struct Skip: Decodable {}

    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        var result: [Element] = []
        while !c.isAtEnd {
            if let e = try? c.decode(Element.self) {
                result.append(e)
            } else if (try? c.decode(Skip.self)) == nil {
                break
            }
        }
        elements = result
    }
}

public enum DiscordDate {
    // Formatter use is serialized because ISO8601DateFormatter is mutable and not thread-safe.
    private struct Formatters: @unchecked Sendable {
        let withFraction: ISO8601DateFormatter
        let plain: ISO8601DateFormatter
    }

    private static let formatterLock = OSAllocatedUnfairLock(initialState: ())
    private static let formatters = Formatters(
        withFraction: {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }(),
        plain: {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            return formatter
        }()
    )

    /// Discord sends microseconds ("…:00.123456+00:00"); the formatter is only reliable with milliseconds.
    public static func parse(_ string: String) -> Date? {
        var s = string
        if let dot = s.firstIndex(of: ".") {
            let digitsEnd = s[s.index(after: dot)...].firstIndex(where: { !$0.isNumber }) ?? s.endIndex
            let fraction = s[s.index(after: dot)..<digitsEnd].prefix(3)
            s = String(s[..<dot]) + "." + String(fraction).padding(toLength: 3, withPad: "0", startingAt: 0) + String(s[digitsEnd...])
        }
        let normalized = s
        return formatterLock.withLock {
            formatters.withFraction.date(from: normalized) ?? formatters.plain.date(from: normalized)
        }
    }
}
