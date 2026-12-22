import AppKit
import DuhcordCore
import UniformTypeIdentifiers

// MARK: - Friends List & Friend Requests Window (`S-01`)

@MainActor
final class FriendsWindowController: NSWindowController, NSWindowDelegate {
    var onOpenDM: ((Snowflake) -> Void)?
    var onStartCall: ((Snowflake) -> Void)?
    var onShowProfile: ((_ userID: Snowflake, _ rect: NSRect, _ view: NSView) -> Void)?
    var onClose: (() -> Void)?

    private enum Tab: Int {
        case online = 0
        case all = 1
        case pending = 2
        case blocked = 3
    }

    private let session: DiscordSession
    private var store: Store { session.store }
    private let segmented = NSSegmentedControl(labels: ["Online", "All", "Pending", "Blocked"],
                                               trackingMode: .selectOne, target: nil, action: nil)
    private let addField = NSTextField()
    private let addButton = NSButton(title: "Send Request", target: nil, action: nil)
    private let addStatus = NSTextField(labelWithString: "")
    private let scroll = VerticalScrollView()
    private let stack = NSStackView()
    private let emptyLabel = NSTextField(labelWithString: "")

    private var selectedTab: Tab = .online

    init(session: DiscordSession) {
        self.session = session
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 540),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Friends"
        window.minSize = NSSize(width: 440, height: 380)
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        super.init(window: window)
        window.delegate = self
        buildUI()
        window.center()
        reload()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func windowWillClose(_ notification: Notification) { onClose?() }

    private func buildUI() {
        let root = NSView()

        segmented.selectedSegment = 0
        segmented.target = self
        segmented.action = #selector(tabChanged)

        addField.placeholderString = "Add friend by Discord username…"
        addField.target = self
        addField.action = #selector(sendRequest)
        addButton.bezelStyle = .rounded
        addButton.target = self
        addButton.action = #selector(sendRequest)
        addStatus.font = Theme.captionFont
        addStatus.textColor = .secondaryLabelColor
        addStatus.isHidden = true

        let addRow = NSStackView(views: [addField, addButton])
        addRow.orientation = .horizontal
        addRow.spacing = 8

        let divider = NSBox()
        divider.boxType = .separator

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 16, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let doc = SocialFlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        emptyLabel.font = Theme.bodyFont
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        [segmented, addRow, addStatus, divider, scroll, emptyLabel].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }
        NSLayoutConstraint.activate([
            segmented.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 12),
            segmented.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            segmented.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),

