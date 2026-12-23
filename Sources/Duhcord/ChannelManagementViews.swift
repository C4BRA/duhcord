import AppKit
import DuhcordCore

// MARK: - Create Channel / Category Sheet (`UI-3`)

@MainActor
final class CreateChannelSheetController: NSViewController {
    private let guildID: Snowflake
    private let initialCategoryID: Snowflake?
    private let creatingCategory: Bool
    private let session: DiscordSession

    private let typeControl = NSSegmentedControl()
    private let nameField = NSTextField()
    private let categoryPopup = NSPopUpButton()
    private let privateToggle = NSButton(checkboxWithTitle: "Private channel (only Admins and selected roles can view)", target: nil, action: nil)
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let createButton = NSButton(title: "Create", target: nil, action: nil)
    private var isSubmitting = false

    init(guildID: Snowflake, categoryID: Snowflake?, creatingCategory: Bool = false, session: DiscordSession) {
        self.guildID = guildID
        self.initialCategoryID = categoryID
        self.creatingCategory = creatingCategory
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let heading = NSTextField(labelWithString: creatingCategory ? "Create Category" : "Create Channel")
        heading.font = Theme.headingFont

        typeControl.segmentCount = 5
        typeControl.setLabel("Text", forSegment: 0)
        typeControl.setLabel("Voice", forSegment: 1)
        typeControl.setLabel("News", forSegment: 2)
        typeControl.setLabel("Forum", forSegment: 3)
        typeControl.setLabel("Media", forSegment: 4)
        typeControl.trackingMode = .selectOne
        typeControl.selectedSegment = 0
        typeControl.isHidden = creatingCategory

        nameField.placeholderString = creatingCategory ? "Category Name" : "new-channel"
        nameField.translatesAutoresizingMaskIntoConstraints = false
        nameField.widthAnchor.constraint(equalToConstant: 320).isActive = true

        let noCat = NSMenuItem(title: "No Category", action: nil, keyEquivalent: "")
        noCat.representedObject = ""
        categoryPopup.menu?.addItem(noCat)
        for cat in session.store.categories(in: guildID) {
            let item = NSMenuItem(title: cat.displayName, action: nil, keyEquivalent: "")
            item.representedObject = cat.id
            categoryPopup.menu?.addItem(item)
            if cat.id == initialCategoryID {
                categoryPopup.select(item)
            }
        }

        statusLabel.font = Theme.smallFont
        statusLabel.textColor = .systemRed
        statusLabel.isHidden = true

        let cancelButton = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancelButton.keyEquivalent = "\u{1b}"
        createButton.title = creatingCategory ? "Create Category" : "Create Channel"
        createButton.target = self
        createButton.action = #selector(submit)
        createButton.keyEquivalent = "\r"

        let buttonRow = NSStackView(views: [NSView(), cancelButton, createButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8

        var views: [NSView] = [heading]
        if !creatingCategory {
            views += [sectionLabel("Channel Type"), typeControl]
        }
        views += [sectionLabel(creatingCategory ? "Category Name" : "Channel Name"), nameField]
        if !creatingCategory {
            views += [sectionLabel("Category"), categoryPopup]
        }
        views += [privateToggle, statusLabel, buttonRow]

        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        buttonRow.widthAnchor.constraint(equalToConstant: 320).isActive = true
        statusLabel.widthAnchor.constraint(equalToConstant: 320).isActive = true

        let root = NSView()
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        view = root
        preferredContentSize = root.fittingSize
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(nameField)
    }

    private func sectionLabel(_ title: String) -> NSTextField {
        let lbl = NSTextField(labelWithString: title)
        lbl.font = Theme.smallFont.withWeight(.semibold)
        lbl.textColor = .secondaryLabelColor
        return lbl
    }

    @objc private func cancel() {
        dismiss(nil)
    }

    @objc private func submit() {
        guard !isSubmitting else { return }
        var name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            NSSound.beep()
            return
        }
        let type: Int
        if creatingCategory {
            type = ChannelKind.category.rawValue
        } else {
            switch typeControl.selectedSegment {
            case 1: type = ChannelKind.voice.rawValue
            case 2: type = ChannelKind.announcement.rawValue
            case 3: type = ChannelKind.forum.rawValue
            case 4: type = ChannelKind.media.rawValue
            default: type = ChannelKind.text.rawValue
            }
        }
        if type == ChannelKind.text.rawValue || type == ChannelKind.announcement.rawValue
            || type == ChannelKind.forum.rawValue || type == ChannelKind.media.rawValue {
            name = name.lowercased().replacingOccurrences(of: " ", with: "-")
        }
        let rawCat = categoryPopup.selectedItem?.representedObject as? String
        let parentID: Snowflake? = creatingCategory ? nil : ((rawCat?.isEmpty == false) ? rawCat : nil)

        var overwrites: [PermissionOverwrite]?
        if privateToggle.state == .on {
            // Deny VIEW_CHANNEL for @everyone (role ID == guild ID).
            overwrites = [
                PermissionOverwrite(id: guildID, type: 0, allow: "0", deny: String(Permissions.viewChannel)),
            ]
        }

        isSubmitting = true
        createButton.isEnabled = false
        statusLabel.isHidden = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let created = try await self.session.rest.createChannel(
                    in: self.guildID, name: name, type: type, parentID: parentID, permissionOverwrites: overwrites
                )
                self.session.store.apply(.channelCreate(created))
                self.dismiss(nil)
            } catch {
                self.isSubmitting = false
                self.createButton.isEnabled = true
                self.statusLabel.stringValue = error.localizedDescription
                self.statusLabel.isHidden = false
            }
        }
    }
}

