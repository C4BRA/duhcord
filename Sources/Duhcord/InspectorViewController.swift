import AppKit
import DuhcordCore

/// Unified native macOS trailing inspector (`UI-4` + `M-08`):
/// Hosts the collapsible live role-grouped Members List (server Op 37 + Group DM recipients),
/// Pinned Messages panel, and Private Security (MLS + PQ) panel cleanly in one trailing split item.
@MainActor
final class InspectorViewController: NSViewController {
    enum Mode: String {
        case members
        case pins
        case threads
        case search
        case privateSecurity

        var title: String {
            switch self {
            case .members: return "Members"
            case .pins: return "Pinned Messages"
            case .threads: return "Threads"
            case .search: return "Search"
            case .privateSecurity: return "Private Security"
            }
        }
    }

    var onShowProfile: ((_ userID: Snowflake, _ guildID: Snowflake?, _ rect: NSRect, _ view: NSView) -> Void)?
    var onMessageUser: ((Snowflake) -> Void)?
    var onMentionUser: ((Snowflake) -> Void)?
    var onJumpToMessage: ((Snowflake) -> Void)?
    var onOpenChannel: ((Snowflake) -> Void)?
    var onJumpToSearchResult: ((_ channelID: Snowflake, _ messageID: Snowflake) -> Void)?
    var onAddGroupDMRecipient: ((Snowflake) -> Void)?
    var onRemoveGroupDMRecipient: ((_ channelID: Snowflake, _ userID: Snowflake) -> Void)?

    private let session: DiscordSession
    private let privateV4: PrivateV4Controller
    private let uploadManager: UploadManager

    private let titleLabel = NSTextField(labelWithString: "Members")
    private let countLabel = NSTextField(labelWithString: "")
    private let contentContainer = NSView()
    private let membersVC: MembersListViewController
    private let pinsVC: PinsViewController
    private let threadsVC: ThreadsInspectorViewController
    private let searchVC: SearchResultsViewController
    private var governanceVC: PrivateGovernanceViewController?
    private var activeChild: NSViewController?

    private(set) var mode: Mode = Mode(rawValue: Settings.inspectorMode) ?? .members
    private var channelID: Snowflake?
    private var isVisible = false

    init(session: DiscordSession, privateV4: PrivateV4Controller, uploadManager: UploadManager) {
        self.session = session
        self.privateV4 = privateV4
        self.uploadManager = uploadManager
        self.membersVC = MembersListViewController(session: session)
        self.pinsVC = PinsViewController(session: session)
        self.threadsVC = ThreadsInspectorViewController(session: session)
        self.searchVC = SearchResultsViewController(session: session)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = NSVisualEffectView()
        root.material = .sidebar
        root.blendingMode = .behindWindow

        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor
        countLabel.font = Theme.captionFont
        countLabel.textColor = .secondaryLabelColor

        let divider = NSBox()
        divider.boxType = .separator

        [titleLabel, countLabel, divider, contentContainer].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }
        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 10),
            titleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            countLabel.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            countLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            countLabel.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 6),

            divider.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 8),
            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            contentContainer.topAnchor.constraint(equalTo: divider.bottomAnchor),
            contentContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        membersVC.onShowProfile = { [weak self] uid, gid, rect, view in self?.onShowProfile?(uid, gid, rect, view) }
        membersVC.onMessageUser = { [weak self] uid in self?.onMessageUser?(uid) }
        membersVC.onMentionUser = { [weak self] uid in self?.onMentionUser?(uid) }
        membersVC.onAddGroupDMRecipient = { [weak self] cid in self?.onAddGroupDMRecipient?(cid) }
        membersVC.onRemoveGroupDMRecipient = { [weak self] cid, uid in self?.onRemoveGroupDMRecipient?(cid, uid) }
        membersVC.onCountChanged = { [weak self] text in
            guard let self, self.mode == .members else { return }
            self.countLabel.stringValue = text
        }

        pinsVC.onJumpToMessage = { [weak self] id in self?.onJumpToMessage?(id) }
        pinsVC.onCountChanged = { [weak self] text in
            guard let self, self.mode == .pins else { return }
            self.countLabel.stringValue = text
        }

        threadsVC.onOpenThread = { [weak self] tid in self?.onOpenChannel?(tid) }
        threadsVC.onCountChanged = { [weak self] text in
            guard let self, self.mode == .threads else { return }
            self.countLabel.stringValue = text
        }

        searchVC.onJumpToResult = { [weak self] cid, mid in self?.onJumpToSearchResult?(cid, mid) }
        searchVC.onCountChanged = { [weak self] text in
            guard let self, self.mode == .search else { return }
            self.countLabel.stringValue = text
        }

        view = root
        showMode(mode)
    }

    func setVisible(_ visible: Bool) {
        isVisible = visible
        membersVC.setActive(visible && mode == .members)
        if visible && mode == .pins {
            pinsVC.reloadIfNeeded()
        } else if visible && mode == .threads {
            threadsVC.reloadIfNeeded()
        } else if visible && mode == .privateSecurity {
            refreshGovernance()
        }
    }

    func setChannel(_ channelID: Snowflake?) {
        self.channelID = channelID
        membersVC.setChannel(channelID, active: isVisible && mode == .members)
        pinsVC.setChannel(channelID, loadImmediately: isVisible && mode == .pins)
        threadsVC.setChannel(channelID, loadImmediately: isVisible && mode == .threads)
        searchVC.setChannel(channelID)
        if mode == .privateSecurity {
            refreshGovernance()
        }
    }

    func runServerSearch(query: String) {
        showMode(.search)
        searchVC.runSearch(query: query)
    }

    func showMode(_ newMode: Mode) {
        mode = newMode
        Settings.inspectorMode = newMode.rawValue
        titleLabel.stringValue = newMode.title
        countLabel.stringValue = ""

        switch newMode {
        case .members:
            embed(membersVC)
            membersVC.setActive(isVisible)
        case .pins:
            membersVC.setActive(false)
            embed(pinsVC)
            if isVisible { pinsVC.reloadIfNeeded() }
        case .threads:
            membersVC.setActive(false)
            embed(threadsVC)
            if isVisible { threadsVC.reloadIfNeeded() }
        case .search:
            membersVC.setActive(false)
            embed(searchVC)
        case .privateSecurity:
            membersVC.setActive(false)
            refreshGovernance()
        }
    }

    func memberListDidUpdate(guildID: Snowflake) {
        membersVC.memberListDidUpdate(guildID: guildID)
    }

    func presenceDidUpdate(userID: Snowflake) {
        membersVC.presenceDidUpdate(userID: userID)
    }

    func pinsDidUpdate(channelID: Snowflake) {
        pinsVC.pinsDidUpdate(channelID: channelID)
    }

    func privateDidUpdate() {
        if mode == .privateSecurity {
            governanceVC?.rebuild()
        }
    }

    private func refreshGovernance() {
        guard let channelID else {
            let empty = NSViewController()
            let lbl = NSTextField(labelWithString: "Select a conversation to view Private Security.")
            lbl.textColor = .secondaryLabelColor
            lbl.alignment = .center
            lbl.translatesAutoresizingMaskIntoConstraints = false
            let container = NSView()
            container.addSubview(lbl)
            NSLayoutConstraint.activate([
                lbl.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                lbl.centerYAnchor.constraint(equalTo: container.centerYAnchor),
                lbl.widthAnchor.constraint(lessThanOrEqualTo: container.widthAnchor, constant: -24),
            ])
            empty.view = container
            embed(empty)
            return
        }
        privateV4.unlockIfNeeded()
        privateV4.refreshSummary(for: channelID)
        let vc = PrivateGovernanceViewController(
            channelID: channelID, store: session.store, controller: privateV4, uploadManager: uploadManager
        )
        governanceVC = vc
        embed(vc)
    }

    private func embed(_ child: NSViewController) {
        if activeChild === child { return }
        activeChild?.view.removeFromSuperview()
        activeChild?.removeFromParent()
        addChild(child)
        child.view.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(child.view)
        NSLayoutConstraint.activate([
            child.view.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            child.view.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            child.view.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            child.view.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
        ])
        activeChild = child
    }
}