            addRow.topAnchor.constraint(equalTo: segmented.bottomAnchor, constant: 10),
            addRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            addRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),

            addStatus.topAnchor.constraint(equalTo: addRow.bottomAnchor, constant: 4),
            addStatus.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            addStatus.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),

            divider.topAnchor.constraint(equalTo: addStatus.bottomAnchor, constant: 8),
            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            scroll.topAnchor.constraint(equalTo: divider.bottomAnchor),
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
        ])
        window?.contentView = root
    }

    @objc private func tabChanged() {
        selectedTab = Tab(rawValue: segmented.selectedSegment) ?? .online
        reload()
    }

    @objc private func sendRequest() {
        let username = addField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !username.isEmpty else { return }
        addButton.isEnabled = false
        addStatus.stringValue = "Sending request to \(username)…"
        addStatus.textColor = .secondaryLabelColor
        addStatus.isHidden = false
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.session.rest.sendFriendRequest(username: username)
                self.addField.stringValue = ""
                self.addStatus.stringValue = "Friend request sent to \(username) ✓"
                self.addStatus.textColor = .systemGreen
            } catch {
                self.addStatus.stringValue = error.localizedDescription
                self.addStatus.textColor = .systemRed
            }
            self.addButton.isEnabled = true
        }
    }

    func reload() {
        let allFriends = store.friends
        let onlineFriends = allFriends.filter {
            let st = store.presence(of: $0.id)?.status ?? .offline
            return st != .offline
        }
        let pending = store.pendingRelationships
        let blocked = store.blockedRelationships

        segmented.setLabel("Online (\(onlineFriends.count))", forSegment: 0)
        segmented.setLabel("All (\(allFriends.count))", forSegment: 1)
        segmented.setLabel(pending.isEmpty ? "Pending" : "Pending (\(pending.count))", forSegment: 2)
        segmented.setLabel("Blocked (\(blocked.count))", forSegment: 3)

        let shown: [Relationship]
        switch selectedTab {
        case .online: shown = onlineFriends
        case .all: shown = allFriends
        case .pending: shown = pending
        case .blocked: shown = blocked
        }

        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        emptyLabel.isHidden = !shown.isEmpty
        switch selectedTab {
        case .online: emptyLabel.stringValue = "No friends are currently online."
        case .all: emptyLabel.stringValue = "No friends yet. Add someone above!"
        case .pending: emptyLabel.stringValue = "No pending friend requests."
        case .blocked: emptyLabel.stringValue = "No blocked users."
        }

        let scale = window?.backingScaleFactor ?? 2
        for rel in shown {
            let user = rel.user ?? store.user(rel.id) ?? User(id: rel.id, username: "User \(rel.id)")
            let presence = store.presence(of: user.id)
            let status = presence?.status ?? .offline

            let card = SettingsSectionCard()
            let avatar = RemoteImageView()
            avatar.cornerRadius = 16
            avatar.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                avatar.widthAnchor.constraint(equalToConstant: 32),
                avatar.heightAnchor.constraint(equalToConstant: 32),
            ])
            avatar.setImage(MediaRequest.avatarURL(for: user, pixels: Int(32 * scale)),
                            pointSize: NSSize(width: 32, height: 32))

            let name = NSTextField(labelWithString: user.displayName)
            name.font = Theme.boldFont
            let subText: String
            switch rel.kind {
            case .pendingIncoming: subText = "@\(user.username) · Incoming Friend Request"
            case .pendingOutgoing: subText = "@\(user.username) · Outgoing Friend Request"
            case .blocked: subText = "@\(user.username) · Blocked"
            default:
                let act = presence?.customStatus?.headline ?? presence?.shownActivities.first?.headline ?? ProfileText.status(status)
                subText = "@\(user.username) · \(act)"
            }
            let sub = NSTextField(labelWithString: subText)
            sub.font = Theme.captionFont
            sub.textColor = .secondaryLabelColor
            sub.lineBreakMode = .byTruncatingTail

            let labels = NSStackView(views: [name, sub])
            labels.orientation = .vertical
            labels.alignment = .leading
            labels.spacing = 1

            var actions: [NSView] = []
            switch rel.kind {
            case .friend:
                let msgBtn = ClosureActionButton(title: "Message") { [weak self] in self?.onOpenDM?(user.id) }
                msgBtn.bezelStyle = .rounded
                msgBtn.controlSize = .small
                let callBtn = ClosureActionButton(title: "Call") { [weak self] in self?.onStartCall?(user.id) }
                callBtn.bezelStyle = .rounded
                callBtn.controlSize = .small
                let removeBtn = ClosureActionButton(title: "Remove") { [weak self] in
                    self?.runRelationshipAction { try await self?.session.rest.removeRelationship(userID: user.id) }
                }
                removeBtn.bezelStyle = .rounded
                removeBtn.controlSize = .small
                removeBtn.contentTintColor = .systemRed
                actions = [msgBtn, callBtn, removeBtn]
            case .pendingIncoming:
                let acceptBtn = ClosureActionButton(title: "Accept") { [weak self] in
                    self?.runRelationshipAction { try await self?.session.rest.acceptFriendRequest(userID: user.id) }
                }
                acceptBtn.bezelStyle = .rounded
                acceptBtn.controlSize = .small
                let ignoreBtn = ClosureActionButton(title: "Ignore") { [weak self] in
                    self?.runRelationshipAction { try await self?.session.rest.removeRelationship(userID: user.id) }
                }
                ignoreBtn.bezelStyle = .rounded
                ignoreBtn.controlSize = .small
                actions = [acceptBtn, ignoreBtn]
            case .pendingOutgoing:
                let cancelBtn = ClosureActionButton(title: "Cancel") { [weak self] in
                    self?.runRelationshipAction { try await self?.session.rest.removeRelationship(userID: user.id) }
                }
                cancelBtn.bezelStyle = .rounded
                cancelBtn.controlSize = .small
                actions = [cancelBtn]
            case .blocked:
                let unblockBtn = ClosureActionButton(title: "Unblock") { [weak self] in
                    self?.runRelationshipAction { try await self?.session.rest.removeRelationship(userID: user.id) }
                }
                unblockBtn.bezelStyle = .rounded
                unblockBtn.controlSize = .small
                actions = [unblockBtn]
            case .unknown:
                break
            }

            let row = NSStackView(views: [avatar, labels, NSView()] + actions)
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            card.setRows([row])
            stack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
        }
    }

    private func runRelationshipAction(_ work: @escaping () async throws -> Void) {
        Task { @MainActor [weak self] in
            do {
                try await work()
            } catch {
                guard let window = self?.window else { return }
                let alert = NSAlert()
                alert.messageText = "Action failed"
                alert.informativeText = error.localizedDescription
                alert.beginSheetModal(for: window, completionHandler: nil)
            }
        }
    }
}