// MARK: - Channel Settings Window (`UI-3`)

@MainActor
final class ChannelSettingsWindowController: NSWindowController, NSWindowDelegate {
    var onClose: (() -> Void)?

    private let channelID: Snowflake
    private let session: DiscordSession
    private var store: Store { session.store }

    private let tabs = NSTabViewController()

    // Overview controls
    private let nameField = NSTextField()
    private let topicField = NSTextField()
    private let slowmodePopup = NSPopUpButton()
    private let nsfwCheckbox = NSButton(checkboxWithTitle: "Age-Restricted Channel (NSFW)", target: nil, action: nil)
    private let userLimitField = NSTextField()
    private let bitratePopup = NSPopUpButton()
    private let overviewStatus = NSTextField(labelWithString: "")

    // Permissions state
    private let overwriteList = NSStackView()
    private var selectedOverwriteID: Snowflake?
    private let permMatrixStack = NSStackView()
    private let permStatus = NSTextField(labelWithString: "")

    // Invites state
    private let invitesStack = NSStackView()
    private var channelInvites: [Invite] = []

    private static let slowmodeOptions: [(String, Int)] = [
        ("Off", 0), ("5 seconds", 5), ("10 seconds", 10), ("15 seconds", 15), ("30 seconds", 30),
        ("1 minute", 60), ("2 minutes", 120), ("5 minutes", 300), ("10 minutes", 600),
        ("15 minutes", 900), ("30 minutes", 1800), ("1 hour", 3600), ("2 hours", 7200), ("6 hours", 21600),
    ]

    private static let editablePermissions: [(name: String, bit: UInt64)] = [
        ("View Channel", Permissions.viewChannel),
        ("Send Messages", Permissions.sendMessages),
        ("Manage Messages", Permissions.manageMessages),
        ("Attach Files", Permissions.attachFiles),
        ("Add Reactions", Permissions.addReactions),
        ("Read Message History", Permissions.readMessageHistory),
        ("Mention @everyone", Permissions.mentionEveryone),
        ("Create Invite", Permissions.createInstantInvite),
        ("Manage Channel", Permissions.manageChannels),
        ("Connect (Voice)", Permissions.connect),
        ("Speak (Voice)", Permissions.speak),
    ]

    init(channelID: Snowflake, session: DiscordSession) {
        self.channelID = channelID
        self.session = session
        let chName = session.store.channel(channelID)?.displayName ?? "Channel"
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 480),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "#\(chName) — Channel Settings"
        window.minSize = NSSize(width: 520, height: 420)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildUI()
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func windowWillClose(_ notification: Notification) { onClose?() }

    private func buildUI() {
        tabs.tabStyle = .toolbar
        tabs.addTabViewItem(makeTab(title: "Overview", symbol: "slider.horizontal.3", view: buildOverviewTab()))
        tabs.addTabViewItem(makeTab(title: "Permissions", symbol: "lock.shield", view: buildPermissionsTab()))
        if store.channel(channelID)?.kind != .category {
            tabs.addTabViewItem(makeTab(title: "Invites", symbol: "person.badge.plus", view: buildInvitesTab()))
        }
        window?.contentViewController = tabs
    }

