import AppKit
import DuhcordCore

private extension NSPasteboard.PasteboardType {
    static let duhcordChannelRow = NSPasteboard.PasteboardType("com.duhcord.channel-row")
}

/// The middle column: server header menu (for guilds), collapsible categories with `+` create buttons,
/// text and voice channels with private lock badges, hover-revealed Invite/Edit actions, drag-and-drop
/// reordering, voice occupants, and the floating voice bar above the bottom Account Dock.
@MainActor
final class ChannelListViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    var onSelect: ((Snowflake) -> Void)?
    var onJoinVoice: ((Channel) -> Void)?
    var onMarkRead: ((Snowflake) -> Void)?
    var onMarkGuildRead: ((Snowflake) -> Void)?
    var onMessageUser: ((Snowflake) -> Void)?
    var onShowProfile: ((_ userID: Snowflake, _ guildID: Snowflake?, _ rect: NSRect, _ view: NSView) -> Void)?
    var onShowVoiceDetails: (() -> Void)?
    var onMissingNames: ((Snowflake, [Snowflake]) -> Void)?

    // Server & Channel management callbacks (`UI-1`, `UI-3`)
    var onOpenServerSettings: ((Snowflake) -> Void)?
    var onOpenPrivateSecurity: (() -> Void)?
    var onCreateChannel: ((_ guildID: Snowflake, _ categoryID: Snowflake?, _ creatingCategory: Bool) -> Void)?
    var onEditChannel: ((Snowflake) -> Void)?
    var onDeleteChannel: ((Snowflake) -> Void)?
    var onInviteToChannel: ((Snowflake) -> Void)?
    var onInviteToGuild: ((Snowflake) -> Void)?
    var onEditServerNickname: ((Snowflake) -> Void)?
    var onLeaveGuild: ((Snowflake) -> Void)?
    var onReorderChannels: ((_ guildID: Snowflake, _ updates: [RESTClient.ChannelPositionUpdate]) -> Void)?
    /// Opens a voice channel's built-in text chat without leaving/joining voice (`C-06`).
    var onOpenVoiceChat: ((Snowflake) -> Void)?
    /// Mutes/unmutes a guild or channel (`C-01`).
    var onMuteGuild: ((Snowflake, Bool, Int?) -> Void)?
    var onSetGuildNotifications: ((Snowflake, Int) -> Void)?
    var onMuteChannel: ((Snowflake, Snowflake, Bool, Int?) -> Void)?
    var onSetChannelNotifications: ((Snowflake, Snowflake, Int) -> Void)?
    /// Group DM / DM actions (`S-04`).
    var onCreateGroupDM: (() -> Void)?
    var onAddGroupDMRecipient: ((Snowflake) -> Void)?
    var onRenameGroupDM: ((Snowflake) -> Void)?
    var onCloseOrLeaveDM: ((Snowflake) -> Void)?
    /// Voice moderation actions (`V-04`).
    var onVoiceModMute: ((_ userID: Snowflake, _ guildID: Snowflake, _ muted: Bool) -> Void)?
    var onVoiceModDeafen: ((_ userID: Snowflake, _ guildID: Snowflake, _ deafened: Bool) -> Void)?
    var onVoiceModMove: ((_ userID: Snowflake, _ guildID: Snowflake, _ channelID: Snowflake?) -> Void)?
    /// Go Live screen sharing actions (`V-06`).
    var onShareScreen: (() -> Void)?
    var onWatchStream: ((_ streamKey: String, _ streamerName: String) -> Void)?
    /// Returns true if a channel has active Tier 3/4 Duhcord Private Mode encryption.
    var isPrivateE2EEChannel: ((Snowflake) -> Bool)?

    private enum Row {
        case item(ChannelListItem)
        /// An active thread indented under its parent text channel (`C-02`).
        case thread(Channel)
        /// Someone in the voice channel above.
        case member(VoiceState, guildID: Snowflake)

        var key: String {
            switch self {
            case .item(.category(let c)), .item(.channel(let c)), .item(.voiceChannel(let c)): return c.id
            case .thread(let t): return "thread:" + t.id
            case .member(let state, _): return (state.channelId ?? "") + "/" + state.userId
            }
        }
    }

    private let store: Store
    private let voice: VoiceController
    private let serverHeader = ServerHeaderButton()
    private let table = KeyTableView()
    private let scroll = VerticalScrollView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private let voiceBar = VoiceBar()
    private var place: Place = .directMessages
    private var items: [ChannelListItem] = []
    private var rows: [Row] = []
    private var collapsedCategories: Set<Snowflake> = Settings.collapsedCategories
    private var suppressSelection = false
    private var listToBottom: NSLayoutConstraint!
    private var listToBar: NSLayoutConstraint!

    /// Text channel IDs in display order, for keyboard navigation.
    var channelIDs: [Snowflake] {
        items.compactMap { if case .channel(let c) = $0 { return c.id } else { return nil } }
    }

    init(store: Store, voice: VoiceController) {
        self.store = store
        self.voice = voice
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let column = NSTableColumn(identifier: .init("channel"))
        table.addTableColumn(column)
        table.fitColumnToWidth()
        table.headerView = nil
        table.style = .sourceList
        table.rowSizeStyle = Theme.listRowSize
        table.setAccessibilityLabel("Channels")
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)
        table.registerForDraggedTypes([.duhcordChannelRow])
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        table.onReturn = { [weak self] in self?.activateSelectedRow() }

        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: AccountBar.height + 16, right: 0)

        serverHeader.onClick = { [weak self] anchor in self?.showServerMenu(from: anchor) }
        serverHeader.onAddDM = { [weak self] in self?.onCreateGroupDM?() }

        voiceBar.isHidden = true
        voiceBar.onMute = { [weak self] in self?.voice.toggleMute() }
        voiceBar.onDeafen = { [weak self] in self?.voice.toggleDeafen() }
        voiceBar.onLeave = { [weak self] in self?.voice.leave() }
        voiceBar.onShowDetails = { [weak self] in self?.onShowVoiceDetails?() }
        voiceBar.onShareScreen = { [weak self] in self?.onShareScreen?() }

        let container = NSVisualEffectView()
        container.material = .sidebar
        container.blendingMode = .behindWindow
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        [serverHeader, scroll, voiceBar, emptyLabel].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview($0)
        }

        // Leave clean space at the bottom for the floating translucent AccountBar.
        let dockClearance = AccountBar.height + 14
        listToBottom = scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        listToBar = scroll.bottomAnchor.constraint(equalTo: voiceBar.topAnchor, constant: -6)

        NSLayoutConstraint.activate([
            serverHeader.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 6),
            serverHeader.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            serverHeader.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            serverHeader.heightAnchor.constraint(equalToConstant: 30),

            scroll.topAnchor.constraint(equalTo: serverHeader.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            voiceBar.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            voiceBar.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            voiceBar.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -dockClearance),

            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            emptyLabel.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor, constant: -2 * Theme.Spacing.edge),
            listToBottom,
        ])
        view = container
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged), name: Settings.didChange, object: nil)
    }

    @objc private func settingsChanged() {
        if table.rowSizeStyle != Theme.listRowSize {
            table.rowSizeStyle = Theme.listRowSize
        }
        reload()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        table.sizeLastColumnToFit()
    }

    func show(_ place: Place) {
        self.place = place
        reload()
    }

    func reload() {
        switch place {
        case .directMessages:
            serverHeader.configure(title: "Direct Messages", interactive: false, showAddDM: true)
            items = store.privateChannels.map { .channel($0) }
        case .guild(let id):
            let name = store.guilds[id]?.name ?? ""
            serverHeader.configure(title: name, interactive: !name.isEmpty, showAddDM: false)
            items = store.channelList(guildID: id)
        }
        rows = buildRows()
        table.reloadData()
        emptyLabel.stringValue = place == .directMessages ? "No Direct Messages" : "No Channels You Can See"
        emptyLabel.isHidden = !rows.isEmpty
        if let focused = store.focusedChannelID { select(focused) }
        refreshVoiceBar()
    }

    func voiceMembersChanged() {
        guard case .guild = place else { return }
        let oldKeys = rows.map(\.key)
        rows = buildRows()
        guard rows.map(\.key) != oldKeys else {
            refreshVisibleRows()
            return
        }
        table.reloadData()
        if let focused = store.focusedChannelID { select(focused, scroll: false) }
    }

    private func buildRows() -> [Row] {
        var unnamed: [Snowflake: [Snowflake]] = [:]
        var built: [Row] = []
        var activeCategoryCollapsed = false
        let currentGuildID: Snowflake? = {
            if case .guild(let g) = place { return g }
            return nil
        }()
        let hideMuted = currentGuildID.map { Settings.hiddenMutedGuilds.contains($0) } ?? false

        for item in items {
            switch item {
            case .category(let cat):
                activeCategoryCollapsed = collapsedCategories.contains(cat.id)
                built.append(.item(item))

            case .channel(let ch):
                let muted = store.isChannelMuted(ch.id)
                let keepImportant = ch.id == store.focusedChannelID || store.mentionCount(ch.id) > 0
                if hideMuted && muted && !keepImportant { continue }
                // Collapsed categories still reveal focused channels or channels with unread mentions.
                if activeCategoryCollapsed && ch.parentId != nil {
                    let keep = keepImportant || (store.isUnread(ch.id) && !muted)
                    guard keep else { continue }
                }
                built.append(.item(item))
                if !ch.isForumOrMedia, let gid = ch.guildId {
                    let threads = store.activeThreads(in: gid).filter { $0.parentId == ch.id }
                    for t in threads {
                        built.append(.thread(t))
                    }
                }

            case .voiceChannel(let ch):
                guard let guildID = ch.guildId else {
                    built.append(.item(item))
                    continue
                }
                let members = store.voiceStates(in: ch.id, guildID: guildID)
                let muted = store.isChannelMuted(ch.id)
                if hideMuted && muted && members.isEmpty && ch.id != voice.channelID && ch.id != store.focusedChannelID {
                    continue
                }
                if activeCategoryCollapsed && ch.parentId != nil && members.isEmpty && ch.id != voice.channelID {
                    continue
                }
                unnamed[guildID, default: []] += members.filter { knownName(of: $0, in: guildID) == nil }.map(\.userId)
                let sorted = members.sorted {
                    name(of: $0, in: guildID).localizedCaseInsensitiveCompare(name(of: $1, in: guildID)) == .orderedAscending
                }
                built.append(.item(item))
                built.append(contentsOf: sorted.map { .member($0, guildID: guildID) })
            }
        }
        for (guildID, userIDs) in unnamed where !userIDs.isEmpty { onMissingNames?(guildID, userIDs) }
        return built
    }

    func refreshIndicators() {
        if place == .directMessages, channelIDs != store.privateChannels.map(\.id) {
            reload()
            return
        }
        refreshVisibleRows()
    }

    func voiceChanged() {
        refreshVisibleRows()
        refreshVoiceBar()
    }

    func refreshPresence(_ userID: Snowflake) {
        guard place == .directMessages else { return }
        table.enumerateAvailableRowViews { rowView, row in
            guard row < rows.count, case .item(.channel(let channel)) = rows[row], channel.kind == .dm,
                  channel.recipients?.contains(where: { $0.id == userID }) == true,
                  let cell = rowView.view(atColumn: 0) as? ChannelCell else { return }
            configure(cell, rows[row])
        }
    }

    func select(_ channelID: Snowflake, scroll: Bool = true) {
        guard let row = rows.firstIndex(where: {
            switch $0 {
            case .item(.channel(let c)): return c.id == channelID
            case .item(.voiceChannel(let c)): return c.id == channelID
            case .thread(let t): return t.id == channelID
            default: return false
            }
        }) else { return }
        suppressSelection = true
        table.selectRowIndexes([row], byExtendingSelection: false)
        if scroll { table.scrollRowToVisible(row) }
        suppressSelection = false
    }

    private func refreshVisibleRows() {
        table.enumerateAvailableRowViews { rowView, row in
            guard row < rows.count, let cell = rowView.view(atColumn: 0) as? ChannelCell else { return }
            configure(cell, rows[row])
        }
    }

    private func refreshVoiceBar() {
        guard voice.isInCall, let channelID = voice.channelID else {
            showVoiceBar(false)
            return
        }
        let channel = store.channel(channelID)
        let guild = voice.guildID.flatMap { store.guilds[$0] }
        voiceBar.update(status: voice.status, place: [channel?.displayName, guild?.name].compactMap { $0 }.joined(separator: " · "),
                        muted: voice.muted || voice.deafened, deafened: voice.deafened,
                        serverMuted: voice.serverMuted, serverDeafened: voice.serverDeafened,
                        isSharingScreen: voice.streamStatus.isHosting)
        showVoiceBar(true)
    }

    private func showVoiceBar(_ show: Bool) {
        guard voiceBar.isHidden == show else { return }
        voiceBar.isHidden = !show
        listToBottom.isActive = !show
        listToBar.isActive = show
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: show ? 6 : (AccountBar.height + 16), right: 0)
    }

    // MARK: - Server Header Dropdown Menu (`UI-1`)

    private func showServerMenu(from anchor: NSView) {
        guard case .guild(let guildID) = place else { return }
        let menu = NSMenu()

        if store.canCreateAnyInvite(in: guildID) {
            menu.addItem(ActionMenuItem("Invite People…", symbol: "person.badge.plus") { [weak self] in
                self?.onInviteToGuild?(guildID)
            })
        }
        menu.addItem(ActionMenuItem("Server Settings…", symbol: "gearshape") { [weak self] in
            self?.onOpenServerSettings?(guildID)
        })
        if store.canManageChannels(in: guildID) {
            menu.addItem(ActionMenuItem("Create Channel…", symbol: "plus.circle") { [weak self] in
                self?.onCreateChannel?(guildID, nil, false)
            })
            menu.addItem(ActionMenuItem("Create Category…", symbol: "folder.badge.plus") { [weak self] in
                self?.onCreateChannel?(guildID, nil, true)
            })
        }
        menu.addItem(ActionMenuItem("Private Security (Tier 3/4)…", symbol: "lock.shield") { [weak self] in
            self?.onOpenPrivateSecurity?()
        })

        menu.addItem(.separator())
        menu.addItem(makeGuildMuteMenu(guildID: guildID))
        menu.addItem(makeGuildNotifMenu(guildID: guildID))
        menu.addItem(ActionMenuItem("Edit Server Nickname…", symbol: "pencil") { [weak self] in
            self?.onEditServerNickname?(guildID)
        })

        let hiddenSet = Settings.hiddenMutedGuilds
        let hideItem = ActionMenuItem("Hide Muted Channels", symbol: "eye.slash") {
            var next = Settings.hiddenMutedGuilds
            if next.contains(guildID) { next.remove(guildID) } else { next.insert(guildID) }
            Settings.hiddenMutedGuilds = next
        }
        hideItem.state = hiddenSet.contains(guildID) ? .on : .off
        menu.addItem(hideItem)

        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Mark Server as Read", symbol: "checkmark.circle",
                                    enabled: store.guildHasUnread(guildID)) { [weak self] in
            self?.onMarkGuildRead?(guildID)
        })

        let copyMenu = NSMenu(title: "Copy Server Info")
        copyMenu.addItem(ActionMenuItem("Copy Server Link", symbol: "link") {
            Pasteboard.copy("https://discord.com/channels/\(guildID)")
        })
        if Settings.developerMode {
            copyMenu.addItem(ActionMenuItem("Copy Server ID", symbol: "doc.on.doc") {
                Pasteboard.copy(guildID)
            })
        }
        let copyItem = NSMenuItem(title: "Copy Server Info", action: nil, keyEquivalent: "")
        copyItem.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        copyItem.submenu = copyMenu
        menu.addItem(copyItem)

        if !store.isServerOwner(in: guildID) {
            menu.addItem(.separator())
            menu.addItem(ActionMenuItem("Leave Server…", symbol: "rectangle.portrait.and.arrow.right") { [weak self] in
                self?.onLeaveGuild?(guildID)
            })
        }

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + 4), in: anchor)
    }

    private func makeGuildMuteMenu(guildID: Snowflake) -> NSMenuItem {
        let muted = store.isGuildMuted(guildID)
        let sub = NSMenu(title: "Mute Server")
        if muted {
            sub.addItem(ActionMenuItem("Unmute Server", symbol: "bell") { [weak self] in
                self?.onMuteGuild?(guildID, false, nil)
            })
        } else {
            sub.addItem(ActionMenuItem("For 15 Minutes") { [weak self] in self?.onMuteGuild?(guildID, true, 15 * 60) })
            sub.addItem(ActionMenuItem("For 1 Hour") { [weak self] in self?.onMuteGuild?(guildID, true, 60 * 60) })
            sub.addItem(ActionMenuItem("For 8 Hours") { [weak self] in self?.onMuteGuild?(guildID, true, 8 * 60 * 60) })
            sub.addItem(ActionMenuItem("For 24 Hours") { [weak self] in self?.onMuteGuild?(guildID, true, 24 * 60 * 60) })
            sub.addItem(ActionMenuItem("Until I Turn It Back On") { [weak self] in self?.onMuteGuild?(guildID, true, nil) })
        }
        let item = NSMenuItem(title: muted ? "Server Muted" : "Mute Server", action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: muted ? "bell.slash.fill" : "bell.slash", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        item.submenu = sub
        return item
    }

    private func makeGuildNotifMenu(guildID: Snowflake) -> NSMenuItem {
        let current = store.userGuildSettings(for: guildID)?.messageNotifications ?? 1
        let sub = NSMenu(title: "Notification Settings")
        for (level, title) in [(0, "All Messages"), (1, "Only @mentions"), (2, "Nothing")] {
            let mi = ActionMenuItem(title) { [weak self] in
                self?.onSetGuildNotifications?(guildID, level)
            }
            mi.state = current == level ? .on : .off
            sub.addItem(mi)
        }
        let item = NSMenuItem(title: "Notification Settings", action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "bell.badge", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        item.submenu = sub
        return item
    }

    private func makeChannelMuteMenu(channelID: Snowflake, guildID: Snowflake) -> NSMenuItem {
        let muted = store.isChannelMuted(channelID)
        let sub = NSMenu(title: "Mute Channel")
        if muted {
            sub.addItem(ActionMenuItem("Unmute Channel", symbol: "bell") { [weak self] in
                self?.onMuteChannel?(channelID, guildID, false, nil)
            })
        } else {
            sub.addItem(ActionMenuItem("For 15 Minutes") { [weak self] in self?.onMuteChannel?(channelID, guildID, true, 15 * 60) })
            sub.addItem(ActionMenuItem("For 1 Hour") { [weak self] in self?.onMuteChannel?(channelID, guildID, true, 60 * 60) })
            sub.addItem(ActionMenuItem("For 8 Hours") { [weak self] in self?.onMuteChannel?(channelID, guildID, true, 8 * 60 * 60) })
            sub.addItem(ActionMenuItem("For 24 Hours") { [weak self] in self?.onMuteChannel?(channelID, guildID, true, 24 * 60 * 60) })
            sub.addItem(ActionMenuItem("Until I Turn It Back On") { [weak self] in self?.onMuteChannel?(channelID, guildID, true, nil) })
        }
        let item = NSMenuItem(title: muted ? "Channel Muted" : "Mute Channel", action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: muted ? "bell.slash.fill" : "bell.slash", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        item.submenu = sub
        return item
    }

    private func makeChannelNotifMenu(channelID: Snowflake, guildID: Snowflake) -> NSMenuItem {
        let current = store.userGuildSettings(for: guildID)?.channelOverrides.first(where: { $0.channelId == channelID })?.messageNotifications ?? 3
        let sub = NSMenu(title: "Notification Settings")
        for (level, title) in [(3, "Use Server Default"), (0, "All Messages"), (1, "Only @mentions"), (2, "Nothing")] {
            let mi = ActionMenuItem(title) { [weak self] in
                self?.onSetChannelNotifications?(channelID, guildID, level)
            }
            mi.state = current == level ? .on : .off
            sub.addItem(mi)
        }
        let item = NSMenuItem(title: "Notification Settings", action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "bell.badge", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        item.submenu = sub
        return item
    }

    private func toggleCategory(_ categoryID: Snowflake) {
        if collapsedCategories.contains(categoryID) {
            collapsedCategories.remove(categoryID)
        } else {
            collapsedCategories.insert(categoryID)
        }
        Settings.collapsedCategories = collapsedCategories
        rows = buildRows()
        table.reloadData()
        if let focused = store.focusedChannelID { select(focused, scroll: false) }
    }

    private func knownName(of state: VoiceState, in guildID: Snowflake) -> String? {
        state.displayName ?? store.memberName(state.userId, in: guildID) ?? store.user(state.userId)?.displayName
    }

    private func name(of state: VoiceState, in guildID: Snowflake) -> String {
        knownName(of: state, in: guildID) ?? "Someone"
    }

    private func configure(_ cell: ChannelCell, _ row: Row) {
        cell.onCreateInCategory = nil
        cell.onToggleCategory = nil
        cell.onInviteChannel = nil
        cell.onEditChannel = nil
        cell.onOpenVoiceChat = nil

        switch row {
        case .item(let item):
            var inCall = false
            var canManage = false
            var canInvite = false
            var isPrivateRole = false
            var isE2EE = false
            var isCollapsed = false
            var isMuted = false

            switch item {
            case .category(let c):
                isCollapsed = collapsedCategories.contains(c.id)
                if let gid = c.guildId {
                    canManage = store.canManageChannels(in: gid)
                    cell.onCreateInCategory = { [weak self] in
                        self?.onCreateChannel?(gid, c.id, false)
                    }
                }
                cell.onToggleCategory = { [weak self] in
                    self?.toggleCategory(c.id)
                }
            case .channel(let c):
                isMuted = store.isChannelMuted(c.id)
                if !c.isPrivate {
                    canManage = store.canManageChannel(c.id)
                    canInvite = store.canCreateInvite(in: c.id)
                    isPrivateRole = store.isRoleRestrictedChannel(c.id)
                    isE2EE = isPrivateE2EEChannel?(c.id) ?? false
                    cell.onInviteChannel = { [weak self] in self?.onInviteToChannel?(c.id) }
                    cell.onEditChannel = { [weak self] in self?.onEditChannel?(c.id) }
                }
            case .voiceChannel(let c):
                inCall = c.id == voice.channelID
                isMuted = store.isChannelMuted(c.id)
                canManage = store.canManageChannel(c.id)
                canInvite = store.canCreateInvite(in: c.id)
                isPrivateRole = store.isRoleRestrictedChannel(c.id)
                cell.onOpenVoiceChat = { [weak self] in self?.onOpenVoiceChat?(c.id) }
                cell.onInviteChannel = { [weak self] in self?.onInviteToChannel?(c.id) }
                cell.onEditChannel = { [weak self] in self?.onEditChannel?(c.id) }
            }

            cell.configure(
                item, store: store, inCall: inCall, size: table.effectiveRowSizeStyle,
                isCollapsed: isCollapsed, canManage: canManage, canInvite: canInvite,
                isRoleRestricted: isPrivateRole, isE2EE: isE2EE, isMuted: isMuted
            )
            cell.setAccessibilityCustomActions(nil)

        case .thread(let thread):
            cell.configureThread(thread, store: store, size: table.effectiveRowSizeStyle)
            cell.setAccessibilityCustomActions(nil)

        case .member(let state, let guildID):
            let user = state.member?.user ?? store.memberUser(state.userId, in: guildID)
                ?? User(id: state.userId, username: "")
            let locallyMuted = state.userId != store.me?.id && Settings.peerVolume(for: state.userId) <= 0.001
            cell.configureMember(name: name(of: state, in: guildID), user: user, size: table.effectiveRowSizeStyle,
                                 speaking: voice.speaking.contains(state.userId), state: state,
                                 locallyMuted: locallyMuted)
            let userID = state.userId
            cell.setAccessibilityCustomActions([NSAccessibilityCustomAction(name: "Show Profile") { [weak self] in
                self?.showProfile(userID: userID, guildID: guildID)
                return true
            }])
        }
    }

    // MARK: - Right-click menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow
        guard row >= 0, row < rows.count else { return }
        menuItems(for: rows[row]).forEach { menu.addItem($0) }
    }

    private func menuItems(for row: Row) -> [NSMenuItem] {
        switch row {
        case .item(.channel(let c)):
            var items: [NSMenuItem] = [
                ActionMenuItem("Mark as Read", symbol: "checkmark.circle", enabled: store.isUnread(c.id)) { [weak self] in
                    self?.onMarkRead?(c.id)
                },
            ]
            if !c.isPrivate {
                if let gid = c.guildId {
                    items.append(makeChannelMuteMenu(channelID: c.id, guildID: gid))
                    items.append(makeChannelNotifMenu(channelID: c.id, guildID: gid))
                }
                if store.canCreateInvite(in: c.id) {
                    items.append(ActionMenuItem("Invite People…", symbol: "person.badge.plus") { [weak self] in
                        self?.onInviteToChannel?(c.id)
                    })
                }
                if store.canManageChannel(c.id) {
                    items.append(ActionMenuItem("Edit Channel…", symbol: "gearshape") { [weak self] in
                        self?.onEditChannel?(c.id)
                    })
                }
            }
            items += [
                .separator(),
                ActionMenuItem("Copy Link", symbol: "link") {
                    Pasteboard.copy(DiscordLink.channel(c.id, guildID: c.guildId))
                },
            ]
            if Settings.developerMode {
                items.append(ActionMenuItem("Copy Channel ID", symbol: "doc.on.doc") {
                    Pasteboard.copy(c.id)
                })
            }
            if !c.isPrivate, store.canManageChannel(c.id) {
                items += [
                    .separator(),
                    ActionMenuItem("Delete Channel…", symbol: "trash") { [weak self] in
                        self?.onDeleteChannel?(c.id)
                    },
                ]
            }
            if c.kind == .groupDM {
                items += [
                    .separator(),
                    ActionMenuItem("Add Friend to Group…", symbol: "person.badge.plus") { [weak self] in
                        self?.onAddGroupDMRecipient?(c.id)
                    },
                    ActionMenuItem("Rename Group…", symbol: "pencil") { [weak self] in
                        self?.onRenameGroupDM?(c.id)
                    },
                    ActionMenuItem("Leave Group…", symbol: "rectangle.portrait.and.arrow.right") { [weak self] in
                        self?.onCloseOrLeaveDM?(c.id)
                    },
                ]
            } else if c.kind == .dm {
                if let recipient = c.recipients?.first {
                    items += [.separator(), ActionMenuItem("Show \(recipient.displayName)'s Profile", symbol: "person.crop.circle") { [weak self] in
                        guard let self, let index = self.rows.firstIndex(where: { if case .item(.channel(let x)) = $0 { return x.id == c.id }; return false })
                        else { return }
                        self.onShowProfile?(recipient.id, nil, self.table.rect(ofRow: index), self.table)
                    }]
                }
                items.append(ActionMenuItem("Close DM", symbol: "xmark.circle") { [weak self] in
                    self?.onCloseOrLeaveDM?(c.id)
                })
            }
            return items

        case .item(.voiceChannel(let c)):
            let inCall = voice.channelID == c.id
            let joinOrLeave: NSMenuItem = inCall
                ? ActionMenuItem("Disconnect", symbol: "phone.down.fill") { [weak self] in self?.voice.leave() }
                : ActionMenuItem("Join Voice", symbol: "speaker.wave.2.fill") { [weak self] in self?.onJoinVoice?(c) }
            var items: [NSMenuItem] = [
                joinOrLeave,
                ActionMenuItem("Open Chat", symbol: "bubble.left") { [weak self] in self?.onOpenVoiceChat?(c.id) },
            ]
            if let gid = c.guildId {
                items.append(makeChannelMuteMenu(channelID: c.id, guildID: gid))
            }
            if store.canCreateInvite(in: c.id) {
                items.append(ActionMenuItem("Invite People…", symbol: "person.badge.plus") { [weak self] in
                    self?.onInviteToChannel?(c.id)
                })
            }
            if store.canManageChannel(c.id) {
                items.append(ActionMenuItem("Edit Channel…", symbol: "gearshape") { [weak self] in
                    self?.onEditChannel?(c.id)
                })
            }
            items += [
                .separator(),
                ActionMenuItem("Copy Link", symbol: "link") { Pasteboard.copy(DiscordLink.channel(c.id, guildID: c.guildId)) },
            ]
            if Settings.developerMode {
                items.append(ActionMenuItem("Copy Channel ID", symbol: "doc.on.doc") { Pasteboard.copy(c.id) })
            }
            if store.canManageChannel(c.id) {
                items += [
                    .separator(),
                    ActionMenuItem("Delete Channel…", symbol: "trash") { [weak self] in
                        self?.onDeleteChannel?(c.id)
                    },
                ]
            }
            return items

        case .item(.category(let c)):
            let collapsed = collapsedCategories.contains(c.id)
            var items: [NSMenuItem] = [
                ActionMenuItem(collapsed ? "Expand Category" : "Collapse Category",
                               symbol: collapsed ? "chevron.down" : "chevron.right") { [weak self] in
                    self?.toggleCategory(c.id)
                },
            ]
            if let gid = c.guildId, store.canManageChannels(in: gid) {
                items.append(ActionMenuItem("Create Channel…", symbol: "plus.circle") { [weak self] in
                    self?.onCreateChannel?(gid, c.id, false)
                })
                items.append(ActionMenuItem("Edit Category…", symbol: "gearshape") { [weak self] in
                    self?.onEditChannel?(c.id)
                })
            }
            if Settings.developerMode {
                items += [
                    .separator(),
                    ActionMenuItem("Copy Category ID", symbol: "doc.on.doc") { Pasteboard.copy(c.id) },
                ]
            }
            if store.canManageChannel(c.id) {
                items += [
                    .separator(),
                    ActionMenuItem("Delete Category…", symbol: "trash") { [weak self] in
                        self?.onDeleteChannel?(c.id)
                    },
                ]
            }
            return items

        case .thread(let t):
            var items: [NSMenuItem] = [
                ActionMenuItem("Mark as Read", symbol: "checkmark.circle", enabled: store.isUnread(t.id)) { [weak self] in
                    self?.onMarkRead?(t.id)
                },
                .separator(),
                ActionMenuItem("Copy Link", symbol: "link") {
                    Pasteboard.copy(DiscordLink.channel(t.id, guildID: t.guildId))
                },
            ]
            if Settings.developerMode {
                items.append(ActionMenuItem("Copy Thread ID", symbol: "doc.on.doc") {
                    Pasteboard.copy(t.id)
                })
            }
            return items

        case .member(let state, let guildID):
            let userID = state.userId
            let user = store.memberUser(userID, in: guildID)
            var items: [NSMenuItem] = [
                ActionMenuItem("Show Profile", symbol: "person.crop.circle") { [weak self] in
                    self?.showProfile(userID: userID, guildID: guildID)
                },
            ]
            if userID != store.me?.id {
                if state.selfStream, let vcID = state.channelId {
                    let streamKey = StreamKey(guildID: guildID, channelID: vcID, userID: userID).rawValue
                    let streamerName = name(of: state, in: guildID)
                    items.insert(ActionMenuItem("Watch Stream", symbol: "tv.fill") { [weak self] in
                        self?.onWatchStream?(streamKey, streamerName)
                    }, at: 0)
                }
                items.append(ActionMenuItem("Message", symbol: "bubble.left") { [weak self] in
                    self?.onMessageUser?(userID)
                })
                // Per-User Volume & Local Mute (`V-01`)
                let currentVol = Settings.peerVolume(for: userID)
                let volMenu = NSMenu(title: "User Volume")
                let presets: [(String, Float)] = [
                    ("Mute Locally (0%)", 0.0),
                    ("25%", 0.25),
                    ("50%", 0.5),
                    ("75%", 0.75),
                    ("100% (Default)", 1.0),
                    ("150%", 1.5),
                    ("200%", 2.0),
                ]
                for (title, val) in presets {
                    let mi = ActionMenuItem(title) { [weak self] in
                        self?.voice.setPeerVolume(userID, volume: val)
                        self?.refreshVisibleRows()
                    }
                    mi.state = abs(currentVol - val) < 0.05 ? .on : .off
                    volMenu.addItem(mi)
                }
                let volItem = NSMenuItem(title: currentVol <= 0.001 ? "User Volume (Muted)" : "User Volume (\(Int(round(currentVol * 100)))%)",
                                         action: nil, keyEquivalent: "")
                volItem.image = NSImage(systemSymbolName: currentVol <= 0.001 ? "speaker.slash" : "speaker.wave.2",
                                        accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
                volItem.submenu = volMenu
                items.append(volItem)

                // Voice Moderation (`V-04`)
                let canMute = store.canMuteMembers(in: guildID)
                let canDeaf = store.canDeafenMembers(in: guildID)
                let canMove = store.canMoveMembers(in: guildID)
                if canMute || canDeaf || canMove {
                    items.append(.separator())
                    if canMute {
                        items.append(ActionMenuItem(state.mute ? "Remove Server Mute" : "Server Mute",
                                                    symbol: state.mute ? "mic" : "mic.slash") { [weak self] in
                            self?.onVoiceModMute?(userID, guildID, !state.mute)
                        })
                    }
                    if canDeaf {
                        items.append(ActionMenuItem(state.deaf ? "Remove Server Deafen" : "Server Deafen",
                                                    symbol: state.deaf ? "speaker.wave.2" : "speaker.slash") { [weak self] in
                            self?.onVoiceModDeafen?(userID, guildID, !state.deaf)
                        })
                    }
                    if canMove {
                        let voiceChannels = store.channelList(guildID: guildID).compactMap { item -> Channel? in
                            if case .voiceChannel(let vc) = item, vc.id != state.channelId { return vc }
                            return nil
                        }
                        if !voiceChannels.isEmpty {
                            let moveMenu = NSMenu(title: "Move to Channel")
                            for vc in voiceChannels {
                                moveMenu.addItem(ActionMenuItem(vc.displayName, symbol: "speaker.wave.2") { [weak self] in
                                    self?.onVoiceModMove?(userID, guildID, vc.id)
                                })
                            }
                            let moveItem = NSMenuItem(title: "Move to Channel", action: nil, keyEquivalent: "")
                            moveItem.image = NSImage(systemSymbolName: "arrow.right.arrow.left", accessibilityDescription: nil)?
                                .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
                            moveItem.submenu = moveMenu
                            items.append(moveItem)
                        }
                        items.append(ActionMenuItem("Disconnect from Voice", symbol: "phone.down") { [weak self] in
                            self?.onVoiceModMove?(userID, guildID, nil)
                        })
                    }
                }
            }
            if let username = user?.username, !username.isEmpty {
                items += [
                    .separator(),
                    ActionMenuItem("Copy Username", symbol: "at") { Pasteboard.copy(username) },
                ]
            }
            if Settings.developerMode {
                items.append(ActionMenuItem("Copy User ID", symbol: "doc.on.doc") { Pasteboard.copy(userID) })
            }
            return items
        }
    }

    private func showProfile(userID: Snowflake, guildID: Snowflake) {
        guard let row = rows.firstIndex(where: { if case .member(let s, let g) = $0 { return s.userId == userID && g == guildID }; return false })
        else { return }
        table.scrollRowToVisible(row)
        onShowProfile?(userID, guildID, table.rect(ofRow: row), table)
    }

    @objc private func rowClicked() {
        let row = table.clickedRow
        guard row >= 0, row < rows.count else { return }
        switch rows[row] {
        case .item(.category(let cat)):
            toggleCategory(cat.id)
            return
        case .member(let state, let guildID):
            onShowProfile?(state.userId, guildID, table.rect(ofRow: row), table)
            if let focused = store.focusedChannelID { select(focused, scroll: false) }
            return
        case .item(.voiceChannel):
            join(row: row)
            return
        case .item(.channel), .thread:
            break
        }
    }

    private func activateSelectedRow() {
        let row = table.selectedRow
        if row >= 0, row < rows.count, case .member(let state, let guildID) = rows[row] {
            showProfile(userID: state.userId, guildID: guildID)
            return
        }
        join(row: row)
    }

    private func join(row: Int) {
        guard row >= 0, row < rows.count, case .item(.voiceChannel(let channel)) = rows[row] else { return }
        onJoinVoice?(channel)
        if let focused = store.focusedChannelID { select(focused, scroll: false) }
    }

    // MARK: - Drag-and-Drop Channel & Category Reordering (`UI-3`)

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard case .guild(let guildID) = place, store.canManageChannels(in: guildID),
              row >= 0, row < rows.count else { return nil }
        let channelID: Snowflake
        switch rows[row] {
        case .item(.channel(let c)), .item(.voiceChannel(let c)), .item(.category(let c)):
            channelID = c.id
        case .member, .thread:
            return nil
        }
        let item = NSPasteboardItem()
        item.setString(channelID, forType: .duhcordChannelRow)
        return item
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard case .guild(let guildID) = place, store.canManageChannels(in: guildID),
              info.draggingPasteboard.string(forType: .duhcordChannelRow) != nil else { return [] }
        if dropOperation == .on {
            // Allow dropping a channel directly onto a category header to reparent it into that category.
            if row >= 0, row < rows.count, case .item(.category) = rows[row] {
                return .move
            }
            tableView.setDropRow(row, dropOperation: .above)
        }
        return .move
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        guard case .guild(let guildID) = place, store.canManageChannels(in: guildID),
              let draggedID = info.draggingPasteboard.string(forType: .duhcordChannelRow),
              let dragged = store.channel(draggedID) else { return false }

        if dragged.kind == .category {
            return reorderCategory(dragged, dropRow: row, in: guildID)
        } else {
            return reorderChannel(dragged, dropRow: row, dropOperation: dropOperation, in: guildID)
        }
    }

    private func reorderCategory(_ dragged: Channel, dropRow: Int, in guildID: Snowflake) -> Bool {
        var categories = store.categories(in: guildID)
        guard let fromIdx = categories.firstIndex(where: { $0.id == dragged.id }) else { return false }
        let targetCatBefore = rows.prefix(max(0, min(dropRow, rows.count))).compactMap { row -> Snowflake? in
            if case .item(.category(let c)) = row, c.id != dragged.id { return c.id }
            return nil
        }.last
        categories.remove(at: fromIdx)
        let insertIdx: Int
        if let targetCatBefore, let idx = categories.firstIndex(where: { $0.id == targetCatBefore }) {
            insertIdx = idx + 1
        } else {
            insertIdx = 0
        }
        categories.insert(dragged, at: min(insertIdx, categories.count))
        let updates = categories.enumerated().map { idx, cat in
            RESTClient.ChannelPositionUpdate(id: cat.id, position: idx)
        }
        onReorderChannels?(guildID, updates)
        return true
    }

    private func reorderChannel(_ dragged: Channel, dropRow: Int, dropOperation: NSTableView.DropOperation,
                                in guildID: Snowflake) -> Bool {
        let targetParentID: Snowflake?
        if dropOperation == .on, dropRow >= 0, dropRow < rows.count, case .item(.category(let cat)) = rows[dropRow] {
            targetParentID = cat.id
        } else {
            // Find the nearest category header above dropRow
            var foundCat: Snowflake?
            let bound = min(dropRow, rows.count)
            for idx in stride(from: bound - 1, through: 0, by: -1) {
                if case .item(.category(let cat)) = rows[idx] {
                    foundCat = cat.id
                    break
                }
            }
            targetParentID = foundCat
        }

        // Source all siblings from the store so collapsed or filtered channels aren't omitted from position numbering.
        let sameKindIsVoice = dragged.isVoice
        var siblings: [Channel] = store.channelList(guildID: guildID).compactMap { item -> Channel? in
            switch item {
            case .channel(let c), .voiceChannel(let c):
                guard c.parentId == targetParentID, c.isVoice == sameKindIsVoice, c.id != dragged.id else { return nil }
                return c
            case .category:
                return nil
            }
        }
        var visibleSiblingsBeforeDrop: [Snowflake] = []
        for (idx, r) in rows.enumerated() where idx < dropRow {
            let ch: Channel
            switch r {
            case .item(.channel(let c)): ch = c
            case .item(.voiceChannel(let c)): ch = c
            default: continue
            }
            if ch.parentId == targetParentID, ch.isVoice == sameKindIsVoice, ch.id != dragged.id {
                visibleSiblingsBeforeDrop.append(ch.id)
            }
        }
        let insertionIndex: Int
        if dropOperation == .on {
            insertionIndex = siblings.count
        } else if let lastVisibleID = visibleSiblingsBeforeDrop.last,
                  let idx = siblings.firstIndex(where: { $0.id == lastVisibleID }) {
            insertionIndex = idx + 1
        } else {
            insertionIndex = 0
        }
        siblings.insert(dragged, at: min(insertionIndex, siblings.count))

        let updates = siblings.enumerated().map { pos, ch in
            RESTClient.ChannelPositionUpdate(
                id: ch.id,
                position: pos,
                parentID: ch.id == dragged.id ? .some(targetParentID) : nil,
                lockPermissions: nil
            )
        }
        onReorderChannels?(guildID, updates)
        return true
    }

    // MARK: - NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: ChannelCell.identifier, owner: nil) as? ChannelCell ?? ChannelCell()
        configure(cell, rows[row])
        return cell
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        switch rows[row] {
        case .member:
            return max(tableView.rowHeight, Theme.IconSize.listAvatar + Theme.Spacing.related)
        case .item(.channel(let channel)) where channel.isPrivate:
            return max(tableView.rowHeight, Theme.IconSize.dmAvatar + Theme.Spacing.related)
        default:
            return tableView.rowHeight
        }
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .item(.category) = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        switch rows[row] {
        case .item(.channel), .item(.voiceChannel), .thread, .member: return true
        default: return false
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !suppressSelection, table.selectedRow >= 0 else { return }
        switch rows[table.selectedRow] {
        case .item(.channel(let c)):
            onSelect?(c.id)
        case .thread(let t):
            onSelect?(t.id)
        default:
            break
        }
    }
}

// MARK: - Server Header Pull-Down Button (`UI-1`)

@MainActor
private final class ServerHeaderButton: NSView {
    var onClick: ((NSView) -> Void)?
    var onAddDM: (() -> Void)?

    private let titleLabel = NSTextField(labelWithString: "")
    private let chevron = NSImageView()
    private let addDMButton = HoverIconButton(symbol: "plus", label: "New Group DM", pointSize: 12, cornerRadius: 5)
    private var interactive = false
    private var hovered = false { didSet { refreshFill() } }
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6

        titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        chevron.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "Server Menu")?
            .withSymbolConfiguration(.init(pointSize: 10.5, weight: .semibold))
        chevron.contentTintColor = .secondaryLabelColor
        chevron.setContentHuggingPriority(.required, for: .horizontal)

        addDMButton.tintColor = .secondaryLabelColor
        addDMButton.isHidden = true
        addDMButton.onClick = { [weak self] _ in self?.onAddDM?() }

        [titleLabel, chevron, addDMButton].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            addSubview($0)
        }
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: chevron.leadingAnchor, constant: -6),
            chevron.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
            addDMButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            addDMButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            addDMButton.widthAnchor.constraint(equalToConstant: 22),
            addDMButton.heightAnchor.constraint(equalToConstant: 22),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(title: String, interactive: Bool, showAddDM: Bool = false) {
        self.interactive = interactive
        titleLabel.stringValue = title
        chevron.isHidden = !interactive
        addDMButton.isHidden = !showAddDM
        toolTip = interactive ? "Server Menu" : nil
        setAccessibilityElement(interactive)
        setAccessibilityRole(interactive ? .popUpButton : .staticText)
        setAccessibilityLabel(title)
        refreshFill()
        window?.invalidateCursorRects(for: self)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { if interactive { hovered = true } }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseDown(with event: NSEvent) {
        guard interactive else { return }
        onClick?(self)
    }

    override func resetCursorRects() {
        if interactive { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshFill()
    }

    private func refreshFill() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (interactive && hovered)
                ? NSColor.labelColor.withAlphaComponent(0.08).cgColor
                : NSColor.clear.cgColor
        }
    }
}

