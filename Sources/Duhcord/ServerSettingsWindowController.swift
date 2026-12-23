import AppKit
import DuhcordCore
import UniformTypeIdentifiers

/// Non-blocking macOS System Settings–style Server Settings window (`UI-1`, `A-01`–`A-05`, `A-07`).
/// Left `.sidebar` navigation list with SF Symbols + right scrollable inset-card content pane
/// + floating dirty-state Save/Reset bar.
@MainActor
final class ServerSettingsWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    enum Pane: CaseIterable {
        case overview
        case roles
        case members
        case bans
        case invites
        case auditLog
        case privateSecurity

        var title: String {
            switch self {
            case .overview: return "Overview"
            case .roles: return "Roles"
            case .members: return "Members"
            case .bans: return "Bans"
            case .invites: return "Invites"
            case .auditLog: return "Audit Log"
            case .privateSecurity: return "Private Server"
            }
        }

        var symbol: String {
            switch self {
            case .overview: return "slider.horizontal.3"
            case .roles: return "person.badge.key"
            case .members: return "person.3"
            case .bans: return "hand.raised.slash"
            case .invites: return "person.badge.plus"
            case .auditLog: return "list.bullet.clipboard"
            case .privateSecurity: return "lock.shield"
            }
        }
    }

    var onClose: (() -> Void)?
    var onOpenPrivateGovernance: (() -> Void)?
    var onCreateInvite: ((Snowflake) -> Void)?

    private let guildID: Snowflake
    private let session: DiscordSession
    private var store: Store { session.store }
    private var selectedPane: Pane = .overview

    private let sidebarTable = NSTableView()
    private let contentScroll = VerticalScrollView()
    private let contentStack = NSStackView()
    private let saveBar = NSVisualEffectView()
    private let saveStatusLabel = NSTextField(labelWithString: "You have unsaved changes.")
    private let saveButton = NSButton(title: "Save Changes", target: nil, action: nil)
    private let resetButton = NSButton(title: "Reset", target: nil, action: nil)

    // Overview form state
    private let iconPreview = RemoteImageView()
    private let nameField = NSTextField()
    private let descriptionField = NSTextField()
    private let verificationPopup = NSPopUpButton()
    private let notificationsPopup = NSPopUpButton()
    private let filterPopup = NSPopUpButton()
    private let systemChannelPopup = NSPopUpButton()
    private let afkChannelPopup = NSPopUpButton()
    private let afkTimeoutPopup = NSPopUpButton()
    private var pendingIconDataURI: String?? // nil = unchanged, .some(nil) = remove, .some(uri) = new upload
    private var isDirty = false { didSet { saveBar.isHidden = !isDirty } }
    private var isSaving = false

    // Invites state
    private var invites: [Invite] = []
    private var invitesLoaded = false
    private var loadingInvites = false
    private var invitesError: String?

    // Roles state (`A-02`)
    private var selectedRoleID: Snowflake?
    private let roleNameField = NSTextField()
    private let roleColorWell = NSColorWell()
    private let roleHoistCheck = NSButton(checkboxWithTitle: "Display role members separately from online members", target: nil, action: nil)
    private let roleMentionableCheck = NSButton(checkboxWithTitle: "Allow anyone to @mention this role", target: nil, action: nil)
    private var rolePermChecks: [(bit: UInt64, button: NSButton)] = []
    private var roleStatusText: String?

    // Members state (`A-03`)
    private let memberSearchField = NSSearchField()
    private var fetchedMembers: [Member] = []
    private var membersLoaded = false
    private var loadingMembers = false
    private var membersError: String?

    // Bans state (`A-05`)
    private var bans: [GuildBan] = []
    private var bansLoaded = false
    private var loadingBans = false
    private var bansError: String?

    // Audit Log state (`A-07`)
    private var auditLog: AuditLog?
    private var auditFilterIndex = 0
    private var loadingAudit = false
    private var auditError: String?

    private static let auditFilters: [(title: String, types: Set<Int>?, restActionType: Int?)] = [
        ("All Actions", nil, nil),
        ("Server Settings", [1], 1),
        ("Channels", [10, 11, 12, 13, 14, 15], nil),
        ("Roles", [30, 31, 32], nil),
        ("Kicks & Bans", [20, 21, 22, 23], nil),
        ("Member Updates", [24, 25, 26, 27], nil),
        ("Messages", [72, 73, 74, 75], nil),
        ("Invites", [40, 41, 42], nil),
        ("Threads", [110, 111, 112], nil),
    ]

    private static let editablePermissions: [(title: String, bit: UInt64)] = [
        ("Administrator", Permissions.administrator),
        ("Manage Server", Permissions.manageGuild),
        ("Manage Roles", Permissions.manageRoles),
        ("Manage Channels", Permissions.manageChannels),
        ("View Audit Log", Permissions.viewAuditLog),
        ("Create Invite", Permissions.createInstantInvite),
        ("Kick Members", Permissions.kickMembers),
        ("Ban Members", Permissions.banMembers),
        ("Timeout Members", Permissions.moderateMembers),
        ("Manage Nicknames", Permissions.manageNicknames),
        ("Change Nickname", Permissions.changeNickname),
        ("View Channels", Permissions.viewChannel),
        ("Send Messages", Permissions.sendMessages),
        ("Manage Messages", Permissions.manageMessages),
        ("Embed Links", Permissions.embedLinks),
        ("Attach Files", Permissions.attachFiles),
        ("Read Message History", Permissions.readMessageHistory),
        ("Mention Everyone", Permissions.mentionEveryone),
        ("Add Reactions", Permissions.addReactions),
        ("Use External Emojis", Permissions.useExternalEmojis),
        ("Manage Threads", Permissions.manageThreads),
        ("Create Public Threads", Permissions.createPublicThreads),
        ("Create Private Threads", Permissions.createPrivateThreads),
        ("Send in Threads", Permissions.sendMessagesInThreads),
        ("Voice Connect", Permissions.connect),
        ("Voice Speak", Permissions.speak),
        ("Mute Members", Permissions.muteMembers),
        ("Deafen Members", Permissions.deafenMembers),
        ("Move Members", Permissions.moveMembers),
        ("Use Voice Activity", Permissions.useVAD),
        ("Manage Events", Permissions.manageEvents),
        ("Manage Webhooks", Permissions.manageWebhooks),
    ]

    init(guildID: Snowflake, session: DiscordSession, initialPane: Pane = .overview) {
        self.guildID = guildID
        self.session = session
        self.selectedPane = initialPane
        let guildName = session.store.guilds[guildID]?.name ?? "Server"
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "\(guildName) — Server Settings"
        window.minSize = NSSize(width: 620, height: 420)
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        super.init(window: window)
        window.delegate = self
        buildUI()
        window.center()
        selectPane(initialPane)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func windowWillClose(_ notification: Notification) { onClose?() }

    private func buildUI() {
        let split = NSSplitViewController()

        // Left sidebar
        let sidebarVC = NSViewController()
        let sidebarContainer = NSVisualEffectView()
        sidebarContainer.material = .sidebar
        sidebarContainer.blendingMode = .behindWindow

        sidebarTable.addTableColumn(NSTableColumn(identifier: .init("pane")))
        sidebarTable.fitColumnToWidth()
        sidebarTable.headerView = nil
        sidebarTable.style = .sourceList
        sidebarTable.rowHeight = 30
        sidebarTable.dataSource = self
        sidebarTable.delegate = self

        let sidebarScroll = VerticalScrollView()
        sidebarScroll.documentView = sidebarTable
        sidebarScroll.drawsBackground = false
        sidebarScroll.translatesAutoresizingMaskIntoConstraints = false
        sidebarContainer.addSubview(sidebarScroll)
        NSLayoutConstraint.activate([
            sidebarScroll.topAnchor.constraint(equalTo: sidebarContainer.safeAreaLayoutGuide.topAnchor, constant: 8),
            sidebarScroll.leadingAnchor.constraint(equalTo: sidebarContainer.leadingAnchor),
            sidebarScroll.trailingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor),
            sidebarScroll.bottomAnchor.constraint(equalTo: sidebarContainer.bottomAnchor),
        ])
        sidebarVC.view = sidebarContainer

        // Right content pane
        let detailVC = NSViewController()
        let detailRoot = NSView()

        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 16
        contentStack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 72, right: 24)
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        let doc = ServerSettingsFlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(contentStack)

        contentScroll.documentView = doc
        contentScroll.hasVerticalScroller = true
        contentScroll.autohidesScrollers = true
        contentScroll.drawsBackground = false
        contentScroll.translatesAutoresizingMaskIntoConstraints = false

        // Floating dirty save bar
        saveBar.material = .popover
        saveBar.blendingMode = .withinWindow
        saveBar.state = .active
        saveBar.wantsLayer = true
        saveBar.layer?.cornerRadius = 10
        saveBar.layer?.borderWidth = 1
        saveBar.layer?.borderColor = NSColor.separatorColor.cgColor
        saveBar.isHidden = true
        saveBar.translatesAutoresizingMaskIntoConstraints = false

        saveStatusLabel.font = Theme.smallFont.withWeight(.medium)
        resetButton.target = self
        resetButton.action = #selector(resetOverview)
        resetButton.bezelStyle = .rounded
        saveButton.target = self
        saveButton.action = #selector(saveOverview)
        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"

        let barStack = NSStackView(views: [saveStatusLabel, NSView(), resetButton, saveButton])
        barStack.orientation = .horizontal
        barStack.alignment = .centerY
        barStack.spacing = 8
        barStack.translatesAutoresizingMaskIntoConstraints = false
        saveBar.addSubview(barStack)

        detailRoot.addSubview(contentScroll)
        detailRoot.addSubview(saveBar)
        NSLayoutConstraint.activate([
            contentScroll.topAnchor.constraint(equalTo: detailRoot.safeAreaLayoutGuide.topAnchor),
            contentScroll.leadingAnchor.constraint(equalTo: detailRoot.leadingAnchor),
            contentScroll.trailingAnchor.constraint(equalTo: detailRoot.trailingAnchor),
            contentScroll.bottomAnchor.constraint(equalTo: detailRoot.bottomAnchor),

            contentStack.topAnchor.constraint(equalTo: doc.topAnchor),
            contentStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            contentStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            doc.widthAnchor.constraint(equalTo: contentScroll.widthAnchor),

            saveBar.leadingAnchor.constraint(equalTo: detailRoot.leadingAnchor, constant: 20),
            saveBar.trailingAnchor.constraint(equalTo: detailRoot.trailingAnchor, constant: -20),
            saveBar.bottomAnchor.constraint(equalTo: detailRoot.bottomAnchor, constant: -14),
            saveBar.heightAnchor.constraint(equalToConstant: 44),

            barStack.leadingAnchor.constraint(equalTo: saveBar.leadingAnchor, constant: 14),
            barStack.trailingAnchor.constraint(equalTo: saveBar.trailingAnchor, constant: -14),
            barStack.centerYAnchor.constraint(equalTo: saveBar.centerYAnchor),
        ])
        detailVC.view = detailRoot

        let leftItem = NSSplitViewItem(sidebarWithViewController: sidebarVC)
        leftItem.minimumThickness = 175
        leftItem.maximumThickness = 220
        leftItem.canCollapse = false
        let rightItem = NSSplitViewItem(viewController: detailVC)
        rightItem.minimumThickness = 440
        split.addSplitViewItem(leftItem)
        split.addSplitViewItem(rightItem)
        window?.contentViewController = split
    }

    func selectPane(_ pane: Pane) {
        if selectedPane != pane {
            isDirty = false
            pendingIconDataURI = nil
        }
        selectedPane = pane
        if let idx = Pane.allCases.firstIndex(of: pane) {
            sidebarTable.selectRowIndexes([idx], byExtendingSelection: false)
        }
        rebuildPane()
    }

    private func rebuildPane() {
        contentStack.arrangedSubviews.forEach {
            contentStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        saveBar.isHidden = selectedPane != .overview || !isDirty

        switch selectedPane {
        case .overview:
            buildOverviewPane()
        case .roles:
            buildRolesPane()
        case .members:
            buildMembersPane()
        case .bans:
            buildBansPane()
        case .invites:
            buildInvitesPane()
        case .auditLog:
            buildAuditLogPane()
        case .privateSecurity:
            buildPrivateSecurityPane()
        }
    }

    // MARK: - Overview Pane (A-01)

    private func buildOverviewPane() {
        guard let guild = store.guilds[guildID] else { return }
        let canEdit = store.canManageGuild(in: guildID)

        let heading = NSTextField(labelWithString: "Server Overview")
        heading.font = Theme.headingFont
        contentStack.addArrangedSubview(heading)

        // Icon + Name + Description Card
        let identityCard = SettingsSectionCard()
        iconPreview.cornerRadius = 16
        iconPreview.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconPreview.widthAnchor.constraint(equalToConstant: 64),
            iconPreview.heightAnchor.constraint(equalToConstant: 64),
        ])
        let scale = window?.backingScaleFactor ?? 2
        iconPreview.setImage(MediaRequest.iconURL(for: guild, pixels: Int(64 * scale)),
                             pointSize: NSSize(width: 64, height: 64))

        let uploadBtn = NSButton(title: "Change Icon…", target: self, action: #selector(pickServerIcon))
        uploadBtn.bezelStyle = .rounded
        uploadBtn.controlSize = .small
        uploadBtn.isEnabled = canEdit
        let removeBtn = NSButton(title: "Remove", target: self, action: #selector(removeServerIcon))
        removeBtn.bezelStyle = .rounded
        removeBtn.controlSize = .small
        removeBtn.isEnabled = canEdit && (guild.icon != nil || pendingIconDataURI != nil)

        let iconBtns = NSStackView(views: [uploadBtn, removeBtn])
        iconBtns.orientation = .horizontal
        iconBtns.spacing = 8

        let iconMeta = NSStackView(views: [
            NSTextField(labelWithString: "Server Icon").styled(font: Theme.boldFont),
            NSTextField(labelWithString: "Recommended: 512×512 PNG or JPEG.").styled(font: Theme.smallFont, color: .secondaryLabelColor),
            iconBtns,
        ])
        iconMeta.orientation = .vertical
        iconMeta.alignment = .leading
        iconMeta.spacing = 4

        let iconRow = NSStackView(views: [iconPreview, iconMeta])
        iconRow.orientation = .horizontal
        iconRow.alignment = .centerY
        iconRow.spacing = 14

        nameField.stringValue = guild.name
        nameField.isEnabled = canEdit
        nameField.target = self
        nameField.action = #selector(fieldEdited)
        nameField.delegate = self

        descriptionField.stringValue = guild.description ?? ""
        descriptionField.placeholderString = "Optional description for this server"
        descriptionField.isEnabled = canEdit
        descriptionField.delegate = self

        let formGrid = NSGridView(views: [
            [formLabel("Server Name:"), nameField],
            [formLabel("Description:"), descriptionField],
        ])
        formGrid.column(at: 0).xPlacement = .trailing
        formGrid.rowAlignment = .firstBaseline
        formGrid.rowSpacing = 10
        formGrid.columnSpacing = 12
        [nameField, descriptionField].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            $0.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true
        }

        identityCard.setRows([iconRow, formGrid])
        contentStack.addArrangedSubview(identityCard)
        identityCard.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -48).isActive = true

        // Moderation & Channels Card
        let settingsCard = SettingsSectionCard()

        verificationPopup.removeAllItems()
        verificationPopup.addItems(withTitles: [
            "None (Unrestricted)",
            "Low (Verified email)",
            "Medium (Registered > 5 min)",
            "High (Member > 10 min)",
            "Highest (Verified phone)",
        ])
        verificationPopup.selectItem(at: min(max(guild.verificationLevel ?? 0, 0), 4))
        verificationPopup.isEnabled = canEdit
        verificationPopup.target = self
        verificationPopup.action = #selector(fieldEdited)

        notificationsPopup.removeAllItems()
        notificationsPopup.addItems(withTitles: ["All Messages", "Only @mentions"])
        notificationsPopup.selectItem(at: min(max(guild.defaultMessageNotifications ?? 0, 0), 1))
        notificationsPopup.isEnabled = canEdit
        notificationsPopup.target = self
        notificationsPopup.action = #selector(fieldEdited)

        filterPopup.removeAllItems()
        filterPopup.addItems(withTitles: [
            "Don't scan media content",
            "Scan media from members without a role",
            "Scan media from all members",
        ])
        filterPopup.selectItem(at: min(max(guild.explicitContentFilter ?? 0, 0), 2))
        filterPopup.isEnabled = canEdit
        filterPopup.target = self
        filterPopup.action = #selector(fieldEdited)

        // System channel picker (text & announcement channels only; excludes Forum/Media)
        systemChannelPopup.removeAllItems()
        let noneSys = NSMenuItem(title: "None", action: nil, keyEquivalent: "")
        noneSys.representedObject = ""
        systemChannelPopup.menu?.addItem(noneSys)
        let textChannels = store.channelList(guildID: guildID).compactMap { item -> Channel? in
            if case .channel(let c) = item, !c.isForumOrMedia { return c }
            return nil
        }
        for ch in textChannels {
            let item = NSMenuItem(title: "#\(ch.displayName)", action: nil, keyEquivalent: "")
            item.representedObject = ch.id
            systemChannelPopup.menu?.addItem(item)
            if ch.id == guild.systemChannelId { systemChannelPopup.select(item) }
        }
        systemChannelPopup.isEnabled = canEdit
        systemChannelPopup.target = self
        systemChannelPopup.action = #selector(fieldEdited)

        // AFK channel picker
        afkChannelPopup.removeAllItems()
        let noneAfk = NSMenuItem(title: "No Inactive Channel", action: nil, keyEquivalent: "")
        noneAfk.representedObject = ""
        afkChannelPopup.menu?.addItem(noneAfk)
        let voiceChannels = store.channelList(guildID: guildID).compactMap { item -> Channel? in
            if case .voiceChannel(let c) = item { return c }
            return nil
        }
        for ch in voiceChannels {
            let item = NSMenuItem(title: ch.displayName, action: nil, keyEquivalent: "")
            item.representedObject = ch.id
            afkChannelPopup.menu?.addItem(item)
            if ch.id == guild.afkChannelId { afkChannelPopup.select(item) }
        }
        afkChannelPopup.isEnabled = canEdit
        afkChannelPopup.target = self
        afkChannelPopup.action = #selector(fieldEdited)

        afkTimeoutPopup.removeAllItems()
        let timeouts: [(String, Int)] = [("1 minute", 60), ("5 minutes", 300), ("15 minutes", 900), ("30 minutes", 1800), ("1 hour", 3600)]
        for (title, sec) in timeouts {
            afkTimeoutPopup.addItem(withTitle: title)
            afkTimeoutPopup.lastItem?.representedObject = sec
            if (guild.afkTimeout ?? 300) == sec { afkTimeoutPopup.select(afkTimeoutPopup.lastItem) }
        }
        afkTimeoutPopup.isEnabled = canEdit
        afkTimeoutPopup.target = self
        afkTimeoutPopup.action = #selector(fieldEdited)

        let modGrid = NSGridView(views: [
            [formLabel("Default Notifications:"), notificationsPopup],
            [formLabel("Verification Level:"), verificationPopup],
            [formLabel("Explicit Media Filter:"), filterPopup],
            [formLabel("System Messages:"), systemChannelPopup],
            [formLabel("Inactive Voice Channel:"), afkChannelPopup],
            [formLabel("Inactive Timeout:"), afkTimeoutPopup],
        ])
        modGrid.column(at: 0).xPlacement = .trailing
        modGrid.rowAlignment = .firstBaseline
        modGrid.rowSpacing = 10
        modGrid.columnSpacing = 12

        settingsCard.setRows([modGrid])
        contentStack.addArrangedSubview(settingsCard)
        settingsCard.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -48).isActive = true

        if !canEdit {
            let note = NSTextField(wrappingLabelWithString: "You have read-only access to Server Overview (requires Manage Server permission).")
            note.font = Theme.smallFont
            note.textColor = .secondaryLabelColor
            contentStack.addArrangedSubview(note)
        }

        // Non-owner Leave Server danger section
        if !store.isServerOwner(in: guildID) {
            let leaveBtn = NSButton(title: "Leave Server…", target: self, action: #selector(confirmLeaveServer))
            leaveBtn.bezelStyle = .rounded
            leaveBtn.contentTintColor = .systemRed
            contentStack.addArrangedSubview(leaveBtn)
        }
    }

    // MARK: - Roles Pane (`A-02`)

    private func buildRolesPane() {
        guard let guild = store.guilds[guildID] else { return }
        let canEdit = store.canManageRoles(in: guildID)
        let sortedRoles = guild.roles.sorted { a, b in
            if a.id == guildID { return false }
            if b.id == guildID { return true }
            return a.position > b.position
        }
        if selectedRoleID == nil || !sortedRoles.contains(where: { $0.id == selectedRoleID }) {
            selectedRoleID = sortedRoles.first?.id
        }

        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        let heading = NSTextField(labelWithString: "Roles (\(sortedRoles.count))")
        heading.font = Theme.headingFont
        headerRow.addArrangedSubview(heading)
        headerRow.addArrangedSubview(NSView())

        let newBtn = ClosureActionButton(title: "+ New Role") { [weak self] in self?.createNewRole() }
        newBtn.bezelStyle = .rounded
        newBtn.isEnabled = canEdit
        headerRow.addArrangedSubview(newBtn)
        contentStack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -48).isActive = true

        // Role selector card
        let selectorCard = SettingsSectionCard()
        let picker = NSPopUpButton()
        for role in sortedRoles {
            let suffix = role.managed ? " (Managed)" : ""
            let item = NSMenuItem(title: role.name + suffix, action: nil, keyEquivalent: "")
            item.representedObject = role.id
            picker.menu?.addItem(item)
            if role.id == selectedRoleID { picker.select(item) }
        }
        picker.target = self
        picker.action = #selector(roleSelectionChanged(_:))

        let roleSummaryRow = NSStackView(views: [formLabel("Selected Role:"), picker])
        roleSummaryRow.orientation = .horizontal
        roleSummaryRow.alignment = .centerY
        roleSummaryRow.spacing = 10
        selectorCard.setRows([roleSummaryRow])
        contentStack.addArrangedSubview(selectorCard)
        selectorCard.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -48).isActive = true

        guard let role = sortedRoles.first(where: { $0.id == selectedRoleID }) else { return }
        let isEveryone = role.id == guildID
        let editableThisRole = canEdit && !role.managed

        // Role metadata card
        let metaCard = SettingsSectionCard()
        roleNameField.stringValue = role.name
        roleNameField.isEnabled = editableThisRole && !isEveryone
        roleNameField.delegate = nil

        roleColorWell.color = role.color == 0 ? .clear : NSColor(discordColor: role.color)
        roleColorWell.isEnabled = editableThisRole && !isEveryone
        let clearColorBtn = ClosureActionButton(title: "Default Color") { [weak self] in
            self?.roleColorWell.color = .clear
        }
        clearColorBtn.bezelStyle = .rounded
        clearColorBtn.controlSize = .small
        clearColorBtn.isEnabled = editableThisRole && !isEveryone
        let colorRow = NSStackView(views: [roleColorWell, clearColorBtn])
        colorRow.orientation = .horizontal
        colorRow.alignment = .centerY
        colorRow.spacing = 8

        roleHoistCheck.state = role.hoist ? .on : .off
        roleHoistCheck.isEnabled = editableThisRole && !isEveryone
        roleMentionableCheck.state = role.mentionable ? .on : .off
        roleMentionableCheck.isEnabled = editableThisRole && !isEveryone

        let metaGrid = NSGridView(views: [
            [formLabel("Role Name:"), roleNameField],
            [formLabel("Role Color:"), colorRow],
        ])
        metaGrid.column(at: 0).xPlacement = .trailing
        metaGrid.rowAlignment = .firstBaseline
        metaGrid.rowSpacing = 10
        metaGrid.columnSpacing = 12
        roleNameField.translatesAutoresizingMaskIntoConstraints = false
        roleNameField.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true

        metaCard.setRows([metaGrid, roleHoistCheck, roleMentionableCheck])
        contentStack.addArrangedSubview(metaCard)
        metaCard.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -48).isActive = true

        // Permissions checklist card (2-column grid)
        let permsCard = SettingsSectionCard()
        let permsTitle = NSTextField(labelWithString: "Permissions").styled(font: Theme.boldFont)
        let currentBits = UInt64(role.permissions) ?? 0
        rolePermChecks = []
        var gridRows: [[NSView]] = []
        let allPerms = Self.editablePermissions
        for idx in stride(from: 0, to: allPerms.count, by: 2) {
            let leftDef = allPerms[idx]
            let leftBtn = NSButton(checkboxWithTitle: leftDef.title, target: nil, action: nil)
            leftBtn.controlSize = .small
            leftBtn.state = (currentBits & leftDef.bit) != 0 ? .on : .off
            leftBtn.isEnabled = editableThisRole
            rolePermChecks.append((leftDef.bit, leftBtn))

            if idx + 1 < allPerms.count {
                let rightDef = allPerms[idx + 1]
                let rightBtn = NSButton(checkboxWithTitle: rightDef.title, target: nil, action: nil)
                rightBtn.controlSize = .small
                rightBtn.state = (currentBits & rightDef.bit) != 0 ? .on : .off
                rightBtn.isEnabled = editableThisRole
                rolePermChecks.append((rightDef.bit, rightBtn))
                gridRows.append([leftBtn, rightBtn])
            } else {
                gridRows.append([leftBtn, NSGridCell.emptyContentView])
            }
        }
        let permsGrid = NSGridView(views: gridRows)
        permsGrid.rowSpacing = 6
        permsGrid.columnSpacing = 24
        permsCard.setRows([permsTitle, permsGrid])
        contentStack.addArrangedSubview(permsCard)
        permsCard.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -48).isActive = true

        // Action row
        let actionRow = NSStackView()
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.spacing = 10

        if let roleStatusText {
            let st = NSTextField(labelWithString: roleStatusText)
            st.font = Theme.smallFont
            st.textColor = .secondaryLabelColor
            actionRow.addArrangedSubview(st)
        }
        actionRow.addArrangedSubview(NSView())

        if editableThisRole && !isEveryone {
            let delBtn = ClosureActionButton(title: "Delete Role…") { [weak self] in
                self?.confirmDeleteRole(role)
            }
            delBtn.bezelStyle = .rounded
            delBtn.contentTintColor = .systemRed
            actionRow.addArrangedSubview(delBtn)
        }
        let saveRoleBtn = ClosureActionButton(title: "Save Role") { [weak self] in
            self?.saveSelectedRole(role)
        }
        saveRoleBtn.bezelStyle = .rounded
        saveRoleBtn.isEnabled = editableThisRole
        actionRow.addArrangedSubview(saveRoleBtn)

        contentStack.addArrangedSubview(actionRow)
        actionRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -48).isActive = true

        if !canEdit {
            let note = NSTextField(wrappingLabelWithString: "Viewing roles read-only (requires Manage Roles permission).")
            note.font = Theme.smallFont
            note.textColor = .secondaryLabelColor
            contentStack.addArrangedSubview(note)
        }
    }

    @objc private func roleSelectionChanged(_ sender: NSPopUpButton) {
        selectedRoleID = sender.selectedItem?.representedObject as? Snowflake
        roleStatusText = nil
        rebuildPane()
    }

    private func createNewRole() {
        roleStatusText = "Creating role…"
        rebuildPane()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let created = try await self.session.rest.createRole(in: self.guildID, name: "new role")
                self.session.store.apply(.guildRoleCreate(GuildRoleEvent(guildId: self.guildID, role: created)))
                self.selectedRoleID = created.id
                self.roleStatusText = "Created “\(created.name)”"
                if self.selectedPane == .roles { self.rebuildPane() }
            } catch {
                self.roleStatusText = nil
                self.showError("Couldn't create role", detail: error.localizedDescription)
            }
        }
    }

    private func saveSelectedRole(_ role: Role) {
        let isEveryone = role.id == guildID
        let newName = isEveryone ? nil : roleNameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        // Preserve unmanaged Discord permission bits that aren't displayed in our checklist.
        let editableMask = rolePermChecks.reduce(UInt64(0)) { $0 | $1.bit }
        let originalBits = UInt64(role.permissions) ?? 0
        var bits: UInt64 = originalBits & ~editableMask
        for (bit, btn) in rolePermChecks where btn.state == .on {
            bits |= bit
        }
        let rgbInt: Int?
        if isEveryone {
            rgbInt = nil
        } else if roleColorWell.color.alphaComponent < 0.05 {
            rgbInt = 0
        } else if let srgb = roleColorWell.color.usingColorSpace(.sRGB) {
            let r = Int(round(srgb.redComponent * 255))
            let g = Int(round(srgb.greenComponent * 255))
            let b = Int(round(srgb.blueComponent * 255))
            rgbInt = (r << 16) | (g << 8) | b
        } else {
            rgbInt = role.color
        }
        let hoist: Bool? = isEveryone ? nil : (roleHoistCheck.state == .on)
        let mentionable: Bool? = isEveryone ? nil : (roleMentionableCheck.state == .on)

        roleStatusText = "Saving…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let updated = try await self.session.rest.updateRole(
                    role.id, in: self.guildID, name: newName, permissions: bits,
                    color: rgbInt, hoist: hoist, mentionable: mentionable
                )
                self.session.store.apply(.guildRoleUpdate(GuildRoleEvent(guildId: self.guildID, role: updated)))
                self.roleStatusText = "Saved ✓"
                if self.selectedPane == .roles { self.rebuildPane() }
            } catch {
                self.roleStatusText = nil
                self.showError("Couldn't save role", detail: error.localizedDescription)
                if self.selectedPane == .roles { self.rebuildPane() }
            }
        }
    }

    private func confirmDeleteRole(_ role: Role) {
        guard let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete role “\(role.name)”?"
        alert.informativeText = "Members with this role will lose its permissions immediately."
        alert.addButton(withTitle: "Delete Role").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            Task { @MainActor in
                do {
                    try await self.session.rest.deleteRole(role.id, in: self.guildID)
                    self.session.store.apply(.guildRoleDelete(GuildRoleDeleteEvent(guildId: self.guildID, roleId: role.id)))
                    self.selectedRoleID = nil
                    self.roleStatusText = "Deleted “\(role.name)”"
                    if self.selectedPane == .roles { self.rebuildPane() }
                } catch {
                    self.showError("Couldn't delete role", detail: error.localizedDescription)
                }
            }
        }
    }

    // MARK: - Members & Moderation Pane (`A-03`)

    private func buildMembersPane() {
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        let heading = NSTextField(labelWithString: "Members")
        heading.font = Theme.headingFont
        headerRow.addArrangedSubview(heading)
        headerRow.addArrangedSubview(NSView())

        memberSearchField.placeholderString = "Search members…"
        memberSearchField.target = self
        memberSearchField.action = #selector(reloadMembers)
        memberSearchField.translatesAutoresizingMaskIntoConstraints = false
        memberSearchField.widthAnchor.constraint(equalToConstant: 200).isActive = true
        headerRow.addArrangedSubview(memberSearchField)

        let refreshBtn = NSButton(title: "Refresh", target: self, action: #selector(reloadMembers))
        refreshBtn.bezelStyle = .rounded
        headerRow.addArrangedSubview(refreshBtn)
        contentStack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -48).isActive = true

        if !membersLoaded && !loadingMembers && membersError == nil {
            reloadMembers()
            return
        }

        if loadingMembers {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            contentStack.addArrangedSubview(spinner)
            return
        }

        if let membersError {
            let err = NSTextField(wrappingLabelWithString: membersError)
            err.textColor = .systemRed
            err.font = Theme.smallFont
            contentStack.addArrangedSubview(err)
            return
        }

        let displayMembers: [Member]
        if fetchedMembers.isEmpty {
            displayMembers = store.cachedMembers(in: guildID)
        } else {
            displayMembers = fetchedMembers
        }

        if displayMembers.isEmpty {
            let empty = NSTextField(labelWithString: "No members matched.")
            empty.textColor = .secondaryLabelColor
            contentStack.addArrangedSubview(empty)
            return
        }

        let guild = store.guilds[guildID]
        let rolesByID = Dictionary((guild?.roles ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let scale = window?.backingScaleFactor ?? 2

        let card = SettingsSectionCard()
        var rows: [NSView] = []
        for member in displayMembers.prefix(80) {
            guard let uid = member.resolvedUserId else { continue }
            let user = member.user ?? store.user(uid) ?? User(id: uid, username: uid)
            let avatar = RemoteImageView()
            avatar.cornerRadius = 15
            avatar.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                avatar.widthAnchor.constraint(equalToConstant: 30),
                avatar.heightAnchor.constraint(equalToConstant: 30),
            ])
            avatar.setImage(MediaRequest.avatarURL(for: user, pixels: Int(30 * scale)),
                            pointSize: NSSize(width: 30, height: 30))

            let shown = member.displayName ?? user.displayName
            let nameLabel = NSTextField(labelWithString: shown)
            nameLabel.font = Theme.boldFont
            let roleNames = member.roles.compactMap { rolesByID[$0]?.name }.filter { $0 != "@everyone" }
            let subText = "@\(user.username)" + (roleNames.isEmpty ? "" : " · " + roleNames.prefix(3).joined(separator: ", "))
            let subLabel = NSTextField(labelWithString: subText)
            subLabel.font = Theme.captionFont
            subLabel.textColor = .secondaryLabelColor
            subLabel.lineBreakMode = .byTruncatingTail

            let labels = NSStackView(views: [nameLabel, subLabel])
            labels.orientation = .vertical
            labels.alignment = .leading
            labels.spacing = 1

            let rowViews: [NSView]
            let canMod = uid != store.me?.id && (
                store.canManageRoles(in: guildID) || store.canModerateMembers(in: guildID)
                    || store.canKickMembers(in: guildID) || store.canBanMembers(in: guildID)
                    || store.canManageGuild(in: guildID)
            )
            if canMod {
                let actionsBtn = ClosureActionButton(title: "Moderate ▾") { [weak self] in
                    guard let self, let window = self.window else { return }
                    let menu = ModerationMenuHelper.buildMenu(
                        userID: uid,
                        displayName: shown,
                        currentRoles: member.roles,
                        guildID: self.guildID,
                        session: self.session,
                        window: window,
                        onDidMutate: { [weak self] in self?.reloadMembers() }
                    )
                    let loc = window.mouseLocationOutsideOfEventStream
                    if let contentView = window.contentView {
                        menu.popUp(positioning: nil, at: contentView.convert(loc, from: nil), in: contentView)
                    }
                }
                actionsBtn.bezelStyle = .rounded
                actionsBtn.controlSize = .small
                rowViews = [avatar, labels, NSView(), actionsBtn]
            } else {
                rowViews = [avatar, labels, NSView()]
            }

            let row = NSStackView(views: rowViews)
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            rows.append(row)
        }
        card.setRows(rows)
        contentStack.addArrangedSubview(card)
        card.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -48).isActive = true
    }

    @objc private func reloadMembers() {
        let query = memberSearchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        loadingMembers = true
        membersError = nil
        membersLoaded = true
        rebuildPane()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if query.isEmpty {
                    self.fetchedMembers = try await self.session.rest.guildMembers(in: self.guildID, limit: 100)
                } else {
                    self.fetchedMembers = try await self.session.rest.searchGuildMembers(in: self.guildID, query: query, limit: 50)
                }
                self.loadingMembers = false
                if self.selectedPane == .members { self.rebuildPane() }
            } catch {
                // Fall back cleanly to cached members when Discord restricts GET /members for non-privileged clients.
                self.loadingMembers = false
                let cached = self.store.cachedMembers(in: self.guildID).filter { member in
                    guard !query.isEmpty else { return true }
                    let needle = query.lowercased()
                    return (member.displayName?.lowercased().contains(needle) == true)
                        || (member.user?.username.lowercased().contains(needle) == true)
                }
                if !cached.isEmpty {
                    self.fetchedMembers = cached
                    self.membersError = nil
                } else {
                    self.membersError = error.localizedDescription
                }
                if self.selectedPane == .members { self.rebuildPane() }
            }
        }
    }

    // MARK: - Bans Pane (`A-05`)

    private func buildBansPane() {
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        let heading = NSTextField(labelWithString: "Server Bans")
        heading.font = Theme.headingFont
        headerRow.addArrangedSubview(heading)
        headerRow.addArrangedSubview(NSView())
        let refreshBtn = NSButton(title: "Refresh", target: self, action: #selector(reloadBans))
        refreshBtn.bezelStyle = .rounded
        headerRow.addArrangedSubview(refreshBtn)
        contentStack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -48).isActive = true

        if !store.canBanMembers(in: guildID) {
            let msg = NSTextField(wrappingLabelWithString: "Viewing or managing bans requires the Ban Members permission.")
            msg.font = Theme.smallFont
            msg.textColor = .secondaryLabelColor
            contentStack.addArrangedSubview(msg)
            return
        }

        if !bansLoaded && !loadingBans && bansError == nil {
            reloadBans()
            return
        }

        if loadingBans {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            contentStack.addArrangedSubview(spinner)
            return
        }

        if let bansError {
            let err = NSTextField(wrappingLabelWithString: bansError)
            err.textColor = .systemRed
            err.font = Theme.smallFont
            contentStack.addArrangedSubview(err)
            return
        }

        if bans.isEmpty {
            let empty = NSTextField(labelWithString: "No banned users in this server.")
            empty.textColor = .secondaryLabelColor
            contentStack.addArrangedSubview(empty)
            return
        }

        let scale = window?.backingScaleFactor ?? 2
        let card = SettingsSectionCard()
        var rows: [NSView] = []
        for ban in bans {
            let avatar = RemoteImageView()
            avatar.cornerRadius = 15
            avatar.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                avatar.widthAnchor.constraint(equalToConstant: 30),
                avatar.heightAnchor.constraint(equalToConstant: 30),
            ])
            avatar.setImage(MediaRequest.avatarURL(for: ban.user, pixels: Int(30 * scale)),
                            pointSize: NSSize(width: 30, height: 30))

            let name = NSTextField(labelWithString: "\(ban.user.displayName) (@\(ban.user.username))")
            name.font = Theme.boldFont
            let reason = NSTextField(labelWithString: ban.reason?.isEmpty == false ? "Reason: \(ban.reason!)" : "No reason provided")
            reason.font = Theme.smallFont
            reason.textColor = .secondaryLabelColor

            let labels = NSStackView(views: [name, reason])
            labels.orientation = .vertical
            labels.alignment = .leading
            labels.spacing = 2

            let unbanBtn = ClosureActionButton(title: "Unban") { [weak self] in
                self?.unban(user: ban.user)
            }
            unbanBtn.bezelStyle = .rounded
            unbanBtn.controlSize = .small

            let row = NSStackView(views: [avatar, labels, NSView(), unbanBtn])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            rows.append(row)
        }
        card.setRows(rows)
        contentStack.addArrangedSubview(card)
        card.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -48).isActive = true
    }

    @objc private func reloadBans() {
        loadingBans = true
        bansLoaded = true
        bansError = nil
        rebuildPane()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                self.bans = try await self.session.rest.guildBans(in: self.guildID, limit: 100)
                self.loadingBans = false
                if self.selectedPane == .bans { self.rebuildPane() }
            } catch {
                self.loadingBans = false
                self.bansError = error.localizedDescription
                if self.selectedPane == .bans { self.rebuildPane() }
            }
        }
    }

    private func unban(user: User) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.session.rest.unbanMember(user.id, from: self.guildID)
                self.bans.removeAll { $0.user.id == user.id }
                if self.selectedPane == .bans { self.rebuildPane() }
            } catch {
                self.showError("Couldn't unban \(user.displayName)", detail: error.localizedDescription)
            }
        }
    }

    // MARK: - Audit Log Pane (`A-07`)

    private func buildAuditLogPane() {
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        let heading = NSTextField(labelWithString: "Audit Log")
        heading.font = Theme.headingFont
        headerRow.addArrangedSubview(heading)
        headerRow.addArrangedSubview(NSView())

        let filterPopup = NSPopUpButton()
        filterPopup.addItems(withTitles: Self.auditFilters.map(\.title))
        filterPopup.selectItem(at: min(max(auditFilterIndex, 0), Self.auditFilters.count - 1))
        filterPopup.target = self
        filterPopup.action = #selector(auditFilterChanged(_:))
        headerRow.addArrangedSubview(filterPopup)

        let refreshBtn = NSButton(title: "Refresh", target: self, action: #selector(reloadAuditLog))
        refreshBtn.bezelStyle = .rounded
        headerRow.addArrangedSubview(refreshBtn)
        contentStack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -48).isActive = true

        if !store.canViewAuditLog(in: guildID) {
            let msg = NSTextField(wrappingLabelWithString: "Viewing the Audit Log requires the View Audit Log permission.")
            msg.font = Theme.smallFont
            msg.textColor = .secondaryLabelColor
            contentStack.addArrangedSubview(msg)
            return
        }

        if auditLog == nil && !loadingAudit && auditError == nil {
            reloadAuditLog()
            return
        }

        if loadingAudit {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            contentStack.addArrangedSubview(spinner)
            return
        }

        if let auditError {
            let err = NSTextField(wrappingLabelWithString: auditError)
            err.textColor = .systemRed
            err.font = Theme.smallFont
            contentStack.addArrangedSubview(err)
            return
        }

        let usersByID = Dictionary((auditLog?.users ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let filterTypes = Self.auditFilters[min(max(auditFilterIndex, 0), Self.auditFilters.count - 1)].types
        let entries = (auditLog?.auditLogEntries ?? []).filter { entry in
            guard let filterTypes else { return true }
            return filterTypes.contains(entry.actionType)
        }

        if entries.isEmpty {
            let empty = NSTextField(labelWithString: "No audit log entries match this filter.")
            empty.textColor = .secondaryLabelColor
            contentStack.addArrangedSubview(empty)
            return
        }

        let card = SettingsSectionCard()
        var rows: [NSView] = []
        for entry in entries.prefix(60) {
            let actor = entry.userId.flatMap { usersByID[$0] ?? store.user($0) }
            let actorName = actor?.displayName ?? entry.userId ?? "System"
            let title = NSTextField(labelWithString: "\(actorName) · \(entry.actionDescription)")
            title.font = Theme.boldFont
            title.lineBreakMode = .byTruncatingTail

            let time = NSTextField(labelWithString: Theme.timeFormatter.string(from: entry.date))
            time.font = Theme.captionFont
            time.textColor = .tertiaryLabelColor
            time.setContentHuggingPriority(.required, for: .horizontal)

            let top = NSStackView(views: [title, NSView(), time])
            top.orientation = .horizontal
            top.alignment = .firstBaseline

            var detailParts: [String] = []
            if let tid = entry.targetId, !tid.isEmpty {
                if let targetUser = usersByID[tid] ?? store.user(tid) {
                    detailParts.append("Target: \(targetUser.displayName)")
                } else if let ch = store.channel(tid) {
                    detailParts.append("Target: #\(ch.displayName)")
                } else if let role = store.guilds[guildID]?.roles.first(where: { $0.id == tid }) {
                    detailParts.append("Target: @\(role.name)")
                } else {
                    detailParts.append("Target ID: \(tid)")
                }
            }
            if !entry.changes.isEmpty {
                let changes = entry.changes.prefix(3).map { c in
                    if let val = c.summaryValue, !val.isEmpty {
                        return "\(c.key) → \(val)"
                    }
                    return c.key
                }.joined(separator: ", ")
                detailParts.append(changes)
            }
            if let reason = entry.reason, !reason.isEmpty {
                detailParts.append("Reason: \(reason)")
            }

            let box = NSStackView(views: [top])
            box.orientation = .vertical
            box.alignment = .leading
            box.spacing = 3
            if !detailParts.isEmpty {
                let det = NSTextField(wrappingLabelWithString: detailParts.joined(separator: "  ·  "))
                det.font = Theme.smallFont
                det.textColor = .secondaryLabelColor
                box.addArrangedSubview(det)
            }
            rows.append(box)
        }
        card.setRows(rows)
        contentStack.addArrangedSubview(card)
        card.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -48).isActive = true
    }

    @objc private func auditFilterChanged(_ sender: NSPopUpButton) {
        auditFilterIndex = sender.indexOfSelectedItem
        reloadAuditLog()
    }

    @objc private func reloadAuditLog() {
        let restType = Self.auditFilters[min(max(auditFilterIndex, 0), Self.auditFilters.count - 1)].restActionType
        loadingAudit = true
        auditError = nil
        rebuildPane()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                self.auditLog = try await self.session.rest.auditLog(in: self.guildID, actionType: restType, limit: 75)
                self.loadingAudit = false
                if self.selectedPane == .auditLog { self.rebuildPane() }
            } catch {
                self.loadingAudit = false
                self.auditError = error.localizedDescription
                if self.selectedPane == .auditLog { self.rebuildPane() }
            }
        }
    }

    // MARK: - Invites Pane (A-04)

    private func buildInvitesPane() {
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        let heading = NSTextField(labelWithString: "Active Invites")
        heading.font = Theme.headingFont
        headerRow.addArrangedSubview(heading)
        headerRow.addArrangedSubview(NSView())

        if let firstCh = store.channelList(guildID: guildID).compactMap({ item -> Snowflake? in
            if case .channel(let c) = item, store.canCreateInvite(in: c.id) { return c.id }
            return nil
        }).first {
            let createBtn = ClosureActionButton(title: "Create Invite…") { [weak self] in
                self?.onCreateInvite?(firstCh)
            }
            createBtn.bezelStyle = .rounded
            headerRow.addArrangedSubview(createBtn)
        }

        let refreshBtn = NSButton(title: "Refresh", target: self, action: #selector(reloadInvites))
        refreshBtn.bezelStyle = .rounded
        headerRow.addArrangedSubview(refreshBtn)
        contentStack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -48).isActive = true

        if !store.canManageGuild(in: guildID) {
            let msg = NSTextField(wrappingLabelWithString: "Viewing the full server invite list requires the Manage Server permission.")
            msg.font = Theme.smallFont
            msg.textColor = .secondaryLabelColor
            contentStack.addArrangedSubview(msg)
            return
        }

        if !invitesLoaded && !loadingInvites && invitesError == nil {
            reloadInvites()
            return
        }

        if loadingInvites {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            contentStack.addArrangedSubview(spinner)
            return
        }

        if let invitesError {
            let err = NSTextField(wrappingLabelWithString: invitesError)
            err.textColor = .systemRed
            err.font = Theme.smallFont
            contentStack.addArrangedSubview(err)
            return
        }

        if invites.isEmpty {
            let empty = NSTextField(labelWithString: "No active invites for this server.")
            empty.textColor = .secondaryLabelColor
            contentStack.addArrangedSubview(empty)
            return
        }

        let card = SettingsSectionCard()
        var rows: [NSView] = []
        for invite in invites {
            let codeLabel = NSTextField(labelWithString: invite.code)
            codeLabel.font = Theme.monoFont.withWeight(.semibold)
            let channelName = invite.channel?.name.map { "#\($0)" } ?? "Channel"
            let inviterName = invite.inviter?.displayName ?? "Unknown"
            let usesText: String
            if let maxUses = invite.maxUses, maxUses > 0 {
                usesText = "\(invite.uses ?? 0)/\(maxUses) uses"
            } else {
                usesText = "\(invite.uses ?? 0) uses"
            }
            let detail = NSTextField(labelWithString: "\(channelName) · by \(inviterName) · \(usesText)")
            detail.font = Theme.smallFont
            detail.textColor = .secondaryLabelColor

            let left = NSStackView(views: [codeLabel, detail])
            left.orientation = .vertical
            left.alignment = .leading
            left.spacing = 2

            let copyBtn = ClosureActionButton(title: "Copy") {
                Pasteboard.copy(invite.urlString)
            }
            copyBtn.bezelStyle = .rounded
            copyBtn.controlSize = .small

            let revokeBtn = ClosureActionButton(title: "Revoke") { [weak self] in
                self?.revokeInvite(code: invite.code)
            }
            revokeBtn.bezelStyle = .rounded
            revokeBtn.controlSize = .small
            revokeBtn.contentTintColor = .systemRed

            let row = NSStackView(views: [left, NSView(), copyBtn, revokeBtn])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            rows.append(row)
        }
        card.setRows(rows)
        contentStack.addArrangedSubview(card)
        card.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -48).isActive = true
    }

    // MARK: - Private Server Pane (Tier 4 Link)

    private func buildPrivateSecurityPane() {
        let heading = NSTextField(labelWithString: "Private Server Encryption (Tier 4)")
        heading.font = Theme.headingFont
        contentStack.addArrangedSubview(heading)

        let card = SettingsSectionCard()
        let desc = NSTextField(wrappingLabelWithString:
            "Duhcord supports Post-Quantum MLS (ML-KEM-768 + X25519) end-to-end encryption across individual server channels (Tier 3 · Admins) or the entire server by default (Tier 4 · Server Owner).\n\nCryptographic authority is pinned and enforced inside Duhcord's zero-network sandbox vault — Discord cannot read messages or inject keys.")
        desc.font = Theme.bodyFont
        desc.textColor = .secondaryLabelColor

        let openBtn = ClosureActionButton(title: "Open Private Security Governance…") { [weak self] in
            self?.onOpenPrivateGovernance?()
        }
        openBtn.bezelStyle = .rounded

        card.setRows([desc, openBtn])
        contentStack.addArrangedSubview(card)
        card.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -48).isActive = true
    }

    // MARK: - Actions

    @objc private func fieldEdited() {
        isDirty = true
        saveStatusLabel.stringValue = "You have unsaved changes."
        saveStatusLabel.textColor = .labelColor
    }

    @objc private func pickServerIcon() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            guard let data = try? Data(contentsOf: url), data.count <= 8 * 1024 * 1024 else { return }
            let mime = url.pathExtension.lowercased() == "png" ? "image/png" : "image/jpeg"
            self.pendingIconDataURI = .some("data:\(mime);base64,\(data.base64EncodedString())")
            if let img = NSImage(data: data) {
                self.iconPreview.image = img
            }
            self.fieldEdited()
        }
    }

    @objc private func removeServerIcon() {
        pendingIconDataURI = .some(nil)
        iconPreview.setImage(nil, pointSize: .zero)
        fieldEdited()
    }

    @objc private func resetOverview() {
        pendingIconDataURI = nil
        isDirty = false
        rebuildPane()
    }

    @objc private func saveOverview() {
        guard !isSaving else { return }
        let newName = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty else {
            NSSound.beep()
            return
        }
        let newDesc = descriptionField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let ver = verificationPopup.indexOfSelectedItem
        let notif = notificationsPopup.indexOfSelectedItem
        let filter = filterPopup.indexOfSelectedItem
        let sysRaw = systemChannelPopup.selectedItem?.representedObject as? String
        let sysCh: Snowflake? = (sysRaw?.isEmpty == false) ? sysRaw : nil
        let afkRaw = afkChannelPopup.selectedItem?.representedObject as? String
        let afkCh: Snowflake? = (afkRaw?.isEmpty == false) ? afkRaw : nil
        let afkTimeout = (afkTimeoutPopup.selectedItem?.representedObject as? Int) ?? 300
        let iconChange = pendingIconDataURI

        isSaving = true
        saveButton.isEnabled = false
        saveStatusLabel.stringValue = "Saving…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let updated = try await self.session.rest.updateGuild(
                    self.guildID,
                    name: newName,
                    description: .some(newDesc.isEmpty ? nil : newDesc),
                    iconDataURI: iconChange,
                    verificationLevel: ver,
                    defaultMessageNotifications: notif,
                    explicitContentFilter: filter,
                    systemChannelID: .some(sysCh),
                    afkChannelID: .some(afkCh),
                    afkTimeout: afkTimeout
                )
                self.session.store.apply(.guildUpdate(updated))
                self.window?.title = "\(updated.name) — Server Settings"
                self.pendingIconDataURI = nil
                self.isDirty = false
                self.isSaving = false
                self.saveButton.isEnabled = true
            } catch {
                self.isSaving = false
                self.saveButton.isEnabled = true
                self.saveStatusLabel.stringValue = error.localizedDescription
                self.saveStatusLabel.textColor = .systemRed
            }
        }
    }

    @objc private func reloadInvites() {
        loadingInvites = true
        invitesError = nil
        rebuildPane()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                self.invites = try await self.session.rest.guildInvites(in: self.guildID)
                self.invitesLoaded = true
                self.loadingInvites = false
                if self.selectedPane == .invites { self.rebuildPane() }
            } catch {
                self.invitesLoaded = true
                self.loadingInvites = false
                self.invitesError = error.localizedDescription
                if self.selectedPane == .invites { self.rebuildPane() }
            }
        }
    }

    private func revokeInvite(code: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.session.rest.deleteInvite(code: code)
                self.invites.removeAll { $0.code == code }
                if self.selectedPane == .invites { self.rebuildPane() }
            } catch {
                self.showError("Couldn't revoke invite", detail: error.localizedDescription)
            }
        }
    }

    @objc private func confirmLeaveServer() {
        guard let window, let guild = store.guilds[guildID] else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Leave “\(guild.name)”?"
        alert.informativeText = "You won't be able to rejoin unless you receive a new invite."
        alert.addButton(withTitle: "Leave Server").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            Task { @MainActor in
                do {
                    try await self.session.rest.leaveGuild(self.guildID)
                    self.close()
                } catch {
                    self.showError("Couldn't leave server", detail: error.localizedDescription)
                }
            }
        }
    }

    private func showError(_ title: String, detail: String) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.beginSheetModal(for: window, completionHandler: nil)
    }

    private func formLabel(_ text: String) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.font = Theme.bodyFont
        lbl.textColor = .secondaryLabelColor
        return lbl
    }

    // MARK: - Sidebar Table

    func numberOfRows(in tableView: NSTableView) -> Int { Pane.allCases.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let pane = Pane.allCases[row]
        let cell = NSTableCellView()
        let img = NSImageView()
        img.image = NSImage(systemSymbolName: pane.symbol, accessibilityDescription: pane.title)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        img.contentTintColor = .controlAccentColor
        let lbl = NSTextField(labelWithString: pane.title)
        lbl.font = Theme.bodyFont
        [img, lbl].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview($0)
        }
        NSLayoutConstraint.activate([
            img.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            img.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            img.widthAnchor.constraint(equalToConstant: 18),
            lbl.leadingAnchor.constraint(equalTo: img.trailingAnchor, constant: 8),
            lbl.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -6),
            lbl.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = sidebarTable.selectedRow
        guard row >= 0, row < Pane.allCases.count else { return }
        let pane = Pane.allCases[row]
        guard pane != selectedPane else { return }
        selectedPane = pane
        rebuildPane()
    }
}