    private func makeTab(title: String, symbol: String, view: NSView) -> NSTabViewItem {
        let vc = NSViewController()
        vc.view = view
        let item = NSTabViewItem(viewController: vc)
        item.label = title
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        return item
    }

    // MARK: Overview Tab

    private func buildOverviewTab() -> NSView {
        guard let ch = store.channel(channelID) else { return NSView() }
        let canManage = store.canManageChannel(channelID)

        nameField.stringValue = ch.name ?? ""
        nameField.isEnabled = canManage
        nameField.translatesAutoresizingMaskIntoConstraints = false
        nameField.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true

        var rows: [[NSView]] = [[gridLabel("Name:"), nameField]]

        if ch.kind == .text || ch.kind == .announcement || ch.isForumOrMedia {
            topicField.stringValue = ch.topic ?? ""
            topicField.placeholderString = ch.isForumOrMedia ? "Post guidelines / topic" : "Optional channel topic"
            topicField.isEnabled = canManage
            topicField.translatesAutoresizingMaskIntoConstraints = false
            topicField.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true

            slowmodePopup.removeAllItems()
            for (title, sec) in Self.slowmodeOptions {
                slowmodePopup.addItem(withTitle: title)
                slowmodePopup.lastItem?.representedObject = sec
                if (ch.rateLimitPerUser ?? 0) == sec { slowmodePopup.select(slowmodePopup.lastItem) }
            }
            slowmodePopup.isEnabled = canManage

            nsfwCheckbox.state = ch.nsfw == true ? .on : .off
            nsfwCheckbox.isEnabled = canManage

            rows.append([gridLabel("Topic:"), topicField])
            rows.append([gridLabel("Slowmode:"), slowmodePopup])
            rows.append([NSGridCell.emptyContentView, nsfwCheckbox])
        } else if ch.kind == .voice {
            bitratePopup.removeAllItems()
            for kbps in [8, 16, 32, 64, 96, 128, 256, 384] {
                bitratePopup.addItem(withTitle: "\(kbps) kbps")
                bitratePopup.lastItem?.representedObject = kbps * 1000
                if (ch.bitrate ?? 64_000) == kbps * 1000 { bitratePopup.select(bitratePopup.lastItem) }
            }
            bitratePopup.isEnabled = canManage
            userLimitField.stringValue = String(ch.userLimit ?? 0)
            userLimitField.placeholderString = "0 (no limit)"
            userLimitField.isEnabled = canManage
            rows.append([gridLabel("Bitrate:"), bitratePopup])
            rows.append([gridLabel("User Limit:"), userLimitField])
        }

        let grid = NSGridView(views: rows)
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 12
        grid.columnSpacing = 12

        overviewStatus.font = Theme.smallFont
        overviewStatus.textColor = .secondaryLabelColor

        let saveBtn = NSButton(title: "Save Changes", target: self, action: #selector(saveOverview))
        saveBtn.bezelStyle = .rounded
        saveBtn.keyEquivalent = "\r"
        saveBtn.isEnabled = canManage

        let deleteBtn = NSButton(title: "Delete Channel…", target: self, action: #selector(confirmDeleteChannel))
        deleteBtn.bezelStyle = .rounded
        deleteBtn.contentTintColor = .systemRed
        deleteBtn.isEnabled = canManage

        let footer = NSStackView(views: [deleteBtn, NSView(), overviewStatus, saveBtn])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 10

        let card = SettingsSectionCard()
        card.setRows([grid])

        let rootStack = NSStackView(views: [card, footer])
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 16
        rootStack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        rootStack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(rootStack)
        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: container.topAnchor),
            rootStack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            rootStack.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor),
            card.widthAnchor.constraint(equalTo: rootStack.widthAnchor, constant: -40),
            footer.widthAnchor.constraint(equalTo: rootStack.widthAnchor, constant: -40),
        ])
        return container
    }

    @objc private func saveOverview() {
        guard let ch = store.channel(channelID) else { return }
        var newName = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty else { NSSound.beep(); return }
        if ch.kind == .text || ch.kind == .announcement || ch.isForumOrMedia {
            newName = newName.lowercased().replacingOccurrences(of: " ", with: "-")
        }
        let isText = ch.kind == .text || ch.kind == .announcement || ch.isForumOrMedia
        let isVoice = ch.kind == .voice
        let topicVal: String?? = isText ? .some(topicField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) : nil
        let slowVal: Int? = isText ? ((slowmodePopup.selectedItem?.representedObject as? Int) ?? 0) : nil
        let nsfwVal: Bool? = isText ? (nsfwCheckbox.state == .on) : nil
        let bitrateVal: Int? = isVoice ? (bitratePopup.selectedItem?.representedObject as? Int) : nil
        let limitVal: Int? = isVoice ? max(0, min(99, Int(userLimitField.stringValue) ?? 0)) : nil

        overviewStatus.stringValue = "Saving…"
        overviewStatus.textColor = .secondaryLabelColor
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let updated = try await self.session.rest.updateChannel(
                    self.channelID, name: newName, topic: topicVal, nsfw: nsfwVal,
                    rateLimitPerUser: slowVal, bitrate: bitrateVal, userLimit: limitVal
                )
                self.session.store.apply(.channelUpdate(updated))
                self.window?.title = "#\(updated.displayName) — Channel Settings"
                self.overviewStatus.stringValue = "Saved."
                self.overviewStatus.textColor = .systemGreen
            } catch {
                self.overviewStatus.stringValue = error.localizedDescription
                self.overviewStatus.textColor = .systemRed
            }
        }
    }

    @objc private func confirmDeleteChannel() {
        guard let window, let ch = store.channel(channelID) else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete “\(ch.displayName)”?"
        alert.informativeText = "This permanently deletes the channel and cannot be undone."
        alert.addButton(withTitle: "Delete Channel").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            Task { @MainActor in
                do {
                    try await self.session.rest.deleteChannel(self.channelID)
                    self.close()
                } catch {
                    self.overviewStatus.stringValue = error.localizedDescription
                    self.overviewStatus.textColor = .systemRed
                }
            }
        }
    }

    // MARK: Permissions Tab

    private func buildPermissionsTab() -> NSView {
        let root = NSView()
        let leftScroll = VerticalScrollView()
        overwriteList.orientation = .vertical
        overwriteList.alignment = .leading
        overwriteList.spacing = 4
        overwriteList.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        overwriteList.translatesAutoresizingMaskIntoConstraints = false
        let leftDoc = ChannelFlippedView()
        leftDoc.translatesAutoresizingMaskIntoConstraints = false
        leftDoc.addSubview(overwriteList)
        leftScroll.documentView = leftDoc
        leftScroll.drawsBackground = false

        let rightScroll = VerticalScrollView()
        permMatrixStack.orientation = .vertical
        permMatrixStack.alignment = .leading
        permMatrixStack.spacing = 8
        permMatrixStack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        permMatrixStack.translatesAutoresizingMaskIntoConstraints = false
        let rightDoc = ChannelFlippedView()
        rightDoc.translatesAutoresizingMaskIntoConstraints = false
        rightDoc.addSubview(permMatrixStack)
        rightScroll.documentView = rightDoc
        rightScroll.drawsBackground = false

        let addRoleBtn = NSButton(title: "+ Add Role", target: self, action: #selector(addRoleOverwrite(_:)))
        addRoleBtn.bezelStyle = .rounded
        addRoleBtn.controlSize = .small
        addRoleBtn.isEnabled = store.canManageChannel(channelID)

        permStatus.font = Theme.smallFont
        permStatus.textColor = .secondaryLabelColor

        let divider = NSBox()
        divider.boxType = .separator

        [leftScroll, addRoleBtn, divider, rightScroll, permStatus].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }
        NSLayoutConstraint.activate([
            leftScroll.topAnchor.constraint(equalTo: root.topAnchor),
            leftScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            leftScroll.widthAnchor.constraint(equalToConstant: 175),
            leftScroll.bottomAnchor.constraint(equalTo: addRoleBtn.topAnchor, constant: -8),
            overwriteList.topAnchor.constraint(equalTo: leftDoc.topAnchor),
            overwriteList.leadingAnchor.constraint(equalTo: leftDoc.leadingAnchor),
            overwriteList.trailingAnchor.constraint(equalTo: leftDoc.trailingAnchor),
            overwriteList.bottomAnchor.constraint(equalTo: leftDoc.bottomAnchor),
            leftDoc.widthAnchor.constraint(equalTo: leftScroll.widthAnchor),

            addRoleBtn.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            addRoleBtn.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),

            divider.leadingAnchor.constraint(equalTo: leftScroll.trailingAnchor),
            divider.topAnchor.constraint(equalTo: root.topAnchor),
            divider.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),

            rightScroll.topAnchor.constraint(equalTo: root.topAnchor),
            rightScroll.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            rightScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            rightScroll.bottomAnchor.constraint(equalTo: permStatus.topAnchor, constant: -6),
            permMatrixStack.topAnchor.constraint(equalTo: rightDoc.topAnchor),
            permMatrixStack.leadingAnchor.constraint(equalTo: rightDoc.leadingAnchor),
            permMatrixStack.trailingAnchor.constraint(equalTo: rightDoc.trailingAnchor),
            permMatrixStack.bottomAnchor.constraint(equalTo: rightDoc.bottomAnchor),
            rightDoc.widthAnchor.constraint(equalTo: rightScroll.widthAnchor),

            permStatus.leadingAnchor.constraint(equalTo: divider.trailingAnchor, constant: 16),
            permStatus.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            permStatus.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
        ])

        if let gid = store.channel(channelID)?.guildId {
            selectedOverwriteID = gid // Default to @everyone
        }
        rebuildPermissionsUI()
        return root
    }

    private func rebuildPermissionsUI() {
        overwriteList.arrangedSubviews.forEach { $0.removeFromSuperview() }
        permMatrixStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let ch = store.channel(channelID), let gid = ch.guildId, let guild = store.guilds[gid] else { return }

        let canManage = store.canManageChannel(channelID)
        var targets: [(id: Snowflake, type: Int, label: String)] = [(gid, 0, "@everyone")]
        for ow in ch.permissionOverwrites ?? [] where ow.id != gid {
            let label: String
            if ow.type == 0 {
                label = guild.roles.first(where: { $0.id == ow.id })?.name ?? "Role \(ow.id)"
            } else {
                label = store.memberName(ow.id, in: gid) ?? store.user(ow.id)?.displayName ?? "Member \(ow.id)"
            }
            targets.append((ow.id, ow.type, label))
        }

        if selectedOverwriteID == nil || !targets.contains(where: { $0.id == selectedOverwriteID }) {
            selectedOverwriteID = targets.first?.id
        }

        for target in targets {
            let btn = ClosureActionButton(title: target.label) { [weak self] in
                self?.selectedOverwriteID = target.id
                self?.rebuildPermissionsUI()
            }
            btn.bezelStyle = .recessed
            btn.alignment = .left
            btn.state = target.id == selectedOverwriteID ? .on : .off
            btn.translatesAutoresizingMaskIntoConstraints = false
            btn.widthAnchor.constraint(equalToConstant: 150).isActive = true
            overwriteList.addArrangedSubview(btn)
        }

        guard let target = targets.first(where: { $0.id == selectedOverwriteID }) else { return }
        let existing = (ch.permissionOverwrites ?? []).first(where: { $0.id == target.id })
        var allowBits = UInt64(existing?.allow ?? "0") ?? 0
        var denyBits = UInt64(existing?.deny ?? "0") ?? 0

        let titleRow = NSStackView()
        titleRow.orientation = .horizontal
        let titleLbl = NSTextField(labelWithString: target.label)
        titleLbl.font = Theme.titleFont.withWeight(.semibold)
        titleRow.addArrangedSubview(titleLbl)
        titleRow.addArrangedSubview(NSView())
        if target.id != gid, existing != nil, canManage {
            let removeBtn = ClosureActionButton(title: "Remove Overwrite") { [weak self] in
                self?.deleteOverwrite(target.id)
            }
            removeBtn.bezelStyle = .rounded
            removeBtn.controlSize = .small
            removeBtn.contentTintColor = .systemRed
            titleRow.addArrangedSubview(removeBtn)
        }
        permMatrixStack.addArrangedSubview(titleRow)
        titleRow.widthAnchor.constraint(equalTo: permMatrixStack.widthAnchor, constant: -32).isActive = true

        for perm in Self.editablePermissions {
            let lbl = NSTextField(labelWithString: perm.name)
            lbl.font = Theme.bodyFont

            let seg = NSSegmentedControl(labels: ["✕", "/", "✓"], trackingMode: .selectOne, target: nil, action: nil)
            seg.controlSize = .small
            seg.isEnabled = canManage
            if (denyBits & perm.bit) != 0 {
                seg.selectedSegment = 0
            } else if (allowBits & perm.bit) != 0 {
                seg.selectedSegment = 2
            } else {
                seg.selectedSegment = 1
            }

            let bit = perm.bit
            let handler = SegmentedHandler { [weak self] selected in
                guard let self else { return }
                allowBits &= ~bit
                denyBits &= ~bit
                if selected == 0 { denyBits |= bit } else if selected == 2 { allowBits |= bit }
                self.saveOverwrite(PermissionOverwrite(
                    id: target.id, type: target.type, allow: String(allowBits), deny: String(denyBits)
                ))
            }
            seg.target = handler
            seg.action = #selector(SegmentedHandler.changed(_:))
            objc_setAssociatedObject(seg, &SegmentedHandler.key, handler, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

            let row = NSStackView(views: [lbl, NSView(), seg])
            row.orientation = .horizontal
            row.alignment = .centerY
            permMatrixStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: permMatrixStack.widthAnchor, constant: -32).isActive = true
        }
    }

    @objc private func addRoleOverwrite(_ sender: NSButton) {
        guard let ch = store.channel(channelID), let gid = ch.guildId, let guild = store.guilds[gid] else { return }
        let existingIDs = Set((ch.permissionOverwrites ?? []).map(\.id) + [gid])
        let available = guild.roles.filter { !existingIDs.contains($0.id) }.sorted { $0.position > $1.position }
        let menu = NSMenu()
        if available.isEmpty {
            menu.addItem(ActionMenuItem("All roles already added", enabled: false) {})
        } else {
            for role in available {
                menu.addItem(ActionMenuItem(role.name) { [weak self] in
                    let ow = PermissionOverwrite(id: role.id, type: 0, allow: "0", deny: "0")
                    self?.selectedOverwriteID = role.id
                    self?.saveOverwrite(ow)
                })
            }
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height), in: sender)
    }

    private func saveOverwrite(_ overwrite: PermissionOverwrite) {
        permStatus.stringValue = "Updating permission…"
        permStatus.textColor = .secondaryLabelColor
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.session.rest.putChannelOverwrite(overwrite, in: self.channelID)
                if var ch = self.store.channel(self.channelID) {
                    var list = ch.permissionOverwrites ?? []
                    if let idx = list.firstIndex(where: { $0.id == overwrite.id }) {
                        list[idx] = overwrite
                    } else {
                        list.append(overwrite)
                    }
                    ch.permissionOverwrites = list
                    self.session.store.apply(.channelUpdate(ch))
                }
                self.permStatus.stringValue = "Saved."
                self.permStatus.textColor = .systemGreen
                self.rebuildPermissionsUI()
            } catch {
                self.permStatus.stringValue = error.localizedDescription
                self.permStatus.textColor = .systemRed
                self.rebuildPermissionsUI()
            }
        }
    }

    private func deleteOverwrite(_ overwriteID: Snowflake) {
        permStatus.stringValue = "Removing overwrite…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.session.rest.deleteChannelOverwrite(overwriteID, in: self.channelID)
                if var ch = self.store.channel(self.channelID) {
                    ch.permissionOverwrites?.removeAll { $0.id == overwriteID }
                    self.session.store.apply(.channelUpdate(ch))
                }
                self.permStatus.stringValue = "Removed."
                self.permStatus.textColor = .systemGreen
                self.rebuildPermissionsUI()
            } catch {
                self.permStatus.stringValue = error.localizedDescription
                self.permStatus.textColor = .systemRed
            }
        }
    }

    // MARK: Invites Tab

    private func buildInvitesTab() -> NSView {
        let root = NSView()
        let scroll = VerticalScrollView()
        invitesStack.orientation = .vertical
        invitesStack.alignment = .leading
        invitesStack.spacing = 10
        invitesStack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        invitesStack.translatesAutoresizingMaskIntoConstraints = false
        let doc = ChannelFlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(invitesStack)
        scroll.documentView = doc
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            invitesStack.topAnchor.constraint(equalTo: doc.topAnchor),
            invitesStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            invitesStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            invitesStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.widthAnchor),
        ])
        reloadChannelInvites()
        return root
    }

    private func reloadChannelInvites() {
        invitesStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let loading = NSTextField(labelWithString: "Loading invites…")
        loading.textColor = .secondaryLabelColor
        invitesStack.addArrangedSubview(loading)
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                self.channelInvites = try await self.session.rest.channelInvites(in: self.channelID)
                self.renderChannelInvites()
            } catch {
                self.invitesStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
                let err = NSTextField(wrappingLabelWithString: error.localizedDescription)
                err.textColor = .systemRed
                self.invitesStack.addArrangedSubview(err)
            }
        }
    }

    private func renderChannelInvites() {
        invitesStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if channelInvites.isEmpty {
            let empty = NSTextField(labelWithString: "No active invites for this channel.")
            empty.textColor = .secondaryLabelColor
            invitesStack.addArrangedSubview(empty)
            return
        }
        let card = SettingsSectionCard()
        let rows: [NSView] = channelInvites.map { invite in
            let code = NSTextField(labelWithString: invite.urlString)
            code.font = Theme.monoFont
            let uses = NSTextField(labelWithString: "\(invite.uses ?? 0) uses")
            uses.font = Theme.smallFont
            uses.textColor = .secondaryLabelColor
            let copy = ClosureActionButton(title: "Copy") { Pasteboard.copy(invite.urlString) }
            copy.bezelStyle = .rounded
            copy.controlSize = .small
            let revoke = ClosureActionButton(title: "Revoke") { [weak self] in
                Task { @MainActor in
                    try? await self?.session.rest.deleteInvite(code: invite.code)
                    self?.reloadChannelInvites()
                }
            }
            revoke.bezelStyle = .rounded
            revoke.controlSize = .small
            revoke.contentTintColor = .systemRed
            let row = NSStackView(views: [code, uses, NSView(), copy, revoke])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            return row
        }
        card.setRows(rows)
        invitesStack.addArrangedSubview(card)
        card.widthAnchor.constraint(equalTo: invitesStack.widthAnchor, constant: -40).isActive = true
    }

    private func gridLabel(_ text: String) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.textColor = .secondaryLabelColor
        return lbl
    }
}

