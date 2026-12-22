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
        case privateSecurity

        var title: String {
            switch self {
            case .members: return "Members"
            case .pins: return "Pinned Messages"
            case .privateSecurity: return "Private Security"
            }
        }
    }

    var onShowProfile: ((_ userID: Snowflake, _ guildID: Snowflake?, _ rect: NSRect, _ view: NSView) -> Void)?
    var onMessageUser: ((Snowflake) -> Void)?
    var onMentionUser: ((Snowflake) -> Void)?
    var onJumpToMessage: ((Snowflake) -> Void)?

    private let session: DiscordSession
    private let privateV4: PrivateV4Controller
    private let uploadManager: UploadManager

    private let titleLabel = NSTextField(labelWithString: "Members")
    private let countLabel = NSTextField(labelWithString: "")
    private let contentContainer = NSView()
    private let membersVC: MembersListViewController
    private let pinsVC: PinsViewController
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
        membersVC.onCountChanged = { [weak self] text in
            guard let self, self.mode == .members else { return }
            self.countLabel.stringValue = text
        }

        pinsVC.onJumpToMessage = { [weak self] id in self?.onJumpToMessage?(id) }
        pinsVC.onCountChanged = { [weak self] text in
            guard let self, self.mode == .pins else { return }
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
        } else if visible && mode == .privateSecurity {
            refreshGovernance()
        }
    }

    func setChannel(_ channelID: Snowflake?) {
        self.channelID = channelID
        membersVC.setChannel(channelID, active: isVisible && mode == .members)
        pinsVC.setChannel(channelID, loadImmediately: isVisible && mode == .pins)
        if mode == .privateSecurity {
            refreshGovernance()
        }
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
                let key = "\(gid)/\(ch.id)/\(ranges)"
                guard key != self.lastSubscribedKey else { return }
                self.lastSubscribedKey = key
                self.session.subscribeMemberList(guildID: gid, channelID: ch.id, ranges: ranges)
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
        menu.addItem(.separator())
        if let username = user?.username, !username.isEmpty {
            menu.addItem(ActionMenuItem("Copy Username", symbol: "person.text.rectangle") {
                Pasteboard.copy(username)
            })
        }
        menu.addItem(ActionMenuItem("Copy User ID", symbol: "doc.on.doc") {
            Pasteboard.copy(uid)
        })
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
        let roleColor = store.highestRoleColor(for: uid, in: guildID)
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

    func setChannel(_ channelID: Snowflake?, loadImmediately: Bool) {
        if self.channelID != channelID {
            self.channelID = channelID
            self.loadedChannelID = nil
            self.pins = []
        }
        if loadImmediately { reloadIfNeeded() }
    }

    func pinsDidUpdate(channelID: Snowflake) {
        guard channelID == self.channelID else { return }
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
        isLoading = true
        emptyLabel.stringValue = "Loading pinned messages…"
        emptyLabel.isHidden = false
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let fetched = try await self.session.rest.pins(in: channelID)
                guard self.channelID == channelID else { return }
                self.pins = fetched
                self.loadedChannelID = channelID
                self.isLoading = false
                self.render()
            } catch {
                guard self.channelID == channelID else { return }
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

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