// MARK: - Live Role-Grouped Members List (`UI-4`)

@MainActor
final class MembersListViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    var onShowProfile: ((_ userID: Snowflake, _ guildID: Snowflake?, _ rect: NSRect, _ view: NSView) -> Void)?
    var onMessageUser: ((Snowflake) -> Void)?
    var onMentionUser: ((Snowflake) -> Void)?
    var onCountChanged: ((String) -> Void)?
    var onAddGroupDMRecipient: ((Snowflake) -> Void)?
    var onRemoveGroupDMRecipient: ((_ channelID: Snowflake, _ userID: Snowflake) -> Void)?

    private enum DisplayRow {
        case header(title: String, count: Int, roleID: Snowflake?, roleIcon: String?, unicodeEmoji: String?)
        case guildMember(entry: GuildMemberListUpdate.Entry, guildID: Snowflake)
        case dmMember(user: User, isOwner: Bool)
    }

    private let session: DiscordSession
    private var store: Store { session.store }
    private let table = NSTableView()
    private let scroll = VerticalScrollView()
    private let emptyLabel = NSTextField(labelWithString: "")

    private var channelID: Snowflake?
    private var isActive = false
    private var rows: [DisplayRow] = []
    private var lastSubscribedKey: String?
    private var scrollDebounce: Timer?

    init(session: DiscordSession) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let col = NSTableColumn(identifier: .init("member"))
        table.addTableColumn(col)
        table.fitColumnToWidth()
        table.headerView = nil
        table.style = .sourceList
        table.selectionHighlightStyle = .none
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu

        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(didScroll),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(settingsChanged),
            name: Settings.didChange, object: nil
        )

        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.font = Theme.smallFont
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        let root = NSView()
        [scroll, emptyLabel].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            emptyLabel.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -24),
        ])
        view = root
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        table.sizeLastColumnToFit()
    }

    func setActive(_ active: Bool) {
        isActive = active
        if active {
            subscribeIfNeeded(force: false)
            rebuild()
        }
    }

    func setChannel(_ channelID: Snowflake?, active: Bool) {
        let changed = self.channelID != channelID
        self.channelID = channelID
        self.isActive = active
        if changed { lastSubscribedKey = nil }
        if active {
            subscribeIfNeeded(force: changed)
            rebuild()
        }
    }

    func memberListDidUpdate(guildID: Snowflake) {
        guard isActive, let ch = channelID.flatMap({ store.channel($0) }), ch.guildId == guildID else { return }
        rebuild()
    }

    func presenceDidUpdate(userID: Snowflake) {
        guard isActive else { return }
        // Refresh DM rows or guild member presence indicators cleanly.
        table.enumerateAvailableRowViews { rowView, row in
            guard row < rows.count, let cell = rowView.view(atColumn: 0) as? MemberListCell else { return }
            switch rows[row] {
            case .guildMember(let entry, let gid) where entry.member.resolvedUserId == userID:
                configureMemberCell(cell, entry: entry, guildID: gid)
            case .dmMember(let user, let isOwner) where user.id == userID:
                configureDMCell(cell, user: user, isOwner: isOwner)
            default:
                break
            }
        }
    }

    @objc private func settingsChanged() {
        if isActive { rebuild() }
    }

    @objc private func didScroll() {
        guard isActive, let ch = channelID.flatMap({ store.channel($0) }), let gid = ch.guildId else { return }
        scrollDebounce?.invalidate()
        scrollDebounce = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                let visible = self.table.rows(in: self.table.visibleRect)
                let upper = max(0, visible.location + visible.length)
                let chunkIndex = upper / 100
                var ranges: [[Int]] = [[0, 99]]
                if chunkIndex >= 1 {
                    let start = chunkIndex * 100
                    ranges.append([start, start + 99])
                }
                let targetChID = ch.isThread ? (ch.parentId ?? ch.id) : ch.id
                let key = "\(gid)/\(targetChID)/\(ranges)"
                guard key != self.lastSubscribedKey else { return }
                self.lastSubscribedKey = key
                self.session.subscribeMemberList(guildID: gid, channelID: targetChID, ranges: ranges)
            }
        }
    }

    private func subscribeIfNeeded(force: Bool) {
        guard isActive, let ch = channelID.flatMap({ store.channel($0) }), let gid = ch.guildId else { return }
        let targetChID = ch.isThread ? (ch.parentId ?? ch.id) : ch.id
        let key = "\(gid)/\(targetChID)/[[0, 99]]"
        guard force || lastSubscribedKey != key else { return }
        lastSubscribedKey = key
        session.subscribeMemberList(guildID: gid, channelID: targetChID, ranges: [[0, 99]])
    }

    private func rebuild() {
        rows = []
        guard let ch = channelID.flatMap({ store.channel($0) }) else {
            emptyLabel.stringValue = "No conversation selected."
            emptyLabel.isHidden = false
            onCountChanged?("")
            table.reloadData()
            return
        }

        if ch.kind == .groupDM {
            var people = ch.recipients ?? []
            if let me = store.me, !people.contains(where: { $0.id == me.id }) {
                people.insert(me, at: 0)
            }
            people.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
            rows.append(.header(title: "Members", count: people.count, roleID: nil, roleIcon: nil, unicodeEmoji: nil))
            for person in people {
                rows.append(.dmMember(user: person, isOwner: person.id == ch.ownerId))
            }
            onCountChanged?("\(people.count)")
            emptyLabel.isHidden = true
            table.reloadData()
            return
        }

        if ch.kind == .dm {
            var people: [User] = []
            if let peer = ch.recipients?.first { people.append(peer) }
            if let me = store.me { people.append(me) }
            rows.append(.header(title: "Direct Message", count: people.count, roleID: nil, roleIcon: nil, unicodeEmoji: nil))
            for p in people { rows.append(.dmMember(user: p, isOwner: false)) }
            onCountChanged?("")
            emptyLabel.isHidden = true
            table.reloadData()
            return
        }

        guard let gid = ch.guildId, let guild = store.guilds[gid] else {
            emptyLabel.stringValue = "No members available."
            emptyLabel.isHidden = false
            onCountChanged?("")
            table.reloadData()
            return
        }

        guard let list = store.memberList(in: gid) else {
            emptyLabel.stringValue = "Loading members…"
            emptyLabel.isHidden = false
            onCountChanged?("")
            table.reloadData()
            return
        }

        let rolesByID = Dictionary(guild.roles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for item in list.loadedRows {
            switch item {
            case .group(let id, let count):
                let title: String
                let roleIcon: String?
                let unicodeEmoji: String?
                if id == "online" {
                    title = "Online"
                    roleIcon = nil
                    unicodeEmoji = nil
                } else if id == "offline" {
                    title = "Offline"
                    roleIcon = nil
                    unicodeEmoji = nil
                } else if let role = rolesByID[id] {
                    title = role.name
                    roleIcon = role.icon
                    unicodeEmoji = role.unicodeEmoji
                } else {
                    title = "Members"
                    roleIcon = nil
                    unicodeEmoji = nil
                }
                rows.append(.header(title: title, count: count, roleID: rolesByID[id]?.id,
                                    roleIcon: roleIcon, unicodeEmoji: unicodeEmoji))
            case .member(let entry):
                rows.append(.guildMember(entry: entry, guildID: gid))
            }
        }

        if list.onlineCount > 0 {
            onCountChanged?("\(list.onlineCount) online")
        } else if list.memberCount > 0 {
            onCountChanged?("\(list.memberCount)")
        } else {
            onCountChanged?("")
        }
        emptyLabel.stringValue = "Loading members…"
        emptyLabel.isHidden = !rows.isEmpty
        table.reloadData()
    }

    @objc private func rowClicked() {
        let row = table.clickedRow
        guard row >= 0, row < rows.count else { return }
        switch rows[row] {
        case .guildMember(let entry, let gid):
            guard let uid = entry.member.resolvedUserId else { return }
            onShowProfile?(uid, gid, table.rect(ofRow: row), table)
        case .dmMember(let user, _):
            onShowProfile?(user.id, nil, table.rect(ofRow: row), table)
        case .header:
            break
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow
        guard row >= 0, row < rows.count else { return }
        let uid: Snowflake
        let gid: Snowflake?
        let user: User?
        switch rows[row] {
        case .guildMember(let entry, let guildID):
            guard let id = entry.member.resolvedUserId else { return }
            uid = id
            gid = guildID
            user = entry.member.user ?? store.user(id)
        case .dmMember(let u, _):
            uid = u.id
            gid = nil
            user = u
        case .header:
            return
        }

        menu.addItem(ActionMenuItem("Show Profile", symbol: "person.crop.circle") { [weak self] in
            guard let self else { return }
            self.onShowProfile?(uid, gid, self.table.rect(ofRow: row), self.table)
        })
        if uid != store.me?.id {
            menu.addItem(ActionMenuItem("Message", symbol: "bubble.left") { [weak self] in
                self?.onMessageUser?(uid)
            })
        }
        menu.addItem(ActionMenuItem("Mention", symbol: "at") { [weak self] in
            self?.onMentionUser?(uid)
        })
        if let cid = channelID, let ch = store.channel(cid), ch.kind == .groupDM {
            menu.addItem(.separator())
            menu.addItem(ActionMenuItem("Add Friend to Group…", symbol: "person.badge.plus") { [weak self] in
                self?.onAddGroupDMRecipient?(cid)
            })
            if ch.ownerId == store.me?.id && uid != store.me?.id {
                menu.addItem(ActionMenuItem("Remove from Group", symbol: "person.fill.xmark") { [weak self] in
                    self?.onRemoveGroupDMRecipient?(cid, uid)
                })
            }
        }
        menu.addItem(.separator())
        if let username = user?.username, !username.isEmpty {
            menu.addItem(ActionMenuItem("Copy Username", symbol: "person.text.rectangle") {
                Pasteboard.copy(username)
            })
        }
        if Settings.developerMode {
            menu.addItem(ActionMenuItem("Copy User ID", symbol: "doc.on.doc") {
                Pasteboard.copy(uid)
            })
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .header(let title, let count, let roleID, let roleIcon, let unicodeEmoji):
            let cell = tableView.makeView(withIdentifier: MemberGroupHeaderCell.identifier, owner: nil)
                as? MemberGroupHeaderCell ?? MemberGroupHeaderCell()
            cell.configure(title: title, count: count, roleID: roleID, roleIcon: roleIcon, unicodeEmoji: unicodeEmoji)
            return cell
        case .guildMember(let entry, let gid):
            let cell = tableView.makeView(withIdentifier: MemberListCell.identifier, owner: nil)
                as? MemberListCell ?? MemberListCell()
            configureMemberCell(cell, entry: entry, guildID: gid)
            return cell
        case .dmMember(let user, let isOwner):
            let cell = tableView.makeView(withIdentifier: MemberListCell.identifier, owner: nil)
                as? MemberListCell ?? MemberListCell()
            configureDMCell(cell, user: user, isOwner: isOwner)
            return cell
        }
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        switch rows[row] {
        case .header: return 26
        case .guildMember, .dmMember: return 42
        }
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .header = rows[row] { return true }
        return false
    }

    private func configureMemberCell(_ cell: MemberListCell, entry: GuildMemberListUpdate.Entry, guildID: Snowflake) {
        let member = entry.member
        let uid = member.resolvedUserId ?? ""
        let user = member.user ?? store.user(uid) ?? User(id: uid, username: "Unknown")
        let presence = entry.presence ?? store.presence(of: uid)
        let status = presence?.status ?? .offline
        let displayName = member.displayName ?? user.displayName
        let roleColor = Settings.showRoleColors ? store.highestRoleColor(for: uid, in: guildID) : nil
        let subtitle = presence?.customStatus?.headline.nonEmpty ?? presence?.shownActivities.first?.headline.nonEmpty
        let isOwner = store.guilds[guildID]?.ownerId == uid
        let isBooster = member.premiumSince != nil
        let clan = Settings.showClanTags ? user.guildTag : nil
        let nameplate = Settings.showNameplates ? user.collectibles?.nameplate : nil

        cell.configure(
            user: user, guildID: guildID, serverAvatarHash: member.avatar, displayName: displayName,
            roleColor: roleColor, status: status, subtitle: subtitle, isOwner: isOwner,
            isBooster: isBooster, clan: clan, nameplate: nameplate
        )
    }

    private func configureDMCell(_ cell: MemberListCell, user: User, isOwner: Bool) {
        let presence = store.presence(of: user.id)
        let status = presence?.status ?? .offline
        let subtitle = presence?.customStatus?.headline.nonEmpty ?? presence?.shownActivities.first?.headline.nonEmpty
        let clan = Settings.showClanTags ? user.guildTag : nil
        cell.configure(
            user: user, guildID: nil, serverAvatarHash: nil, displayName: user.displayName,
            roleColor: nil, status: status, subtitle: subtitle, isOwner: isOwner,
            isBooster: false, clan: clan, nameplate: nil
        )
    }
}

@MainActor
private final class MemberGroupHeaderCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("MemberGroupHeaderCell")

    private let roleIconView = RemoteImageView()
    private let emojiLabel = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        roleIconView.cornerRadius = 3
        emojiLabel.font = NSFont.systemFont(ofSize: 11)
        titleLabel.font = Theme.captionFont.withWeight(.semibold)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail

        let stack = NSStackView(views: [roleIconView, emojiLabel, titleLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            roleIconView.widthAnchor.constraint(equalToConstant: 14),
            roleIconView.heightAnchor.constraint(equalToConstant: 14),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(title: String, count: Int, roleID: Snowflake?, roleIcon: String?, unicodeEmoji: String?) {
        titleLabel.stringValue = "\(title) — \(count)"
        if let roleID, let roleIcon, !roleIcon.isEmpty {
            let scale = window?.backingScaleFactor ?? 2
            roleIconView.isHidden = false
            emojiLabel.isHidden = true
            roleIconView.setImage(MediaRequest.roleIconURL(roleID: roleID, hash: roleIcon, pixels: Int(14 * scale)),
                                  pointSize: NSSize(width: 14, height: 14))
        } else if let unicodeEmoji, !unicodeEmoji.isEmpty {
            roleIconView.isHidden = true
            emojiLabel.isHidden = false
            emojiLabel.stringValue = unicodeEmoji
        } else {
            roleIconView.isHidden = true
            emojiLabel.isHidden = true
        }
    }
}

@MainActor
private final class MemberListCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("MemberListCell")

    private let backdrop = NSView()
    private let avatar = RemoteImageView()
    private let statusDot = NSView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let botBadge = NSTextField(labelWithString: "APP")
    private let crownIcon = NSImageView()
    private let clanPill = NSView()
    private let clanIcon = RemoteImageView()
    private let clanLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private var hovered = false { didSet { refreshBackdrop() } }
    private var tracking: NSTrackingArea?
    private var nameplatePalette: String?
    private var isOffline = false

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier

        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = 7

        avatar.cornerRadius = 15
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 5
        statusDot.layer?.borderWidth = 1.75

        nameLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        botBadge.font = NSFont.systemFont(ofSize: 9, weight: .bold)
        botBadge.textColor = .white
        botBadge.wantsLayer = true
        botBadge.layer?.cornerRadius = 3
        botBadge.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        botBadge.alignment = .center
        botBadge.isHidden = true

        crownIcon.image = NSImage(systemSymbolName: "crown.fill", accessibilityDescription: "Server Owner")?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        crownIcon.contentTintColor = .systemYellow
        crownIcon.isHidden = true

        clanPill.wantsLayer = true
        clanPill.layer?.cornerRadius = 4
        clanPill.isHidden = true
        clanIcon.cornerRadius = 2
        clanLabel.font = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
        clanLabel.textColor = .secondaryLabelColor
        let clanStack = NSStackView(views: [clanIcon, clanLabel])
        clanStack.orientation = .horizontal
        clanStack.alignment = .centerY
        clanStack.spacing = 3
        clanStack.edgeInsets = NSEdgeInsets(top: 1, left: 4, bottom: 1, right: 4)
        clanStack.translatesAutoresizingMaskIntoConstraints = false
        clanPill.addSubview(clanStack)
        NSLayoutConstraint.activate([
            clanIcon.widthAnchor.constraint(equalToConstant: 11),
            clanIcon.heightAnchor.constraint(equalToConstant: 11),
            clanStack.topAnchor.constraint(equalTo: clanPill.topAnchor),
            clanStack.leadingAnchor.constraint(equalTo: clanPill.leadingAnchor),
            clanStack.trailingAnchor.constraint(equalTo: clanPill.trailingAnchor),
            clanStack.bottomAnchor.constraint(equalTo: clanPill.bottomAnchor),
        ])

        subtitleLabel.font = NSFont.systemFont(ofSize: 11)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleLabel.isHidden = true

        let topRow = NSStackView(views: [nameLabel, botBadge, crownIcon, clanPill])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 4

        let textStack = NSStackView(views: [topRow, subtitleLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1

        [backdrop, avatar, statusDot, textStack].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            addSubview($0)
        }
        NSLayoutConstraint.activate([
            backdrop.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            backdrop.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            backdrop.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            backdrop.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),

            avatar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            avatar.centerYAnchor.constraint(equalTo: centerYAnchor),
            avatar.widthAnchor.constraint(equalToConstant: 30),
            avatar.heightAnchor.constraint(equalToConstant: 30),

            statusDot.widthAnchor.constraint(equalToConstant: 10),
            statusDot.heightAnchor.constraint(equalToConstant: 10),
            statusDot.trailingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: 1),
            statusDot.bottomAnchor.constraint(equalTo: avatar.bottomAnchor, constant: 1),

            textStack.leadingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: 9),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),

            botBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 26),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(user: User, guildID: Snowflake?, serverAvatarHash: String?, displayName: String,
                   roleColor: Int?, status: Presence.Status, subtitle: String?, isOwner: Bool,
                   isBooster: Bool, clan: User.PrimaryGuild?, nameplate: User.Nameplate?) {
        let scale = window?.backingScaleFactor ?? 2
        let avatarURL = guildID.flatMap { MediaRequest.guildMemberAvatarURL(guildID: $0, userID: user.id, hash: serverAvatarHash, pixels: Int(30 * scale)) }
            ?? MediaRequest.avatarURL(for: user, pixels: Int(30 * scale))
        avatar.setImage(avatarURL, pointSize: NSSize(width: 30, height: 30))

        isOffline = status == .offline
        alphaValue = isOffline ? 0.55 : 1.0
        statusDot.isHidden = isOffline
        statusDot.layer?.backgroundColor = ProfileText.statusColor(status).cgColor

        nameLabel.stringValue = displayName
        if let roleColor, roleColor != 0 {
            nameLabel.textColor = Theme.legibleDiscordColor(roleColor, in: effectiveAppearance)
        } else {
            nameLabel.textColor = .labelColor
        }

        botBadge.isHidden = user.bot != true
        crownIcon.isHidden = !isOwner && !isBooster
        if isOwner {
            crownIcon.image = NSImage(systemSymbolName: "crown.fill", accessibilityDescription: "Server Owner")?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
            crownIcon.contentTintColor = .systemYellow
        } else if isBooster {
            crownIcon.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Server Booster")?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
            crownIcon.contentTintColor = .systemPink
        }

        if let clan, let tag = clan.tag, !tag.isEmpty {
            clanPill.isHidden = false
            clanLabel.stringValue = tag
            if let badgeGuild = clan.identityGuildId, let badge = clan.badge {
                clanIcon.isHidden = false
                clanIcon.setImage(MediaRequest.clanBadgeURL(guildID: badgeGuild, hash: badge, pixels: Int(11 * scale)),
                                  pointSize: NSSize(width: 11, height: 11))
            } else {
                clanIcon.isHidden = true
            }
        } else {
            clanPill.isHidden = true
        }

        if let subtitle, !subtitle.isEmpty, !isOffline {
            subtitleLabel.stringValue = subtitle
            subtitleLabel.isHidden = false
        } else {
            subtitleLabel.isHidden = true
        }

        nameplatePalette = nameplate?.palette
        refreshBackdrop()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshBackdrop()
    }

    private func refreshBackdrop() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            statusDot.layer?.borderColor = NSColor.windowBackgroundColor.cgColor
            clanPill.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
            if hovered {
                backdrop.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
            } else if let palette = nameplatePalette {
                let tint: NSColor
                switch palette.lowercased() {
                case "berry", "crimson": tint = .systemPink
                case "cobalt", "sky": tint = .systemBlue
                case "forest", "clover": tint = .systemGreen
                case "violet", "lavender": tint = .systemPurple
                default: tint = .controlAccentColor
                }
                backdrop.layer?.backgroundColor = tint.withAlphaComponent(0.14).cgColor
            } else {
                backdrop.layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }
}