extension ServerSettingsWindowController: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        fieldEdited()
    }
}

/// Reusable System Settings–style grouped card container used across Server Settings and Channel Settings.
@MainActor
final class SettingsSectionCard: NSView {
    private let stack = NSStackView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        translatesAutoresizingMaskIntoConstraints = false

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        refreshColors()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func setRows(_ views: [NSView]) {
        stack.arrangedSubviews.forEach {
            stack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        for (i, view) in views.enumerated() {
            if i > 0 {
                let sep = NSBox()
                sep.boxType = .separator
                sep.translatesAutoresizingMaskIntoConstraints = false
                stack.addArrangedSubview(sep)
                sep.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
            }
            stack.addArrangedSubview(view)
            if view is NSStackView || view is NSTextField {
                view.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -32).isActive = true
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.045).cgColor
            layer?.borderWidth = 1
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        }
    }
}

@MainActor
final class ClosureActionButton: NSButton {
    private var handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(frame: .zero)
        self.title = title
        self.target = self
        self.action = #selector(run)
    }

    required init?(coder: NSCoder) { fatalError("not used") }
    @objc private func run() { handler() }
}

@MainActor
private final class ServerSettingsFlippedView: NSView {
    override var isFlipped: Bool { true }
}

private extension NSTextField {
    func styled(font: NSFont, color: NSColor = .labelColor) -> NSTextField {
        self.font = font
        self.textColor = color
        return self
    }
}