// MARK: - Edit Global & Per-Server Profile Sheet (`S-02`)

@MainActor
final class EditProfileSheetController: NSViewController {
    private let session: DiscordSession
    private let guildID: Snowflake?

    private let tabs = NSSegmentedControl(labels: ["Global Profile", "Server Profile"],
                                          trackingMode: .selectOne, target: nil, action: nil)
    private let avatarPreview = RemoteImageView()
    private let displayNameField = NSTextField()
    private let pronounsField = NSTextField()
    private let bioField = NSTextField()
    private let serverNickField = NSTextField()
    private let serverBioField = NSTextField()
    private let globalBox = NSStackView()
    private let serverBox = NSStackView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let saveButton = NSButton(title: "Save Profile", target: nil, action: nil)

    private var pendingAvatarURI: String??

    init(session: DiscordSession, guildID: Snowflake?) {
        self.session = session
        self.guildID = guildID
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 450, height: 390))
        let me = session.store.me

        let title = NSTextField(labelWithString: "Edit Profile")
        title.font = Theme.headingFont

        tabs.selectedSegment = 0
        tabs.setEnabled(guildID != nil, forSegment: 1)
        tabs.target = self
        tabs.action = #selector(tabChanged)

        // Global Profile
        avatarPreview.cornerRadius = 28
        avatarPreview.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            avatarPreview.widthAnchor.constraint(equalToConstant: 56),
            avatarPreview.heightAnchor.constraint(equalToConstant: 56),
        ])
        if let me {
            avatarPreview.setImage(MediaRequest.avatarURL(for: me, pixels: 112), pointSize: NSSize(width: 56, height: 56))
        }
        let changeAvatarBtn = NSButton(title: "Change Avatar…", target: self, action: #selector(pickAvatar))
        changeAvatarBtn.bezelStyle = .rounded
        changeAvatarBtn.controlSize = .small
        let removeAvatarBtn = NSButton(title: "Remove", target: self, action: #selector(removeAvatar))
        removeAvatarBtn.bezelStyle = .rounded
        removeAvatarBtn.controlSize = .small
        let avatarRow = NSStackView(views: [avatarPreview, changeAvatarBtn, removeAvatarBtn])
        avatarRow.orientation = .horizontal
        avatarRow.alignment = .centerY
        avatarRow.spacing = 10

        displayNameField.stringValue = me?.globalName ?? ""
        displayNameField.placeholderString = me?.username ?? "Display Name"
        pronounsField.placeholderString = "Optional pronouns (e.g. they/them)"
        bioField.placeholderString = "About Me (Markdown supported)"
        bioField.usesSingleLineMode = false
        bioField.lineBreakMode = .byWordWrapping

        let globalGrid = NSGridView(views: [
            [fieldLabel("Display Name:"), displayNameField],
            [fieldLabel("Pronouns:"), pronounsField],
            [fieldLabel("About Me:"), bioField],
        ])
        globalGrid.column(at: 0).xPlacement = .trailing
        globalGrid.rowSpacing = 10
        globalGrid.columnSpacing = 10
        [displayNameField, pronounsField, bioField].forEach {
            $0.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true
        }
        bioField.heightAnchor.constraint(equalToConstant: 64).isActive = true

        globalBox.orientation = .vertical
        globalBox.alignment = .leading
        globalBox.spacing = 14
        globalBox.addArrangedSubview(avatarRow)
        globalBox.addArrangedSubview(globalGrid)

        // Server Profile
        let currentNick = guildID.flatMap { gid in
            me.flatMap { session.store.memberName($0.id, in: gid) }
        } ?? ""
        let serverName = guildID.flatMap { session.store.guilds[$0]?.name } ?? "Server"
        let serverNote = NSTextField(labelWithString: "Customize how you appear in \(serverName).")
        serverNote.font = Theme.smallFont
        serverNote.textColor = .secondaryLabelColor
        serverNickField.stringValue = currentNick == me?.displayName ? "" : currentNick
        serverNickField.placeholderString = me?.displayName ?? "Server Nickname"
        serverBioField.placeholderString = "Per-server bio (optional)"

        let serverGrid = NSGridView(views: [
            [fieldLabel("Server Nickname:"), serverNickField],
            [fieldLabel("Server Bio:"), serverBioField],
        ])
        serverGrid.column(at: 0).xPlacement = .trailing
        serverGrid.rowSpacing = 10
        serverGrid.columnSpacing = 10
        [serverNickField, serverBioField].forEach {
            $0.widthAnchor.constraint(greaterThanOrEqualToConstant: 250).isActive = true
        }

        serverBox.orientation = .vertical
        serverBox.alignment = .leading
        serverBox.spacing = 12
        serverBox.addArrangedSubview(serverNote)
        serverBox.addArrangedSubview(serverGrid)
        serverBox.isHidden = true

        statusLabel.font = Theme.captionFont
        statusLabel.textColor = .secondaryLabelColor

        let cancelBtn = NSButton(title: "Cancel", target: self, action: #selector(cancelClicked))
        cancelBtn.keyEquivalent = "\u{1b}"
        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"
        saveButton.target = self
        saveButton.action = #selector(saveClicked)

        let footer = NSStackView(views: [statusLabel, NSView(), cancelBtn, saveButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8

        [title, tabs, globalBox, serverBox, footer].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            title.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),

            tabs.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 10),
            tabs.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            tabs.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            globalBox.topAnchor.constraint(equalTo: tabs.bottomAnchor, constant: 16),
            globalBox.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            globalBox.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            serverBox.topAnchor.constraint(equalTo: tabs.bottomAnchor, constant: 16),
            serverBox.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            serverBox.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ])
        view = root

        // Preload current bio & pronouns from profile endpoint
        if let meID = me?.id {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let profile = try? await self.session.rest.profile(of: meID, guildID: self.guildID) {
                    if self.pronounsField.stringValue.isEmpty { self.pronounsField.stringValue = profile.pronouns ?? "" }
                    if self.bioField.stringValue.isEmpty { self.bioField.stringValue = profile.bio ?? "" }
                }
            }
        }
    }

    private func fieldLabel(_ text: String) -> NSTextField {
        let f = NSTextField(labelWithString: text)
        f.font = Theme.smallFont
        f.textColor = .secondaryLabelColor
        return f
    }

    @objc private func tabChanged() {
        let isGlobal = tabs.selectedSegment == 0
        globalBox.isHidden = !isGlobal
        serverBox.isHidden = isGlobal
    }

    @objc private func pickAvatar() {
        guard let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.beginSheetModal(for: window) { [weak self] res in
            guard res == .OK, let url = panel.url, let self,
                  let data = try? Data(contentsOf: url), data.count <= 8 * 1024 * 1024 else { return }
            let mime = url.pathExtension.lowercased() == "png" ? "image/png" : "image/jpeg"
            self.pendingAvatarURI = .some("data:\(mime);base64,\(data.base64EncodedString())")
            self.avatarPreview.image = NSImage(data: data)
        }
    }

    @objc private func removeAvatar() {
        pendingAvatarURI = .some(nil)
        avatarPreview.setImage(nil, pointSize: .zero)
    }

    @objc private func cancelClicked() { dismiss(self) }

    @objc private func saveClicked() {
        saveButton.isEnabled = false
        statusLabel.stringValue = "Saving…"
        statusLabel.textColor = .secondaryLabelColor
        if tabs.selectedSegment == 0 {
            let gn = displayNameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let pronouns = pronounsField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let bio = bioField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let avatarChange = pendingAvatarURI
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let updated = try await self.session.rest.updateCurrentUser(
                        globalName: .some(gn.isEmpty ? nil : gn),
                        avatarDataURI: avatarChange
                    )
                    self.session.store.updateCurrentUser(updated)
                    try await self.session.rest.updateCurrentProfile(bio: bio, pronouns: pronouns)
                    self.dismiss(self)
                } catch {
                    self.statusLabel.stringValue = error.localizedDescription
                    self.statusLabel.textColor = .systemRed
                    self.saveButton.isEnabled = true
                }
            }
        } else if let guildID {
            let nick = serverNickField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let sbio = serverBioField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try await self.session.rest.updateMyGuildProfile(
                        in: guildID,
                        nick: .some(nick.isEmpty ? nil : nick),
                        bio: sbio.isEmpty ? nil : sbio
                    )
                    self.dismiss(self)
                } catch {
                    self.statusLabel.stringValue = error.localizedDescription
                    self.statusLabel.textColor = .systemRed
                    self.saveButton.isEnabled = true
                }
            }
        }
    }
}