// MARK: - Pinned Messages Panel (`M-08`)

@MainActor
final class PinsViewController: NSViewController {
    var onJumpToMessage: ((Snowflake) -> Void)?
    var onCountChanged: ((String) -> Void)?

    private let session: DiscordSession
    private var store: Store { session.store }
    private let scroll = VerticalScrollView()
    private let stack = NSStackView()
    private let emptyLabel = NSTextField(labelWithString: "No pinned messages in this channel.")

    private var channelID: Snowflake?
    private var loadedChannelID: Snowflake?
    private var pins: [Message] = []
    private var isLoading = false

    init(session: DiscordSession) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 16, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let doc = InspectorFlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        emptyLabel.font = Theme.smallFont
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        let root = NSView()
        [scroll, emptyLabel].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.widthAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            emptyLabel.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -24),
        ])
        view = root
    }

    private var loadTask: Task<Void, Never>?

    func setChannel(_ channelID: Snowflake?, loadImmediately: Bool) {
        if self.channelID != channelID {
            loadTask?.cancel()
            loadTask = nil
            isLoading = false
            self.channelID = channelID
            self.loadedChannelID = nil
            self.pins = []
        }
        if loadImmediately { reloadIfNeeded() }
    }

    func pinsDidUpdate(channelID: Snowflake) {
        guard channelID == self.channelID else { return }
        loadTask?.cancel()
        loadTask = nil
        isLoading = false
        loadedChannelID = nil
        reloadIfNeeded()
    }

    func reloadIfNeeded() {
        guard let channelID else {
            pins = []
            render()
            return
        }
        guard loadedChannelID != channelID, !isLoading else {
            render()
            return
        }
        loadTask?.cancel()
        isLoading = true
        emptyLabel.stringValue = "Loading pinned messages…"
        emptyLabel.isHidden = false
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let targetID = channelID
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let fetched = try await self.session.rest.pins(in: targetID)
                guard !Task.isCancelled, self.channelID == targetID else { return }
                self.pins = fetched
                self.loadedChannelID = targetID
                self.isLoading = false
                self.render()
            } catch {
                guard !Task.isCancelled, self.channelID == targetID else { return }
                self.isLoading = false
                self.emptyLabel.stringValue = error.localizedDescription
                self.emptyLabel.isHidden = false
            }
        }
    }

    private func render() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let channelID else {
            onCountChanged?("")
            emptyLabel.stringValue = "No conversation selected."
            emptyLabel.isHidden = false
            return
        }
        onCountChanged?(pins.isEmpty ? "" : "\(pins.count)")
        emptyLabel.stringValue = "No pinned messages in this channel."
        emptyLabel.isHidden = !pins.isEmpty
        let canUnpin = store.canPinMessages(in: channelID)
        let scale = view.window?.backingScaleFactor ?? 2
        let guildID = store.channel(channelID)?.guildId

        for msg in pins {
            let card = SettingsSectionCard()
            let avatar = RemoteImageView()
            avatar.cornerRadius = 11
            avatar.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                avatar.widthAnchor.constraint(equalToConstant: 22),
                avatar.heightAnchor.constraint(equalToConstant: 22),
            ])
            avatar.setImage(MediaRequest.avatarURL(for: msg.author, pixels: Int(22 * scale)),
                            pointSize: NSSize(width: 22, height: 22))

            let name = NSTextField(labelWithString: guildID.flatMap { store.memberName(msg.author.id, in: $0) } ?? msg.author.displayName)
            name.font = Theme.smallFont.withWeight(.semibold)
            name.lineBreakMode = .byTruncatingTail

            let timeText = msg.date.map { Theme.timeFormatter.string(from: $0) } ?? ""
            let time = NSTextField(labelWithString: timeText)
            time.font = Theme.captionFont
            time.textColor = .secondaryLabelColor

            let header = NSStackView(views: [avatar, name, NSView(), time])
            header.orientation = .horizontal
            header.alignment = .centerY
            header.spacing = 6

            let isV4 = PrivateV4Controller.isV4Carrier(msg.content)
            let previewText: String
            if isV4 {
                previewText = "🔒 Private Security Anchor / Encrypted Message"
            } else if !msg.content.isEmpty {
                previewText = Markdown.plainText(msg.content, resolver: store.resolver(for: msg))
            } else if !msg.attachments.isEmpty {
                previewText = "[\(msg.attachments.count) attachment\(msg.attachments.count == 1 ? "" : "s")]"
            } else {
                previewText = "(embed)"
            }
            let body = NSTextField(wrappingLabelWithString: previewText)
            body.font = Theme.smallFont
            body.maximumNumberOfLines = 5
            body.lineBreakMode = .byTruncatingTail

            var actions: [NSView] = []
            let jump = ClosureActionButton(title: "Jump") { [weak self] in
                self?.onJumpToMessage?(msg.id)
            }
            jump.bezelStyle = .rounded
            jump.controlSize = .mini
            actions.append(jump)

            let copy = ClosureActionButton(title: "Copy Link") {
                Pasteboard.copy(DiscordLink.message(msg.id, channelID: msg.channelId, guildID: guildID))
            }
            copy.bezelStyle = .rounded
            copy.controlSize = .mini
            actions.append(copy)

            if canUnpin && !isV4 {
                actions.append(NSView())
                let unpin = ClosureActionButton(title: "Unpin") { [weak self] in
                    self?.session.pinMessage(msg.id, in: msg.channelId, pinned: false) { _ in
                        self?.loadedChannelID = nil
                        self?.reloadIfNeeded()
                    }
                }
                unpin.bezelStyle = .rounded
                unpin.controlSize = .mini
                unpin.contentTintColor = .systemRed
                actions.append(unpin)
            }

            let actionRow = NSStackView(views: actions)
            actionRow.orientation = .horizontal
            actionRow.spacing = 6

            let inner = NSStackView(views: [header, body, actionRow])
            inner.orientation = .vertical
            inner.alignment = .leading
            inner.spacing = 6
            card.setRows([inner])
            stack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        }
    }
}

