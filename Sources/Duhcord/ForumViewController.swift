import AppKit
import DuhcordCore

/// Native macOS Forum & Media channel browser (`C-05`).
/// Displays tag filter pills, search, active & archived posts in translucent HIG cards, and a `+ New Post…` sheet.
@MainActor
final class ForumViewController: NSViewController {
    var onOpenPost: ((Snowflake) -> Void)?

    private let session: DiscordSession
    private var store: Store { session.store }
    private var channelID: Snowflake?
    private var archivedPosts: [Channel] = []
    private var loadingArchived = false
    private var selectedTagIDs: Set<Snowflake> = []

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let guidelinesLabel = NSTextField(wrappingLabelWithString: "")
    private let searchField = NSSearchField()
    private let newPostButton = NSButton(title: "New Post…", target: nil, action: nil)
    private let tagsStack = NSStackView()
    private let scroll = VerticalScrollView()
    private let postsStack = NSStackView()
    private let emptyLabel = NSTextField(labelWithString: "")

    init(session: DiscordSession) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = NSView()

        iconView.symbolConfiguration = .init(pointSize: 18, weight: .semibold)
        iconView.contentTintColor = .controlAccentColor

        titleLabel.font = Theme.headingFont
        titleLabel.lineBreakMode = .byTruncatingTail

        guidelinesLabel.font = Theme.smallFont
        guidelinesLabel.textColor = .secondaryLabelColor
        guidelinesLabel.maximumNumberOfLines = 2
        guidelinesLabel.lineBreakMode = .byTruncatingTail

        searchField.placeholderString = "Filter posts…"
        searchField.target = self
        searchField.action = #selector(searchChanged)
        searchField.sendsSearchStringImmediately = true
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.widthAnchor.constraint(equalToConstant: 200).isActive = true

        newPostButton.bezelStyle = .rounded
        newPostButton.target = self
        newPostButton.action = #selector(openNewPostSheet)

        let titleCol = NSStackView(views: [titleLabel, guidelinesLabel])
        titleCol.orientation = .vertical
        titleCol.alignment = .leading
        titleCol.spacing = 2

        let headerBar = NSStackView(views: [iconView, titleCol, NSView(), searchField, newPostButton])
        headerBar.orientation = .horizontal
        headerBar.alignment = .centerY
        headerBar.spacing = 10

        tagsStack.orientation = .horizontal
        tagsStack.alignment = .centerY
        tagsStack.spacing = 6

        let divider = NSBox()
        divider.boxType = .separator

        postsStack.orientation = .vertical
        postsStack.alignment = .leading
        postsStack.spacing = 10
        postsStack.edgeInsets = NSEdgeInsets(top: 14, left: 20, bottom: 24, right: 20)
        postsStack.translatesAutoresizingMaskIntoConstraints = false