// MARK: - Channel Cell (Category `+`, Lock Badge, Hover Invite/Edit Icons)

@MainActor
private final class ChannelCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("ChannelCell")

    private enum Leading { case none, categoryChevron, icon, avatar, cluster }

    var onCreateInCategory: (() -> Void)?
    var onToggleCategory: (() -> Void)?
    var onInviteChannel: (() -> Void)?
    var onEditChannel: (() -> Void)?
    var onOpenVoiceChat: (() -> Void)?

    private let categoryChevron = NSImageView()
    private let icon = NSImageView()
    private let lockBadge = NSImageView()
    private let avatar = RemoteImageView()
    private let cluster = AvatarClusterView()
    private let statusDot = NSView()
    private let label = NSTextField(labelWithString: "")
    private let e2eeBadge = NSImageView()
    private let liveBadge = NSTextField(labelWithString: " LIVE ")
    private let badge = BadgeView()
    private let muteIcon = NSImageView()
    private let deafenIcon = NSImageView()
    private lazy var voiceIcons = NSStackView(views: [muteIcon, deafenIcon])

    // Inline management action buttons
    private let addCategoryChannelBtn = HoverIconButton(symbol: "plus", label: "Create Channel", pointSize: 11.5, cornerRadius: 4)
    private let voiceChatBtn = HoverIconButton(symbol: "bubble.left", label: "Open Chat", pointSize: 11.5, cornerRadius: 4)
    private let inviteBtn = HoverIconButton(symbol: "person.badge.plus", label: "Invite to Channel", pointSize: 11.5, cornerRadius: 4)
    private let editBtn = HoverIconButton(symbol: "gearshape", label: "Edit Channel", pointSize: 11.5, cornerRadius: 4)
    private lazy var hoverActions = NSStackView(views: [voiceChatBtn, inviteBtn, editBtn])

    private var labelAtStart: NSLayoutConstraint!
    private var labelAfterChevron: NSLayoutConstraint!
    private var labelAfterIcon: NSLayoutConstraint!
    private var labelAfterAvatar: NSLayoutConstraint!
    private var labelAfterCluster: NSLayoutConstraint!
    private var avatarLeadingFlush: NSLayoutConstraint!
    private var avatarLeadingIndented: NSLayoutConstraint!
    private var iconLeadingFlush: NSLayoutConstraint!
    private var iconLeadingIndented: NSLayoutConstraint!
    private var avatarWidth: NSLayoutConstraint!
    private var avatarHeight: NSLayoutConstraint!
    private var rowEmphasized = false
    private var isHovered = false
    private var showsVoiceChatAction = false
    private var showsInviteAction = false
    private var showsEditAction = false
    private var tracking: NSTrackingArea?

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        label.lineBreakMode = .byTruncatingTail

        categoryChevron.symbolConfiguration = .init(pointSize: 9.5, weight: .semibold)
        categoryChevron.contentTintColor = .secondaryLabelColor
        icon.symbolConfiguration = .init(pointSize: 12.5, weight: .medium)

        lockBadge.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "Private channel")?
            .withSymbolConfiguration(.init(pointSize: 7.5, weight: .bold))
        lockBadge.contentTintColor = .secondaryLabelColor
        lockBadge.isHidden = true

        e2eeBadge.image = NSImage(systemSymbolName: "lock.shield.fill", accessibilityDescription: "End-to-End Encrypted")?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        e2eeBadge.contentTintColor = .systemGreen
        e2eeBadge.isHidden = true

        liveBadge.font = NSFont.systemFont(ofSize: 9, weight: .bold)
        liveBadge.textColor = .white
        liveBadge.wantsLayer = true
        liveBadge.layer?.cornerRadius = 3
        liveBadge.layer?.backgroundColor = NSColor.systemRed.cgColor
        liveBadge.isHidden = true

        for (view, symbol, label) in [(muteIcon, "mic.slash.fill", "Muted"), (deafenIcon, "speaker.slash.fill", "Deafened")] {
            view.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            view.symbolConfiguration = .init(pointSize: 12, weight: .medium)
        }
        voiceIcons.spacing = Theme.Spacing.tight
        voiceIcons.setHuggingPriority(.required, for: .horizontal)

        addCategoryChannelBtn.tintColor = .secondaryLabelColor
        addCategoryChannelBtn.onClick = { [weak self] _ in self?.onCreateInCategory?() }
        addCategoryChannelBtn.isHidden = true

        voiceChatBtn.tintColor = .secondaryLabelColor
        voiceChatBtn.onClick = { [weak self] _ in self?.onOpenVoiceChat?() }
        inviteBtn.tintColor = .secondaryLabelColor
        inviteBtn.onClick = { [weak self] _ in self?.onInviteChannel?() }
        editBtn.tintColor = .secondaryLabelColor
        editBtn.onClick = { [weak self] _ in self?.onEditChannel?() }

        hoverActions.orientation = .horizontal
        hoverActions.spacing = 2
        hoverActions.setHuggingPriority(.required, for: .horizontal)
        hoverActions.isHidden = true

        avatar.layer?.borderColor = NSColor.systemGreen.cgColor
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4.5
        statusDot.layer?.borderWidth = 1.5
        statusDot.setAccessibilityElement(false)

        [categoryChevron, icon, lockBadge, avatar, cluster, statusDot, label, e2eeBadge, liveBadge, badge, voiceIcons,
         addCategoryChannelBtn, hoverActions].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            addSubview($0)
        }
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        voiceIcons.setContentCompressionResistancePriority(.required, for: .horizontal)
        hoverActions.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        labelAtStart = label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Theme.Spacing.tight)
        labelAfterChevron = label.leadingAnchor.constraint(equalTo: categoryChevron.trailingAnchor, constant: 4)
        labelAfterIcon = label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: Theme.Spacing.related)
        labelAfterAvatar = label.leadingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: Theme.Spacing.related)
        labelAfterCluster = label.leadingAnchor.constraint(equalTo: cluster.trailingAnchor, constant: Theme.Spacing.related)
        avatarLeadingFlush = avatar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Theme.Spacing.tight)
        avatarLeadingIndented = avatar.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: Theme.Spacing.related)
        iconLeadingFlush = icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Theme.Spacing.tight)
        iconLeadingIndented = icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Theme.Spacing.tight + 16)
        avatarWidth = avatar.widthAnchor.constraint(equalToConstant: Theme.IconSize.listAvatar)
        avatarHeight = avatar.heightAnchor.constraint(equalToConstant: Theme.IconSize.listAvatar)

        NSLayoutConstraint.activate([
            categoryChevron.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            categoryChevron.centerYAnchor.constraint(equalTo: centerYAnchor),
            categoryChevron.widthAnchor.constraint(equalToConstant: 12),

            iconLeadingFlush,
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: Theme.IconSize.sidebar),

            lockBadge.trailingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 2),
            lockBadge.topAnchor.constraint(equalTo: icon.topAnchor, constant: -2),

            avatar.centerYAnchor.constraint(equalTo: centerYAnchor),
            avatarWidth, avatarHeight,
            cluster.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Theme.Spacing.tight),
            cluster.centerYAnchor.constraint(equalTo: centerYAnchor),
            cluster.widthAnchor.constraint(equalToConstant: Theme.IconSize.dmAvatar),
            cluster.heightAnchor.constraint(equalToConstant: Theme.IconSize.dmAvatar),
            statusDot.trailingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: 1),
            statusDot.bottomAnchor.constraint(equalTo: avatar.bottomAnchor, constant: 1),
            statusDot.widthAnchor.constraint(equalToConstant: 9),
            statusDot.heightAnchor.constraint(equalToConstant: 9),

            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            e2eeBadge.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 4),
            e2eeBadge.centerYAnchor.constraint(equalTo: centerYAnchor),
            liveBadge.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 5),
            liveBadge.centerYAnchor.constraint(equalTo: centerYAnchor),

            badge.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: Theme.Spacing.tight),
            badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Theme.Spacing.related),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),

            voiceIcons.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: Theme.Spacing.tight),
            voiceIcons.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Theme.Spacing.related),
            voiceIcons.centerYAnchor.constraint(equalTo: centerYAnchor),

            addCategoryChannelBtn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            addCategoryChannelBtn.centerYAnchor.constraint(equalTo: centerYAnchor),
            addCategoryChannelBtn.widthAnchor.constraint(equalToConstant: 20),
            addCategoryChannelBtn.heightAnchor.constraint(equalToConstant: 20),

            hoverActions.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            hoverActions.centerYAnchor.constraint(equalTo: centerYAnchor),
            voiceChatBtn.widthAnchor.constraint(equalToConstant: 20),
            voiceChatBtn.heightAnchor.constraint(equalToConstant: 20),
            inviteBtn.widthAnchor.constraint(equalToConstant: 20),
            inviteBtn.heightAnchor.constraint(equalToConstant: 20),
            editBtn.widthAnchor.constraint(equalToConstant: 20),
            editBtn.heightAnchor.constraint(equalToConstant: 20),
        ])
        updateCutout()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func prepareForReuse() {
        super.prepareForReuse()
        isHovered = false
        refreshHoverButtons()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshHoverButtons()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshHoverButtons()
    }

    private func refreshHoverButtons() {
        let show = (isHovered || rowEmphasized) && (showsVoiceChatAction || showsInviteAction || showsEditAction)
        hoverActions.isHidden = !show
        voiceChatBtn.isHidden = !showsVoiceChatAction
        inviteBtn.isHidden = !showsInviteAction
        editBtn.isHidden = !showsEditAction
        badge.alphaValue = show ? 0 : 1
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            rowEmphasized = backgroundStyle == .emphasized
            updateCutout()
            refreshHoverButtons()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            avatar.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        }
        updateCutout()
    }

    private func updateCutout() {
        let color: NSColor = rowEmphasized ? .selectedContentBackgroundColor : .windowBackgroundColor
        statusDot.layer?.borderColor = color.cgColor
        cluster.setCutout(color)
    }

    private func use(_ leading: Leading, avatarSize: CGFloat = Theme.IconSize.listAvatar, indented: Bool = false) {
        categoryChevron.isHidden = leading != .categoryChevron
        icon.isHidden = leading != .icon
        lockBadge.isHidden = true
        avatar.isHidden = leading != .avatar
        cluster.isHidden = leading != .cluster
        statusDot.isHidden = true
        labelAtStart.isActive = leading == .none
        labelAfterChevron.isActive = leading == .categoryChevron
        labelAfterIcon.isActive = leading == .icon
        labelAfterAvatar.isActive = leading == .avatar
        labelAfterCluster.isActive = leading == .cluster
        iconLeadingFlush.isActive = !(leading == .icon && indented)
        iconLeadingIndented.isActive = leading == .icon && indented
        avatarLeadingFlush.isActive = !(leading == .avatar && indented)
        avatarLeadingIndented.isActive = leading == .avatar && indented
        avatarWidth.constant = avatarSize
        avatarHeight.constant = avatarSize
        avatar.cornerRadius = avatarSize / 2
        if leading != .avatar {
            avatar.setImage(nil, pointSize: .zero)
            avatar.layer?.borderWidth = 0
        }
        if leading != .cluster { cluster.clear() }
    }

    private func showAvatar(_ user: User, side: CGFloat) {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        avatar.setImage(MediaRequest.avatarURL(for: user, pixels: Int(side * scale)),
                        pointSize: NSSize(width: side, height: side))
    }

    private func showStatus(_ status: Presence.Status) {
        statusDot.isHidden = false
        statusDot.layer?.backgroundColor = ProfileText.statusColor(status).cgColor
        updateCutout()
    }

    func configure(_ item: ChannelListItem, store: Store, inCall: Bool, size: NSTableView.RowSizeStyle,
                   isCollapsed: Bool, canManage: Bool, canInvite: Bool, isRoleRestricted: Bool, isE2EE: Bool, isMuted: Bool) {
        voiceIcons.isHidden = true
        avatar.layer?.borderWidth = 0
        addCategoryChannelBtn.isHidden = true
        e2eeBadge.isHidden = true
        liveBadge.isHidden = true
        showsVoiceChatAction = false
        showsInviteAction = false
        showsEditAction = false
        alphaValue = isMuted ? 0.55 : 1.0

        switch item {
        case .category(let c):
            use(.categoryChevron)
            categoryChevron.image = NSImage(systemSymbolName: isCollapsed ? "chevron.right" : "chevron.down",
                                            accessibilityDescription: nil)
            label.stringValue = c.displayName.uppercased()
            setAccessibilityLabel(c.displayName + ", category" + (isCollapsed ? ", collapsed" : ""))
            label.font = Theme.captionFont.withWeight(.semibold)
            label.textColor = .secondaryLabelColor
            badge.count = 0
            addCategoryChannelBtn.isHidden = !canManage

        case .channel(let c):
            let unread = store.isUnread(c.id) && !isMuted
            if c.kind == .groupDM, let people = c.recipients, !people.isEmpty {
                use(.cluster)
                cluster.show(people)
            } else if c.kind == .dm {
                use(.avatar, avatarSize: Theme.IconSize.dmAvatar)
                if let user = c.recipients?.first {
                    showAvatar(user, side: Theme.IconSize.dmAvatar)
                    showStatus(store.presence(of: user.id)?.status ?? .offline)
                }
            } else if c.isPrivate {
                use(.none)
            } else {
                use(.icon)
                let symbolName: String
                if isMuted {
                    symbolName = "bell.slash"
                } else if c.kind == .forum {
                    symbolName = Theme.threadsSymbol
                } else if c.kind == .media {
                    symbolName = "photo.stack"
                } else if c.kind == .announcement {
                    symbolName = "megaphone"
                } else {
                    symbolName = "number"
                }
                icon.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Channel")
                icon.contentTintColor = unread ? .labelColor : .secondaryLabelColor
                lockBadge.isHidden = !isRoleRestricted
                e2eeBadge.isHidden = !isE2EE
                showsInviteAction = canInvite
                showsEditAction = canManage
            }
            label.stringValue = c.displayName
            label.font = Theme.listFont(for: size, bold: unread)
            label.textColor = isMuted ? .tertiaryLabelColor : (unread ? .labelColor : .secondaryLabelColor)
            badge.count = store.mentionCount(c.id)
            var spoken = c.displayName
            if c.kind == .groupDM {
                spoken += ", group direct message"
            } else if c.kind == .dm {
                spoken += ", direct message"
                if let user = c.recipients?.first {
                    spoken += ", " + ProfileText.status(store.presence(of: user.id)?.status ?? .offline)
                }
            } else {
                spoken += isRoleRestricted ? ", private text channel" : ", text channel"
            }
            if isMuted { spoken += ", muted" }
            if badge.count > 0 { spoken += ", \(badge.count) mention\(badge.count == 1 ? "" : "s")" } else if unread { spoken += ", unread" }
            setAccessibilityLabel(spoken)

        case .voiceChannel(let c):
            use(.icon)
            icon.image = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: "Voice channel")
            icon.contentTintColor = inCall ? .systemGreen : .secondaryLabelColor
            lockBadge.isHidden = !isRoleRestricted
            showsVoiceChatAction = true
            showsInviteAction = canInvite
            showsEditAction = canManage
            label.stringValue = c.displayName
            label.font = Theme.listFont(for: size, bold: inCall)
            label.textColor = inCall ? .labelColor : .secondaryLabelColor
            badge.count = store.mentionCount(c.id)
            setAccessibilityLabel(c.displayName + ", voice channel" + (inCall ? ", connected" : ""))
        }
        refreshHoverButtons()
    }

    func configureThread(_ thread: Channel, store: Store, size: NSTableView.RowSizeStyle) {
        voiceIcons.isHidden = true
        avatar.layer?.borderWidth = 0
        addCategoryChannelBtn.isHidden = true
        e2eeBadge.isHidden = true
        liveBadge.isHidden = true
        showsVoiceChatAction = false
        showsInviteAction = false
        showsEditAction = false
        alphaValue = 1.0
        use(.icon, indented: true)
        let unread = store.isUnread(thread.id)
        icon.image = NSImage(systemSymbolName: "arrow.turn.down.right", accessibilityDescription: "Thread")
        icon.contentTintColor = unread ? .labelColor : .tertiaryLabelColor
        label.stringValue = thread.displayName
        label.font = Theme.listFont(for: size, bold: unread)
        label.textColor = unread ? .labelColor : .secondaryLabelColor
        badge.count = store.mentionCount(thread.id)
        setAccessibilityLabel(thread.displayName + ", thread" + (unread ? ", unread" : ""))
        refreshHoverButtons()
    }

    func configureMember(name: String, user: User, size: NSTableView.RowSizeStyle, speaking: Bool,
                         state: VoiceState, locallyMuted: Bool = false) {
        let side = Theme.IconSize.listAvatar
        addCategoryChannelBtn.isHidden = true
        e2eeBadge.isHidden = true
        liveBadge.isHidden = !state.selfStream
        showsVoiceChatAction = false
        showsInviteAction = false
        showsEditAction = false
        alphaValue = locallyMuted ? 0.65 : 1.0
        use(.avatar, avatarSize: side, indented: true)
        showAvatar(user, side: side)
        avatar.layer?.borderWidth = speaking ? 2 : 0
        label.stringValue = name
        label.font = Theme.listFont(for: size)
        label.textColor = speaking ? .labelColor : .secondaryLabelColor
        badge.count = 0

        let muted = state.selfMute || state.mute || locallyMuted
        let deafened = state.selfDeaf || state.deaf
        muteIcon.isHidden = !muted
        deafenIcon.isHidden = !deafened
        muteIcon.contentTintColor = (state.mute || locallyMuted) ? .systemRed : .labelColor
        deafenIcon.contentTintColor = state.deaf ? .systemRed : .labelColor
        voiceIcons.isHidden = !(muted || deafened)

        var spoken = name + (speaking ? ", speaking" : "")
        if deafened { spoken += state.deaf ? ", deafened by a moderator" : ", deafened" }
        if muted { spoken += locallyMuted ? ", locally muted" : (state.mute ? ", muted by a moderator" : ", muted") }
        setAccessibilityLabel(spoken)
        refreshHoverButtons()
    }
}

