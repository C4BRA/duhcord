import Foundation

public enum ChannelListItem: Equatable {
    case category(Channel)
    case channel(Channel)
    case voiceChannel(Channel)
}

/// In-memory state for the session. Main-thread only.
///
/// Only a few channels' messages are kept at a time, so memory stays flat no matter how long the app runs.
public final class Store {
    public enum Change: Equatable {
        case guilds
        case channels(guildID: Snowflake?)
        case messages(channelID: Snowflake)
        case unread(channelID: Snowflake)
        /// Someone joined, left or changed mute/deafen in one of the guild's voice channels.
        case voice(guildID: Snowflake)
        /// Someone's status or activities changed.
        case presence(userID: Snowflake)
        /// Live role-grouped member list updated (`GUILD_MEMBER_LIST_UPDATE`).
        case memberList(guildID: Snowflake)
        /// Pinned messages changed in a channel.
        case pins(channelID: Snowflake)
        /// Friends, requests, or blocked users changed (`S-01`).
        case relationships
        /// Private user note changed (`S-05`).
        case note(userID: Snowflake)
        /// DM or Group DM voice call started, updated, or ended (`V-02`).
        case dmCall(channelID: Snowflake)
        /// Go Live screen share started, updated, or ended (`V-06`).
        case streams(guildID: Snowflake?)
    }

    public var onChange: ((Change) -> Void)?
    /// Fires on every incoming gateway message even when its channel isn't in the 8-channel UI cache,
    /// so private-chat handshakes/commits/receipts in background DMs/channels are never dropped.
    public var onRawMessage: ((Message) -> Void)?
    /// Fires on gateway message deletions (single or bulk), even for uncached channels.
    public var onMessagesDeleted: ((Snowflake, [Snowflake]) -> Void)?
    /// Fires when a Group DM recipient is added (`true`) or removed (`false`).
    public var onChannelRecipientsChanged: ((Snowflake, Snowflake, Bool) -> Void)?
    /// Fires when guild roles or member roles change (for live Discord Admin vs. crypto Admin auditing).
    public var onRolesOrMemberUpdated: ((Snowflake) -> Void)?
    /// Fires when a channel's pinned messages change (e.g. updated `ChannelCheckpoint` / `GuildAnchor`).
    public var onPinsUpdated: ((Snowflake) -> Void)?

    public private(set) var me: User?
    /// The account's Nitro tier (0 or nil: none) and what one message's files may add up to (see UploadLimit).
    public private(set) var premiumType: Int?
    public private(set) var uploadLimit = UploadLimit.bytes(premiumType: nil)
    public private(set) var guilds: [Snowflake: Guild] = [:]
    public private(set) var guildOrder: [Snowflake] = []
    /// The channel the user is looking at. New messages there don't count as unread.
    public var focusedChannelID: Snowflake? {
        // Reopening a cached channel makes it the most recent, so the cache evicts the least recently viewed.
        didSet { if let id = focusedChannelID, messageCache[id] != nil { touch(id) } }
    }

    private var channels: [Snowflake: Channel] = [:]
    private var myRoles: [Snowflake: [Snowflake]] = [:]
    private var readStates: [Snowflake: ReadState] = [:]
    private var messageCache: [Snowflake: [Message]] = [:]
    /// Voice channel occupants: guild → user → state.
    private var voiceByGuild: [Snowflake: [Snowflake: VoiceState]] = [:]
    /// DM / Group DM call occupants: channelID → user → state (`V-02`).
    private var voiceByDMChannel: [Snowflake: [Snowflake: VoiceState]] = [:]
    /// Members we've learned about (from voice states, messages, member list and member requests): guild → user → member.
    private var knownMembers: [Snowflake: [Snowflake: Member]] = [:]
    private static let maxKnownMembersPerGuild = 2_000
    /// Live virtualized member lists from Gateway Opcode 37 (`GUILD_MEMBER_LIST_UPDATE`).
    private var memberLists: [Snowflake: MemberListState] = [:]
    /// Per-server & per-channel mute / notification overrides (`@me` key for DM settings).
    private var guildSettings: [Snowflake: UserGuildSettings] = [:]
    /// Friends, incoming/outgoing requests, and blocked users (`S-01`).
    public private(set) var relationships: [Snowflake: Relationship] = [:]
    /// Private user notes (`S-05`).
    public private(set) var userNotes: [Snowflake: String] = [:]
    /// Active DM / Group DM voice calls (`channelID` → call event) (`V-02`).
    public private(set) var activeDMCalls: [Snowflake: DMCallEvent] = [:]
    /// Server folders decoded from `PreloadedUserSettings` (`C-04`).
    public private(set) var guildFolders: [GuildFolder] = []
    /// Active Go Live streams (`streamKey` → `ActiveStream`) (`V-06`).
    public private(set) var activeStreams: [String: ActiveStream] = [:]
    /// Status and activities for everyone we've been told is online. Offline people are dropped, so this only
    /// grows with the number of people online at once.
    private var presences: [Snowflake: Presence] = [:]
    /// Everyone we've seen (message authors, mentions, DM recipients, members), newest copy wins, so looking
    /// someone up is one dictionary read instead of a search through every cached message.
    private var users: [Snowflake: User] = [:]
    private static let maxRememberedUsers = 20_000
    private var cacheOrder: [Snowflake] = []
    private var fullyLoaded: Set<Snowflake> = []
    /// Channels currently viewing historical jump-to-message windows (`setAroundHistory`) rather than the live tail.
    private var detachedChannels: Set<Snowflake> = []
    /// Computed channel lists, since permission checks run on every unread refresh.
    private var channelListCache: [Snowflake: [ChannelListItem]] = [:]
    /// The sorted DM list, rebuilt only when a DM changes rather than on every sidebar refresh.
    private var privateChannelCache: [Channel]?
    /// Mention totals per guild (DMs under `directMessagesKey`), counted in one pass and kept until a read state
    /// or the channel set changes.
    private var mentionTotals: [Snowflake: Int]?
    private static let directMessagesKey: Snowflake = "@me"

    public let maxCachedChannels: Int
    public let maxMessagesPerChannel: Int

    public init(maxCachedChannels: Int = 8, maxMessagesPerChannel: Int = 300) {
        self.maxCachedChannels = maxCachedChannels
        self.maxMessagesPerChannel = maxMessagesPerChannel
    }

    // MARK: - Queries

    public var orderedGuilds: [Guild] { guildOrder.compactMap { guilds[$0] } }

    public func channel(_ id: Snowflake) -> Channel? { channels[id] }

    public func myRoles(in guildID: Snowflake) -> [Snowflake] { myRoles[guildID] ?? [] }

    public func isAdministrator(in guildID: Snowflake) -> Bool {
        guard let guild = guilds[guildID], let me else { return false }
        return Permissions.isAdministrator(in: guild, userID: me.id, memberRoles: myRoles[guildID] ?? [])
    }

    public func isServerOwner(in guildID: Snowflake) -> Bool {
        guard let guild = guilds[guildID], let me else { return false }
        return Permissions.isServerOwner(in: guild, userID: me.id)
    }

    public func isRoleRestrictedChannel(_ channelID: Snowflake) -> Bool {
        guard let ch = channels[channelID] else { return true }
        if ch.isPrivate { return false }
        guard let gid = ch.guildId, let guild = guilds[gid] else { return true }
        if ch.isThread {
            if ch.kind == .privateThread { return true }
            guard let parentID = ch.parentId, let parent = channels[parentID] else { return true }
            return Permissions.isRoleRestricted(channel: parent, guild: guild)
        }
        return Permissions.isRoleRestricted(channel: ch, guild: guild)
    }