@MainActor
private final class InspectorFlippedView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Threads Inspector Panel (`C-02`)

@MainActor
final class ThreadsInspectorViewController: NSViewController {
    var onOpenThread: ((Snowflake) -> Void)?
    var onCountChanged: ((String) -> Void)?

    private let session: DiscordSession
    private var store: Store { session.store }
    private let segmented = NSSegmentedControl(labels: ["Active", "Archived"], trackingMode: .selectOne, target: nil, action: nil)
    private let newButton = NSButton(title: "New…", target: nil, action: nil)
    private let scroll = VerticalScrollView()
    private let stack = NSStackView()
    private let emptyLabel = NSTextField(labelWithString: "No threads in this channel.")

    private var channelID: Snowflake?
    private var archivedThreads: [Channel] = []
    private var archivedLoadedFor: Snowflake?
    private var isLoadingArchived = false

    init(session: DiscordSession) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        segmented.selectedSegment = 0
        segmented.controlSize = .small
        segmented.target = self
        segmented.action = #selector(tabChanged)

        newButton.bezelStyle = .rounded
        newButton.controlSize = .small
        newButton.target = self
        newButton.action = #selector(createThreadClicked)

        let topBar = NSStackView(views: [segmented, NSView(), newButton])
        topBar.orientation = .horizontal
        topBar.alignment = .centerY
        topBar.spacing = 6

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 16, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let doc = InspectorFlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        emptyLabel.font = Theme.smallFont
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        let root = NSView()
        [topBar, scroll, emptyLabel].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }
        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),

            scroll.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.widthAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            emptyLabel.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor, constant: -24),
        ])
        view = root
    }

    private var loadTask: Task<Void, Never>?

    func setChannel(_ channelID: Snowflake?, loadImmediately: Bool) {
        if self.channelID != channelID {
            loadTask?.cancel()
            loadTask = nil
            isLoadingArchived = false
            self.channelID = channelID
            self.archivedLoadedFor = nil
            self.archivedThreads = []
        }
        if loadImmediately { reloadIfNeeded() }
    }

    func reloadIfNeeded() {
        let ch = channelID.flatMap { store.channel($0) }
        newButton.isEnabled = ch?.guildId != nil && !(ch?.isThread ?? true)
        if segmented.selectedSegment == 1 {
            loadArchivedIfNeeded()
        } else {
            render()
        }
    }

    @objc private func tabChanged() {
        reloadIfNeeded()
    }

    private func loadArchivedIfNeeded() {
        guard let cid = channelID, let ch = store.channel(cid), !ch.isPrivate else {
            archivedThreads = []
            render()
            return
        }
        let parentID = ch.isThread ? (ch.parentId ?? ch.id) : ch.id
        guard archivedLoadedFor != parentID, !isLoadingArchived else {
            render()
            return
        }
        loadTask?.cancel()
        isLoadingArchived = true
        emptyLabel.stringValue = "Loading archived threads…"
        emptyLabel.isHidden = false
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let list = try await self.session.rest.archivedThreads(in: parentID, isPrivate: false)
                guard !Task.isCancelled, self.channelID == cid else { return }
                self.archivedThreads = list
                self.archivedLoadedFor = parentID
                self.isLoadingArchived = false
                self.render()
            } catch {
                guard !Task.isCancelled, self.channelID == cid else { return }
                self.isLoadingArchived = false
                self.emptyLabel.stringValue = error.localizedDescription
                self.emptyLabel.isHidden = false
            }
        }
    }

    private func render() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let cid = channelID, let ch = store.channel(cid), let gid = ch.guildId else {
            onCountChanged?("")
            emptyLabel.stringValue = "Threads are available in server channels."
            emptyLabel.isHidden = false
            return
        }
        let parentID = ch.isThread ? ch.parentId : ch.id
        let list: [Channel]
        if segmented.selectedSegment == 0 {
            let all = store.activeThreads(in: gid)
            let scoped = parentID.map { pid in all.filter { $0.parentId == pid } } ?? []
            list = scoped.isEmpty ? all : scoped
        } else {
            list = archivedThreads
        }
        onCountChanged?(list.isEmpty ? "" : "\(list.count)")
        emptyLabel.stringValue = segmented.selectedSegment == 0 ? "No active threads." : "No archived threads."
        emptyLabel.isHidden = !list.isEmpty

        for thread in list {
            let card = SettingsSectionCard()
            let name = NSTextField(labelWithString: "🧵 \(thread.displayName)")
            name.font = Theme.smallFont.withWeight(.semibold)
            name.lineBreakMode = .byTruncatingTail

            let parentName = thread.parentId.flatMap { store.channel($0)?.displayName }
            let countPart = thread.messageCount.map { "\($0) msg\($0 == 1 ? "" : "s")" }
            let metaText = [parentName.map { "#\($0)" }, countPart].compactMap { $0 }.joined(separator: " · ")
            let meta = NSTextField(labelWithString: metaText.isEmpty ? "Thread" : metaText)
            meta.font = Theme.captionFont
            meta.textColor = .secondaryLabelColor

            let openBtn = ClosureActionButton(title: "Open") { [weak self] in
                self?.onOpenThread?(thread.id)
            }
            openBtn.bezelStyle = .rounded
            openBtn.controlSize = .mini

            let joinBtn = ClosureActionButton(title: "Join") { [weak self] in
                Task { @MainActor in
                    try? await self?.session.rest.joinThread(thread.id)
                    self?.onOpenThread?(thread.id)
                }
            }
            joinBtn.bezelStyle = .rounded
            joinBtn.controlSize = .mini

            let leaveBtn = ClosureActionButton(title: "Leave") { [weak self] in
                Task { @MainActor in
                    try? await self?.session.rest.leaveThread(thread.id)
                }
            }
            leaveBtn.bezelStyle = .rounded
            leaveBtn.controlSize = .mini

            let actions = NSStackView(views: [openBtn, joinBtn, leaveBtn, NSView()])
            actions.orientation = .horizontal
            actions.spacing = 6

            let inner = NSStackView(views: [name, meta, actions])
            inner.orientation = .vertical
            inner.alignment = .leading
            inner.spacing = 4
            card.setRows([inner])
            stack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        }
    }

    @objc private func createThreadClicked() {
        guard let cid = channelID, let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = "Create Thread"
        alert.informativeText = "Start a new public thread in this channel."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "Thread name"
        alert.accessoryView = field
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let created = try? await self.session.rest.createThread(in: cid, name: name) {
                    self.onOpenThread?(created.id)
                }
            }
        }
    }
}