// MARK: - Create Group DM / Add Member Sheet (`S-04`)

@MainActor
final class CreateGroupDMSheetController: NSViewController {
    var onCreated: ((Channel) -> Void)?

    private let session: DiscordSession
    private let existingGroupID: Snowflake?
    private let stack = NSStackView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let submitButton = NSButton(title: "Create Group DM", target: nil, action: nil)
    private var selectedIDs: Set<Snowflake> = []

    init(session: DiscordSession, existingGroupID: Snowflake? = nil) {
        self.session = session
        self.existingGroupID = existingGroupID
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 380))
        let isAdding = existingGroupID != nil
        let title = NSTextField(labelWithString: isAdding ? "Add Friend to Group DM" : "New Group DM")
        title.font = Theme.headingFont

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let doc = SocialFlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        let scroll = VerticalScrollView()
        scroll.documentView = doc
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        let existingRecipients = Set(existingGroupID.flatMap { session.store.channel($0)?.recipients?.map(\.id) } ?? [])
        let friends = session.store.friends.filter { !existingRecipients.contains($0.id) }
        if friends.isEmpty {
            let empty = NSTextField(labelWithString: "No eligible friends available.")
            empty.textColor = .secondaryLabelColor
            stack.addArrangedSubview(empty)
        } else {
            for rel in friends {
                let u = rel.user ?? session.store.user(rel.id)
                let label = "\(u?.displayName ?? rel.id) (@\(u?.username ?? rel.id))"
                let check = NSButton(checkboxWithTitle: label, target: self, action: #selector(toggled(_:)))
                check.identifier = NSUserInterfaceItemIdentifier(rel.id)
                stack.addArrangedSubview(check)
            }
        }

        statusLabel.font = Theme.captionFont
        statusLabel.textColor = .systemRed
        let cancelBtn = NSButton(title: "Cancel", target: self, action: #selector(cancelClicked))
        cancelBtn.keyEquivalent = "\u{1b}"
        submitButton.title = isAdding ? "Add Selected" : "Create Group DM"
        submitButton.bezelStyle = .rounded
        submitButton.keyEquivalent = "\r"
        submitButton.target = self
        submitButton.action = #selector(submitClicked)
        submitButton.isEnabled = false

        let buttons = NSStackView(views: [statusLabel, NSView(), cancelBtn, submitButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        [title, scroll, buttons].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            title.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),

            scroll.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            scroll.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -12),

            stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.widthAnchor),

            buttons.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            buttons.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            buttons.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ])
        view = root
    }

    @objc private func toggled(_ sender: NSButton) {
        guard let uid = sender.identifier?.rawValue else { return }
        if sender.state == .on { selectedIDs.insert(uid) } else { selectedIDs.remove(uid) }
        submitButton.isEnabled = !selectedIDs.isEmpty
    }

    @objc private func cancelClicked() { dismiss(self) }

    @objc private func submitClicked() {
        let ids = Array(selectedIDs)
        guard !ids.isEmpty else { return }
        submitButton.isEnabled = false
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if let gid = self.existingGroupID {
                    for uid in ids {
                        try await self.session.rest.addGroupDMRecipient(channelID: gid, userID: uid)
                    }
                    self.dismiss(self)
                } else {
                    let ch = try await self.session.rest.createGroupDM(recipientIDs: ids)
                    self.session.store.apply(.channelCreate(ch))
                    self.onCreated?(ch)
                    self.dismiss(self)
                }
            } catch {
                self.statusLabel.stringValue = error.localizedDescription
                self.submitButton.isEnabled = true
            }
        }
    }
}