    public func effectivePermissions(in channelID: Snowflake) -> UInt64 {
        guard let ch = channels[channelID] else { return 0 }
        if ch.isPrivate { return .max }
        guard let gid = ch.guildId, let guild = guilds[gid], let me else { return 0 }
        let parent = ch.parentId.flatMap { channels[$0] }
        return Permissions.effective(channel: ch, parent: parent, guild: guild, userID: me.id,
                                     memberRoles: myRoles[gid] ?? [])
    }

    public func guildBasePermissions(in guildID: Snowflake) -> UInt64 {
        guard let guild = guilds[guildID], let me else { return 0 }
        return Permissions.base(in: guild, userID: me.id, memberRoles: myRoles[guildID] ?? [])
    }

    public func canPinMessages(in channelID: Snowflake) -> Bool {
        guard let ch = channels[channelID] else { return false }
        if ch.isPrivate { return true }
        return (effectivePermissions(in: channelID) & (Permissions.manageMessages | Permissions.pinMessages)) != 0
    }

    public func canSendMessages(in channelID: Snowflake) -> Bool {
        guard let ch = channels[channelID] else { return false }
        if ch.isPrivate { return true }
        let eff = effectivePermissions(in: channelID)
        if ch.isThread {
            if ch.threadMetadata?.locked == true {
                return (eff & Permissions.manageThreads) != 0
            }
            return (eff & Permissions.sendMessagesInThreads) != 0
        }
        return (eff & Permissions.sendMessages) != 0
    }

    public func canStream(in channelID: Snowflake) -> Bool {
        guard let ch = channels[channelID] else { return false }
        if ch.isPrivate { return true }
        return (effectivePermissions(in: channelID) & Permissions.stream) != 0
    }

    public func canManageMessages(in channelID: Snowflake) -> Bool {
        guard let ch = channels[channelID], !ch.isPrivate else { return false }
        return (effectivePermissions(in: channelID) & Permissions.manageMessages) != 0
    }

    public func canManageChannels(in guildID: Snowflake) -> Bool {
        (guildBasePermissions(in: guildID) & Permissions.manageChannels) != 0
    }

    public func canManageChannel(_ channelID: Snowflake) -> Bool {
        guard let ch = channels[channelID], !ch.isPrivate else { return false }
        return (effectivePermissions(in: channelID) & Permissions.manageChannels) != 0
    }

    public func canManageGuild(in guildID: Snowflake) -> Bool {
        (guildBasePermissions(in: guildID) & Permissions.manageGuild) != 0
    }

    public func canManageRoles(in guildID: Snowflake) -> Bool {
        (guildBasePermissions(in: guildID) & Permissions.manageRoles) != 0
    }

    public func canKickMembers(in guildID: Snowflake) -> Bool {
        (guildBasePermissions(in: guildID) & Permissions.kickMembers) != 0
    }

    public func canBanMembers(in guildID: Snowflake) -> Bool {
        (guildBasePermissions(in: guildID) & Permissions.banMembers) != 0
    }

    public func canModerateMembers(in guildID: Snowflake) -> Bool {
        (guildBasePermissions(in: guildID) & Permissions.moderateMembers) != 0
    }

    public func canViewAuditLog(in guildID: Snowflake) -> Bool {
        (guildBasePermissions(in: guildID) & Permissions.viewAuditLog) != 0
    }

    public func canMuteMembers(in guildID: Snowflake) -> Bool {
        (guildBasePermissions(in: guildID) & Permissions.muteMembers) != 0
    }

    public func canDeafenMembers(in guildID: Snowflake) -> Bool {
        (guildBasePermissions(in: guildID) & Permissions.deafenMembers) != 0
    }

    public func canMoveMembers(in guildID: Snowflake) -> Bool {
        (guildBasePermissions(in: guildID) & Permissions.moveMembers) != 0
    }

    public func canManageNicknames(in guildID: Snowflake) -> Bool {
        (guildBasePermissions(in: guildID) & Permissions.manageNicknames) != 0
    }

    public func relationship(with userID: Snowflake) -> Relationship? {
        relationships[userID]
    }

    public var friends: [Relationship] {
        relationships.values.filter { $0.kind == .friend }
            .sorted { ($0.user?.displayName ?? $0.id).localizedCaseInsensitiveCompare($1.user?.displayName ?? $1.id) == .orderedAscending }
    }

    public var pendingRelationships: [Relationship] {
        relationships.values.filter { $0.kind == .pendingIncoming || $0.kind == .pendingOutgoing }
            .sorted { $0.type < $1.type }
    }

    public var blockedRelationships: [Relationship] {
        relationships.values.filter { $0.kind == .blocked }
            .sorted { ($0.user?.displayName ?? $0.id).localizedCaseInsensitiveCompare($1.user?.displayName ?? $1.id) == .orderedAscending }
    }

    public func note(for userID: Snowflake) -> String {
        userNotes[userID] ?? ""
    }

    /// Reorders local guild sidebar order (persisted visually in session; `C-04`).
    public func reorderGuild(_ guildID: Snowflake, toIndex index: Int) {
        guard let from = guildOrder.firstIndex(of: guildID) else { return }
        guildOrder.remove(at: from)
        let clamped = max(0, min(index, guildOrder.count))
        guildOrder.insert(guildID, at: clamped)
        if !guildFolders.isEmpty {
            // Keep folder ordering aligned with manual sidebar reordering.
            var updated: [GuildFolder] = []
            for folder in guildFolders {
                let remaining = folder.guildIDs.filter { $0 != guildID }
                if !remaining.isEmpty {
                    updated.append(GuildFolder(id: folder.id, guildIDs: remaining, name: folder.name, color: folder.color))
                }
            }
            var targetFolderIndex = updated.count
            var seenGuilds = 0
            for (i, folder) in updated.enumerated() {
                if seenGuilds >= clamped {
                    targetFolderIndex = i
                    break
                }
                seenGuilds += folder.guildIDs.filter { guilds[$0] != nil }.count
            }
            updated.insert(GuildFolder(id: nil, guildIDs: [guildID], name: nil, color: nil), at: targetFolderIndex)
            guildFolders = updated
        }
        onChange?(.guilds)
    }

    /// Updates our own cached user object after global profile edits (`S-02`).
    public func updateCurrentUser(_ updated: User) {
        me = updated
        remember(updated)
        onChange?(.presence(userID: updated.id))
    }

    public func canCreateInvite(in channelID: Snowflake) -> Bool {
        guard let ch = channels[channelID], !ch.isPrivate else { return false }
        return (effectivePermissions(in: channelID) & Permissions.createInstantInvite) != 0
    }

    public func canCreateAnyInvite(in guildID: Snowflake) -> Bool {
        (guildBasePermissions(in: guildID) & Permissions.createInstantInvite) != 0
            || channelList(guildID: guildID).contains { item in
                switch item {
                case .channel(let c), .voiceChannel(let c): return canCreateInvite(in: c.id)
                case .category: return false
                }
            }
    }

    public func memberList(in guildID: Snowflake) -> MemberListState? {
        memberLists[guildID]
    }

    public func userGuildSettings(for guildID: Snowflake) -> UserGuildSettings? {
        guildSettings[guildID]
    }

    public func isGuildMuted(_ guildID: Snowflake) -> Bool {
        guildSettings[guildID]?.isCurrentlyMuted ?? false
    }

    public func isChannelMuted(_ channelID: Snowflake) -> Bool {
        guard let ch = channels[channelID] else { return false }
        let key = ch.guildId ?? Self.directMessagesKey
        if let settings = guildSettings[key] {
            if let ov = settings.channelOverrides.first(where: { $0.channelId == channelID }) {
                if ov.isCurrentlyMuted { return true }
            }
            if let parentID = ch.parentId,
               let parentOv = settings.channelOverrides.first(where: { $0.channelId == parentID }),
               parentOv.isCurrentlyMuted {
                return true
            }
            if settings.isCurrentlyMuted { return true }
        }
        return false
    }