// MARK: - Invite Sheet (`UI-3`, `A-04`)

@MainActor
final class InviteSheetController: NSViewController {
    private let channelID: Snowflake
    private let session: DiscordSession

    private let linkField = NSTextField()
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)
    private let expiryPopup = NSPopUpButton()
    private let maxUsesPopup = NSPopUpButton()
    private let temporaryCheckbox = NSButton(checkboxWithTitle: "Grant temporary membership", target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: "Generating invite…")

    private static let expiryOptions: [(String, Int)] = [
        ("30 minutes", 1800), ("1 hour", 3600), ("6 hours", 21600),
        ("12 hours", 43200), ("1 day", 86400), ("7 days", 604800), ("Never", 0),
    ]
    private static let maxUsesOptions: [(String, Int)] = [
        ("No limit", 0), ("1 use", 1), ("5 uses", 5), ("10 uses", 10), ("25 uses", 25), ("100 uses", 100),
    ]

    init(channelID: Snowflake, session: DiscordSession) {
        self.channelID = channelID
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let channel = session.store.channel(channelID)
        let guildName = channel?.guildId.flatMap { session.store.guilds[$0]?.name } ?? "Server"
        let heading = NSTextField(labelWithString: "Invite People to \(guildName)")
        heading.font = Theme.headingFont
        let sub = NSTextField(labelWithString: "Channel: #\(channel?.displayName ?? "")")
        sub.font = Theme.smallFont
        sub.textColor = .secondaryLabelColor

        linkField.isEditable = false
        linkField.isSelectable = true
        linkField.font = Theme.monoFont
        linkField.placeholderString = "https://discord.gg/…"
        linkField.translatesAutoresizingMaskIntoConstraints = false
        linkField.widthAnchor.constraint(equalToConstant: 270).isActive = true

        copyButton.target = self
        copyButton.action = #selector(copyLink)
        copyButton.bezelStyle = .rounded
        copyButton.isEnabled = false

        let linkRow = NSStackView(views: [linkField, copyButton])
        linkRow.orientation = .horizontal
        linkRow.spacing = 8

        for (title, sec) in Self.expiryOptions {
            expiryPopup.addItem(withTitle: title)
            expiryPopup.lastItem?.representedObject = sec
        }
        expiryPopup.selectItem(at: 5) // 7 days default

        for (title, uses) in Self.maxUsesOptions {
            maxUsesPopup.addItem(withTitle: title)
            maxUsesPopup.lastItem?.representedObject = uses
        }

        let regenBtn = NSButton(title: "Generate New Link", target: self, action: #selector(generateInvite))
        regenBtn.bezelStyle = .rounded
        regenBtn.controlSize = .small

        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "Expire After:"), expiryPopup],
            [NSTextField(labelWithString: "Max Uses:"), maxUsesPopup],
            [NSGridCell.emptyContentView, temporaryCheckbox],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 8
        grid.columnSpacing = 10

        statusLabel.font = Theme.smallFont
        statusLabel.textColor = .secondaryLabelColor

        let doneBtn = NSButton(title: "Done", target: self, action: #selector(closeSheet))
        doneBtn.bezelStyle = .rounded
        doneBtn.keyEquivalent = "\r"

        let bottom = NSStackView(views: [regenBtn, NSView(), doneBtn])
        bottom.orientation = .horizontal
        bottom.spacing = 8

        let stack = NSStackView(views: [heading, sub, linkRow, grid, statusLabel, bottom])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        bottom.widthAnchor.constraint(equalToConstant: 350).isActive = true

        let root = NSView()
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        view = root
        preferredContentSize = root.fittingSize
        generateInvite()
    }

    @objc private func generateInvite() {
        let maxAge = (expiryPopup.selectedItem?.representedObject as? Int) ?? 604_800
        let maxUses = (maxUsesPopup.selectedItem?.representedObject as? Int) ?? 0
        let temp = temporaryCheckbox.state == .on
        statusLabel.stringValue = "Generating invite…"
        statusLabel.textColor = .secondaryLabelColor
        copyButton.isEnabled = false
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let invite = try await self.session.rest.createInvite(
                    in: self.channelID, maxAge: maxAge, maxUses: maxUses, temporary: temp
                )
                self.linkField.stringValue = invite.urlString
                self.copyButton.isEnabled = true
                self.copyButton.title = "Copy"
                self.statusLabel.stringValue = "Invite link ready."
            } catch {
                self.statusLabel.stringValue = error.localizedDescription
                self.statusLabel.textColor = .systemRed
            }
        }
    }

    @objc private func copyLink() {
        guard !linkField.stringValue.isEmpty else { return }
        Pasteboard.copy(linkField.stringValue)
        copyButton.title = "Copied!"
    }

    @objc private func closeSheet() { dismiss(nil) }
}