/// Shared moderation menu builder used in Server Settings Members (`A-03`) and Profile cards/windows.
@MainActor
enum ModerationMenuHelper {
    static func buildMenu(
        userID: Snowflake,
        displayName: String,
        currentRoles: [Snowflake],
        guildID: Snowflake,
        session: DiscordSession,
        window: NSWindow?,
        onDidMutate: (() -> Void)? = nil
    ) -> NSMenu {
        let store = session.store
        let menu = NSMenu()

        // 1. Change Nickname
        if store.canManageNicknames(in: guildID) {
            menu.addItem(ActionMenuItem("Change Nickname…", symbol: "pencil") {
                guard let window else { return }
                let alert = NSAlert()
                alert.messageText = "Change Nickname for \(displayName)"
                alert.informativeText = "Leave blank to reset to their username."
                let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
                field.stringValue = store.memberName(userID, in: guildID) ?? ""
                alert.accessoryView = field
                alert.addButton(withTitle: "Save")
                alert.addButton(withTitle: "Cancel")
                alert.beginSheetModal(for: window) { response in
                    guard response == .alertFirstButtonReturn else { return }
                    let nick = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task { @MainActor in
                        do {
                            try await session.rest.updateMember(userID, in: guildID, nick: .some(nick.isEmpty ? nil : nick))
                            onDidMutate?()
                        } catch {
                            presentError("Couldn't change nickname", detail: error.localizedDescription, window: window)
                        }
                    }
                }
            })
        }

        // 2. Assign / Remove Roles
        if store.canManageRoles(in: guildID), let guild = store.guilds[guildID] {
            let assignable = guild.roles
                .filter { $0.id != guildID && !$0.managed }
                .sorted { $0.position > $1.position }
            if !assignable.isEmpty {
                let roleMenu = NSMenu(title: "Roles")
                let held = Set(currentRoles)
                for role in assignable {
                    let hasRole = held.contains(role.id)
                    let item = ActionMenuItem(role.name) {
                        var next = held
                        if hasRole { next.remove(role.id) } else { next.insert(role.id) }
                        Task { @MainActor in
                            do {
                                try await session.rest.updateMember(userID, in: guildID, roles: Array(next))
                                onDidMutate?()
                            } catch {
                                presentError("Couldn't update roles", detail: error.localizedDescription, window: window)
                            }
                        }
                    }
                    item.state = hasRole ? .on : .off
                    roleMenu.addItem(item)
                }
                let rolesItem = NSMenuItem(title: "Roles", action: nil, keyEquivalent: "")
                rolesItem.image = NSImage(systemSymbolName: "person.badge.key", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
                rolesItem.submenu = roleMenu
                menu.addItem(rolesItem)
            }
        }

        // 3. Timeout
        if store.canModerateMembers(in: guildID) {
            let timeoutMenu = NSMenu(title: "Timeout")
            let durations: [(String, TimeInterval?)] = [
                ("60 Seconds", 60),
                ("5 Minutes", 5 * 60),
                ("10 Minutes", 10 * 60),
                ("1 Hour", 60 * 60),
                ("1 Day", 24 * 60 * 60),
                ("1 Week", 7 * 24 * 60 * 60),
                ("Remove Timeout", nil),
            ]
            for (title, seconds) in durations {
                timeoutMenu.addItem(ActionMenuItem(title) {
                    let isoValue: String?
                    if let seconds {
                        let fmt = ISO8601DateFormatter()
                        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                        isoValue = fmt.string(from: Date().addingTimeInterval(seconds))
                    } else {
                        isoValue = nil
                    }
                    Task { @MainActor in
                        do {
                            try await session.rest.updateMember(userID, in: guildID, timeoutUntilISO: .some(isoValue))
                            onDidMutate?()
                        } catch {
                            presentError("Couldn't update timeout", detail: error.localizedDescription, window: window)
                        }
                    }
                })
            }
            let timeoutItem = NSMenuItem(title: "Timeout", action: nil, keyEquivalent: "")
            timeoutItem.image = NSImage(systemSymbolName: "clock.badge.exclamationmark", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
            timeoutItem.submenu = timeoutMenu
            menu.addItem(timeoutItem)
        }

        // 4. Kick / Ban
        if store.canKickMembers(in: guildID) || store.canBanMembers(in: guildID) {
            menu.addItem(.separator())
        }
        if store.canKickMembers(in: guildID) {
            menu.addItem(ActionMenuItem("Kick \(displayName)…", symbol: "person.fill.xmark") {
                guard let window else { return }
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Kick \(displayName)?"
                alert.informativeText = "They will be removed from the server but can rejoin with a new invite."
                alert.addButton(withTitle: "Kick").hasDestructiveAction = true
                alert.addButton(withTitle: "Cancel")
                alert.beginSheetModal(for: window) { response in
                    guard response == .alertFirstButtonReturn else { return }
                    Task { @MainActor in
                        do {
                            try await session.rest.kickMember(userID, from: guildID)
                            onDidMutate?()
                        } catch {
                            presentError("Couldn't kick \(displayName)", detail: error.localizedDescription, window: window)
                        }
                    }
                }
            })
        }
        if store.canBanMembers(in: guildID) {
            menu.addItem(ActionMenuItem("Ban \(displayName)…", symbol: "hand.raised.slash") {
                guard let window else { return }
                let alert = NSAlert()
                alert.alertStyle = .critical
                alert.messageText = "Ban \(displayName)?"
                alert.informativeText = "They will be permanently banned from this server until unbanned."
                let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 240, height: 26))
                popup.addItems(withTitles: [
                    "Don't delete message history",
                    "Delete previous 1 hour",
                    "Delete previous 24 hours",
                    "Delete previous 7 days",
                ])
                alert.accessoryView = popup
                alert.addButton(withTitle: "Ban").hasDestructiveAction = true
                alert.addButton(withTitle: "Cancel")
                alert.beginSheetModal(for: window) { response in
                    guard response == .alertFirstButtonReturn else { return }
                    let secs: Int
                    switch popup.indexOfSelectedItem {
                    case 1: secs = 3600
                    case 2: secs = 86_400
                    case 3: secs = 604_800
                    default: secs = 0
                    }
                    Task { @MainActor in
                        do {
                            try await session.rest.banMember(userID, from: guildID, deleteMessageSeconds: secs)
                            onDidMutate?()
                        } catch {
                            presentError("Couldn't ban \(displayName)", detail: error.localizedDescription, window: window)
                        }
                    }
                }
            })
        }
        return menu
    }

    private static func presentError(_ title: String, detail: String, window: NSWindow?) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.beginSheetModal(for: window, completionHandler: nil)
    }
}