        let doc = ForumFlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(postsStack)
        scroll.documentView = doc
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        emptyLabel.font = Theme.bodyFont
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        [headerBar, tagsStack, divider, scroll, emptyLabel].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }
        NSLayoutConstraint.activate([
            headerBar.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 12),
            headerBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            headerBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            tagsStack.topAnchor.constraint(equalTo: headerBar.bottomAnchor, constant: 10),
            tagsStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            tagsStack.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20),

            divider.topAnchor.constraint(equalTo: tagsStack.bottomAnchor, constant: 10),
            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            scroll.topAnchor.constraint(equalTo: divider.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            postsStack.topAnchor.constraint(equalTo: doc.topAnchor),
            postsStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            postsStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            postsStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.widthAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
        view = root
    }

    func show(channelID: Snowflake) {
        let changed = self.channelID != channelID
        self.channelID = channelID
        if changed {
            selectedTagIDs.removeAll()
            searchField.stringValue = ""
            archivedPosts = []
            loadArchivedPosts(for: channelID)
        }
        reload()
    }

    func reload() {
        guard isViewLoaded, let channelID, let channel = store.channel(channelID) else { return }
        let isMedia = channel.kind == .media
        iconView.image = NSImage(
            systemSymbolName: isMedia ? "photo.stack" : Theme.threadsSymbol,
            accessibilityDescription: isMedia ? "Media Channel" : "Forum Channel"
        )
        titleLabel.stringValue = channel.displayName
        let topic = channel.topic?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guidelinesLabel.stringValue = topic
        guidelinesLabel.isHidden = topic.isEmpty
        newPostButton.isEnabled = store.canSendMessages(in: channelID)

        // Rebuild Tag Filter Pills
        tagsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let tags = channel.availableTags ?? []
        if !tags.isEmpty {
            let allBtn = ClosureActionButton(title: "All") { [weak self] in
                self?.selectedTagIDs.removeAll()
                self?.reload()
            }
            allBtn.bezelStyle = .recessed
            allBtn.controlSize = .small
            allBtn.state = selectedTagIDs.isEmpty ? .on : .off
            tagsStack.addArrangedSubview(allBtn)

            for tag in tags.prefix(10) {
                let prefix = tag.emojiName.map { "\($0) " } ?? ""
                let btn = ClosureActionButton(title: prefix + tag.name) { [weak self] in
                    guard let self else { return }
                    if self.selectedTagIDs.contains(tag.id) {
                        self.selectedTagIDs.remove(tag.id)
                    } else {
                        self.selectedTagIDs.insert(tag.id)
                    }
                    self.reload()
                }
                btn.bezelStyle = .recessed
                btn.controlSize = .small
                btn.state = selectedTagIDs.contains(tag.id) ? .on : .off
                tagsStack.addArrangedSubview(btn)
            }
        }

        // Merge active threads from Store + fetched archived posts
        var byID: [Snowflake: Channel] = [:]
        for p in archivedPosts { byID[p.id] = p }
        for p in store.forumPosts(in: channelID) { byID[p.id] = p }
        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let posts = byID.values.filter { post in
            if !query.isEmpty, !post.displayName.lowercased().contains(query) { return false }
            if !selectedTagIDs.isEmpty {
                let applied = Set(post.appliedTags ?? [])
                if !selectedTagIDs.isSubset(of: applied) { return false }
            }
            return true
        }.sorted { a, b in
            let ta = a.lastMessageId?.snowflakeValue ?? a.id.snowflakeValue
            let tb = b.lastMessageId?.snowflakeValue ?? b.id.snowflakeValue
            return ta > tb
        }

        postsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if posts.isEmpty {
            emptyLabel.stringValue = loadingArchived ? "Loading posts…" : "No posts match this view."
            emptyLabel.isHidden = false
            return
        }
        emptyLabel.isHidden = true

        let tagsByID = Dictionary(tags.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for post in posts {
            let card = ForumPostCardView(
                post: post,
                tagsByID: tagsByID,
                store: store,
                isUnread: store.isUnread(post.id),
                onOpen: { [weak self] in
                    // Ensure archived posts exist in Store so opening them works seamlessly
                    self?.session.store.apply(.threadCreate(post))
                    self?.onOpenPost?(post.id)
                }
            )
            postsStack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: postsStack.widthAnchor, constant: -40).isActive = true
        }
    }

    private func loadArchivedPosts(for channelID: Snowflake) {
        loadingArchived = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            let fetched = (try? await self.session.rest.archivedThreads(in: channelID, isPrivate: false)) ?? []
            guard self.channelID == channelID else { return }
            self.archivedPosts = fetched
            self.loadingArchived = false
            self.reload()
        }
    }

    @objc private func searchChanged() {
        reload()
    }

    @objc private func openNewPostSheet() {
        guard let channelID else { return }
        let sheet = CreateForumPostSheetController(channelID: channelID, session: session)
        sheet.onCreated = { [weak self] post in
            self?.reload()
            self?.onOpenPost?(post.id)
        }
        presentAsSheet(sheet)
    }
}

@MainActor
private final class ForumPostCardView: NSView {
    private let onOpen: () -> Void
    private var hovered = false { didSet { refreshColors() } }
    private var tracking: NSTrackingArea?

    init(post: Channel, tagsByID: [Snowflake: ForumTag], store: Store, isUnread: Bool, onOpen: @escaping () -> Void) {
        self.onOpen = onOpen
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        translatesAutoresizingMaskIntoConstraints = false

        let title = NSTextField(labelWithString: post.displayName)
        title.font = Theme.boldFont
        title.lineBreakMode = .byTruncatingTail

        var metaParts: [String] = []
        if let ownerID = post.ownerId {
            let author = post.guildId.flatMap { store.memberName(ownerID, in: $0) }
                ?? store.user(ownerID)?.displayName
            if let author { metaParts.append("by \(author)") }
        }
        let count = post.totalMessageSent ?? post.messageCount ?? 0
        if count > 0 { metaParts.append("\(count) message\(count == 1 ? "" : "s")") }
        if post.threadMetadata?.archived == true { metaParts.append("Archived") }
        if post.threadMetadata?.locked == true { metaParts.append("🔒 Locked") }
        if isUnread { metaParts.insert("● New", at: 0) }

        let meta = NSTextField(labelWithString: metaParts.joined(separator: "  ·  "))
        meta.font = Theme.captionFont
        meta.textColor = isUnread ? .controlAccentColor : .secondaryLabelColor

        var rows: [NSView] = [title]
        let tagNames = (post.appliedTags ?? []).compactMap { tagsByID[$0] }
        if !tagNames.isEmpty {
            let tagRow = NSStackView()
            tagRow.orientation = .horizontal
            tagRow.spacing = 4
            for t in tagNames.prefix(5) {
                let prefix = t.emojiName.map { "\($0) " } ?? ""
                tagRow.addArrangedSubview(PillView(text: prefix + t.name))
            }
            rows.append(tagRow)
        }
        rows.append(meta)

        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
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

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onOpen() }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(hovered ? 0.085 : 0.045).cgColor
            layer?.borderWidth = 1
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        }
    }
}