// MARK: - Server / DM Full Message Search Panel (`M-07`)

@MainActor
final class SearchResultsViewController: NSViewController, NSSearchFieldDelegate {
    var onJumpToResult: ((_ channelID: Snowflake, _ messageID: Snowflake) -> Void)?
    var onCountChanged: ((String) -> Void)?

    private let session: DiscordSession
    private var store: Store { session.store }
    private let queryField = NSSearchField()
    private let hasPopup = NSPopUpButton()
    private let scopePopup = NSPopUpButton()
    private let pinnedCheck = NSButton(checkboxWithTitle: "Pinned", target: nil, action: nil)
    private let scroll = VerticalScrollView()
    private let stack = NSStackView()
    private let statusLabel = NSTextField(wrappingLabelWithString: "Press Return to search server history.")
    private let prevBtn = NSButton(title: "‹ Prev", target: nil, action: nil)
    private let nextBtn = NSButton(title: "Next ›", target: nil, action: nil)
    private let pageLabel = NSTextField(labelWithString: "")

    private var channelID: Snowflake?
    private var offset = 0
    private var totalResults = 0
    private var results: [Message] = []
    private var searchTask: Task<Void, Never>?

    init(session: DiscordSession) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        queryField.controlSize = .small
        queryField.placeholderString = "Search messages… (Return)"
        queryField.delegate = self
        queryField.target = self
        queryField.action = #selector(submitSearch)