    /// All custom emojis available across the user's guilds (current guild first when `preferredGuildID` is given).
    public func customEmojis(preferring guildID: Snowflake? = nil) -> [(guildName: String, guildID: Snowflake, emojis: [GuildEmoji])] {
        var list = orderedGuilds.filter { !$0.emojis.isEmpty }.map { ($0.name, $0.id, $0.emojis.filter { $0.available != false }) }
        if let guildID, let idx = list.firstIndex(where: { $0.1 == guildID }), idx > 0 {
            let item = list.remove(at: idx)
            list.insert(item, at: 0)
        }
        return list.filter { !$0.2.isEmpty }
    }

    /// Known members cached for a guild (useful for `@` mention autocomplete).
    public func cachedMembers(in guildID: Snowflake) -> [Member] {
        Array((knownMembers[guildID] ?? [:]).values)
    }

    /// All active (non-archived) threads in a guild, grouped by parent channel.
    public func activeThreads(in guildID: Snowflake) -> [Channel] {
        channels.values
            .filter { $0.guildId == guildID && $0.isThread && $0.threadMetadata?.archived != true }
            .sorted { ($0.lastMessageId ?? $0.id).snowflakeValue > ($1.lastMessageId ?? $1.id).snowflakeValue }
    }

    /// Returns the last-read message ID before opening a channel (for the "NEW" unread divider).
    public func lastReadMessageID(in channelID: Snowflake) -> Snowflake? {
        readStates[channelID]?.lastMessageId
    }

    /// True if `channelID` is currently displaying a jumped historical window instead of the live message tail.
    public func isDetachedHistory(_ channelID: Snowflake) -> Bool {
        detachedChannels.contains(channelID)
    }

    /// Replaces the message cache for `channelID` centered around a jump target (`M-11`).
    public func setAroundHistory(_ messages: [Message], for channelID: Snowflake) {
        let sorted = messages.sorted { $0.id.snowflakeValue < $1.id.snowflakeValue }
        for message in sorted {
            remember(message.author)
            message.mentions?.forEach(remember)
            rememberMessageMember(message, in: channelID)
        }
        messageCache[channelID] = sorted
        fullyLoaded.remove(channelID)
        detachedChannels.insert(channelID)
        touch(channelID)
        onChange?(.messages(channelID: channelID))
    }

    /// Replaces the message cache for `channelID` with the latest live page (clearing detached jump state).
    public func replaceHistory(_ newestFirst: [Message], for channelID: Snowflake, requestedLimit: Int) {
        let page = Array(newestFirst.reversed()).sorted { $0.id.snowflakeValue < $1.id.snowflakeValue }
        for message in page {
            remember(message.author)
            message.mentions?.forEach(remember)
            rememberMessageMember(message, in: channelID)
        }
        messageCache[channelID] = page
        detachedChannels.remove(channelID)
        if newestFirst.count < requestedLimit {
            fullyLoaded.insert(channelID)
        } else {
            fullyLoaded.remove(channelID)
        }
        touch(channelID)
        onChange?(.messages(channelID: channelID))
    }

    /// Locally marks a channel unread starting from `messageID`. Returns the preceding cursor ID to ack to Discord.
    @discardableResult
    public func markUnreadLocally(_ channelID: Snowflake, before messageID: Snowflake) -> Snowflake? {
        let raw = messageID.snowflakeValue
        guard raw > 0 else { return nil }
        let prevID = String(raw - 1)
        readStates[channelID] = ReadState(id: channelID, lastMessageId: prevID, mentionCount: 0)
        mentionTotals = nil
        onChange?(.unread(channelID: channelID))
        return prevID
    }

    /// A member's server-specific avatar hash if known.
    public func memberAvatarHash(_ userID: Snowflake, in guildID: Snowflake) -> String? {
        knownMembers[guildID]?[userID]?.avatar
    }

    /// The member's highest non-zero role color (`0xRRGGBB`) in `guildID`, if any.
    public func highestRoleColor(for userID: Snowflake, in guildID: Snowflake) -> Int? {
        guard let guild = guilds[guildID] else { return nil }
        let roleIDs = userID == me?.id ? (myRoles[guildID] ?? knownMembers[guildID]?[userID]?.roles ?? [])
            : (knownMembers[guildID]?[userID]?.roles ?? [])
        guard !roleIDs.isEmpty else { return nil }
        let roleSet = Set(roleIDs)
        return guild.roles
            .filter { roleSet.contains($0.id) && $0.color != 0 }
            .max(by: { $0.position < $1.position })?
            .color
    }

    /// All categories in `guildID` visible to the user (including empty categories when the user can manage channels).
    public func categories(in guildID: Snowflake) -> [Channel] {
        guard let guild = guilds[guildID], let me else { return [] }
        let roles = myRoles[guildID] ?? []
        let base = Permissions.base(in: guild, userID: me.id, memberRoles: roles)
        let roleSet = Set(roles)
        return channels.values
            .filter {
                $0.guildId == guildID && $0.kind == .category
                    && Permissions.canView(channel: $0, guildID: guildID, base: base, userID: me.id, memberRoles: roleSet)
            }
            .sorted { ($0.position ?? 0, $0.id.snowflakeValue) < ($1.position ?? 0, $1.id.snowflakeValue) }
    }

    public func knownDiscordAdminIDs(in guildID: Snowflake) -> [Snowflake] {
        guard let guild = guilds[guildID] else { return [] }
        return Permissions.knownDiscordAdmins(in: guild, members: knownMembers[guildID] ?? [:])
    }

    public func threads(in parentChannelID: Snowflake) -> [Channel] {
        channels.values
            .filter { $0.isThread && $0.parentId == parentChannelID }
            .sorted { ($0.lastMessageId ?? $0.id).snowflakeValue > ($1.lastMessageId ?? $1.id).snowflakeValue }
    }

    /// Evaluates `<@myID>`, `@everyone`, `@here`, and `<@&myRoleID>` locally on decrypted Private Mode text,
    /// honoring channel mutes and server mention-suppression flags.
    public func localDecryptedMentionsMe(text: String, in channelID: Snowflake) -> Bool {
        guard let me, !isChannelMuted(channelID) else { return false }
        if text.contains("<@\(me.id)>") || text.contains("<@!\(me.id)>") { return true }
        let gid = channels[channelID]?.guildId
        let settings = gid.flatMap { guildSettings[$0] }
        if settings?.suppressEveryone != true && (text.contains("@everyone") || text.contains("@here")) {
            return true
        }
        if settings?.suppressRoles != true, let gid {
            for roleID in myRoles[gid] ?? [] {
                if text.contains("<@&\(roleID)>") { return true }
            }
        }
        return false
    }

    /// DMs and group DMs, most recently active first.
    public var privateChannels: [Channel] {
        if let cached = privateChannelCache { return cached }
        let sorted = channels.values
            .filter(\.isPrivate)
            .sorted { ($0.lastMessageId ?? "0").snowflakeValue > ($1.lastMessageId ?? "0").snowflakeValue }
        privateChannelCache = sorted
        return sorted
    }

    /// The text channels we can see in a guild, grouped under their categories in Discord's order.
    public func channelList(guildID: Snowflake) -> [ChannelListItem] {
        if let cached = channelListCache[guildID] { return cached }
        let items = computeChannelList(guildID: guildID)
        channelListCache[guildID] = items
        return items
    }