/// Up to three profile pictures in one direct-message slot.
@MainActor
private final class AvatarClusterView: NSView {
    private let images = (0..<3).map { _ in RemoteImageView() }
    private var users: [User] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        for image in images {
            image.translatesAutoresizingMaskIntoConstraints = false
            image.setAccessibilityElement(false)
            addSubview(image)
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ users: [User]) {
        self.users = Array(users.prefix(3))
        needsLayout = true
    }

    func clear() {
        users = []
        for image in images {
            image.isHidden = true
            image.setImage(nil, pointSize: .zero)
        }
    }

    func setCutout(_ color: NSColor) {
        let width: CGFloat = users.count > 1 ? 1.5 : 0
        for image in images {
            image.layer?.borderWidth = width
            image.layer?.borderColor = color.cgColor
        }
    }

    override func layout() {
        super.layout()
        let frames = Self.frames(count: users.count, side: bounds.width)
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        for (index, image) in images.enumerated() {
            guard index < users.count, index < frames.count, frames[index].width > 1 else {
                image.isHidden = true
                image.setImage(nil, pointSize: .zero)
                continue
            }
            image.isHidden = false
            image.frame = frames[index]
            image.cornerRadius = frames[index].width / 2
            let pixels = max(Int(frames[index].width * scale), 1)
            image.setImage(MediaRequest.avatarURL(for: users[index], pixels: pixels), pointSize: frames[index].size)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color = NSColor.quaternaryLabelColor.cgColor
            for image in images { image.layer?.backgroundColor = color }
        }
    }

