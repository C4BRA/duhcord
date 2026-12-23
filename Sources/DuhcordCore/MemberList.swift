import Foundation

/// Discord's Gateway `GUILD_MEMBER_LIST_UPDATE` event (returned in response to Opcode 37
/// `GUILD_SUBSCRIPTIONS_BULK` channel range subscriptions).
public struct GuildMemberListUpdate: Decodable, Sendable {
    public struct Group: Decodable, Hashable, Sendable {
        public let id: String
        public let count: Int
    }

    public struct Entry: Decodable, Hashable, Sendable {
        public let member: Member
        public let presence: Presence?

        private enum CodingKeys: String, CodingKey {
            case user, userId, roles, nick, avatar, banner, joinedAt, premiumSince, communicationDisabledUntil, presence
        }

        public init(member: Member, presence: Presence?) {
            self.member = member
            self.presence = presence
        }

        public init(from decoder: Decoder) throws {
            let member = try Member(from: decoder)
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let rawPresence = try? c.decodeIfPresent(RawPresence.self, forKey: .presence)
            self.member = member
            self.presence = rawPresence?.presence
        }
    }

    public enum Item: Decodable, Hashable, Sendable {
        case group(Group)
        case member(Entry)

        private enum CodingKeys: String, CodingKey { case group, member }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if let g = try? c.decodeIfPresent(Group.self, forKey: .group) {
                self = .group(g)
            } else if let m = try? c.decodeIfPresent(Entry.self, forKey: .member) {
                self = .member(m)
            } else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown member list item"))
            }
        }
    }

    public struct Operation: Decodable, Sendable {
        public let op: String
        public let range: [Int]?
        public let index: Int?
        public let items: [Item]?
        public let item: Item?

        private enum CodingKeys: String, CodingKey { case op, range, index, items, item }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            op = try c.decode(String.self, forKey: .op)
            range = try? c.decodeIfPresent([Int].self, forKey: .range)
            index = try? c.decodeIfPresent(Int.self, forKey: .index)
            items = (try? c.decodeIfPresent(LossyArray<Item>.self, forKey: .items))?.elements
            item = try? c.decodeIfPresent(Item.self, forKey: .item)
        }
    }

    public let guildId: Snowflake
    public let id: String
    public let onlineCount: Int?
    public let memberCount: Int?
    public let groups: [Group]
    public let ops: [Operation]

    private enum CodingKeys: String, CodingKey {
        case guildId, id, onlineCount, memberCount, groups, ops
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guildId = try c.decode(Snowflake.self, forKey: .guildId)
        id = (try? c.decode(String.self, forKey: .id)) ?? "everyone"
        onlineCount = try? c.decodeIfPresent(Int.self, forKey: .onlineCount)
        memberCount = try? c.decodeIfPresent(Int.self, forKey: .memberCount)
        groups = (try? c.decodeIfPresent(LossyArray<Group>.self, forKey: .groups))?.elements ?? []
        ops = (try? c.decodeIfPresent(LossyArray<Operation>.self, forKey: .ops))?.elements ?? []
    }
}

/// Maintains the virtualized role-grouped member list for one guild list ID from Gateway
/// `GUILD_MEMBER_LIST_UPDATE` `SYNC`, `INSERT`, `UPDATE`, `DELETE`, and `INVALIDATE` ops.
public struct MemberListState: Equatable, Sendable {
    public enum Row: Equatable, Sendable {
        case group(id: String, count: Int)
        case member(GuildMemberListUpdate.Entry)
    }

    public private(set) var listID: String = "everyone"
    public private(set) var onlineCount: Int = 0
    public private(set) var memberCount: Int = 0
    public private(set) var groups: [GuildMemberListUpdate.Group] = []
    /// Sparse array indexed by Discord's list index (`nil` = not yet fetched in range).
    private var slots: [Row?] = []

    public init() {}

    public var totalRowCount: Int {
        let groupSum = groups.reduce(0) { $0 + 1 + $1.count }
        return max(groupSum, slots.count)
    }

    /// Contiguous loaded rows in display order (skips unloaded tail gaps cleanly).
    public var loadedRows: [Row] {
        slots.compactMap { $0 }
    }

    public func row(at index: Int) -> Row? {
        guard index >= 0, index < slots.count else { return nil }
        return slots[index]
    }

    /// Applies one `GUILD_MEMBER_LIST_UPDATE` and returns all member entries touched (for caching in `Store`).
    @discardableResult
    public mutating func apply(_ update: GuildMemberListUpdate) -> [GuildMemberListUpdate.Entry] {
        if listID != update.id {
            listID = update.id
            slots = []
        }
        if let online = update.onlineCount { onlineCount = online }
        if let total = update.memberCount { memberCount = total }
        if !update.groups.isEmpty { groups = update.groups }

        var touched: [GuildMemberListUpdate.Entry] = []

        func convert(_ item: GuildMemberListUpdate.Item) -> Row {
            switch item {
            case .group(let g):
                return .group(id: g.id, count: g.count)
            case .member(let e):
                touched.append(e)
                return .member(e)
            }
        }

        for op in update.ops {
            switch op.op {
            case "SYNC":
                guard let range = op.range, range.count == 2 else { continue }
                let start = max(0, range[0])
                let items = (op.items ?? []).map(convert)
                let endExclusive = start + items.count
                if slots.count < endExclusive {
                    slots.append(contentsOf: Array(repeating: nil, count: endExclusive - slots.count))
                }
                for (offset, row) in items.enumerated() {
                    slots[start + offset] = row
                }
                // Trim tail beyond the end of the synced range if Discord returned fewer items than the requested window.
                let rangeEnd = max(start, range[1])
                let windowSize = rangeEnd - start + 1
                if items.count < windowSize, endExclusive < slots.count {
                    slots.removeSubrange(endExclusive..<slots.count)
                }

            case "INSERT":
                guard let idx = op.index, idx >= 0, let item = op.item else { continue }
                let row = convert(item)
                if idx > slots.count {
                    slots.append(contentsOf: Array(repeating: nil, count: idx - slots.count))
                }
                slots.insert(row, at: idx)

            case "UPDATE":
                guard let idx = op.index, idx >= 0, let item = op.item else { continue }
                let row = convert(item)
                if idx >= slots.count {
                    slots.append(contentsOf: Array(repeating: nil, count: idx - slots.count + 1))
                }
                slots[idx] = row

            case "DELETE":
                guard let idx = op.index, idx >= 0, idx < slots.count else { continue }
                slots.remove(at: idx)

            case "INVALIDATE":
                guard let range = op.range, range.count == 2 else { continue }
                let start = max(0, range[0])
                let end = min(slots.count - 1, range[1])
                if start <= end {
                    for i in start...end { slots[i] = nil }
                }

            default:
                break
            }
        }

        // Trim trailing nils
        while slots.last == Optional<Row>.none && !slots.isEmpty {
            slots.removeLast()
        }
        return touched
    }
}