    private func computeChannelList(guildID: Snowflake) -> [ChannelListItem] {
        guard let guild = guilds[guildID], let me else { return [] }
        let roles = myRoles[guildID] ?? []
        let base = Permissions.base(in: guild, userID: me.id, memberRoles: roles)
        let roleSet = Set(roles)
        let visible = channels.values.filter {
            $0.guildId == guildID
                && Permissions.canView(channel: $0, guildID: guildID, base: base, userID: me.id, memberRoles: roleSet)
        }

        func byPosition(_ a: Channel, _ b: Channel) -> Bool {
            let pa = a.position ?? 0, pb = b.position ?? 0
            return pa != pb ? pa < pb : a.id.snowflakeValue < b.id.snowflakeValue
        }

        // Discord lists text channels above voice channels within each group.
        func byKindThenPosition(_ a: Channel, _ b: Channel) -> Bool {
            a.isVoice != b.isVoice ? !a.isVoice : byPosition(a, b)
        }
        func item(_ channel: Channel) -> ChannelListItem { channel.isVoice ? .voiceChannel(channel) : .channel(channel) }

        let listed = visible.filter { ($0.kind == .text || $0.kind == .announcement || $0.isForumOrMedia) || $0.isVoice }
        var items: [ChannelListItem] = listed.filter { $0.parentId == nil }.sorted(by: byKindThenPosition).map(item)

        let canManage = (base & Permissions.manageChannels) != 0
        let categories = visible.filter { $0.kind == .category }.sorted(by: byPosition)
        for category in categories {
            let children = listed.filter { $0.parentId == category.id }.sorted(by: byKindThenPosition)
            guard !children.isEmpty || canManage else { continue }
            items.append(.category(category))
            items.append(contentsOf: children.map(item))
        }
        return items
    }

    public func isUnread(_ channelID: Snowflake) -> Bool {
        guard !isChannelMuted(channelID) else { return false }
        guard let last = channels[channelID]?.lastMessageId else { return false }
        // With no read state we treat the channel as read, so servers you've never opened don't all light up.
        guard let read = readStates[channelID] else { return false }
        return last.snowflakeValue > (read.lastMessageId ?? "0").snowflakeValue
    }

    public func mentionCount(_ channelID: Snowflake) -> Int {
        readStates[channelID]?.mentionCount ?? 0
    }

    public func guildHasUnread(_ guildID: Snowflake) -> Bool {
        channelList(guildID: guildID).contains {
            if case .channel(let c) = $0 { return isUnread(c.id) }
            return false
        }
    }

    public func guildMentionCount(_ guildID: Snowflake) -> Int {
        computedMentionTotals[guildID] ?? 0
    }

    public var privateMentionCount: Int {
        computedMentionTotals[Self.directMessagesKey] ?? 0
    }

    public var privateUnreadCount: Int {
        privateChannels.filter { isUnread($0.id) }.count
    }

    public var totalMentionCount: Int {
        computedMentionTotals.values.reduce(0, +)
    }

    private var computedMentionTotals: [Snowflake: Int] {
        if let cached = mentionTotals { return cached }
        var totals: [Snowflake: Int] = [:]
        for state in readStates.values {
            guard let count = state.mentionCount, count > 0, let channel = channels[state.id] else { continue }
            totals[channel.isPrivate ? Self.directMessagesKey : channel.guildId ?? Self.directMessagesKey, default: 0] += count
        }
        mentionTotals = totals
        return totals
    }

    /// Active threads belonging to a Forum or Media channel, newest activity first (`C-05`).
    public func forumPosts(in channelID: Snowflake) -> [Channel] {
        channels.values
            .filter { $0.isThread && $0.parentId == channelID }
            .sorted {
                let a = $0.lastMessageId?.snowflakeValue ?? $0.id.snowflakeValue
                let b = $1.lastMessageId?.snowflakeValue ?? $1.id.snowflakeValue
                return a > b
            }
    }

    /// Who is in a voice channel.
    public func voiceStates(in channelID: Snowflake, guildID: Snowflake) -> [VoiceState] {
        (voiceByGuild[guildID] ?? [:]).values.filter { $0.channelId == channelID }
    }

    /// A member's server nickname or display name, if we've seen it.
    public func memberName(_ userID: Snowflake, in guildID: Snowflake) -> String? {
        knownMembers[guildID]?[userID]?.displayName
    }

    /// The account behind a member, for their profile picture.
    public func memberUser(_ userID: Snowflake, in guildID: Snowflake) -> User? {
        knownMembers[guildID]?[userID]?.user ?? user(userID)
    }

    /// Role IDs held by `userID` in `guildID`, if cached.
    public func memberRoles(_ userID: Snowflake, in guildID: Snowflake) -> [Snowflake] {
        knownMembers[guildID]?[userID]?.roles ?? []
    }

    /// Our own voice state in a guild, if we're in one of its voice channels.
    /// Someone's status and activities, if they're online and Discord has told us about them.
    public func presence(of userID: Snowflake) -> Presence? { presences[userID] }

    private func setPresence(_ presence: Presence) {
        presences[presence.userID] = presence.status == .offline ? nil : presence
    }

    public func myVoiceState(in guildID: Snowflake) -> VoiceState? {
        me.flatMap { voiceByGuild[guildID]?[$0.id] }
    }

    /// Our own voice state in a DM or Group DM call (`V-02`).
    public func myDMVoiceState(in channelID: Snowflake) -> VoiceState? {
        me.flatMap { voiceByDMChannel[channelID]?[$0.id] }
    }

    /// All participants currently connected to a DM or Group DM voice call (`V-02`).
    public func dmVoiceStates(in channelID: Snowflake) -> [VoiceState] {
        Array((voiceByDMChannel[channelID] ?? [:]).values)
    }

    /// Cached messages for a channel, oldest first, or nil if we haven't loaded it.
    public func messages(in channelID: Snowflake) -> [Message]? { messageCache[channelID] }

    /// True once we've scrolled back to the very first message.
    public func hasReachedStart(of channelID: Snowflake) -> Bool { fullyLoaded.contains(channelID) }

    public func user(_ id: Snowflake) -> User? {
        if me?.id == id { return me }
        return users[id]
    }

    private func remember(_ user: User) {
        if users.count >= Self.maxRememberedUsers, users[user.id] == nil {
            // Keeps memory flat in a very long session: start over from what's still cached.
            users = [:]
            for list in messageCache.values { list.forEach(rememberPeople) }
            for c in channels.values where c.isPrivate { c.recipients?.forEach { users[$0.id] = $0 } }
        }
        users[user.id] = user
    }

    private func rememberPeople(in message: Message) {
        users[message.author.id] = message.author
        message.mentions?.forEach { users[$0.id] = $0 }
    }

    /// Whether a new message deserves a desktop notification (honoring guild & channel mutes/overrides).
    public func shouldNotify(_ message: Message) -> Bool {
        guard let me, message.author.id != me.id else { return false }
        if isChannelMuted(message.channelId) { return false }
        guard let ch = channels[message.channelId] else { return false }
        if ch.isPrivate { return true }
        let gid = ch.guildId
        let settings = gid.flatMap { guildSettings[$0] }
        let chOverride = settings?.channelOverrides.first(where: { $0.channelId == message.channelId })
        let parentOverride = ch.parentId.flatMap { pid in
            settings?.channelOverrides.first(where: { $0.channelId == pid })
        }
        func explicitLevel(_ raw: Int?) -> Int? {
            guard let raw, raw != 3 else { return nil }
            return raw
        }
        let guildDefault = gid.flatMap { guilds[$0]?.defaultMessageNotifications }
        let level = explicitLevel(chOverride?.messageNotifications)
            ?? explicitLevel(parentOverride?.messageNotifications)
            ?? explicitLevel(settings?.messageNotifications)
            ?? guildDefault
            ?? 1
        if level == 2 { return false } // Nothing
        if level == 0 { return true }  // All messages
        // Only @mentions: also honor suppress_everyone / suppress_roles
        if message.mentionEveryone == true && settings?.suppressEveryone != true { return true }
        if message.mentions?.contains(where: { $0.id == me.id }) == true { return true }
        if settings?.suppressRoles != true, let roleMentions = message.mentionRoles, !roleMentions.isEmpty, let gid {
            let mine = Set(myRoles[gid] ?? [])
            if roleMentions.contains(where: { mine.contains($0) }) { return true }
        }
        return false
    }