/// Sheet for creating a new Forum / Media post (`C-05`).
@MainActor
final class CreateForumPostSheetController: NSViewController {
    var onCreated: ((Channel) -> Void)?

    private let channelID: Snowflake
    private let session: DiscordSession
    private let titleField = NSTextField()
    private let bodyTextView = NSTextView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let postButton = NSButton(title: "Create Post", target: nil, action: nil)
    private var selectedTagIDs: Set<Snowflake> = []

    init(channelID: Snowflake, session: DiscordSession) {
        self.channelID = channelID
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 390))
        let channel = session.store.channel(channelID)

        let heading = NSTextField(labelWithString: "New Post in #\(channel?.displayName ?? "forum")")
        heading.font = Theme.headingFont

        titleField.placeholderString = "Post title…"
        bodyTextView.frame = NSRect(x: 0, y: 0, width: 420, height: 150)
        bodyTextView.minSize = NSSize(width: 0, height: 150)
        bodyTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        bodyTextView.isVerticallyResizable = true
        bodyTextView.isHorizontallyResizable = false
        bodyTextView.autoresizingMask = [.width]
        bodyTextView.textContainer?.widthTracksTextView = true
        bodyTextView.textContainer?.containerSize = NSSize(width: 420, height: CGFloat.greatestFiniteMagnitude)
        bodyTextView.textContainerInset = NSSize(width: 6, height: 6)
        bodyTextView.font = Theme.bodyFont
        bodyTextView.isRichText = false
        bodyTextView.isAutomaticQuoteSubstitutionEnabled = false
        let bodyScroll = NSScrollView()
        bodyScroll.documentView = bodyTextView
        bodyScroll.hasVerticalScroller = true
        bodyScroll.borderType = .bezelBorder

        var tagViews: [NSView] = []
        let tags = (channel?.availableTags ?? []).filter { $0.moderated != true }
        if !tags.isEmpty {
            let lbl = NSTextField(labelWithString: "Tags:")
            lbl.font = Theme.smallFont.withWeight(.semibold)
            lbl.textColor = .secondaryLabelColor
            tagViews.append(lbl)
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 8
            row.translatesAutoresizingMaskIntoConstraints = false
            for t in tags.prefix(10) {
                let prefix = t.emojiName.map { "\($0) " } ?? ""
                let check = NSButton(checkboxWithTitle: prefix + t.name, target: self, action: #selector(tagToggled(_:)))
                check.controlSize = .small
                check.identifier = NSUserInterfaceItemIdentifier(t.id)
                row.addArrangedSubview(check)
            }
            let tagScroll = NSScrollView()
            tagScroll.drawsBackground = false
            tagScroll.hasHorizontalScroller = true
            tagScroll.hasVerticalScroller = false
            tagScroll.autohidesScrollers = true
            tagScroll.documentView = row
            tagScroll.translatesAutoresizingMaskIntoConstraints = false
            tagScroll.heightAnchor.constraint(equalToConstant: 24).isActive = true
            tagScroll.widthAnchor.constraint(equalToConstant: 420).isActive = true
            tagViews.append(tagScroll)
        }

        statusLabel.font = Theme.captionFont
        statusLabel.textColor = .systemRed
        let cancelBtn = NSButton(title: "Cancel", target: self, action: #selector(cancelClicked))
        cancelBtn.keyEquivalent = "\u{1b}"
        postButton.bezelStyle = .rounded
        postButton.target = self
        postButton.action = #selector(submitClicked)

        let buttons = NSStackView(views: [statusLabel, NSView(), cancelBtn, postButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let stack = NSStackView(views: [heading, titleField] + tagViews + [bodyScroll, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            titleField.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            bodyScroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            bodyScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 150),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
        ])
        view = root
    }

    @objc private func tagToggled(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        if sender.state == .on { selectedTagIDs.insert(id) } else { selectedTagIDs.remove(id) }
    }

    @objc private func cancelClicked() { dismiss(self) }

    @objc private func submitClicked() {
        let title = titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = bodyTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !body.isEmpty else {
            statusLabel.stringValue = "Enter both a title and a starting message."
            return
        }
        postButton.isEnabled = false
        statusLabel.stringValue = ""
        let tags = Array(selectedTagIDs)
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let created = try await self.session.rest.createForumPost(
                    in: self.channelID, title: title, content: body, appliedTags: tags
                )
                self.session.store.apply(.threadCreate(created))
                self.onCreated?(created)
                self.dismiss(self)
            } catch {
                self.statusLabel.stringValue = error.localizedDescription
                self.postButton.isEnabled = true
            }
        }
    }
}

@MainActor
private final class ForumFlippedView: NSView {
    override var isFlipped: Bool { true }
}
