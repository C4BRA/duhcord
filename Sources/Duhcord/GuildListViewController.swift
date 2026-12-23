import AppKit
import DuhcordCore

private extension NSPasteboard.PasteboardType {
    static let duhcordGuildRow = NSPasteboard.PasteboardType("com.duhcord.guild-row")
}

/// The sidebar: Direct Messages, Friends, then collapsible Server Folders and servers,
/// as a standard macOS source list with drag-and-drop server reordering (`C-04`, `S-01`).
@MainActor
final class GuildListViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    var onSelect: ((Place) -> Void)?
    var onOpenFriends: (() -> Void)?
    /// "Mark as Read" on a server or on Direct Messages.
    var onMarkAllRead: ((Place) -> Void)?
    var onOpenServerSettings: ((Snowflake) -> Void)?
    var onCreateChannel: ((Snowflake, Snowflake?, Bool) -> Void)?
    var onInviteToGuild: ((Snowflake) -> Void)?
    var onEditNickname: ((Snowflake) -> Void)?
    var onLeaveGuild: ((Snowflake) -> Void)?
    var onAddServer: (() -> Void)?
    var onMuteGuild: ((Snowflake, Bool, Int?) -> Void)?
    var onSetGuildNotifications: ((Snowflake, Int) -> Void)?

    private enum Row: Equatable {
        case place(Place, indented: Bool = false)
        case friends
        case header(String)
        case folder(GuildFolder)
    }

    private let store: Store
    private let table = NSTableView()
    private var rows: [Row] = []
    private var collapsedFolders: Set<String> = Settings.collapsedFolders
    private var suppressSelection = false

    init(store: Store) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        table.addTableColumn(NSTableColumn(identifier: .init("place")))
        table.fitColumnToWidth()
        table.headerView = nil
        table.style = .sourceList
        table.rowSizeStyle = Theme.listRowSize
        table.floatsGroupRows = false
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)
        table.registerForDraggedTypes([.duhcordGuildRow])
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        table.setAccessibilityLabel("Servers")
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu

        let scroll = VerticalScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: AccountBar.height + 16, right: 0)
        view = scroll
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged), name: Settings.didChange, object: nil)
    }

    /// Keeps the column fitted to the list after layout changes. AppKit does the sizing so the source list's row
    /// insets are taken into account; setting the column to the full visible width made cells wider than their
    /// rows and clipped anything on the right (mute icons, mention badges).
    override func viewDidLayout() {
        super.viewDidLayout()
        if let scroll = view as? NSScrollView {
            let top = scroll.safeAreaInsets.top
            let bottom = AccountBar.height + 16
            if scroll.contentInsets.top != top || scroll.contentInsets.bottom != bottom {
                scroll.contentInsets = NSEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
            }
        }
        table.sizeLastColumnToFit()
    }

    func reload() {
        let selectedPlace: Place? = {
            guard table.selectedRow >= 0, table.selectedRow < rows.count,
                  case .place(let p, _) = rows[table.selectedRow] else { return nil }
            return p
        }()

        rows = [.place(.directMessages), .friends]
        if !store.guildOrder.isEmpty {
            rows.append(.header("Servers"))
            var emitted = Set<Snowflake>()
            for folder in store.guildFolders {
                let valid = folder.guildIDs.filter { store.guilds[$0] != nil && !emitted.contains($0) }
                guard !valid.isEmpty else { continue }
                if let fid = folder.id {
                    let key = String(fid)
                    rows.append(.folder(folder))
                    let isCollapsed = collapsedFolders.contains(key)
                    if !isCollapsed {
                        for gid in valid {
                            rows.append(.place(.guild(gid), indented: true))
                        }
                    }
                    emitted.formUnion(valid)
                } else {
                    for gid in valid {
                        rows.append(.place(.guild(gid)))
                        emitted.insert(gid)
                    }
                }
            }
            for gid in store.guildOrder where !emitted.contains(gid) {
                rows.append(.place(.guild(gid)))
                emitted.insert(gid)
            }
        }
        table.reloadData()
        if let selectedPlace { select(selectedPlace, scroll: false) }
    }

    func refreshIndicators() {
        table.enumerateAvailableRowViews { rowView, row in
            guard row < rows.count else { return }
            switch rows[row] {
            case .place(let place, let indented):
                if let cell = rowView.view(atColumn: 0) as? PlaceCell {
                    cell.configure(place: place, store: store, size: table.effectiveRowSizeStyle, indented: indented)
                }
            case .friends:
                if let cell = rowView.view(atColumn: 0) as? PlaceCell {
                    cell.configureFriends(store: store, size: table.effectiveRowSizeStyle)
                }
            case .folder(let folder):
                if let cell = rowView.view(atColumn: 0) as? FolderCell {
                    let key = folder.id.map(String.init) ?? ""
                    cell.configure(folder: folder, collapsed: collapsedFolders.contains(key),
                                   store: store, size: table.effectiveRowSizeStyle)
                }
            case .header:
                break
            }
        }
    }

    func select(_ place: Place, scroll: Bool = true) {
        guard let row = rows.firstIndex(where: {
            if case .place(let p, _) = $0 { return p == place }
            return false
        }) else { return }
        suppressSelection = true
        table.selectRowIndexes([row], byExtendingSelection: false)
        if scroll { table.scrollRowToVisible(row) }
        suppressSelection = false
    }

    @objc private func rowClicked() {
        let row = table.clickedRow
        guard row >= 0, row < rows.count else { return }
        switch rows[row] {
        case .friends:
            onOpenFriends?()
        case .folder(let folder):
            guard let fid = folder.id else { return }
            let key = String(fid)
            if collapsedFolders.contains(key) { collapsedFolders.remove(key) } else { collapsedFolders.insert(key) }
            Settings.collapsedFolders = collapsedFolders
            reload()
        default:
            break
        }
    }

    @objc private func settingsChanged() {
        guard table.rowSizeStyle != Theme.listRowSize else { return }
        table.rowSizeStyle = Theme.listRowSize
        reload()
    }

    /// Right-click on a server or Direct Messages, as in the official client.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow
        guard row >= 0, row < rows.count else { return }
        if case .friends = rows[row] {
            menu.addItem(ActionMenuItem("Open Friends…", symbol: "person.2") { [weak self] in self?.onOpenFriends?() })
            return
        }
        guard case .place(let place, _) = rows[row] else { return }
        let unread: Bool
        switch place {
        case .directMessages: unread = store.privateUnreadCount > 0
        case .guild(let id): unread = store.guildHasUnread(id)
        }
        menu.addItem(ActionMenuItem("Mark as Read", enabled: unread) { [weak self] in self?.onMarkAllRead?(place) })
        if case .guild(let id) = place {
            menu.addItem(.separator())
            if store.canCreateAnyInvite(in: id) {
                menu.addItem(ActionMenuItem("Invite People…", symbol: "person.badge.plus") { [weak self] in
                    self?.onInviteToGuild?(id)
                })
            }
            menu.addItem(ActionMenuItem("Server Settings…", symbol: "gearshape") { [weak self] in
                self?.onOpenServerSettings?(id)
            })
            if store.canManageChannels(in: id) {
                menu.addItem(ActionMenuItem("Create Channel…", symbol: "plus.circle") { [weak self] in
                    self?.onCreateChannel?(id, nil, false)
                })
            }
            menu.addItem(ActionMenuItem("Edit Server Nickname…", symbol: "pencil") { [weak self] in
                self?.onEditNickname?(id)
            })
            menu.addItem(.separator())
            menu.addItem(makeGuildMuteMenu(guildID: id))
            menu.addItem(makeGuildNotifMenu(guildID: id))
            menu.addItem(.separator())
            menu.addItem(ActionMenuItem("Copy Server Link", symbol: "link") {
                Pasteboard.copy("https://discord.com/channels/\(id)")
            })
            if Settings.developerMode {
                menu.addItem(ActionMenuItem("Copy Server ID", symbol: "doc.on.doc") {
                    Pasteboard.copy(id)
                })
            }
            if !store.isServerOwner(in: id) {
                menu.addItem(.separator())
                menu.addItem(ActionMenuItem("Leave Server…", symbol: "rectangle.portrait.and.arrow.right") { [weak self] in
                    self?.onLeaveGuild?(id)
                })
            }
        }
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Add or Join Server…", symbol: "plus.circle") { [weak self] in
            self?.onAddServer?()
        })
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

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .header(let title):
            let header = tableView.makeView(withIdentifier: HeaderCell.identifier, owner: nil) as? HeaderCell ?? HeaderCell()
            header.textField?.stringValue = title
            header.onAdd = { [weak self] in self?.onAddServer?() }
            return header
        case .friends:
            let cell = tableView.makeView(withIdentifier: PlaceCell.identifier, owner: nil) as? PlaceCell ?? PlaceCell()
            cell.configureFriends(store: store, size: tableView.effectiveRowSizeStyle)
            return cell
        case .folder(let folder):
            let cell = tableView.makeView(withIdentifier: FolderCell.identifier, owner: nil) as? FolderCell ?? FolderCell()
            let key = folder.id.map(String.init) ?? ""
            cell.configure(folder: folder, collapsed: collapsedFolders.contains(key),
                           store: store, size: tableView.effectiveRowSizeStyle)
            return cell
        case .place(let place, let indented):
            let cell = tableView.makeView(withIdentifier: PlaceCell.identifier, owner: nil) as? PlaceCell ?? PlaceCell()
            cell.configure(place: place, store: store, size: tableView.effectiveRowSizeStyle, indented: indented)
            return cell
        }
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .header = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .place = rows[row] { return true }
        return false
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !suppressSelection, table.selectedRow >= 0, case .place(let place, _) = rows[table.selectedRow] else { return }
        onSelect?(place)
    }

    // MARK: - Drag-and-Drop Server Reordering (`C-04`)

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard row >= 0, row < rows.count, case .place(.guild(let gid), _) = rows[row] else { return nil }
        let item = NSPasteboardItem()
        item.setString(gid, forType: .duhcordGuildRow)
        return item
    }

    private var firstServerRow: Int {
        if let headerIdx = rows.firstIndex(where: { if case .header = $0 { return true }; return false }) {
            return headerIdx + 1
        }
        return rows.count
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard info.draggingPasteboard.string(forType: .duhcordGuildRow) != nil else { return [] }
        let clampedRow = max(firstServerRow, row)
        if dropOperation == .on || clampedRow != row {
            tableView.setDropRow(clampedRow, dropOperation: .above)
        }
        return .move
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        guard let draggedID = info.draggingPasteboard.string(forType: .duhcordGuildRow) else { return false }
        let clampedRow = max(firstServerRow, min(row, rows.count))
        let guildsBefore = rows.prefix(clampedRow).reduce(0) { count, r in
            if case .place(.guild(let g), _) = r, g != draggedID { return count + 1 }
            return count
        }
        store.reorderGuild(draggedID, toIndex: guildsBefore)
        reload()
        return true
    }
}