// MARK: - Inbox / Recent Mentions Popover (`S-06`)

@MainActor
final class InboxPopoverController: NSViewController {
    var onJumpToMessage: ((_ channelID: Snowflake, _ messageID: Snowflake) -> Void)?
    var onOpenChannel: ((Snowflake) -> Void)?

    private let session: DiscordSession
    private var store: Store { session.store }
    private let segmented = NSSegmentedControl(labels: ["Mentions", "Unreads"],
                                               trackingMode: .selectOne, target: nil, action: nil)
    private let refreshButton = HoverIconButton(symbol: "arrow.clockwise", label: "Refresh", pointSize: 12)
    private let scroll = VerticalScrollView()
    private let stack = NSStackView()
    private let emptyLabel = NSTextField(labelWithString: "")

    private var mentions: [Message] = []
    private var loading = false

    init(session: DiscordSession) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 420))

        segmented.selectedSegment = 0
        segmented.controlSize = .small
        segmented.target = self
        segmented.action = #selector(tabChanged)

        refreshButton.tintColor = .secondaryLabelColor
        refreshButton.onClick = { [weak self] _ in self?.loadMentions() }

        let topBar = NSStackView(views: [segmented, NSView(), refreshButton])
        topBar.orientation = .horizontal
        topBar.alignment = .centerY

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 14, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let doc = SocialFlippedView()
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

        [topBar, scroll, emptyLabel].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }
        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            refreshButton.widthAnchor.constraint(equalToConstant: 24),
            refreshButton.heightAnchor.constraint(equalToConstant: 24),

            scroll.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 8),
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
        ])
        view = root
        preferredContentSize = NSSize(width: 380, height: 420)
        loadMentions()
    }

    @objc private func tabChanged() {
        render()
    }

    private func loadMentions() {
        loading = true
        render()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                self.mentions = try await self.session.rest.recentMentions(limit: 25)
                self.loading = false
                self.render()
            } catch {
                self.loading = false
                self.emptyLabel.stringValue = error.localizedDescription
                self.emptyLabel.isHidden = false
            }
        }
    }

    private func render() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if segmented.selectedSegment == 0 {
            if loading && mentions.isEmpty {
                emptyLabel.stringValue = "Loading recent mentions…"
                emptyLabel.isHidden = false
                return
            }
            emptyLabel.stringValue = "No recent mentions."
            emptyLabel.isHidden = !mentions.isEmpty
            for msg in mentions {
                let card = SettingsSectionCard()
                let ch = store.channel(msg.channelId)
                let guildName = ch?.guildId.flatMap { store.guilds[$0]?.name }
                let place = ch.map { $0.isPrivate ? "@\($0.displayName)" : "#\($0.displayName)" } ?? "Channel"
                let loc = [guildName, place].compactMap { $0 }.joined(separator: " · ")

                let head = NSTextField(labelWithString: "\(msg.author.displayName) in \(loc)")
                head.font = Theme.smallFont.withWeight(.semibold)
                head.lineBreakMode = .byTruncatingTail

                let time = NSTextField(labelWithString: msg.date.map { Theme.timeFormatter.string(from: $0) } ?? "")
                time.font = Theme.captionFont
                time.textColor = .secondaryLabelColor

                let text = Markdown.plainText(msg.content, resolver: store.resolver(for: msg))
                let body = NSTextField(wrappingLabelWithString: text.isEmpty ? "(attachment)" : text)
                body.font = Theme.smallFont
                body.maximumNumberOfLines = 4

                let jump = ClosureActionButton(title: "Jump") { [weak self] in
                    self?.onJumpToMessage?(msg.channelId, msg.id)
                }
                jump.bezelStyle = .rounded
                jump.controlSize = .mini

                let inner = NSStackView(views: [head, time, body, jump])
                inner.orientation = .vertical
                inner.alignment = .leading
                inner.spacing = 4
                card.setRows([inner])
                stack.addArrangedSubview(card)
                card.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
            }
        } else {
            // Unreads across all DMs and servers
            var unreadChannels: [(channel: Channel, subtitle: String)] = []
            for dm in store.privateChannels where store.isUnread(dm.id) {
                unreadChannels.append((dm, "Direct Message"))
            }
            for guild in store.orderedGuilds {
                for case .channel(let ch) in store.channelList(guildID: guild.id) where store.isUnread(ch.id) {
                    unreadChannels.append((ch, guild.name))
                }
            }
            emptyLabel.stringValue = "You're all caught up!"
            emptyLabel.isHidden = !unreadChannels.isEmpty
            for entry in unreadChannels.prefix(40) {
                let card = SettingsSectionCard()
                let title = NSTextField(labelWithString: (entry.channel.isPrivate ? "@" : "#") + entry.channel.displayName)
                title.font = Theme.smallFont.withWeight(.semibold)
                let sub = NSTextField(labelWithString: entry.subtitle)
                sub.font = Theme.captionFont
                sub.textColor = .secondaryLabelColor

                let openBtn = ClosureActionButton(title: "Open") { [weak self] in
                    self?.onOpenChannel?(entry.channel.id)
                }
                openBtn.bezelStyle = .rounded
                openBtn.controlSize = .mini

                let readBtn = ClosureActionButton(title: "Mark Read") { [weak self] in
                    self?.session.markRead(channelID: entry.channel.id)
                    self?.render()
                }
                readBtn.bezelStyle = .rounded
                readBtn.controlSize = .mini

                let labels = NSStackView(views: [title, sub])
                labels.orientation = .vertical
                labels.alignment = .leading
                labels.spacing = 1

                let row = NSStackView(views: [labels, NSView(), openBtn, readBtn])
                row.orientation = .horizontal
                row.alignment = .centerY
                row.spacing = 6
                card.setRows([row])
                stack.addArrangedSubview(card)
                card.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
            }
        }
    }
}

@MainActor
private final class SocialFlippedView: NSView {
    override var isFlipped: Bool { true }
}