    // MARK: - Loading messages

    /// Stores a page fetched over REST. `newestFirst` is the order Discord returns.
    public func addHistory(_ newestFirst: [Message], for channelID: Snowflake, requestedLimit: Int) {
        let page = Array(newestFirst.reversed())
        var existing = messageCache[channelID] ?? []
        let known = Set(existing.map(\.id))
        existing = page.filter { !known.contains($0.id) } + existing
        for message in page {
            remember(message.author)
            message.mentions?.forEach(remember)
            rememberMessageMember(message, in: channelID)
        }
        existing.sort { $0.id.snowflakeValue < $1.id.snowflakeValue }
        messageCache[channelID] = existing
        if newestFirst.count < requestedLimit { fullyLoaded.insert(channelID) }
        touch(channelID)
        onChange?(.messages(channelID: channelID))
    }

    /// Records that the user has read a channel. Returns the message ID to acknowledge, or nil if nothing changed.
    public func markRead(_ channelID: Snowflake) -> Snowflake? {
        guard let last = channels[channelID]?.lastMessageId ?? messageCache[channelID]?.last?.id else { return nil }
        let current = readStates[channelID]
        let wasUnread = (current?.lastMessageId ?? "0").snowflakeValue < last.snowflakeValue || (current?.mentionCount ?? 0) > 0
        guard wasUnread else { return nil }
        readStates[channelID] = ReadState(id: channelID, lastMessageId: last, mentionCount: 0)
        mentionTotals = nil
        onChange?(.unread(channelID: channelID))
        return last
    }

    /// Marks every unread channel in a server (or, with nil, every DM) read. Returns what to acknowledge.
    public func markAllRead(guildID: Snowflake?) -> [(channelID: Snowflake, messageID: Snowflake)] {
        let ids: [Snowflake]
        if let guildID {
            ids = channelList(guildID: guildID).compactMap { if case .channel(let c) = $0 { return c.id }; return nil }
        } else {
            ids = privateChannels.map(\.id)
        }
        return ids.compactMap { id in markRead(id).map { (id, $0) } }
    }

    // MARK: - Gateway events