/// Collapsible server folder row (`C-04`).
@MainActor
private final class FolderCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("FolderCell")

    private let chevron = NSImageView()
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let badge = BadgeView()

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        chevron.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        chevron.contentTintColor = .secondaryLabelColor
        icon.symbolConfiguration = .init(pointSize: 13, weight: .medium)
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        [chevron, icon, name, badge].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            addSubview($0)
        }
        NSLayoutConstraint.activate([
            chevron.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.widthAnchor.constraint(equalToConstant: 10),
            icon.leadingAnchor.constraint(equalTo: chevron.trailingAnchor, constant: 3),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: Theme.IconSize.sidebar),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: Theme.Spacing.related),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.leadingAnchor.constraint(greaterThanOrEqualTo: name.trailingAnchor, constant: Theme.Spacing.tight),
            badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Theme.Spacing.related),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(folder: GuildFolder, collapsed: Bool, store: Store, size: NSTableView.RowSizeStyle) {
        chevron.image = NSImage(systemSymbolName: collapsed ? "chevron.right" : "chevron.down", accessibilityDescription: nil)
        icon.image = NSImage(systemSymbolName: collapsed ? "folder.fill" : "folder", accessibilityDescription: nil)
        if let color = folder.color, color != 0 {
            icon.contentTintColor = Theme.legibleDiscordColor(color)
        } else {
            icon.contentTintColor = .controlAccentColor
        }
        let folderTitle = (folder.name?.isEmpty == false) ? folder.name! : "Folder (\(folder.guildIDs.count))"
        let mentions = collapsed ? folder.guildIDs.reduce(0) { $0 + store.guildMentionCount($1) } : 0
        let unread = collapsed && folder.guildIDs.contains { store.guildHasUnread($0) }
        name.stringValue = folderTitle
        name.font = Theme.listFont(for: size, bold: unread)
        name.textColor = .labelColor
        badge.count = mentions
        setAccessibilityLabel("\(folderTitle), server folder" + (collapsed ? ", collapsed" : ""))
    }
}