        hasPopup.controlSize = .small
        hasPopup.addItems(withTitles: ["Any type", "Has image", "Has file", "Has link", "Has embed", "Has video"])
        hasPopup.target = self
        hasPopup.action = #selector(submitSearch)

        scopePopup.controlSize = .small
        scopePopup.addItems(withTitles: ["Entire Server", "This Channel"])
        scopePopup.target = self
        scopePopup.action = #selector(submitSearch)

        pinnedCheck.controlSize = .small
        pinnedCheck.target = self
        pinnedCheck.action = #selector(submitSearch)

        let filterRow = NSStackView(views: [scopePopup, hasPopup, pinnedCheck])
        filterRow.orientation = .horizontal
        filterRow.alignment = .centerY
        filterRow.spacing = 4

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 14, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let doc = InspectorFlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        statusLabel.font = Theme.smallFont
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.alignment = .center

        prevBtn.bezelStyle = .rounded
        prevBtn.controlSize = .mini
        prevBtn.target = self
        prevBtn.action = #selector(prevPage)
        prevBtn.isEnabled = false
        nextBtn.bezelStyle = .rounded
        nextBtn.controlSize = .mini
        nextBtn.target = self
        nextBtn.action = #selector(nextPage)
        nextBtn.isEnabled = false
        pageLabel.font = Theme.captionFont
        pageLabel.textColor = .secondaryLabelColor