    public func apply(_ event: GatewayEvent) {
        switch event {
        case .ready(let ready):
            reset()
            me = ready.user
            premiumType = ready.premiumType
            uploadLimit = UploadLimit.bytes(premiumType: ready.premiumType)
            for (index, guild) in ready.guilds.enumerated() {
                let merged = ready.mergedMembers.flatMap { index < $0.count ? $0[index] : nil }
                addGuild(guild, mergedMembers: merged)
            }
            for channel in ready.privateChannels {
                channels[channel.id] = channel
                channel.recipients?.forEach(remember)
            }
            ready.presences.forEach(setPresence)
            for state in ready.readStates { readStates[state.id] = state }
            for s in ready.userGuildSettings {
                guildSettings[s.guildId ?? Self.directMessagesKey] = s
            }
            for rel in ready.relationships {
                relationships[rel.id] = rel
                if let u = rel.user { remember(u) }
            }
            userNotes = ready.notes
            guildFolders = ready.guildFolders
            if !ready.guildFolders.isEmpty {
                let orderedFromFolders = ready.guildFolders.flatMap(\.guildIDs).filter { guilds[$0] != nil }
                let seen = Set(orderedFromFolders)
                let remainder = guildOrder.filter { !seen.contains($0) }
                guildOrder = orderedFromFolders + remainder
            }
            // No change events: the session reports READY itself, and the UI reloads everything once then.

        case .resumed:
            break

        case .guildCreate(let guild):
            addGuild(guild, mergedMembers: nil)
            onChange?(.guilds)
            onChange?(.channels(guildID: guild.id))

        case .guildUpdate(let updated):
            if var existing = guilds[updated.id] {
                existing.name = updated.name.isEmpty ? existing.name : updated.name
                existing.icon = updated.icon
                existing.banner = updated.banner
                existing.description = updated.description
                if let owner = updated.ownerId { existing.ownerId = owner }
                if let v = updated.verificationLevel { existing.verificationLevel = v }
                if let n = updated.defaultMessageNotifications { existing.defaultMessageNotifications = n }
                if let f = updated.explicitContentFilter { existing.explicitContentFilter = f }
                existing.afkChannelId = updated.afkChannelId
                if let t = updated.afkTimeout { existing.afkTimeout = t }
                existing.systemChannelId = updated.systemChannelId
                if let tier = updated.premiumTier { existing.premiumTier = tier }
                if let count = updated.premiumSubscriptionCount { existing.premiumSubscriptionCount = count }
                existing.vanityUrlCode = updated.vanityUrlCode
                if !updated.roles.isEmpty { existing.roles = updated.roles }
                guilds[updated.id] = existing
                channelListCache[updated.id] = nil
                onChange?(.guilds)
                onChange?(.channels(guildID: updated.id))
            }

        case .guildDelete(let id):
            let removedChannelIDs = channels.values.filter { $0.guildId == id }.map(\.id)
            for cid in removedChannelIDs {
                evict(cid)
                readStates[cid] = nil
                channels[cid] = nil
            }
            guilds[id] = nil
            channelListCache[id] = nil
            myRoles[id] = nil
            guildSettings[id] = nil
            voiceByGuild[id] = nil
            knownMembers[id] = nil
            memberLists[id] = nil
            guildOrder.removeAll { $0 == id }
            guildFolders = guildFolders.compactMap { folder in
                let remaining = folder.guildIDs.filter { $0 != id }
                guard !remaining.isEmpty else { return nil }
                return GuildFolder(id: folder.id, guildIDs: remaining, name: folder.name, color: folder.color)
            }
            activeStreams = activeStreams.filter { StreamKey(rawValue: $0.key)?.guildID != id }
            mentionTotals = nil
            onChange?(.guilds)

        case .guildMemberListUpdate(let update):
            var state = memberLists[update.guildId] ?? MemberListState()
            let touched = state.apply(update)
            memberLists[update.guildId] = state
            for entry in touched {
                let member = entry.member
                if let uid = member.resolvedUserId {
                    rememberMember(member, userID: uid, in: update.guildId)
                }
                if let user = member.user { remember(user) }
                if let presence = entry.presence { setPresence(presence) }
            }
            onChange?(.memberList(guildID: update.guildId))

        case .guildEmojisUpdate(let ev):
            if var guild = guilds[ev.guildId] {
                guild.emojis = ev.emojis
                guilds[ev.guildId] = guild
                onChange?(.guilds)
            }

        case .userGuildSettingsUpdate(let s):
            let key = s.guildId ?? Self.directMessagesKey
            guildSettings[key] = s
            if let gid = s.guildId { channelListCache[gid] = nil }
            onChange?(.channels(guildID: s.guildId))
            onChange?(.unread(channelID: key))

        case .channelCreate(let channel), .channelUpdate(let channel):
            var updated = channel
            let existing = channels[channel.id]
            // Updates don't always repeat lastMessageId or DM/Group DM recipients.
            if updated.lastMessageId == nil { updated.lastMessageId = existing?.lastMessageId }
            if updated.recipients == nil { updated.recipients = existing?.recipients }
            channels[channel.id] = updated
            updated.recipients?.forEach(remember)
            if let guildID = updated.guildId { channelListCache[guildID] = nil }
            if updated.isPrivate { privateChannelCache = nil }
            mentionTotals = nil
            onChange?(.channels(guildID: updated.guildId))

        case .channelDelete(let channel):
            channels[channel.id] = nil
            if let guildID = channel.guildId { channelListCache[guildID] = nil }
            if channel.isPrivate { privateChannelCache = nil }
            mentionTotals = nil
            evict(channel.id)
            onChange?(.channels(guildID: channel.guildId))

        case .channelRecipientAdd(let ev):
            remember(ev.user)
            if var ch = channels[ev.channelId] {
                var list = ch.recipients ?? []
                if !list.contains(where: { $0.id == ev.user.id }) { list.append(ev.user) }
                ch.recipients = list
                channels[ev.channelId] = ch
                privateChannelCache = nil
                onChange?(.channels(guildID: nil))
            }
            onChannelRecipientsChanged?(ev.channelId, ev.user.id, true)

        case .channelRecipientRemove(let ev):
            if var ch = channels[ev.channelId] {
                ch.recipients?.removeAll { $0.id == ev.user.id }
                channels[ev.channelId] = ch
                privateChannelCache = nil
                onChange?(.channels(guildID: nil))
            }
            onChannelRecipientsChanged?(ev.channelId, ev.user.id, false)

        case .channelPinsUpdate(let ev):
            onPinsUpdated?(ev.channelId)
            onChange?(.pins(channelID: ev.channelId))

        case .threadCreate(let thread), .threadUpdate(let thread):
            var updated = thread
            if updated.lastMessageId == nil { updated.lastMessageId = channels[thread.id]?.lastMessageId }
            channels[thread.id] = updated
            if let gid = thread.guildId { channelListCache[gid] = nil }
            onChange?(.channels(guildID: thread.guildId))

        case .threadDelete(let deleted):
            channels[deleted.id] = nil
            evict(deleted.id)
            mentionTotals = nil
            if let gid = deleted.guildId { channelListCache[gid] = nil }
            onChange?(.channels(guildID: deleted.guildId))

        case .threadListSync(let sync):
            let incomingIDs = Set(sync.threads.map(\.id))
            let parentFilter = sync.channelIds.map(Set.init)
            let staleIDs = channels.values.compactMap { ch -> Snowflake? in
                guard ch.guildId == sync.guildId, ch.isThread, !incomingIDs.contains(ch.id) else { return nil }
                if let parentFilter {
                    guard let pid = ch.parentId, parentFilter.contains(pid) else { return nil }
                }
                return ch.id
            }
            for id in staleIDs {
                channels[id] = nil
                evict(id)
            }
            for var t in sync.threads {
                t.guildId = sync.guildId
                if t.lastMessageId == nil { t.lastMessageId = channels[t.id]?.lastMessageId }
                channels[t.id] = t
            }
            mentionTotals = nil
            channelListCache[sync.guildId] = nil
            onChange?(.channels(guildID: sync.guildId))

        case .guildMemberUpdate(let ev):
            remember(ev.user)
            rememberMember(
                Member(
                    user: ev.user, userId: ev.user.id, roles: ev.roles, nick: ev.nick, avatar: ev.avatar,
                    premiumSince: ev.premiumSince, communicationDisabledUntil: ev.communicationDisabledUntil
                ),
                userID: ev.user.id,
                in: ev.guildId
            )
            if ev.user.id == me?.id {
                myRoles[ev.guildId] = ev.roles
                channelListCache[ev.guildId] = nil
                onChange?(.channels(guildID: ev.guildId))
            }
            onRolesOrMemberUpdated?(ev.guildId)
            onChange?(.memberList(guildID: ev.guildId))

        case .guildMemberRemove(let ev):
            knownMembers[ev.guildId]?[ev.user.id] = nil
            voiceByGuild[ev.guildId]?[ev.user.id] = nil
            onRolesOrMemberUpdated?(ev.guildId)
            onChange?(.memberList(guildID: ev.guildId))
            onChange?(.voice(guildID: ev.guildId))

        case .guildRoleCreate(let ev), .guildRoleUpdate(let ev):
            if var guild = guilds[ev.guildId] {
                if let idx = guild.roles.firstIndex(where: { $0.id == ev.role.id }) {
                    guild.roles[idx] = ev.role
                } else {
                    guild.roles.append(ev.role)
                }
                guilds[ev.guildId] = guild
                channelListCache[ev.guildId] = nil
                onChange?(.channels(guildID: ev.guildId))
                onRolesOrMemberUpdated?(ev.guildId)
            }

        case .guildRoleDelete(let ev):
            if var guild = guilds[ev.guildId] {
                guild.roles.removeAll { $0.id == ev.roleId }
                guilds[ev.guildId] = guild
                myRoles[ev.guildId]?.removeAll { $0 == ev.roleId }
                if var members = knownMembers[ev.guildId] {
                    for (uid, member) in members where member.roles.contains(ev.roleId) {
                        members[uid] = Member(
                            user: member.user, userId: member.userId,
                            roles: member.roles.filter { $0 != ev.roleId },
                            nick: member.nick, avatar: member.avatar, banner: member.banner,
                            joinedAt: member.joinedAt, premiumSince: member.premiumSince,
                            communicationDisabledUntil: member.communicationDisabledUntil
                        )
                    }
                    knownMembers[ev.guildId] = members
                }
                channelListCache[ev.guildId] = nil
                onChange?(.channels(guildID: ev.guildId))
                onRolesOrMemberUpdated?(ev.guildId)
            }

        case .messageCreate(let message):
            handleNewMessage(message)

        case .messageUpdate(let update):
            guard let i = messageCache[update.channelId]?.firstIndex(where: { $0.id == update.id }) else { return }
            if let content = update.content { messageCache[update.channelId]?[i].content = content }
            if let edited = update.editedTimestamp { messageCache[update.channelId]?[i].editedTimestamp = edited }
            if let pinned = update.pinned { messageCache[update.channelId]?[i].pinned = pinned }
            if let attachments = update.attachments { messageCache[update.channelId]?[i].attachments = attachments }
            if let embeds = update.embeds { messageCache[update.channelId]?[i].embeds = embeds }
            if let poll = update.poll { messageCache[update.channelId]?[i].poll = poll }
            messageCache[update.channelId]?[i].revision += 1
            onChange?(.messages(channelID: update.channelId))

        case .messageReactionAdd(let ev):
            guard let i = messageCache[ev.channelId]?.firstIndex(where: { $0.id == ev.messageId }) else { return }
            let isMe = ev.userId == me?.id
            if let r = messageCache[ev.channelId]?[i].reactions.firstIndex(where: { $0.emoji.key == ev.emoji.key }) {
                messageCache[ev.channelId]?[i].reactions[r].count += 1
                if isMe { messageCache[ev.channelId]?[i].reactions[r].me = true }
            } else {
                messageCache[ev.channelId]?[i].reactions.append(Reaction(count: 1, me: isMe, emoji: ev.emoji))
            }
            messageCache[ev.channelId]?[i].revision += 1
            onChange?(.messages(channelID: ev.channelId))

        case .messageReactionRemove(let ev):
            guard let i = messageCache[ev.channelId]?.firstIndex(where: { $0.id == ev.messageId }),
                  let r = messageCache[ev.channelId]?[i].reactions.firstIndex(where: { $0.emoji.key == ev.emoji.key }) else { return }
            let isMe = ev.userId == me?.id
            let nextCount = (messageCache[ev.channelId]?[i].reactions[r].count ?? 1) - 1
            if nextCount <= 0 {
                messageCache[ev.channelId]?[i].reactions.remove(at: r)
            } else {
                messageCache[ev.channelId]?[i].reactions[r].count = nextCount
                if isMe { messageCache[ev.channelId]?[i].reactions[r].me = false }
            }
            messageCache[ev.channelId]?[i].revision += 1
            onChange?(.messages(channelID: ev.channelId))

        case .messageReactionRemoveAll(let ev):
            guard let i = messageCache[ev.channelId]?.firstIndex(where: { $0.id == ev.messageId }) else { return }
            messageCache[ev.channelId]?[i].reactions.removeAll()
            messageCache[ev.channelId]?[i].revision += 1
            onChange?(.messages(channelID: ev.channelId))

        case .messageReactionRemoveEmoji(let ev):
            guard let i = messageCache[ev.channelId]?.firstIndex(where: { $0.id == ev.messageId }) else { return }
            messageCache[ev.channelId]?[i].reactions.removeAll { $0.emoji.key == ev.emoji.key }
            messageCache[ev.channelId]?[i].revision += 1
            onChange?(.messages(channelID: ev.channelId))

        case .messagePollVoteAdd(let ev):
            guard let i = messageCache[ev.channelId]?.firstIndex(where: { $0.id == ev.messageId }),
                  var poll = messageCache[ev.channelId]?[i].poll else { return }
            var results = poll.results ?? Poll.Results(isFinalized: false, answerCounts: [])
            let isMe = ev.userId == me?.id
            if let idx = results.answerCounts.firstIndex(where: { $0.id == ev.answerId }) {
                results.answerCounts[idx].count += 1
                if isMe { results.answerCounts[idx].meVoted = true }
            } else {
                results.answerCounts.append(Poll.AnswerCount(id: ev.answerId, count: 1, meVoted: isMe))
            }
            poll.results = results
            messageCache[ev.channelId]?[i].poll = poll
            messageCache[ev.channelId]?[i].revision += 1
            onChange?(.messages(channelID: ev.channelId))

        case .messagePollVoteRemove(let ev):
            guard let i = messageCache[ev.channelId]?.firstIndex(where: { $0.id == ev.messageId }),
                  var poll = messageCache[ev.channelId]?[i].poll,
                  var results = poll.results else { return }
            let isMe = ev.userId == me?.id
            if let idx = results.answerCounts.firstIndex(where: { $0.id == ev.answerId }) {
                results.answerCounts[idx].count = max(0, results.answerCounts[idx].count - 1)
                if isMe { results.answerCounts[idx].meVoted = false }
            }
            poll.results = results
            messageCache[ev.channelId]?[i].poll = poll
            messageCache[ev.channelId]?[i].revision += 1
            onChange?(.messages(channelID: ev.channelId))

        case .messageDelete(let deleted):
            onMessagesDeleted?(deleted.channelId, [deleted.id])
            guard messageCache[deleted.channelId] != nil else { return }
            messageCache[deleted.channelId]?.removeAll { $0.id == deleted.id }
            onChange?(.messages(channelID: deleted.channelId))

        case .messageDeleteBulk(let deleted):
            onMessagesDeleted?(deleted.channelId, deleted.ids)
            guard messageCache[deleted.channelId] != nil else { return }
            let removed = Set(deleted.ids)
            messageCache[deleted.channelId]?.removeAll { removed.contains($0.id) }
            onChange?(.messages(channelID: deleted.channelId))

        case .channelUnreadUpdate(let update):
            var changed: Snowflake?
            for entry in update.channelUnreadUpdates {
                guard var channel = channels[entry.id], let last = entry.lastMessageId,
                      last.snowflakeValue > (channel.lastMessageId ?? "0").snowflakeValue else { continue }
                channel.lastMessageId = last
                channels[entry.id] = channel
                if channel.isPrivate { privateChannelCache = nil }
                changed = entry.id
            }
            if let changed { onChange?(.unread(channelID: changed)) }

        case .typingStart, .voiceServerUpdate:
            break

        case .presenceUpdate(let presence):
            // Our own presence is never sent; everything else updates the table.
            guard presences[presence.userID] != presence || presence.status == .offline else { return }
            setPresence(presence)
            onChange?(.presence(userID: presence.userID))

        case .voiceStateUpdate(let state):
            if let guildID = state.guildId {
                voiceByGuild[guildID, default: [:]][state.userId] = state.channelId == nil ? nil : state
                if let member = state.member, let user = member.user {
                    rememberMember(member, userID: state.userId, in: guildID)
                    remember(user)
                }
                onChange?(.voice(guildID: guildID))
            } else {
                var touchedChannels = Set<Snowflake>()
                for (cid, var occupants) in voiceByDMChannel where occupants[state.userId] != nil && cid != state.channelId {
                    occupants[state.userId] = nil
                    voiceByDMChannel[cid] = occupants.isEmpty ? nil : occupants
                    touchedChannels.insert(cid)
                }
                if let cid = state.channelId {
                    voiceByDMChannel[cid, default: [:]][state.userId] = state
                    touchedChannels.insert(cid)
                }
                for cid in touchedChannels {
                    onChange?(.dmCall(channelID: cid))
                }
            }

        case .guildMembersChunk(let chunk):
            for member in chunk.members {
                guard let userID = member.resolvedUserId, member.user != nil else { continue }
                rememberMember(member, userID: userID, in: chunk.guildId)
                if let user = member.user { remember(user) }
            }
            for presence in chunk.presences {
                guard presences[presence.userID] != presence || presence.status == .offline else { continue }
                setPresence(presence)
                onChange?(.presence(userID: presence.userID))
            }
            // Names are only shown under voice channels for now.
            onChange?(.voice(guildID: chunk.guildId))

        case .messageAck(let ack):
            // Read or marked unread on this or another device.
            readStates[ack.channelId] = ReadState(id: ack.channelId, lastMessageId: ack.messageId,
                                                  mentionCount: ack.mentionCount ?? 0)
            mentionTotals = nil
            onChange?(.unread(channelID: ack.channelId))

        case .relationshipAdd(let rel), .relationshipUpdate(let rel):
            relationships[rel.id] = rel
            if let u = rel.user { remember(u) }
            onChange?(.relationships)

        case .relationshipRemove(let ev):
            relationships.removeValue(forKey: ev.id)
            onChange?(.relationships)

        case .userNoteUpdate(let ev):
            let note = ev.note ?? ""
            userNotes[ev.id] = note.isEmpty ? nil : note
            onChange?(.note(userID: ev.id))

        case .callCreate(let call):
            activeDMCalls[call.channelId] = call
            if let states = call.voiceStates {
                var map: [Snowflake: VoiceState] = [:]
                for vs in states where vs.channelId != nil { map[vs.userId] = vs }
                voiceByDMChannel[call.channelId] = map
            }
            onChange?(.dmCall(channelID: call.channelId))

        case .callUpdate(let call):
            if var existing = activeDMCalls[call.channelId] {
                if let msg = call.messageId { existing.messageId = msg }
                if let reg = call.region { existing.region = reg }
                if let ring = call.ringing { existing.ringing = ring }
                if let states = call.voiceStates {
                    existing.voiceStates = states
                    var map: [Snowflake: VoiceState] = [:]
                    for vs in states where vs.channelId != nil { map[vs.userId] = vs }
                    voiceByDMChannel[call.channelId] = map
                }
                activeDMCalls[call.channelId] = existing
            } else {
                activeDMCalls[call.channelId] = call
            }
            onChange?(.dmCall(channelID: call.channelId))

        case .callDelete(let ev):
            activeDMCalls.removeValue(forKey: ev.channelId)
            voiceByDMChannel.removeValue(forKey: ev.channelId)
            onChange?(.dmCall(channelID: ev.channelId))

        case .guildBanAdd(let ev):
            knownMembers[ev.guildId]?[ev.user.id] = nil
            onChange?(.memberList(guildID: ev.guildId))

        case .guildBanRemove:
            break

        case .streamCreate(let ev):
            activeStreams[ev.streamKey] = ActiveStream(
                streamKey: ev.streamKey, rtcServerID: ev.rtcServerId, region: ev.region,
                viewerIDs: ev.viewerIds ?? [], paused: ev.paused ?? false
            )
            onChange?(.streams(guildID: StreamKey(rawValue: ev.streamKey)?.guildID))

        case .streamUpdate(let ev):
            if var cur = activeStreams[ev.streamKey] {
                if let viewers = ev.viewerIds { cur.viewerIDs = viewers }
                if let paused = ev.paused { cur.paused = paused }
                activeStreams[ev.streamKey] = cur
                onChange?(.streams(guildID: StreamKey(rawValue: ev.streamKey)?.guildID))
            }

        case .streamServerUpdate:
            break

        case .streamDelete(let ev):
            activeStreams.removeValue(forKey: ev.streamKey)
            onChange?(.streams(guildID: StreamKey(rawValue: ev.streamKey)?.guildID))
        }
    }

