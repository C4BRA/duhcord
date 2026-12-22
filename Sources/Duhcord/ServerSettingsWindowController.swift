import AppKit
import DuhcordCore
import UniformTypeIdentifiers

/// Non-blocking macOS System Settings–style Server Settings window (`UI-1`, `A-01`, `A-04`).
/// Left `.sidebar` navigation list with SF Symbols + right scrollable inset-card content pane
/// + floating dirty-state Save/Reset bar.
@MainActor
final class ServerSettingsWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    enum Pane: CaseIterable {
        case overview
        case invites
        case privateSecurity

        var title: String {
            switch self {
            case .overview: return "Overview"
            case .invites: return "Invites"
            case .privateSecurity: return "Private Server"
            }
        }

        var symbol: String {
            switch self {
            case .overview: return "slider.horizontal.3"
            case .invites: return "person.badge.plus"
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
    private var loadingInvites = false
    private var invitesError: String?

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
        case .invites:
            buildInvitesPane()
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

        // System channel picker
        systemChannelPopup.removeAllItems()
        systemChannelPopup.addItem(withTitle: "None")
        systemChannelPopup.lastItem?.representedObject = ""
        let textChannels = store.channelList(guildID: guildID).compactMap { item -> Channel? in
            if case .channel(let c) = item { return c }
            return nil
        }
        for ch in textChannels {
            systemChannelPopup.addItem(withTitle: "#\(ch.displayName)")
            systemChannelPopup.lastItem?.representedObject = ch.id
            if ch.id == guild.systemChannelId { systemChannelPopup.select(systemChannelPopup.lastItem) }
        }
        systemChannelPopup.isEnabled = canEdit
        systemChannelPopup.target = self
        systemChannelPopup.action = #selector(fieldEdited)

        // AFK channel picker
        afkChannelPopup.removeAllItems()
        afkChannelPopup.addItem(withTitle: "No Inactive Channel")
        afkChannelPopup.lastItem?.representedObject = ""
        let voiceChannels = store.channelList(guildID: guildID).compactMap { item -> Channel? in
            if case .voiceChannel(let c) = item { return c }
            return nil
        }
        for ch in voiceChannels {
            afkChannelPopup.addItem(withTitle: ch.displayName)
            afkChannelPopup.lastItem?.representedObject = ch.id
            if ch.id == guild.afkChannelId { afkChannelPopup.select(afkChannelPopup.lastItem) }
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

        if invites.isEmpty && !loadingInvites && invitesError == nil {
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
                self.loadingInvites = false
                if self.selectedPane == .invites { self.rebuildPane() }
            } catch {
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
        alert.beginSheetModal(for: window)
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