// MARK: - Edit Server Nickname Sheet

@MainActor
final class EditNicknameSheetController: NSViewController {
    private let guildID: Snowflake
    private let session: DiscordSession
    private let field = NSTextField()
    private let statusLabel = NSTextField(labelWithString: "")

    init(guildID: Snowflake, session: DiscordSession) {
        self.guildID = guildID
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let guildName = session.store.guilds[guildID]?.name ?? "Server"
        let heading = NSTextField(labelWithString: "Edit Nickname in \(guildName)")
        heading.font = Theme.headingFont
        let currentNick = session.store.me.flatMap { session.store.memberName($0.id, in: guildID) }
        field.stringValue = currentNick == session.store.me?.displayName ? "" : (currentNick ?? "")
        field.placeholderString = session.store.me?.displayName ?? "Nickname"
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(equalToConstant: 300).isActive = true

        statusLabel.font = Theme.smallFont
        statusLabel.textColor = .systemRed
        statusLabel.isHidden = true

        let resetBtn = NSButton(title: "Reset", target: self, action: #selector(clearNick))
        let cancelBtn = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancelBtn.keyEquivalent = "\u{1b}"
        let saveBtn = NSButton(title: "Save", target: self, action: #selector(save))
        saveBtn.keyEquivalent = "\r"

        let row = NSStackView(views: [resetBtn, NSView(), cancelBtn, saveBtn])
        row.orientation = .horizontal
        row.spacing = 8

        let stack = NSStackView(views: [heading, field, statusLabel, row])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: 300).isActive = true

        let root = NSView()
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        view = root
        preferredContentSize = root.fittingSize
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(field)
    }

    @objc private func clearNick() { field.stringValue = "" }
    @objc private func cancel() { dismiss(nil) }

    @objc private func save() {
        let nick = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.session.rest.updateMyNickname(in: self.guildID, nick: nick.isEmpty ? nil : nick)
                self.dismiss(nil)
            } catch {
                self.statusLabel.stringValue = error.localizedDescription
                self.statusLabel.isHidden = false
            }
        }
    }
}

@MainActor
private final class SegmentedHandler: NSObject {
    static var key: UInt8 = 0
    private let handler: (Int) -> Void
    init(_ handler: @escaping (Int) -> Void) { self.handler = handler }
    @objc func changed(_ sender: NSSegmentedControl) { handler(sender.selectedSegment) }
}

@MainActor
private final class ChannelFlippedView: NSView {
    override var isFlipped: Bool { true }
}