    private static func frames(count: Int, side: CGFloat) -> [NSRect] {
        switch count {
        case 1:
            return [NSRect(x: 0, y: 0, width: side, height: side)]
        case 2:
            let width = (side * 0.72).rounded()
            let y = ((side - width) / 2).rounded()
            return [NSRect(x: 0, y: y, width: width, height: width),
                    NSRect(x: side - width, y: y, width: width, height: width)]
        case 3...:
            let width = (side * 0.62).rounded()
            return [NSRect(x: 0, y: side - width, width: width, height: width),
                    NSRect(x: side - width, y: side - width, width: width, height: width),
                    NSRect(x: ((side - width) / 2).rounded(), y: 0, width: width, height: width)]
        default:
            return []
        }
    }
}

/// Active voice call card docked neatly above the floating AccountBar.
@MainActor
private final class VoiceBar: NSVisualEffectView {
    var onMute: (() -> Void)?
    var onDeafen: (() -> Void)?
    var onLeave: (() -> Void)?
    var onShowDetails: (() -> Void)?
    var onShareScreen: (() -> Void)?

    private let statusLabel = NSButton(title: "", target: nil, action: nil)
    private let placeLabel = NSTextField(labelWithString: "")
    private let muteButton = VoiceBar.button("Mute")
    private let deafenButton = VoiceBar.button("Deafen")
    private let leaveButton = VoiceBar.button("Disconnect")
    private let shareScreenButton = NSButton(title: "Share Screen", target: nil, action: nil)