    // MARK: - Internals

    private func reset() {
        me = nil
        guilds = [:]
        guildOrder = []
        channels = [:]
        myRoles = [:]
        readStates = [:]
        messageCache = [:]
        voiceByGuild = [:]
        voiceByDMChannel = [:]
        knownMembers = [:]
        memberLists = [:]
        guildSettings = [:]
        relationships = [:]
        userNotes = [:]
        activeDMCalls = [:]
        guildFolders = []
        activeStreams = [:]
        presences = [:]
        users = [:]
        cacheOrder = []
        fullyLoaded = []
        detachedChannels = []
        channelListCache = [:]
        privateChannelCache = nil
        mentionTotals = nil
    }

    private func addGuild(_ guild: Guild, mergedMembers: [Member]?) {
        guard !guild.unavailable else { return }
        channelListCache[guild.id] = nil
        mentionTotals = nil
        if guilds[guild.id] == nil { guildOrder.append(guild.id) }
        guild.presences.forEach(setPresence)
        var stored = guild
        stored.presences = []
        guilds[guild.id] = stored
        for channel in guild.channels {
            var c = channel
            c.guildId = guild.id
            channels[c.id] = c
        }
        for thread in guild.threads {
            var t = thread
            t.guildId = guild.id
            channels[t.id] = t
        }
        voiceByGuild[guild.id] = Dictionary(guild.voiceStates.filter { $0.channelId != nil }.map { ($0.userId, $0) },
                                           uniquingKeysWith: { _, latest in latest })
        for member in guild.members {
            guard let uid = member.resolvedUserId else { continue }
            knownMembers[guild.id, default: [:]][uid] = member
            if let user = member.user { remember(user) }
        }
        let selfMember = (mergedMembers ?? []).first { $0.resolvedUserId == me?.id }
            ?? guild.members.first { $0.resolvedUserId == me?.id }
        if let selfMember {
            myRoles[guild.id] = selfMember.roles
            if let uid = selfMember.resolvedUserId {
                knownMembers[guild.id, default: [:]][uid] = selfMember
            }
        }
    }