/// "Servers": a standard source-list section header with a subtle `+` button to Join or Create a Server (`C-03`).
@MainActor
private final class HeaderCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("HeaderCell")
    var onAdd: (() -> Void)?
    private let addButton = HoverIconButton(symbol: "plus", label: "Add or Join Server", pointSize: 11, cornerRadius: 4)

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        let label = NSTextField(labelWithString: "")
        label.translatesAutoresizingMaskIntoConstraints = false
        addButton.translatesAutoresizingMaskIntoConstraints = false
        addButton.tintColor = .secondaryLabelColor
        addButton.onClick = { [weak self] _ in self?.onAdd?() }
        addSubview(label)
        addSubview(addButton)
        textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Theme.Spacing.tight),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            addButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            addButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            addButton.widthAnchor.constraint(equalToConstant: 20),
            addButton.heightAnchor.constraint(equalToConstant: 20),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }
}

/// One sidebar row: icon, name (bold while unread) and a mention count.
@MainActor
private final class PlaceCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("PlaceCell")

    private let icon = RemoteImageView()
    private let symbol = NSImageView()
    /// Shown for servers without an icon.
    private let monogram = NSTextField(labelWithString: "")
    private let name = NSTextField(labelWithString: "")
    private let badge = BadgeView()
    private var iconLeading: NSLayoutConstraint!

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        icon.cornerRadius = Theme.Radius.small
        monogram.alignment = .center
        monogram.font = .systemFont(ofSize: 9, weight: .semibold)
        monogram.textColor = .secondaryLabelColor
        monogram.wantsLayer = true
        monogram.layer?.cornerRadius = Theme.Radius.small
        symbol.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        symbol.contentTintColor = .controlAccentColor
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        [icon, symbol, monogram, name, badge].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            addSubview($0)
        }
        let size = Theme.IconSize.sidebar
        iconLeading = icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Theme.Spacing.tight)
        NSLayoutConstraint.activate([
            iconLeading,
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: size),
            icon.heightAnchor.constraint(equalToConstant: size),
            symbol.centerXAnchor.constraint(equalTo: icon.centerXAnchor),
            symbol.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
            monogram.centerXAnchor.constraint(equalTo: icon.centerXAnchor),
            monogram.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
            monogram.widthAnchor.constraint(equalToConstant: size),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: Theme.Spacing.related),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.leadingAnchor.constraint(greaterThanOrEqualTo: name.trailingAnchor, constant: Theme.Spacing.tight),
            badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Theme.Spacing.related),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            monogram.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        }
    }

    func configureFriends(store: Store, size: NSTableView.RowSizeStyle) {
        iconLeading.constant = Theme.Spacing.tight
        symbol.image = NSImage(systemSymbolName: "person.2.fill", accessibilityDescription: "Friends")
        symbol.isHidden = false
        icon.setImage(nil, pointSize: .zero)
        icon.isHidden = true
        monogram.isHidden = true
        let incoming = store.pendingRelationships.filter { $0.kind == .pendingIncoming }.count
        name.stringValue = "Friends"
        name.font = Theme.listFont(for: size, bold: incoming > 0)
        name.textColor = .labelColor
        alphaValue = 1.0
        badge.count = incoming
        setAccessibilityLabel(incoming > 0 ? "Friends, \(incoming) pending requests" : "Friends")
    }

    func configure(place: Place, store: Store, size: NSTableView.RowSizeStyle, indented: Bool = false) {
        iconLeading.constant = indented ? (Theme.Spacing.tight + 14) : Theme.Spacing.tight
        let unread: Bool
        let mentions: Int
        let title: String
        switch place {
        case .directMessages:
            title = "Direct Messages"
            unread = store.privateUnreadCount > 0
            mentions = store.privateMentionCount
            symbol.image = NSImage(systemSymbolName: "bubble.left.and.bubble.right.fill", accessibilityDescription: nil)
            symbol.isHidden = false
            icon.setImage(nil, pointSize: .zero)
            icon.isHidden = true
            monogram.isHidden = true
        case .guild(let id):
            let guild = store.guilds[id]
            title = guild?.name ?? ""
            unread = store.guildHasUnread(id)
            mentions = store.guildMentionCount(id)
            symbol.isHidden = true
            monogram.stringValue = Theme.initials(title)
            monogram.isHidden = false
            icon.isHidden = false
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
            let pixels = Int(Theme.IconSize.sidebar * scale)
            icon.setImage(guild.flatMap { MediaRequest.iconURL(for: $0, pixels: pixels) },
                          pointSize: NSSize(width: Theme.IconSize.sidebar, height: Theme.IconSize.sidebar)) { [weak self] loaded in
                self?.monogram.isHidden = loaded
            }
        }
        let mutedGuild: Bool
        if case .guild(let id) = place {
            mutedGuild = store.isGuildMuted(id)
        } else {
            mutedGuild = false
        }
        name.stringValue = title
        name.font = Theme.listFont(for: size, bold: unread && !mutedGuild)
        name.textColor = mutedGuild ? .tertiaryLabelColor : .labelColor
        alphaValue = mutedGuild ? 0.65 : 1.0
        badge.count = mentions
        monogram.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor

        var spoken = title
        if mentions > 0 { spoken += ", \(mentions) mention\(mentions == 1 ? "" : "s")" } else if unread { spoken += ", unread" }
        setAccessibilityLabel(spoken)
    }
}

/// A source-list count badge (like Mail's unread counts), red because mentions need attention.
@MainActor
final class BadgeView: NSView {
    private let label = NSTextField(labelWithString: "")

    var count = 0 {
        didSet {
            label.stringValue = count > 99 ? "99+" : String(count)
            isHidden = count == 0
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        label.textColor = .white
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 16),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 16),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.systemRed.cgColor
    }

    override var wantsUpdateLayer: Bool { true }
}