    init() {
        super.init(frame: .zero)
        material = .popover
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1

        statusLabel.isBordered = false
        statusLabel.target = self
        statusLabel.action = #selector(showDetails)
        statusLabel.lineBreakMode = .byTruncatingTail
        placeLabel.font = Theme.smallFont
        placeLabel.lineBreakMode = .byTruncatingTail
        [statusLabel, placeLabel].forEach { $0.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        leaveButton.image = Self.symbol("phone.down.fill", "Disconnect")
        leaveButton.contentTintColor = .systemRed
        muteButton.target = self
        muteButton.action = #selector(mute)
        deafenButton.target = self
        deafenButton.action = #selector(deafen)
        leaveButton.target = self
        leaveButton.action = #selector(leave)

        shareScreenButton.bezelStyle = .rounded
        shareScreenButton.controlSize = .regular
        shareScreenButton.image = Self.symbol("display", "Share Your Screen")
        shareScreenButton.imagePosition = .imageLeading
        shareScreenButton.target = self
        shareScreenButton.action = #selector(shareScreenClicked)
        shareScreenButton.toolTip = "Share Your Screen (Go Live)"

        let mediaRow = NSStackView(views: [shareScreenButton])
        mediaRow.distribution = .fillEqually
        mediaRow.spacing = Theme.Spacing.related

        let views: [NSView] = [statusLabel, placeLabel, muteButton, deafenButton, leaveButton, mediaRow]
        views.forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            addSubview($0)
        }
        NSLayoutConstraint.activate([
            statusLabel.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            statusLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: muteButton.leadingAnchor, constant: -6),
            placeLabel.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 1),
            placeLabel.leadingAnchor.constraint(equalTo: statusLabel.leadingAnchor),
            placeLabel.trailingAnchor.constraint(lessThanOrEqualTo: muteButton.leadingAnchor, constant: -6),
            mediaRow.topAnchor.constraint(equalTo: placeLabel.bottomAnchor, constant: 8),
            mediaRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            mediaRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            mediaRow.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),

            leaveButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            deafenButton.trailingAnchor.constraint(equalTo: leaveButton.leadingAnchor, constant: -2),
            muteButton.trailingAnchor.constraint(equalTo: deafenButton.leadingAnchor, constant: -2),
        ])
        for button in [muteButton, deafenButton, leaveButton] {
            NSLayoutConstraint.activate([
                button.centerYAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 1),
                button.widthAnchor.constraint(equalToConstant: 26),
                button.heightAnchor.constraint(equalToConstant: 26),
            ])
        }
        refreshBorder()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshBorder()
    }

    private func refreshBorder() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        }
    }

    func update(status: VoiceController.Status, place: String, muted: Bool, deafened: Bool, serverMuted: Bool,
                serverDeafened: Bool, isSharingScreen: Bool = false) {
        switch status {
        case .idle, .connecting:
            setStatus("Connecting…", color: .secondaryLabelColor)
            statusLabel.isEnabled = false
            statusLabel.toolTip = nil
        case .connected(let endToEndEncrypted):
            if endToEndEncrypted {
                setStatus("End-to-End Encrypted", color: .systemGreen)
                statusLabel.toolTip = "Show connection details"
            } else {
                setStatus("Not Encrypted — Muted", color: .systemOrange)
                statusLabel.toolTip = "Waiting for end-to-end encryption — nothing you say is sent"
            }
            statusLabel.isEnabled = true
        }
        if serverMuted || serverDeafened {
            placeLabel.stringValue = serverDeafened ? "Deafened by a moderator" : "Muted by a moderator"
            placeLabel.textColor = .systemOrange
        } else {
            placeLabel.stringValue = place
            placeLabel.textColor = .secondaryLabelColor
        }
        let micOff = muted || serverMuted || serverDeafened
        let soundOff = deafened || serverDeafened
        muteButton.image = Self.symbol(micOff ? "mic.slash.fill" : "mic.fill", muted ? "Unmute" : "Mute")
        muteButton.contentTintColor = micOff ? .systemRed : .secondaryLabelColor
        muteButton.toolTip = muted ? "Unmute" : "Mute"
        deafenButton.image = Self.symbol(soundOff ? "speaker.slash.fill" : "headphones", deafened ? "Undeafen" : "Deafen")
        deafenButton.contentTintColor = soundOff ? .systemRed : .secondaryLabelColor
        deafenButton.toolTip = deafened ? "Undeafen" : "Deafen"
        shareScreenButton.title = isSharingScreen ? "Stop Sharing" : "Share Screen"
        shareScreenButton.contentTintColor = isSharingScreen ? .systemRed : nil
        shareScreenButton.image = Self.symbol(isSharingScreen ? "stop.circle.fill" : "display", shareScreenButton.title)
        shareScreenButton.toolTip = isSharingScreen ? "Stop Sharing Your Screen" : "Share Your Screen (Go Live)"
    }

    private func setStatus(_ text: String, color: NSColor) {
        statusLabel.attributedTitle = NSAttributedString(string: text, attributes: [
            .font: Theme.smallFont.withWeight(.semibold),
            .foregroundColor: color,
        ])
        statusLabel.setAccessibilityLabel(text)
    }

    @objc private func showDetails() { onShowDetails?() }
    @objc private func mute() { onMute?() }
    @objc private func deafen() { onDeafen?() }
    @objc private func leave() { onLeave?() }
    @objc private func shareScreenClicked() { onShareScreen?() }

    private static func symbol(_ name: String, _ label: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
    }

    private static func box(_ symbolName: String, _ label: String) -> NSButton {
        let button = NSButton(title: "", target: nil, action: nil)
        button.bezelStyle = .rounded
        button.controlSize = .regular
        button.imagePosition = .imageOnly
        button.image = symbol(symbolName, label)
        button.isEnabled = false
        button.toolTip = "\(label) — coming in Wave 4"
        button.setAccessibilityLabel("\(label), coming soon")
        return button
    }

    private static func button(_ label: String) -> NSButton {
        let button = NSButton(title: "", target: nil, action: nil)
        button.bezelStyle = .recessed
        button.showsBorderOnlyWhileMouseInside = true
        button.imagePosition = .imageOnly
        button.toolTip = label
        return button
    }
}

/// A table that reports Return, which plain NSTableView ignores.
@MainActor
private final class KeyTableView: NSTableView {
    var onReturn: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76, let onReturn {
            onReturn()
        } else {
            super.keyDown(with: event)
        }
    }
}