    public func mentionsMe(_ message: Message) -> Bool {
        guard let me else { return false }
        if message.mentionEveryone == true { return true }
        if message.mentions?.contains(where: { $0.id == me.id }) == true { return true }
        if let roleMentions = message.mentionRoles, !roleMentions.isEmpty,
           let gid = channels[message.channelId]?.guildId {
            let mine = Set(myRoles[gid] ?? [])
            if roleMentions.contains(where: { mine.contains($0) }) { return true }
        }
        return false
    }

    private func handleNewMessage(_ message: Message) {
        let id = message.channelId
        remember(message.author)
        message.mentions?.forEach(remember)
        rememberMessageMember(message, in: id)
        if var channel = channels[id] {
            channel.lastMessageId = message.id
            channels[id] = channel
            if channel.isPrivate { privateChannelCache = nil }
        }

        onRawMessage?(message)

        if !detachedChannels.contains(id), messageCache[id]?.contains(where: { $0.id == message.id }) == false {
            messageCache[id]?.append(message)
            if let count = messageCache[id]?.count, count > maxMessagesPerChannel {
                messageCache[id]?.removeFirst(count - maxMessagesPerChannel)
                fullyLoaded.remove(id)
            }
            onChange?(.messages(channelID: id))
        }

        if message.author.id == me?.id {
            // Our own messages are read by definition.
            readStates[id] = ReadState(id: id, lastMessageId: message.id, mentionCount: 0)
            mentionTotals = nil
        } else if id != focusedChannelID {
            let isAutomaticHandshake: Bool
            if channels[id]?.kind == .dm, channels[id]?.recipients?.count == 1,
               case .handshake(let hs) = PrivateMessaging.kind(of: message.content), !hs.wantsReply {
                isAutomaticHandshake = true
            } else {
                isAutomaticHandshake = false
            }
            if !isAutomaticHandshake {
                var state = readStates[id] ?? ReadState(id: id, lastMessageId: nil, mentionCount: 0)
                if mentionsMe(message) || channels[id]?.isPrivate == true {
                    state.mentionCount = (state.mentionCount ?? 0) + 1
                }
                readStates[id] = state
                mentionTotals = nil
            }
        }
        onChange?(.unread(channelID: id))
    }

    private func touch(_ channelID: Snowflake) {
        cacheOrder.removeAll { $0 == channelID }
        cacheOrder.append(channelID)
        while cacheOrder.count > maxCachedChannels {
            guard let victim = cacheOrder.first(where: { $0 != focusedChannelID }) else { break }
            evict(victim)
        }
    }

    private func rememberMessageMember(_ message: Message, in channelID: Snowflake) {
        guard let member = message.member, let gid = channels[channelID]?.guildId else { return }
        let resolved = Member(user: member.user ?? message.author, userId: message.author.id,
                              roles: member.roles, nick: member.nick, avatar: member.avatar,
                              banner: member.banner, joinedAt: member.joinedAt,
                              premiumSince: member.premiumSince,
                              communicationDisabledUntil: member.communicationDisabledUntil)
        rememberMember(resolved, userID: message.author.id, in: gid)
    }

    private func rememberMember(_ member: Member, userID: Snowflake, in guildID: Snowflake) {
        var table = knownMembers[guildID] ?? [:]
        if table.count >= Self.maxKnownMembersPerGuild, table[userID] == nil {
            var keep = Set<Snowflake>()
            if let myID = me?.id { keep.insert(myID) }
            if let voice = voiceByGuild[guildID] { keep.formUnion(voice.keys) }
            if let list = memberLists[guildID] {
                for row in list.loadedRows {
                    if case .member(let entry) = row, let uid = entry.member.resolvedUserId {
                        keep.insert(uid)
                    }
                }
            }
            table = table.filter { keep.contains($0.key) }
        }
        table[userID] = member
        knownMembers[guildID] = table
    }

    private func evict(_ channelID: Snowflake) {
        cacheOrder.removeAll { $0 == channelID }
        messageCache[channelID] = nil
        fullyLoaded.remove(channelID)
        detachedChannels.remove(channelID)
    }
}

extension Store {
    /// Names for the mentions in a message: the people it mentions (Discord sends them with it), anyone else we
    /// know, the server's roles and its channels. Server nicknames win, as in the official client.
    public func resolver(for message: Message) -> Markdown.Resolver {
        let mentioned = Dictionary((message.mentions ?? []).map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
        let guildID = channel(message.channelId)?.guildId
        return Markdown.Resolver(
            user: { [weak self] id in
                guard let self else { return mentioned[id] }
                return guildID.flatMap { self.memberName(id, in: $0) } ?? mentioned[id] ?? self.user(id)?.displayName
            },
            channel: { [weak self] id in self?.channel(id)?.displayName },
            role: { [weak self] id in guildID.flatMap { self?.guilds[$0]?.roles.first { $0.id == id }?.name } }
        )
    }
}