        let pager = NSStackView(views: [prevBtn, NSView(), pageLabel, NSView(), nextBtn])
        pager.orientation = .horizontal
        pager.alignment = .centerY

        let root = NSView()
        [queryField, filterRow, scroll, statusLabel, pager].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }
        NSLayoutConstraint.activate([
            queryField.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            queryField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            queryField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),

            filterRow.topAnchor.constraint(equalTo: queryField.bottomAnchor, constant: 6),
            filterRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            filterRow.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -10),

            scroll.topAnchor.constraint(equalTo: filterRow.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: pager.topAnchor, constant: -6),

            stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.widthAnchor),

            statusLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            statusLabel.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor, constant: -24),

            pager.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            pager.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            pager.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),
        ])
        view = root
    }

    func setChannel(_ channelID: Snowflake?) {
        self.channelID = channelID
        let isGuild = channelID.flatMap { store.channel($0)?.guildId } != nil
        scopePopup.isEnabled = isGuild
        if !isGuild { scopePopup.selectItem(at: 1) }
    }

    func runSearch(query: String) {
        queryField.stringValue = query
        offset = 0
        executeSearch()
    }

    @objc private func submitSearch() {
        offset = 0
        executeSearch()
    }

    @objc private func prevPage() {
        offset = max(0, offset - 25)
        executeSearch()
    }

    @objc private func nextPage() {
        if offset + 25 < totalResults {
            offset += 25
            executeSearch()
        }
    }

    private func executeSearch() {
        searchTask?.cancel()
        guard let cid = channelID, let ch = store.channel(cid) else {
            statusLabel.stringValue = "Select a channel or server to search."
            statusLabel.isHidden = false
            return
        }
        let rawQuery = queryField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasValues: [String?] = [nil, "image", "file", "link", "embed", "video"]
        let hasVal = hasPopup.indexOfSelectedItem < hasValues.count ? hasValues[hasPopup.indexOfSelectedItem] : nil
        let pinnedVal: Bool? = pinnedCheck.state == .on ? true : nil
        guard !rawQuery.isEmpty || hasVal != nil || pinnedVal != nil else {
            results = []
            render()
            return
        }

        let guildID = ch.guildId
        let inChannelFilter: Snowflake? = (guildID != nil && scopePopup.indexOfSelectedItem == 1) ? cid : nil
        let targetChannelForDM: Snowflake? = guildID == nil ? cid : nil

        statusLabel.stringValue = "Searching Discord…"
        statusLabel.isHidden = false
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        searchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let res = try await self.session.rest.searchMessages(
                    guildID: guildID,
                    channelID: targetChannelForDM,
                    content: rawQuery.isEmpty ? nil : rawQuery,
                    inChannelID: inChannelFilter,
                    has: hasVal,
                    pinned: pinnedVal,
                    offset: self.offset
                )
                guard !Task.isCancelled else { return }
                self.totalResults = res.totalResults
                self.results = res.messages.compactMap(\.first)
                self.render()
            } catch {
                guard !Task.isCancelled else { return }
                self.statusLabel.stringValue = error.localizedDescription
                self.statusLabel.isHidden = false
                self.onCountChanged?("")
            }
        }
    }

    private func render() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        onCountChanged?(totalResults > 0 ? "\(totalResults)" : "")
        statusLabel.stringValue = results.isEmpty ? "No matching messages." : ""
        statusLabel.isHidden = !results.isEmpty
        prevBtn.isEnabled = offset > 0
        nextBtn.isEnabled = offset + 25 < totalResults
        let page = (offset / 25) + 1
        let pages = max(1, (totalResults + 24) / 25)
        pageLabel.stringValue = totalResults > 0 ? "Page \(page) of \(pages)" : ""

        for msg in results {
            let card = SettingsSectionCard()
            let chName = store.channel(msg.channelId).map { $0.isPrivate ? "@\($0.displayName)" : "#\($0.displayName)" } ?? ""
            let gid = store.channel(msg.channelId)?.guildId
            let authorName = gid.flatMap { store.memberName(msg.author.id, in: $0) } ?? msg.author.displayName
            let timeStr = msg.date.map { Theme.timeFormatter.string(from: $0) } ?? ""

            let head = NSTextField(labelWithString: "\(authorName) · \(chName)")
            head.font = Theme.smallFont.withWeight(.semibold)
            head.lineBreakMode = .byTruncatingTail

            let sub = NSTextField(labelWithString: timeStr)
            sub.font = Theme.captionFont
            sub.textColor = .secondaryLabelColor

            let snippet: String
            if PrivateV4Controller.isV4Carrier(msg.content) || PrivateMessaging.kind(of: msg.content) != .plain {
                snippet = "🔒 Encrypted message"
            } else if !msg.content.isEmpty {
                snippet = Markdown.plainText(msg.content, resolver: store.resolver(for: msg))
            } else if !msg.attachments.isEmpty {
                snippet = "[\(msg.attachments.count) attachment\(msg.attachments.count == 1 ? "" : "s")]"
            } else {
                snippet = "(embed)"
            }
            let body = NSTextField(wrappingLabelWithString: snippet)
            body.font = Theme.smallFont
            body.maximumNumberOfLines = 4
            body.lineBreakMode = .byTruncatingTail

            let jump = ClosureActionButton(title: "Jump") { [weak self] in
                self?.onJumpToResult?(msg.channelId, msg.id)
            }
            jump.bezelStyle = .rounded
            jump.controlSize = .mini

            let inner = NSStackView(views: [head, sub, body, jump])
            inner.orientation = .vertical
            inner.alignment = .leading
            inner.spacing = 4
            card.setRows([inner])
            stack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
