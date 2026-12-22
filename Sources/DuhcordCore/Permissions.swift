import Foundation

/// Discord channel and guild permission bitmasks and evaluation.
/// Note: For Private Mode (spec/PRIVATE-CHANNELS.md), Discord `Administrator` gates UI eligibility only;
/// cryptographic authority is enforced by `DuhcordPolicy.admin_keys` inside `DuhcordCrypto.xpc`.
public enum Permissions {
    public static let administrator: UInt64 = 1 << 3
    public static let manageChannels: UInt64 = 1 << 4
    public static let viewChannel: UInt64 = 1 << 10
    public static let sendMessages: UInt64 = 1 << 11
    public static let manageMessages: UInt64 = 1 << 13
    public static let attachFiles: UInt64 = 1 << 15
    public static let readMessageHistory: UInt64 = 1 << 16
    public static let manageRoles: UInt64 = 1 << 28
    public static let manageThreads: UInt64 = 1 << 34
    public static let createPublicThreads: UInt64 = 1 << 35
    public static let createPrivateThreads: UInt64 = 1 << 36
    public static let sendMessagesInThreads: UInt64 = 1 << 38

    /// Computes effective permissions for `userID` in `channel` inside `guild`.
    public static func effective(channel: Channel, guild: Guild, userID: Snowflake, memberRoles: [Snowflake]) -> UInt64 {
        let b = base(in: guild, userID: userID, memberRoles: memberRoles)
        return effective(channel: channel, guildID: guild.id, base: b, userID: userID, memberRoles: Set(memberRoles))
    }

    /// Computes effective permissions applying `channel`'s overwrites on top of guild-wide `base`.
    public static func effective(channel: Channel, guildID: Snowflake, base: UInt64, userID: Snowflake,
                                 memberRoles: Set<Snowflake>) -> UInt64 {
        if base & administrator != 0 { return .max }

        var perms = base
        let overwrites = channel.permissionOverwrites ?? []

        if let everyone = overwrites.first(where: { $0.id == guildID }) {
            perms &= ~(UInt64(everyone.deny) ?? 0)
            perms |= UInt64(everyone.allow) ?? 0
        }

        var roleAllow: UInt64 = 0
        var roleDeny: UInt64 = 0
        for ow in overwrites where ow.type == 0 && memberRoles.contains(ow.id) {
            roleAllow |= UInt64(ow.allow) ?? 0
            roleDeny |= UInt64(ow.deny) ?? 0
        }
        perms &= ~roleDeny
        perms |= roleAllow

        if let member = overwrites.first(where: { $0.type == 1 && $0.id == userID }) {
            perms &= ~(UInt64(member.deny) ?? 0)
            perms |= UInt64(member.allow) ?? 0
        }

        return perms
    }

    /// Computes whether `userID` can view `channel` in `guild`, given the roles they hold.
    public static func canView(channel: Channel, guild: Guild, userID: Snowflake, memberRoles: [Snowflake]) -> Bool {
        canView(channel: channel, guildID: guild.id, base: base(in: guild, userID: userID, memberRoles: memberRoles),
                userID: userID, memberRoles: Set(memberRoles))
    }

    /// The guild-wide permissions from @everyone and the user's roles; everything for the owner.
    public static func base(in guild: Guild, userID: Snowflake, memberRoles: [Snowflake]) -> UInt64 {
        if guild.ownerId == userID { return .max }
        let rolesByID = Dictionary(guild.roles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // The @everyone role shares the guild's ID.
        var base = UInt64(rolesByID[guild.id]?.permissions ?? "0") ?? 0
        for roleID in memberRoles {
            base |= UInt64(rolesByID[roleID]?.permissions ?? "0") ?? 0
        }
        return base
    }

    /// Applies `channel`'s overwrites to a guild-wide `base` from `base(in:userID:memberRoles:)`.
    public static func canView(channel: Channel, guildID: Snowflake, base: UInt64, userID: Snowflake,
                               memberRoles: Set<Snowflake>) -> Bool {
        effective(channel: channel, guildID: guildID, base: base, userID: userID, memberRoles: memberRoles)
            & viewChannel != 0
    }

    /// True if `userID` is the Discord Server Owner or holds a role with `ADMINISTRATOR`.
    public static func isAdministrator(in guild: Guild, userID: Snowflake, memberRoles: [Snowflake]) -> Bool {
        base(in: guild, userID: userID, memberRoles: memberRoles) & administrator != 0
    }

    /// True strictly if `userID` is the Discord Server Owner (required for Tier 4 Private Server bootstrap).
    public static func isServerOwner(in guild: Guild, userID: Snowflake) -> Bool {
        guild.ownerId == userID
    }

    /// Returns `true` when `@everyone` cannot view `channel` (e.g. `#mods-only`, `#staff`).
    /// In Tier 4 Private Servers, role-restricted channels MUST use an isolated Tier 3 MLS group
    /// rather than the Guild Root exporter key so regular server members cannot decrypt them.
    public static func isRoleRestricted(channel: Channel, guild: Guild) -> Bool {
        if channel.kind == .privateThread { return true }
        let everyoneRolePerms = UInt64(guild.roles.first(where: { $0.id == guild.id })?.permissions ?? "0") ?? 0
        var effectiveEveryone = everyoneRolePerms
        if let ow = (channel.permissionOverwrites ?? []).first(where: { $0.id == guild.id }) {
            effectiveEveryone &= ~(UInt64(ow.deny) ?? 0)
            effectiveEveryone |= UInt64(ow.allow) ?? 0
        }
        return (effectiveEveryone & viewChannel) == 0
    }

    /// Returns known user IDs in `guild` whom Discord reports as having `ADMINISTRATOR` (or being owner).
    public static func knownDiscordAdmins(in guild: Guild, members: [Snowflake: Member]) -> [Snowflake] {
        var result = Set<Snowflake>()
        if let owner = guild.ownerId { result.insert(owner) }
        let adminRoleIDs = Set(guild.roles.compactMap { role -> Snowflake? in
            let bits = UInt64(role.permissions) ?? 0
            return (bits & administrator) != 0 ? role.id : nil
        })
        for (uid, member) in members {
            if member.roles.contains(where: { adminRoleIDs.contains($0) }) {
                result.insert(uid)
            }
        }
        return Array(result)
    }
}
