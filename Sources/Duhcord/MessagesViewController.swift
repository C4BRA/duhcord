import AppKit
import AVFoundation
import DuhcordCore
import UniformTypeIdentifiers

/// The right column: channel title, message history and the input box.
@MainActor
final class MessagesViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuItemValidation {
    private enum Row {
        case dayDivider(String)
        case unreadDivider
        case message(Message, grouped: Bool)

        var messageValue: Message? {
            if case .message(let m, _) = self { return m }
            return nil
        }

        var idKey: String {
            switch self {
            case .dayDivider(let label): return "day:\(label)"
            case .unreadDivider: return "unread"
            case .message(let m, _): return "msg:\(m.id)"
            }
        }
    }

    private let session: DiscordSession
    private var store: Store { session.store }

    /// Someone's name or picture was clicked: show their profile card beside `rect` in `view`.
    var onShowProfile: ((_ userID: Snowflake, _ guildID: Snowflake?, _ rect: NSRect, _ view: NSView) -> Void)?
    /// User clicked a `#channel` mention or created/opened a thread.
    var onJumpToChannel: ((Snowflake) -> Void)?

    private let emptyLabel = NSTextField(labelWithString: "")
    private let loadingSpinner = NSProgressIndicator()
    private let scrollView = VerticalScrollView()
    private let table = NSTableView()
    private let input = ComposerView()
    private let attachButton = NSButton(title: "", target: nil, action: nil)
    private let savedMediaButton = NSButton(title: "", target: nil, action: nil)
    private let emojiButton = NSButton(title: "", target: nil, action: nil)
    private let jumpToPresentButton = NSButton(title: "Jump to Present ↓", target: nil, action: nil)
    private let autocomplete = ComposerAutocompleteController()
    private var savedMediaPopover: NSPopover?
    private var emojiPopover: NSPopover?
    private var emojiRefreshTimer: Timer?
    private let typingTabs = TypingTabsView()
    private var typingTimer: Timer?

    // Reply (`M-01`), Edit (`M-02`), Slowmode & Character Counter (`P-05`)
    private let modeBar = NSVisualEffectView()
    private let modeLabel = NSTextField(labelWithString: "")
    private let mentionToggle = NSButton(checkboxWithTitle: "Ping", target: nil, action: nil)
    private let modeCancelButton = HoverIconButton(symbol: "xmark.circle.fill", label: "Cancel", pointSize: 12)
    private var modeBarHeight: NSLayoutConstraint!
    private let composerStatusLabel = NSTextField(labelWithString: "")
    private var replyingTo: Message?
    private var editingMessage: Message?
    private var slowmodeUntil: [Snowflake: Date] = [:]
    private var slowmodeTimer: Timer?
    private var reactionPopover: NSPopover?
    /// Read boundary captured when opening a channel so the red "NEW" divider remains stable until switching away.
    private var unreadBoundaryID: Snowflake?

    private var channelID: Snowflake?
    private var rows: [Row] = []

    /// Text from the toolbar's search field: only messages containing it are shown (by text or author).
    /// Searches what's loaded, the way Find works in a document; scrolling up loads older messages to search too.
    var filterText = "" {
        didSet {
            guard filterText != oldValue else { return }
            rebuildRows()
            table.reloadData()
            if filterText.isEmpty || !rows.isEmpty { scrollToBottom() }
            updateEmptyState()
            if !filterText.isEmpty {
                let count = rows.filter { $0.messageValue != nil }.count
                NSAccessibility.post(element: table, notification: .announcementRequested, userInfo: [
                    .announcement: count == 0 ? "No matches" : "\(count) matching message\(count == 1 ? "" : "s")",
                    .priority: NSAccessibilityPriorityLevel.medium.rawValue,
                ])
            }
        }
    }
    /// Private messaging (encrypted DMs). Set by the window controller.
    var privateChat: PrivateChatController?
    /// Protocol v4 MLS + Hybrid PQ controller across all 4 tiers (DM, Group DM, Channel/Thread, Private Server).
    var privateV4: PrivateV4Controller?
    /// Session-scoped Reel v2 encrypted video uploader (immune to channel switching).
    var uploadManager: UploadManager?
    /// Under the toolbar in a DM: the private chat's state (waiting, not verified, a request) and what to do.
    private let privateBar = BannerView()
    private var scrollToTop: NSLayoutConstraint!
    private var scrollToBar: NSLayoutConstraint!

    private var isPrivate: Bool {
        guard let channelID else { return false }
        if privateV4?.isChannelPrivate(channelID) == true { return true }
        return privateChat?.mode(for: channelID) == .private
    }

    /// Images can be attached in any channel; in Private, once the encryption group/key is active.
    var canAttachImages: Bool {
        guard let channelID, store.channel(channelID) != nil, !isUploading else { return false }
        if !store.canSendMessages(in: channelID) { return false }
        if editingMessage != nil { return false }
        if privateV4?.vaultLocked == true { return false }
        if privateV4?.isChannelPrivate(channelID) == true {
            return privateV4?.canSendEncrypted(in: channelID) == true
        }
        if privateChat?.mode(for: channelID) == .locked { return false }
        if isPrivate, case .ready = privateChat?.status(for: channelID) { return true }
        return !isPrivate
    }

    // Images and videos attached to the next message, shown in a horizontally scrollable row above the message box.
    private let trayScroll = NSScrollView()
    private let tray = NSStackView()
    private var trayHeight: NSLayoutConstraint!
    private var trayGap: NSLayoutConstraint!
    private var preEditDraftText: String?
    private var attached: [PreparedAttachment] = []
    /// Attachments still being prepared, shown as spinners (videos with their progress, and ✕ to stop).
    private struct Job {
        var progress: Double?
        let video: VideoPrep?
    }

    private var jobs: [UUID: Job] = [:]
    private var jobOrder: [UUID] = []
    private var jobIndicators: [UUID: NSProgressIndicator] = [:]
    private var preparing: Int { jobs.count }
    /// Return was pressed while images were still being prepared: send once they're ready.
    private var sendWhenReady = false

    /// What the message box holds belongs to one conversation, and to Standard or Private in it. Switching either
    /// puts it away and brings back that one's, so text written to be encrypted never ends up in a box that
    /// sends it as it is (another channel, or the same DM in Standard).
    private struct DraftKey: Hashable {
        let channelID: Snowflake
        let isPrivate: Bool
    }

    private struct Draft {
        var text = ""
        var images: [PreparedAttachment] = []
        var isEmpty: Bool { text.isEmpty && images.isEmpty }
    }

    private var drafts: [DraftKey: Draft] = [:]
    /// Whose draft the box shows now.
    private var draftKey: DraftKey?
    /// Messages with images still uploading. Their box waits (the others don't).
    private var uploading: Set<DraftKey> = []
    private var isUploading: Bool { draftKey.map(uploading.contains) ?? false }
    private static let trayItemSize: CGFloat = 56

    private struct LayoutKey: Hashable {
        let id: Snowflake
        let revision: Int
        let grouped: Bool
        /// What's shown can differ from what was sent (a private message, decrypted or folded away).
        let shown: Int
    }

    private struct CachedLayout {
        let layout: MessageLayout
        /// Name and time line, nil for grouped rows. Built once rather than on every scroll.
        let header: NSAttributedString?
    }

    /// Layouts for the current width. Cleared when the width, the channel or a display setting changes.
    private var layoutCache: [LayoutKey: CachedLayout] = [:]
    private var lastWidth: CGFloat = 0

    private static let sidePadding = Theme.Spacing.edge
    /// Room between the newest message and the message box.
    private static let bottomInset: CGFloat = 10
    private static var headerHeight: CGFloat { ceil(Theme.messageBoldFont.pointSize * 1.4) }
    private static let groupWindow: TimeInterval = 7 * 60

    init(session: DiscordSession) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = LiveResizeView()
        root.onEndLiveResize = { [weak self] in self?.updateAllRowHeights() }

        let column = NSTableColumn(identifier: .init("message"))
        table.addTableColumn(column)
        table.fitColumnToWidth()
        table.headerView = nil
        table.style = .plain
        table.selectionHighlightStyle = .none
        table.intercellSpacing = .zero
        table.backgroundColor = .textBackgroundColor
        table.dataSource = self
        table.delegate = self

        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(didScroll),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        table.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(didResize),
                                               name: NSView.frameDidChangeNotification, object: table)
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged),
                                               name: Settings.didChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(backingPropertiesChanged(_:)),
                                               name: NSWindow.didChangeBackingPropertiesNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(customEmojiLoaded),
                                               name: Theme.customEmojiDidLoad, object: nil)

        input.placeholder = "Message"
        input.font = Theme.messageFont
        input.onSend = { [weak self] text in self?.send(text) }
        input.onEscape = { [weak self] in self?.cancelComposerMode() }
        input.onUpArrowEmpty = { [weak self] in self?.editLastOwnMessage() }
        input.onInterceptCommand = { [weak self] sel in self?.autocomplete.handleCommand(sel) ?? false }
        input.onSelectionChange = { [weak self] in self?.updateAutocomplete() }
        input.acceptsImages = { [weak self] in self?.canAttachImages ?? false }
        input.allowsArbitraryFiles = { [weak self] in !(self?.isPrivate ?? true) }
        input.onImages = { [weak self] pasteboard in
            guard let self, self.canAttachImages else { return false }
            let sources = ImagePrep.sources(from: pasteboard, allowArbitraryFiles: !self.isPrivate)
            if sources.isEmpty { NSSound.beep() }
            self.attach(sources)
            return true
        }
        input.canSendEmpty = { [weak self] in self.map { !$0.attached.isEmpty || $0.preparing > 0 } ?? false }

        autocomplete.onAccept = { [weak self] range, insertion in
            self?.input.replaceRange(range, with: insertion)
            self?.refreshComposerStatus()
        }

        // Files, images & videos dropped anywhere on the messages attach too, not just on the box.
        root.registerForDraggedTypes([.fileURL, .png, .tiff])
        root.acceptsImages = { [weak self] pasteboard in
            guard let self, self.canAttachImages else { return false }
            return ImagePrep.canRead(pasteboard, allowArbitraryFiles: !self.isPrivate)
        }
        root.onDropImages = { [weak self] pasteboard in
            guard let self else { return }
            self.attach(ImagePrep.sources(from: pasteboard, allowArbitraryFiles: !self.isPrivate))
        }
        attachButton.bezelStyle = .recessed
        attachButton.showsBorderOnlyWhileMouseInside = true
        attachButton.imagePosition = .imageOnly
        attachButton.image = NSImage(systemSymbolName: "paperclip", accessibilityDescription: "Attach Files")
        attachButton.setAccessibilityLabel("Attach Files")
        attachButton.toolTip = "Attach Files, Images, GIFs or Videos (⇧⌘A)"
        attachButton.target = self
        attachButton.action = #selector(attachFiles(_:))

        savedMediaButton.bezelStyle = .recessed
        savedMediaButton.showsBorderOnlyWhileMouseInside = true
        savedMediaButton.imagePosition = .imageOnly
        savedMediaButton.image = NSImage(systemSymbolName: "star.square.on.square", accessibilityDescription: "Saved GIFs & Images")
        savedMediaButton.setAccessibilityLabel("Saved GIFs & Images")
        savedMediaButton.toolTip = "Saved GIFs & Images (Local Library)"
        savedMediaButton.target = self
        savedMediaButton.action = #selector(showSavedMediaPopover(_:))

        emojiButton.bezelStyle = .recessed
        emojiButton.showsBorderOnlyWhileMouseInside = true
        emojiButton.imagePosition = .imageOnly
        emojiButton.image = NSImage(systemSymbolName: "face.smiling", accessibilityDescription: "Insert Emoji")
        emojiButton.setAccessibilityLabel("Insert Emoji")
        emojiButton.toolTip = "Server & Standard Emojis"
        emojiButton.target = self
        emojiButton.action = #selector(showComposerEmojiPopover(_:))

        jumpToPresentButton.bezelStyle = .rounded
        jumpToPresentButton.controlSize = .small
        jumpToPresentButton.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        jumpToPresentButton.wantsLayer = true
        jumpToPresentButton.layer?.cornerRadius = 12
        jumpToPresentButton.isHidden = true
        jumpToPresentButton.target = self
        jumpToPresentButton.action = #selector(jumpToPresentClicked)

        tray.orientation = .horizontal
        tray.alignment = .centerY
        tray.spacing = Theme.Spacing.tight
        tray.translatesAutoresizingMaskIntoConstraints = false
        tray.setAccessibilityLabel("Attached files")
        trayScroll.drawsBackground = false
        trayScroll.hasHorizontalScroller = true
        trayScroll.hasVerticalScroller = false
        trayScroll.autohidesScrollers = true
        trayScroll.documentView = tray
        input.onTextChange = { [weak self] text in
            guard let self else { return }
            self.refreshComposerStatus()
            self.updateAutocomplete()
            guard !self.isPrivate, Settings.sendTypingIndicator, let channelID = self.channelID,
                  self.editingMessage == nil,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            self.session.userIsTyping(in: channelID)
        }
        session.onTypingChange = { [weak self] in self?.refreshTyping() }
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: Self.bottomInset, right: 0)
        // Growing the box shrinks the message list; stay pinned to the newest message if we were.
        input.onHeightChange = { [weak self] in
            guard let self, self.isAtBottom else { return }
            self.view.layoutSubtreeIfNeeded()
            self.scrollToBottom()
        }

        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        loadingSpinner.style = .spinning
        loadingSpinner.controlSize = .regular
        loadingSpinner.isDisplayedWhenStopped = false
        table.setAccessibilityLabel("Messages")

        modeBar.material = .popover
        modeBar.blendingMode = .withinWindow
        modeBar.state = .active
        modeBar.wantsLayer = true
        modeBar.layer?.cornerRadius = 7
        modeBar.layer?.borderWidth = 1
        modeBar.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        modeBar.isHidden = true
        modeLabel.font = Theme.smallFont
        modeLabel.textColor = .secondaryLabelColor
        modeLabel.lineBreakMode = .byTruncatingTail
        modeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        mentionToggle.controlSize = .small
        mentionToggle.state = .on
        mentionToggle.font = Theme.smallFont
        modeCancelButton.tintColor = .secondaryLabelColor
        modeCancelButton.onClick = { [weak self] _ in self?.cancelComposerMode() }
        let modeRow = NSStackView(views: [modeLabel, NSView(), mentionToggle, modeCancelButton])
        modeRow.orientation = .horizontal
        modeRow.alignment = .centerY
        modeRow.spacing = 8
        modeRow.translatesAutoresizingMaskIntoConstraints = false
        modeBar.addSubview(modeRow)
        NSLayoutConstraint.activate([
            modeRow.leadingAnchor.constraint(equalTo: modeBar.leadingAnchor, constant: 10),
            modeRow.trailingAnchor.constraint(equalTo: modeBar.trailingAnchor, constant: -6),
            modeRow.centerYAnchor.constraint(equalTo: modeBar.centerYAnchor),
            modeCancelButton.widthAnchor.constraint(equalToConstant: 20),
            modeCancelButton.heightAnchor.constraint(equalToConstant: 20),
        ])

        composerStatusLabel.font = Theme.captionFont
        composerStatusLabel.textColor = .secondaryLabelColor
        composerStatusLabel.alignment = .right
        composerStatusLabel.isHidden = true

        [scrollView, jumpToPresentButton, typingTabs, modeBar, composerStatusLabel, input, attachButton, savedMediaButton, emojiButton, emptyLabel, loadingSpinner, privateBar, trayScroll].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }
        privateBar.isHidden = true
        privateBar.onAction = { [weak self] in self?.privateBarAction() }
        privateBar.onSecondaryAction = { [weak self] in self?.privateBarSecondaryAction() }
        scrollToTop = scrollView.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor)
        scrollToBar = scrollView.topAnchor.constraint(equalTo: privateBar.bottomAnchor)
        scrollToTop.isActive = true
        trayHeight = trayScroll.heightAnchor.constraint(equalToConstant: 0)
        trayGap = modeBar.topAnchor.constraint(equalTo: trayScroll.bottomAnchor)
        modeBarHeight = modeBar.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            trayHeight, trayGap, modeBarHeight,
            trayScroll.topAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: Theme.Spacing.group),
            trayScroll.leadingAnchor.constraint(equalTo: input.leadingAnchor),
            trayScroll.trailingAnchor.constraint(equalTo: emojiButton.trailingAnchor),
            tray.topAnchor.constraint(equalTo: trayScroll.contentView.topAnchor),
            tray.leadingAnchor.constraint(equalTo: trayScroll.contentView.leadingAnchor),
            tray.heightAnchor.constraint(equalTo: trayScroll.heightAnchor),

            modeBar.leadingAnchor.constraint(equalTo: input.leadingAnchor),
            modeBar.trailingAnchor.constraint(equalTo: emojiButton.trailingAnchor),
            input.topAnchor.constraint(equalTo: modeBar.bottomAnchor, constant: 4),

            composerStatusLabel.trailingAnchor.constraint(equalTo: emojiButton.trailingAnchor, constant: -4),
            composerStatusLabel.bottomAnchor.constraint(equalTo: modeBar.topAnchor, constant: -2),

            attachButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Self.sidePadding),
            attachButton.trailingAnchor.constraint(equalTo: input.leadingAnchor, constant: -Theme.Spacing.tight),
            attachButton.widthAnchor.constraint(equalToConstant: 30),
            attachButton.heightAnchor.constraint(equalToConstant: 30),
            attachButton.bottomAnchor.constraint(equalTo: input.bottomAnchor),

            savedMediaButton.leadingAnchor.constraint(equalTo: input.trailingAnchor, constant: 4),
            savedMediaButton.widthAnchor.constraint(equalToConstant: 28),
            savedMediaButton.heightAnchor.constraint(equalToConstant: 30),
            savedMediaButton.bottomAnchor.constraint(equalTo: input.bottomAnchor),

            emojiButton.leadingAnchor.constraint(equalTo: savedMediaButton.trailingAnchor, constant: 2),
            emojiButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Self.sidePadding),
            emojiButton.widthAnchor.constraint(equalToConstant: 28),
            emojiButton.heightAnchor.constraint(equalToConstant: 30),
            emojiButton.bottomAnchor.constraint(equalTo: input.bottomAnchor),

            jumpToPresentButton.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor, constant: -16),
            jumpToPresentButton.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: -12),

            // The channel's name is in the toolbar; messages start just below it.
            privateBar.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            privateBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            privateBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            // The tabs' bottom edge is the message box's top edge, so they rise out from behind it.
            typingTabs.bottomAnchor.constraint(equalTo: input.topAnchor),
            typingTabs.leadingAnchor.constraint(equalTo: input.leadingAnchor, constant: 14),
            typingTabs.heightAnchor.constraint(equalToConstant: TypingTabsView.tabSize.height),
            typingTabs.widthAnchor.constraint(equalToConstant: 7 * (TypingTabsView.tabSize.width + 4)),
            input.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -Theme.Spacing.group),
            loadingSpinner.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            loadingSpinner.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
        ])
        view = root
    }

    // MARK: - Showing a channel

    func show(channelID: Snowflake?) {
        guard channelID != self.channelID else { return }
        autocomplete.dismiss()
        savedMediaPopover?.close()
        emojiPopover?.close()
        cancelComposerMode(clearEditText: true)
        self.channelID = channelID
        self.unreadBoundaryID = channelID.flatMap { store.isUnread($0) ? store.lastReadMessageID(in: $0) : nil }
        olderPagesForPrivate = 0
        layoutCache = [:]
        swapDraftIfNeeded()

        refreshInput()
        refreshComposerStatus()
        refreshPrivateBar()
        rebuildRows()
        table.reloadData()
        scrollToBottom()
        updateJumpToPresentVisibility()
        updateEmptyState()
        findOlderPrivateMessages()
        input.focus()
    }

    func insertMention(userID: Snowflake) {
        input.insertText("<@\(userID)> ")
        refreshComposerStatus()
    }

    func jumpToMessage(_ messageID: Snowflake) {
        if scrollAndHighlightMessage(messageID) { return }
        guard let channelID else { NSSound.beep(); return }
        session.loadAround(messageID: messageID, in: channelID) { [weak self] ok in
            guard let self else { return }
            if !ok || !self.scrollAndHighlightMessage(messageID) {
                NSSound.beep()
            }
        }
    }

    @discardableResult
    private func scrollAndHighlightMessage(_ messageID: Snowflake) -> Bool {
        guard let idx = rows.firstIndex(where: { $0.messageValue?.id == messageID }) else { return false }
        table.scrollRowToVisible(idx)
        if let rowView = table.rowView(atRow: idx, makeIfNecessary: false) {
            rowView.wantsLayer = true
            rowView.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                rowView.layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
        return true
    }

    private func updateAutocomplete() {
        guard input.isEnabled else {
            autocomplete.dismiss()
            return
        }
        autocomplete.update(textView: input.textView, anchorView: input, channelID: channelID, store: store)
    }

    @objc private func customEmojiLoaded() {
        emojiRefreshTimer?.invalidate()
        emojiRefreshTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.layoutCache = [:]
                self.table.reloadData()
            }
        }
    }

    @objc private func showSavedMediaPopover(_ sender: NSButton) {
        guard canAttachImages else { NSSound.beep(); return }
        emojiPopover?.close()
        if let pop = savedMediaPopover, pop.isShown {
            pop.close()
            return
        }
        let vc = SavedMediaPopoverController()
        vc.onSelect = { [weak self] item in
            self?.savedMediaPopover?.close()
            self?.stageSavedMedia(item)
        }
        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentViewController = vc
        savedMediaPopover = pop
        pop.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    private func stageSavedMedia(_ item: SavedMediaItem) {
        guard canAttachImages, !isUploading, !rejectAttachWhileFilmPending() else { return }
        let limit = isPrivate ? PrivateMessaging.maxFiles : ImagePrep.maxStandardFiles
        guard attached.count + preparing < limit else {
            NSSound.beep()
            return
        }
        guard let prepared = SavedMediaVault.shared.prepareForComposer(item, forPrivate: isPrivate) else {
            showSendError("Couldn't stage media", detail: "The saved file could not be read from disk.")
            return
        }
        // Split private videos must be sent alone.
        if prepared.sourceURL != nil && (!attached.isEmpty || preparing > 0) {
            showSendError("Send video on its own", detail: "A video that has to be split must be sent without other attachments.")
            return
        }
        // Enforce Discord per-message combined size limit before staging.
        if prepared.sourceURL == nil {
            let currentBytes = attached.reduce(0) { $0 + $1.data.count }
            if currentBytes + prepared.data.count > store.uploadLimit {
                let limitText = ByteCountFormatter.string(fromByteCount: Int64(store.uploadLimit), countStyle: .binary)
                showSendError("File exceeds upload limit",
                              detail: "Staging this item would exceed your \(limitText) per-message upload limit.")
                return
            }
        }
        attached.append(prepared)
        refreshTray()
        input.focus()
    }

    @objc private func showComposerEmojiPopover(_ sender: NSButton) {
        guard input.isEnabled else { return }
        savedMediaPopover?.close()
        if let pop = emojiPopover, pop.isShown {
            pop.close()
            return
        }
        let guildID = channelID.flatMap { store.channel($0)?.guildId }
        let vc = EmojiPickerPopoverController(store: store, preferredGuildID: guildID)
        vc.onSelect = { [weak self] selection in
            self?.emojiPopover?.close()
            self?.input.insertText(selection.composerText + " ")
            self?.refreshComposerStatus()
        }
        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentViewController = vc
        emojiPopover = pop
        pop.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    @objc private func jumpToPresentClicked() {
        if let channelID, store.isDetachedHistory(channelID) {
            session.jumpToPresent(channelID: channelID) { [weak self] _ in
                self?.scrollToBottom()
                self?.updateJumpToPresentVisibility()
            }
            return
        }
        scrollToBottom()
        updateJumpToPresentVisibility()
    }

    private func updateJumpToPresentVisibility() {
        if let channelID, store.isDetachedHistory(channelID) {
            jumpToPresentButton.isHidden = false
            return
        }
        let clip = scrollView.contentView
        let distanceFromBottom = table.bounds.height - clip.bounds.maxY
        jumpToPresentButton.isHidden = rows.isEmpty || distanceFromBottom < 380
    }

    private func startReply(to message: Message) {
        editingMessage = nil
        replyingTo = message
        mentionToggle.state = .on
        mentionToggle.isHidden = false
        let guildID = store.channel(message.channelId)?.guildId
        let authorName = guildID.flatMap { store.memberName(message.author.id, in: $0) } ?? message.author.displayName
        let preview = displayed(message).content.replacingOccurrences(of: "\n", with: " ")
        let clipped = preview.count > 60 ? String(preview.prefix(60)) + "…" : preview
        modeLabel.stringValue = "Replying to @\(authorName)" + (clipped.isEmpty ? "" : ": \(clipped)")
        modeBar.isHidden = false
        modeBarHeight.constant = 28
        refreshInput()
        input.focus()
    }

    private func startEdit(_ message: Message) {
        if editingMessage == nil {
            preEditDraftText = input.text
        }
        replyingTo = nil
        editingMessage = message
        mentionToggle.isHidden = true
        modeLabel.stringValue = "Editing message · Press Escape to cancel, Return to save"
        modeBar.isHidden = false
        modeBarHeight.constant = 28
        input.text = message.content
        refreshInput()
        refreshComposerStatus()
        input.focus()
    }

    private func editLastOwnMessage() {
        guard let meID = store.me?.id else { return }
        guard let lastOwn = rows.reversed().compactMap(\.messageValue).first(where: {
            $0.author.id == meID
                && !PrivateV4Controller.isV4Carrier($0.content)
                && PrivateMessaging.kind(of: $0.content) == .plain
        }) else { return }
        startEdit(lastOwn)
    }

    private func cancelComposerMode(clearEditText: Bool = true) {
        let wasEditing = editingMessage != nil
        guard replyingTo != nil || wasEditing else { return }
        replyingTo = nil
        editingMessage = nil
        modeBar.isHidden = true
        modeBarHeight.constant = 0
        if wasEditing {
            if clearEditText {
                input.text = preEditDraftText ?? ""
            }
            preEditDraftText = nil
        }
        refreshInput()
        refreshComposerStatus()
    }

    private func refreshComposerStatus() {
        guard let channelID else {
            composerStatusLabel.isHidden = true
            return
        }
        var parts: [String] = []
        var alertColor: NSColor = .secondaryLabelColor

        if let until = slowmodeUntil[channelID] {
            let remaining = Int(ceil(until.timeIntervalSinceNow))
            if remaining > 0 {
                parts.append(String(format: "Slowmode %d:%02d", remaining / 60, remaining % 60))
            } else {
                slowmodeUntil[channelID] = nil
            }
        }

        let limit = (store.premiumType ?? 0) >= 2 ? 4000 : 2000
        let count = input.text.count
        if count >= limit - 200 {
            parts.append("\(count) / \(limit)")
            if count > limit { alertColor = .systemRed }
        }

        if parts.isEmpty {
            composerStatusLabel.isHidden = true
        } else {
            composerStatusLabel.stringValue = parts.joined(separator: " · ")
            composerStatusLabel.textColor = alertColor
            composerStatusLabel.isHidden = false
        }
    }

    private func startSlowmodeCountdownIfNeeded(in channelID: Snowflake) {
        guard let seconds = store.channel(channelID)?.rateLimitPerUser, seconds > 0,
              !store.canManageMessages(in: channelID), !store.canManageChannel(channelID) else { return }
        slowmodeUntil[channelID] = Date().addingTimeInterval(TimeInterval(seconds))
        refreshComposerStatus()
        refreshInput()
        slowmodeTimer?.invalidate()
        slowmodeTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let now = Date()
                self.slowmodeUntil = self.slowmodeUntil.filter { $0.value > now }
                self.refreshComposerStatus()
                self.refreshInput()
                if self.slowmodeUntil.isEmpty {
                    self.slowmodeTimer?.invalidate()
                    self.slowmodeTimer = nil
                }
            }
        }
    }

    /// The message box follows the channel: named after it, permission-gated (`SEND_MESSAGES`), and aware of Private mode.
    private func refreshInput() {
        if let channelID, let channel = store.channel(channelID) {
            let slowSuffix = (channel.rateLimitPerUser ?? 0) > 0 ? " · Slowmode \(channel.rateLimitPerUser!)s" : ""
            if !store.canSendMessages(in: channelID) {
                input.placeholder = "You do not have permission to send messages in this channel."
                input.isEnabled = false
            } else if let until = slowmodeUntil[channelID], until.timeIntervalSinceNow > 0, editingMessage == nil {
                let secs = Int(ceil(until.timeIntervalSinceNow))
                input.placeholder = "Slowmode active (\(secs)s remaining)…"
                input.isEnabled = false
            } else if privateV4?.vaultLocked == true && privateV4?.mustBlockPlaintext(in: channelID) == true {
                input.placeholder = "Encrypted vault locked — plaintext blocked"
                input.isEnabled = false
            } else if privateV4?.isChannelPrivate(channelID) == true {
                let ready = privateV4?.canSendEncrypted(in: channelID) == true
                let namePrefix = channel.isPrivate ? "@" : "#"
                input.placeholder = ready
                    ? "Private (PQ-MLS) \(namePrefix)\(channel.displayName)\(slowSuffix)"
                    : "Private mode required — open Private Security to join\(slowSuffix)"
                input.isEnabled = ready && !isUploading
            } else if privateChat?.mode(for: channelID) == .locked {
                input.placeholder = "Private messaging keys unavailable"
                input.isEnabled = false
            } else if isPrivate {
                let ready: Bool
                if case .ready = privateChat?.status(for: channelID) { ready = true } else { ready = false }
                input.placeholder = ready ? "Private message to @\(channel.displayName)" : "Waiting for @\(channel.displayName)…"
                input.isEnabled = ready && !isUploading
            } else {
                var placeholder = (channel.isPrivate ? "Message @\(channel.displayName)" : "Message #\(channel.displayName)") + slowSuffix
                if case .ready = privateChat?.status(for: channelID) { placeholder += " (not encrypted)" }
                input.placeholder = placeholder
                input.isEnabled = !isUploading
            }
        } else {
            input.placeholder = ""
            input.isEnabled = false
        }
        attachButton.isEnabled = canAttachImages
        savedMediaButton.isEnabled = canAttachImages
        emojiButton.isEnabled = input.isEnabled
    }

    @objc func attachFiles(_ sender: Any?) {
        guard canAttachImages, let window = view.window, let expectedDraftKey = draftKey else { return }
        let allowAny = !isPrivate
        let panel = NSOpenPanel()
        if !allowAny {
            panel.allowedContentTypes = [.image, .movie]
        }
        panel.allowsMultipleSelection = true
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, self.draftKey == expectedDraftKey, self.canAttachImages else { return }
            let sources = ImagePrep.sources(from: panel.urls, allowArbitraryFiles: allowAny)
            if sources.isEmpty { NSSound.beep() }
            self.attach(sources)
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(attachFiles(_:)) { return canAttachImages }
        return true
    }

    // MARK: - Drafts and attached images

    /// Puts the box's text and images away for the conversation (and mode) it was showing, and brings back the
    /// ones for what's showing now.
    private func swapDraftIfNeeded() {
        let key = channelID.map { DraftKey(channelID: $0, isPrivate: isPrivate) }
        guard key != draftKey else { return }
        if let old = draftKey {
            let draft = Draft(text: input.text, images: attached)
            drafts[old] = draft.isEmpty ? nil : draft
        }
        clearAttachments()
        let draft = key.flatMap { drafts.removeValue(forKey: $0) } ?? Draft()
        draftKey = key
        input.text = draft.text
        attached = draft.images
        refreshTray()
    }

    /// A message that wasn't sent goes back where it was written: into the box if that's still showing, otherwise
    /// into that conversation's draft (never into whatever box is open now). Returns whether it's in the box.
    @discardableResult
    private func restoreUnsent(_ text: String, images: [PreparedAttachment], to key: DraftKey) -> Bool {
        if key == draftKey {
            if input.text.isEmpty { input.text = text }
            if attached.isEmpty { attached = images }
            refreshTray()
            return true
        }
        var draft = drafts[key] ?? Draft()
        if draft.text.isEmpty { draft.text = text }
        if draft.images.isEmpty { draft.images = images }
        drafts[key] = draft.isEmpty ? nil : draft
        return false
    }

    private func rejectAttachWhileFilmPending() -> Bool {
        guard attached.contains(where: { $0.sourceURL != nil }) else { return false }
        NSSound.beep()
        return true
    }

    /// Prepares dropped or pasted images and videos in the background, then adds them to the row (up to the most a
    /// message can carry).
    private func attach(_ sources: [ImagePrep.Source]) {
        guard canAttachImages, !isUploading, !sources.isEmpty, !rejectAttachWhileFilmPending() else { return }
        let maxCount = isPrivate ? PrivateMessaging.maxFiles : ImagePrep.maxStandardFiles
        let room = maxCount - attached.count - preparing
        if sources.count > room { NSSound.beep() }
        let uploadLimit = store.uploadLimit
        for source in sources.prefix(max(0, room)) {
            let id = UUID()
            jobOrder.append(id)
            switch source {
            case .image(let data, let name):
                jobs[id] = Job(progress: nil, video: nil)
                let bytes = Handoff(value: data)
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let prepared = Handoff(value: ImagePrep.prepare(bytes.value, name: name))
                    Task { @MainActor [weak self] in
                        self?.finishJob(id, prepared.value, failure: prepared.value == nil
                            ? "It isn't an image Duhcord can read, or it's too large." : nil, name: name)
                    }
                }
            case .gif(let data, let name):
                jobs[id] = Job(progress: nil, video: nil)
                let bytes = Handoff(value: data)
                let priv = isPrivate
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let prepared: PreparedAttachment? = priv
                        ? ImagePrep.prepare(bytes.value, name: name)
                        : ImagePrep.prepareGIF(bytes.value, name: name, maxBytes: uploadLimit)
                    let wrapped = Handoff(value: prepared)
                    Task { @MainActor [weak self] in
                        self?.finishJob(id, wrapped.value, failure: wrapped.value == nil
                            ? "This GIF exceeds your upload limit or couldn't be read." : nil, name: name)
                    }
                }
            case .file(let url, let name):
                guard !isPrivate else {
                    jobOrder.removeAll { $0 == id }
                    showSendError("Couldn't attach “\(name)”", detail: "Arbitrary file uploads are currently available in Standard channels.")
                    continue
                }
                jobs[id] = Job(progress: nil, video: nil)
                let prepared = ImagePrep.prepareArbitraryFile(url, maxBytes: uploadLimit)
                finishJob(id, prepared, failure: prepared == nil
                    ? "This file exceeds your upload limit (\(ByteCountFormatter.string(fromByteCount: Int64(uploadLimit), countStyle: .binary))) or couldn't be read." : nil,
                          name: name)
            case .video(let url, let name):
                let prep = VideoPrep()
                jobs[id] = Job(progress: 0, video: prep)
                // Room left in the message, and in Private, for the padding encryption adds (up to 12%).
                // A private video on its own is sized to one Discord file. If it can't fit, it is split when sent.
                let used = attached.reduce(0) { $0 + $1.data.count }
                let alone = isPrivate && attached.isEmpty && jobs.count == 1
                let premium = store.premiumType
                var limit = store.uploadLimit - used
                if isPrivate {
                    limit = alone ? UploadLimit.privatePiecePlaintext(premiumType: premium)
                        : min(Int(Double(limit) / 1.13), PrivateMessaging.maxFileBytes)
                }
                let options = VideoPrep.Options(limit: limit, compress: Settings.compressVideos, forPrivate: isPrivate)
                let owner = WeakReference(self)
                Task.detached(priority: .userInitiated) {
                    do {
                        let sourceSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                        let pieceLimit = UploadLimit.privatePiecePlaintext(premiumType: premium)
                        if alone, sourceSize > pieceLimit {
                            let seconds = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
                            let icon = NSImage(systemSymbolName: "film", accessibilityDescription: "Video") ?? NSImage()
                            let placeholder = PreparedAttachment(data: Data(), width: 16, height: 9, kind: .mp4,
                                                                thumbnail: icon, name: name, duration: seconds,
                                                                sourceURL: url)
                            let result = Handoff(value: placeholder)
                            await MainActor.run { owner.object?.finishJob(id, result.value, failure: nil, name: name) }
                            return
                        }
                        let prepared = try await prep.prepare(url, name: name, options: options) { fraction in
                            DispatchQueue.main.async { owner.object?.updateJob(id, progress: fraction) }
                        }
                        let result = Handoff(value: prepared)
                        await MainActor.run { owner.object?.finishJob(id, result.value, failure: nil, name: name) }
                    } catch is CancellationError {
                        await MainActor.run { owner.object?.finishJob(id, nil, failure: nil, name: name) }
                    } catch VideoPrep.Failure.tooLong where alone {
                        let seconds = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
                        let icon = NSImage(systemSymbolName: "film", accessibilityDescription: "Video") ?? NSImage()
                        let placeholder = PreparedAttachment(data: Data(), width: 16, height: 9, kind: .mp4,
                                                            thumbnail: icon, name: name, duration: seconds, sourceURL: url)
                        let result = Handoff(value: placeholder)
                        await MainActor.run { owner.object?.finishJob(id, result.value, failure: nil, name: name) }
                    } catch {
                        let message = error.localizedDescription
                        await MainActor.run { owner.object?.finishJob(id, nil, failure: message, name: name) }
                    }
                }
            }
        }
        refreshTray()
    }

    private func updateJob(_ id: UUID, progress: Double) {
        guard jobs[id] != nil else { return }
        jobs[id]?.progress = progress
        jobIndicators[id]?.doubleValue = progress
    }

    /// An attachment is ready (or failed, or was stopped). A job no longer listed was cleared meanwhile: dropped.
    private func finishJob(_ id: UUID, _ prepared: PreparedAttachment?, failure: String?, name: String) {
        guard jobs.removeValue(forKey: id) != nil else { return }
        jobOrder.removeAll { $0 == id }
        var rejectedSplit = false
        if let prepared {
            if prepared.sourceURL != nil, !attached.isEmpty || !jobs.isEmpty {
                rejectedSplit = true
                showSendError("Couldn't attach “\(name)”", detail: "A video that has to be split is sent on its own.")
            } else {
                attached.append(prepared)
            }
        } else if let failure {
            showSendError("Couldn't attach “\(name)”", detail: failure)
        }
        refreshTray()
        // Return was pressed meanwhile: now everything's ready, send what's in the box.
        if preparing == 0, sendWhenReady {
            sendWhenReady = false
            if !rejectedSplit {
                send(input.text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
    }

    /// Active multi-chunk private video uploads keyed by draft key, kept alive across channel switches and only
    /// cancelled explicitly by the user or on account switch/logout.
    private var activeReelUploads: [UUID: (key: DraftKey, video: VideoPrep)] = [:]

    @objc private func cancelJob(_ sender: NSButton) {
        guard let id = sender.identifier.flatMap({ UUID(uuidString: $0.rawValue) }) else { return }
        if let job = jobs.removeValue(forKey: id) {
            job.video?.cancel()
            jobOrder.removeAll { $0 == id }
        }
        if let active = activeReelUploads.removeValue(forKey: id) {
            active.video.cancel()
        }
        refreshTray()
    }

    private func clearAttachments() {
        cancelDraftJobs()
    }

    /// Cancels draft preparation jobs for the channel being left, without aborting background Reel uploads.
    private func cancelDraftJobs() {
        for (id, job) in jobs where activeReelUploads[id] == nil {
            job.video?.cancel()
            jobs.removeValue(forKey: id)
            jobOrder.removeAll { $0 == id }
        }
        attached = []
        sendWhenReady = false
        refreshTray()
    }

    func cancelAllJobs() {
        jobs.values.forEach { $0.video?.cancel() }
        activeReelUploads.values.forEach { $0.video.cancel() }
        jobs = [:]
        activeReelUploads = [:]
        jobOrder = []
        attached = []
        sendWhenReady = false
        refreshTray()
    }

    private func refreshTray() {
        tray.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (index, image) in attached.enumerated() {
            tray.addArrangedSubview(trayItem(image, index: index))
        }
        jobIndicators = [:]
        for id in jobOrder {
            guard let job = jobs[id] else { continue }
            tray.addArrangedSubview(jobItem(id, job))
        }
        if isUploading || sendWhenReady {
            let status = isUploading ? (isPrivate ? "Encrypting and sending…" : "Sending…") : "Sends when everything's ready…"
            let label = NSTextField(labelWithString: status)
            label.textColor = .secondaryLabelColor
            label.font = Theme.messageSmallFont
            tray.addArrangedSubview(label)
        }
        let visible = !attached.isEmpty || preparing > 0
        let wasAtBottom = isAtBottom
        trayHeight.constant = visible ? Self.trayItemSize : 0
        // Room for the typing tabs between the row and the box.
        trayGap.constant = visible ? TypingTabsView.tabSize.height + 2 : 0
        if wasAtBottom {
            view.layoutSubtreeIfNeeded()
            scrollToBottom()
        }
    }

    /// An attachment being prepared: a spinner, or for a video its progress and ✕ to stop.
    private func jobItem(_ id: UUID, _ job: Job) -> NSView {
        let indicator = NSProgressIndicator()
        indicator.controlSize = .small
        guard let progress = job.progress else {
            indicator.style = .spinning
            indicator.startAnimation(nil)
            indicator.setAccessibilityLabel("Preparing image")
            return indicator
        }
        indicator.style = .bar
        indicator.isIndeterminate = false
        indicator.minValue = 0
        indicator.maxValue = 1
        indicator.doubleValue = progress
        indicator.setAccessibilityLabel(Settings.compressVideos ? "Compressing video" : "Preparing video")
        jobIndicators[id] = indicator
        let label = NSTextField(labelWithString: Settings.compressVideos ? "Compressing video…" : "Preparing video…")
        label.font = Theme.messageSmallFont
        label.textColor = .secondaryLabelColor
        let stop = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Stop")!,
                            target: self, action: #selector(cancelJob(_:)))
        stop.isBordered = false
        stop.identifier = NSUserInterfaceItemIdentifier(id.uuidString)
        stop.toolTip = "Stop"
        let column = NSStackView(views: [label, indicator])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 2
        indicator.widthAnchor.constraint(equalToConstant: 120).isActive = true
        let row = NSStackView(views: [column, stop])
        row.orientation = .horizontal
        row.spacing = Theme.Spacing.tight
        return row
    }

    private func trayItem(_ image: PreparedAttachment, index: Int) -> NSView {
        let size = Self.trayItemSize
        let item = NSView()
        item.translatesAutoresizingMaskIntoConstraints = false
        let picture = NSImageView(image: image.thumbnail)
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.wantsLayer = true
        picture.layer?.cornerRadius = 6
        picture.layer?.masksToBounds = true
        picture.setAccessibilityLabel(image.name)
        picture.toolTip = image.name
        let remove = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Remove \(image.name)")!,
                              target: self, action: #selector(removeAttachment(_:)))
        remove.isBordered = false
        remove.tag = index
        remove.isEnabled = !isUploading
        remove.toolTip = "Remove"

        let spoilerBtn = NSButton(image: NSImage(systemSymbolName: image.isSpoiler ? "eye.slash.fill" : "eye",
                                                 accessibilityDescription: "Toggle Spoiler")!,
                                  target: self, action: #selector(toggleSpoilerAttachment(_:)))
        spoilerBtn.isBordered = false
        spoilerBtn.tag = index
        spoilerBtn.isEnabled = !isUploading && !isPrivate
        spoilerBtn.isHidden = isPrivate
        spoilerBtn.contentTintColor = image.isSpoiler ? .systemOrange : .white
        spoilerBtn.toolTip = image.isSpoiler ? "Spoiler enabled (click to unmark)" : "Mark as Spoiler"

        var views: [NSView] = [picture, remove, spoilerBtn]
        var badgeConstraints: [NSLayoutConstraint] = [
            spoilerBtn.topAnchor.constraint(equalTo: item.topAnchor, constant: 2),
            spoilerBtn.leadingAnchor.constraint(equalTo: item.leadingAnchor, constant: 2),
        ]
        if image.isSpoiler {
            picture.alphaValue = 0.45
        }
        if image.kind.isVideo {
            let seconds = Int(image.duration.rounded())
            let badge = NSTextField(labelWithString: String(format: " ▶ %d:%02d ", seconds / 60, seconds % 60))
            badge.font = .systemFont(ofSize: 10, weight: .bold)
            badge.textColor = .white
            badge.drawsBackground = true
            badge.backgroundColor = NSColor.black.withAlphaComponent(0.55)
            badge.setAccessibilityLabel("Video, \(seconds) seconds")
            views.append(badge)
            badgeConstraints += [
                badge.leadingAnchor.constraint(equalTo: item.leadingAnchor, constant: 3),
                badge.bottomAnchor.constraint(equalTo: item.bottomAnchor, constant: -3),
            ]
        } else if image.isAnimatedGIF || image.isArbitraryFile {
            let text = image.isAnimatedGIF ? " GIF " : " \(URL(fileURLWithPath: image.name).pathExtension.uppercased()) "
            let badge = NSTextField(labelWithString: text)
            badge.font = .systemFont(ofSize: 9, weight: .bold)
            badge.textColor = .white
            badge.drawsBackground = true
            badge.backgroundColor = NSColor.black.withAlphaComponent(0.6)
            views.append(badge)
            badgeConstraints += [
                badge.leadingAnchor.constraint(equalTo: item.leadingAnchor, constant: 3),
                badge.bottomAnchor.constraint(equalTo: item.bottomAnchor, constant: -3),
            ]
        }
        views.forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            item.addSubview($0)
        }
        NSLayoutConstraint.activate([
            item.widthAnchor.constraint(equalToConstant: size),
            item.heightAnchor.constraint(equalToConstant: size),
            picture.topAnchor.constraint(equalTo: item.topAnchor),
            picture.bottomAnchor.constraint(equalTo: item.bottomAnchor),
            picture.leadingAnchor.constraint(equalTo: item.leadingAnchor),
            picture.trailingAnchor.constraint(equalTo: item.trailingAnchor),
            remove.topAnchor.constraint(equalTo: item.topAnchor, constant: 2),
            remove.trailingAnchor.constraint(equalTo: item.trailingAnchor, constant: -2),
        ] + badgeConstraints)
        return item
    }

    @objc private func toggleSpoilerAttachment(_ sender: NSButton) {
        guard !isUploading, attached.indices.contains(sender.tag) else { return }
        attached[sender.tag].isSpoiler.toggle()
        refreshTray()
    }

    @objc private func removeAttachment(_ sender: NSButton) {
        guard !isUploading, attached.indices.contains(sender.tag) else { return }
        attached.remove(at: sender.tag)
        refreshTray()
    }

    private func showSendError(_ title: String, detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        if let window = view.window { alert.beginSheetModal(for: window) }
    }

    /// Sends the attached images with the text. In Private, each image is encrypted with a key of its own, the
    /// keys go in the private message, and the encrypted images are uploaded as its attachments; otherwise they're
    /// uploaded as they were prepared. The row clears once Discord has the message.
    private func rejectUnsupportedPrivateFeature(_ feature: PeerFeatures, in channelID: Snowflake) {
        let name = privateChat?.peer(in: channelID)?.displayName ?? "This person"
        let kind = feature == .openImages ? "images" : "videos"
        showSendError("Private message not sent",
                      detail: "\(name) uses the Duhcord Private Companion, which can't open private \(kind) yet.")
    }

    private func sendWithImages(_ text: String, in channelID: Snowflake) {
        guard let key = draftKey else { return }
        let images = attached
        let replyTarget = replyingTo
        let mentionReplied = mentionToggle.state == .on

        // Protocol v4 (Tiers 1–4 MLS + Hybrid PQ + Reel v2) send path — MUST run before v3 checks!
        if let privateV4, privateV4.isChannelPrivate(channelID) || privateV4.mustBlockPlaintext(in: channelID) {
            guard privateV4.canSendEncrypted(in: channelID) else {
                showSendError(
                    "Private mode required",
                    detail: "Open Private Security in the toolbar to join or initialize encryption before sending."
                )
                return
            }
            if let video = images.first(where: { $0.sourceURL != nil }), let url = video.sourceURL {
                guard images.count == 1, let uploadManager else {
                    showSendError("Private video not sent", detail: "Send one video at a time in Private mode.")
                    return
                }
                let ch = store.channel(channelID)
                let (groupCh, threadNum) = privateV4.effectiveGroupChannelID(for: channelID)
                let summary = privateV4.summary(for: channelID)
                _ = uploadManager.startReelUpload(
                    sourceURL: url,
                    caption: text,
                    channelID: groupCh,
                    guildID: ch?.guildId,
                    threadID: threadNum == 0 ? nil : String(threadNum),
                    isRoleRestricted: store.isRoleRestrictedChannel(channelID),
                    slowmodeSeconds: ch?.rateLimitPerUser ?? 0,
                    allRecipientsSupportHEVC: summary?.allSupportHEVC ?? false
                )
                cancelComposerMode(clearEditText: false)
                input.text = ""
                attached = []
                refreshInput()
                refreshTray()
                refreshComposerStatus()
                return
            }
            if !images.isEmpty {
                showSendError(
                    "Attachment not supported in PQ-MLS Private mode yet",
                    detail: "Protocol v4 encrypted channels currently support encrypted text and encrypted Reel v2 videos. Remove the staged image/file or switch to Standard mode."
                )
                return
            }
            guard !text.isEmpty else { return }
            cancelComposerMode(clearEditText: false)
            input.text = ""
            refreshComposerStatus()
            uploading.insert(key)
            refreshInput()
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    self.uploading.remove(key)
                    self.refreshInput()
                }
                do {
                    try await privateV4.encryptAndSendText(text, in: channelID, hasQuotedReply: replyTarget != nil)
                    self.startSlowmodeCountdownIfNeeded(in: channelID)
                } catch {
                    self.reportUnsent(text, images: [], to: key, error: error)
                }
            }
            return
        }
        if key.isPrivate, let privateChat {
            if images.contains(where: { $0.sourceURL != nil || $0.kind.isVideo }),
               !privateChat.recipientsCanOpen(.openVideo, in: channelID) {
                rejectUnsupportedPrivateFeature(.openVideo, in: channelID)
                return
            }
            if images.contains(where: { $0.sourceURL == nil && !$0.kind.isVideo }),
               !privateChat.recipientsCanOpen(.openImages, in: channelID) {
                rejectUnsupportedPrivateFeature(.openImages, in: channelID)
                return
            }
        }
        if key.isPrivate, images.contains(where: { $0.sourceURL != nil }) {
            guard images.count == 1, let url = images[0].sourceURL, #available(macOS 14, *) else {
                showSendError("Private message not sent", detail: "A video that has to be split is sent on its own.")
                return
            }
            sendFilm(url, caption: text, placeholder: images[0], in: channelID, key: key)
            return
        }
        let content: String
        let files: [UploadFile]
        do {
            if key.isPrivate {
                guard #available(macOS 14, *), let privateChat else { return }
                let sealed = try images.map { try PrivateCrypto.sealFile($0.data, width: $0.width, height: $0.height, kind: $0.kind) }
                files = sealed.map { UploadFile(name: PrivateMessaging.fileName, data: $0.sealed, contentType: "application/octet-stream") }
                content = try privateChat.seal(text, files: sealed.map(\.file), in: channelID)
                // Each sealed file and the combined message batch must stay inside Discord's per-message limit.
                let messageLimit = UploadLimit.bytes(premiumType: store.premiumType)
                guard files.allSatisfy({ $0.data.count <= messageLimit }),
                      files.reduce(0, { $0 + $1.data.count }) <= messageLimit else {
                    throw PrivateMessagingError.filesTooLarge
                }
            } else {
                files = images.map(\.upload)
                content = text
                guard files.reduce(0, { $0 + $1.data.count }) <= store.uploadLimit else {
                    throw PrivateMessagingError.filesTooLarge
                }
            }
        } catch {
            showSendError(key.isPrivate ? "Private message not sent" : "Message not sent", detail: error.localizedDescription)
            return
        }
        cancelComposerMode(clearEditText: false)
        input.text = ""
        refreshComposerStatus()
        uploading.insert(key)
        refreshInput()
        refreshTray()
        startSlowmodeCountdownIfNeeded(in: channelID)
        session.send(content, files: files, replyToMessageID: replyTarget?.id, mentionRepliedUser: mentionReplied,
                     to: channelID) { [weak self] error in
            guard let self else { return }
            self.uploading.remove(key)
            if error == nil {
                // Sent: the images leave the row, or the draft they were put away in.
                if key == self.draftKey { self.attached = [] } else { self.drafts[key]?.images = [] }
                if self.drafts[key]?.isEmpty == true { self.drafts[key] = nil }
            }
            self.refreshInput()
            self.refreshTray()
            guard let error else { return }
            self.reportUnsent(text, images: [], to: key, error: error)
        }
    }

    /// Encodes a private video once, then sends its encrypted chunks in batches.
    @available(macOS 14, *)
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func sendFilm(_ url: URL, caption: String, placeholder: PreparedAttachment,
                          in channelID: Snowflake, key: DraftKey) {
        if let privateChat, !privateChat.recipientsCanOpen(.openReels, in: channelID) {
            rejectUnsupportedPrivateFeature(.openReels, in: channelID)
            return
        }
        let premiumType = store.premiumType
        let pieceLimit = UploadLimit.privatePiecePlaintext(premiumType: premiumType)
        let batchCount = UploadLimit.privateBatchCount(premiumType: premiumType)
        let prep = VideoPrep()
        let jobID = UUID()
        jobOrder.append(jobID)
        jobs[jobID] = Job(progress: 0, video: prep)
        activeReelUploads[jobID] = (key: key, video: prep)
        let held = Handoff(value: placeholder)
        input.text = ""
        attached = []
        uploading.insert(key)
        refreshInput()
        refreshTray()
        let filmName = placeholder.name
        let owner = WeakReference(self)
        Task.detached(priority: .userInitiated) {
            var spool: ReelSpool?
            var sentAny = false
            var totalChunks = 1
            var chunksSent = 0
            defer { spool?.remove() }

            func waitForSlot() async throws {
                if prep.isCancelled { throw CancellationError() }
                if sentAny {
                    // Conservative jittered spacing (2.5–4.0s) avoids robotic 1s bursts and respects Discord buckets.
                    let jitterMs = UInt64.random(in: 2_500...4_000)
                    try await Task.sleep(nanoseconds: jitterMs * 1_000_000)
                    if prep.isCancelled { throw CancellationError() }
                    guard let rest = await MainActor.run(body: { owner.object?.session.rest }) else {
                        throw CancellationError()
                    }
                    try await rest.waitForMessageSlot(in: channelID)
                    if prep.isCancelled { throw CancellationError() }
                }
            }

            func send(_ content: String, uploads: [UploadFile], chunks: Int) async throws {
                if prep.isCancelled { throw CancellationError() }
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    Task { @MainActor in
                        guard let session = owner.object?.session else {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        session.send(content, files: uploads, to: channelID) { error in
                            if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                        }
                    }
                }
                sentAny = true
                chunksSent += chunks
                let fraction = 0.8 + 0.2 * Double(chunksSent) / Double(max(1, totalChunks))
                await MainActor.run { owner.object?.updateJob(jobID, progress: fraction) }
            }

            func checkUploadLimits(_ uploads: [UploadFile]) async throws {
                let messageLimit = await MainActor.run {
                    UploadLimit.bytes(premiumType: owner.object?.store.premiumType)
                }
                guard uploads.allSatisfy({ $0.data.count <= messageLimit }),
                      uploads.reduce(0, { $0 + $1.data.count }) <= messageLimit else {
                    throw PrivateMessagingError.filesTooLarge
                }
            }

            func ship(_ items: inout [PreparedAttachment]) async throws {
                guard !items.isEmpty else { return }
                try await waitForSlot()
                // Seal one batch and drop its plaintext before sending.
                let sealed = try items.map {
                    try PrivateCrypto.sealFile($0.data, width: $0.width, height: $0.height, kind: $0.kind)
                }
                let count = items.count
                items = []
                let uploads = sealed.map {
                    UploadFile(name: PrivateMessaging.fileName, data: $0.sealed,
                               contentType: "application/octet-stream")
                }
                try await checkUploadLimits(uploads)
                let content = try await MainActor.run { () throws -> String in
                    guard let chat = owner.object?.privateChat else { throw CancellationError() }
                    return try chat.seal(caption, files: sealed.map(\.file), in: channelID)
                }
                try await send(content, uploads: uploads, chunks: count)
            }

            func ship(_ source: ReelSpool, reelID: Data, thumbnail: NSImage) async throws {
                let files = source.files
                guard !files.isEmpty else { throw VideoPrep.Failure.failed }
                guard files.count <= PrivateMessaging.maxReelChunks else {
                    throw PrivateMessagingError.filesTooLarge
                }
                totalChunks = files.count
                if files.count == 1 {
                    guard let data = PrivateCrypto.openFile(try source.sealedChunk(0), file: files[0]) else {
                        throw VideoPrep.Failure.failed
                    }
                    var items = [PreparedAttachment(data: data, width: files[0].width, height: files[0].height,
                                                    kind: .mp4, thumbnail: thumbnail, name: filmName)]
                    try await ship(&items)
                    return
                }
                for start in stride(from: 0, to: files.count, by: batchCount) {
                    try await waitForSlot()
                    let end = min(files.count, start + batchCount)
                    let batchFiles = Array(files[start..<end])
                    let uploads = try (start..<end).map { index in
                        UploadFile(name: PrivateMessaging.fileName, data: try source.sealedChunk(index),
                                   contentType: "application/octet-stream")
                    }
                    try await checkUploadLimits(uploads)
                    let note = PrivateReelNote.text(
                        caption: sentAny ? "" : caption,
                        reel: PrivateReel(id: reelID, start: start, count: files.count, bytes: source.totalBytes))
                    let content = try await MainActor.run { () throws -> String in
                        guard let object = owner.object, let chat = object.privateChat else { throw CancellationError() }
                        guard chat.recipientsCanOpen(.openReels, in: channelID) else {
                            object.rejectUnsupportedPrivateFeature(.openReels, in: channelID)
                            throw CancellationError()
                        }
                        return try chat.seal(note, files: batchFiles, in: channelID)
                    }
                    try await send(content, uploads: uploads, chunks: end - start)
                }
            }

            do {
                var unchanged: PreparedAttachment?
                if await prep.sendsUnchanged(url, limit: UploadLimit.privateUnchangedReelPlaintext) {
                    do {
                        unchanged = try await prep.prepare(
                            url, name: filmName,
                            options: VideoPrep.Options(limit: UploadLimit.privateUnchangedReelPlaintext,
                                                       compress: false, forPrivate: true)
                        ) { fraction in
                            DispatchQueue.main.async {
                                owner.object?.updateJob(jobID, progress: min(0.8, max(0, fraction * 0.8)))
                            }
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        unchanged = nil
                    }
                }
                if var ready = unchanged {
                    unchanged = nil
                    guard !ready.data.isEmpty else { throw VideoPrep.Failure.failed }
                    if ready.data.count <= pieceLimit {
                        totalChunks = 1
                        var items = [ready]
                        try await ship(&items)
                    } else {
                        let source = try ReelSpool(chunkBytes: pieceLimit)
                        spool = source
                        source.size = (ready.width, ready.height)
                        let thumb = ready.thumbnail
                        try source.append(ready.data)
                        ready = PreparedAttachment(data: Data(), width: 1, height: 1, kind: .mp4,
                                                   thumbnail: thumb, name: filmName)
                        try source.finish()
                        try await ship(source, reelID: PrivateReelNote.newID(), thumbnail: thumb)
                    }
                } else {
                    let dimensions = try await prep.reelDimensions(url)
                    let source = try ReelSpool(chunkBytes: pieceLimit)
                    spool = source
                    source.size = dimensions
                    let encoded = try await prep.encodeReel(url, progress: { fraction in
                        DispatchQueue.main.async {
                            owner.object?.updateJob(jobID, progress: min(0.8, max(0, fraction * 0.8)))
                        }
                    }, output: { try source.append($0) })
                    guard encoded.width == dimensions.width, encoded.height == dimensions.height else {
                        throw VideoPrep.Failure.failed
                    }
                    try source.finish()
                    await MainActor.run { owner.object?.updateJob(jobID, progress: 0.8) }
                    try await ship(source, reelID: PrivateReelNote.newID(), thumbnail: encoded.thumbnail)
                }
                await MainActor.run {
                    guard let self = owner.object else { return }
                    self.activeReelUploads.removeValue(forKey: jobID)
                    self.jobs.removeValue(forKey: jobID)
                    self.jobOrder.removeAll { $0 == jobID }
                    self.uploading.remove(key)
                    self.refreshInput()
                    self.refreshTray()
                }
            } catch {
                let sent = sentAny
                await MainActor.run {
                    guard let self = owner.object else { return }
                    self.activeReelUploads.removeValue(forKey: jobID)
                    self.jobs.removeValue(forKey: jobID)
                    self.jobOrder.removeAll { $0 == jobID }
                    prep.cancel()
                    self.uploading.remove(key)
                    self.refreshInput()
                    self.refreshTray()
                    if sent {
                        guard !(error is CancellationError) else {
                            self.showSendError("The rest of the video didn't send", detail: "Sending stopped.")
                            return
                        }
                        self.showSendError("The rest of the video didn't send", detail: error.localizedDescription)
                    } else if error is CancellationError {
                        _ = self.restoreUnsent(caption, images: [held.value], to: key)
                    } else {
                        self.reportUnsent(caption, images: [held.value], to: key, error: error)
                    }
                }
            }
        }
    }

    /// Puts an unsent message back where it was written and says why it wasn't sent.
    private func reportUnsent(_ text: String, images: [PreparedAttachment], to key: DraftKey, error: Error) {
        let inBox = restoreUnsent(text, images: images, to: key)
        // Connection problems lock the app instead; no separate alert.
        guard !DiscordSession.isConnectivityError(error) else { return }
        var detail = error.localizedDescription
        if !inBox, let channel = store.channel(key.channelID) {
            detail += "\n\nIt's back in the message box for \(channel.isPrivate ? "@" : "#")\(channel.displayName)"
                + (key.isPrivate ? " in Private." : ".")
        }
        showSendError("Message not sent", detail: detail)
    }

    // MARK: - Private messaging

    /// Pages of older history fetched to find private messages, since this DM was opened in Private.
    private var olderPagesForPrivate = 0
    /// Enough to look through the last 300 messages (six pages) without ever loading a whole history.
    private static let maxOlderPagesForPrivate = 6

    /// In Private, private messages can be few and far between: when fewer than a screenful are loaded,
    /// older history is fetched (a page at a time, up to six pages) to find more.
    private func findOlderPrivateMessages() {
        guard isPrivate, filterText.isEmpty, rows.count < 20, let channelID, store.messages(in: channelID) != nil,
              !store.hasReachedStart(of: channelID), !session.isLoading(channelID),
              olderPagesForPrivate < Self.maxOlderPagesForPrivate else { return }
        olderPagesForPrivate += 1
        session.loadOlder(channelID: channelID)
        updateEmptyState()
    }

    /// What the Private view says when it has nothing to show.
    private var privateEmptyText: String? {
        guard isPrivate, let channelID else { return nil }
        if session.isLoading(channelID) { return "Looking for earlier private messages…" }
        if store.hasReachedStart(of: channelID) { return "No Private Messages Yet" }
        let count = store.messages(in: channelID)?.count ?? 0
        return "No private messages in the last \(count) messages"
    }

    /// A message as shown: private messages (v4 MLS + PQ across all 4 tiers, or legacy v3 DMs) decrypted
    /// and handshakes/control frames summarized cleanly. Everything else unchanged.
    private func displayed(_ message: Message) -> Message {
        if PrivateV4Controller.isV4Carrier(message.content) {
            var shown = message
            shown.attachments = []
            if let stored = privateV4?.decryptedMessage(id: message.id, in: message.channelId) {
                let warnPrefix = stored.warnings.isEmpty
                    ? ""
                    : stored.warnings.map { "⚠️ *\($0)*" }.joined(separator: "\n") + "\n"
                if let reel = privateV4?.decodedReels[message.id] {
                    let codecName = reel.isHEVC ? "HEVC" : "H.264"
                    let secs = max(1, Int((Double(reel.durationMS) / 1000.0).rounded()))
                    let caption = reel.caption.isEmpty ? "" : "\n\(reel.caption)"
                    shown.content = "\(warnPrefix)🎬 **Encrypted Video (Reel v2 · \(codecName), \(reel.width)×\(reel.height), \(secs)s, \(reel.chunks.count) chunk\(reel.chunks.count == 1 ? "" : "s"))**\(caption)"
                } else {
                    shown.content = warnPrefix + (stored.textBody ?? "🔒 *Encrypted v4 payload*")
                }
            } else {
                shown.content = "🔒 *Encrypted Private v4 frame (MLS + PQ)*"
            }
            return shown
        }
        guard privateChat?.peer(in: message.channelId) != nil else { return message }
        var shown = message
        // A reply quoting a private message shows it like the message itself, not as the encrypted block.
        if let reply = message.referencedMessage {
            switch PrivateMessaging.kind(of: reply.content) {
            case .plain: break
            case .handshake, .newerHandshake: shown.referencedMessage?.content = "🔒 Offer to chat privately"
            case .encrypted:
                let text = isPrivate ? privateChat?.plaintext(content: reply.content, id: reply.id, authorID: reply.author.id,
                                                              channelID: message.channelId) : nil
                shown.referencedMessage?.content = text.map { $0.isEmpty ? "🖼 Image" : $0 } ?? "🔒 Private message"
            }
        }
        switch PrivateMessaging.kind(of: message.content) {
        case .plain:
            return shown
        case .handshake, .newerHandshake:
            shown.content = message.author.id == store.me?.id ? "🔒 *You offered to chat privately.*" : "🔒 *Wants to chat privately.*"
        case .encrypted:
            // Its attachments are the encrypted images: shown decrypted below the text in Private, never as files.
            shown.attachments = []
            if isPrivate {
                shown.content = privateChat?.plaintext(of: message) ?? "🔒 *This private message can't be read with this Mac's key.*"
            } else {
                shown.content = "🔒 *Private message. Switch to Private to read it.*"
            }
        }
        return shown
    }

    /// A key arrived, the mode switched or a request came in: redraw for it.
    func privateChanged() {
        swapDraftIfNeeded()
        olderPagesForPrivate = 0
        layoutCache = [:]
        rebuildRows()
        table.reloadData()
        scrollToBottom()
        updateEmptyState()
        refreshInput()
        refreshPrivateBar()
        findOlderPrivateMessages()
    }

    private enum BarAction { case none, verify, accept, reviewKey, settings, retryKeychain, allowStandard, resendKey }
    private var barAction = BarAction.none
    private var secondaryBarAction = BarAction.none

    private func refreshPrivateBar() {
        guard let channelID, let privateChat, let peer = privateChat.peer(in: channelID) else {
            setPrivateBar(nil)
            return
        }
        let name = peer.displayName
        if case .locked = privateChat.status(for: channelID) {
            if privateChat.mode(for: channelID) == .standard {
                setPrivateBar("Messages in this DM will be sent unencrypted while Keychain access is unavailable.",
                              tone: .warning, action: "Try Again", then: .retryKeychain)
            } else {
                setPrivateBar("Duhcord couldn't open your private-messaging keys in the Keychain, so messages in this DM are paused.",
                              tone: .warning, action: "Try Again", secondaryAction: "Send Unencrypted",
                              then: .retryKeychain, thenSecondary: .allowStandard)
            }
            return
        }
        if !Settings.allowCompanionChat, privateChat.hasCompanionNotice(in: channelID) {
            setPrivateBar("\(name) wants to chat privately using the Duhcord Private Companion. Private chat with Companion users is off.",
                          tone: .warning, action: "Settings…", then: .settings)
            return
        }
        if isPrivate {
            switch privateChat.status(for: channelID) {
            case .unavailable:
                setPrivateBar(nil)
            case .locked:
                setPrivateBar(nil)
            case .waiting(let newKey):
                if newKey {
                    if privateChat.newKeysIncludeCompanion(in: channelID) {
                        setPrivateBar("\(name) uses the Duhcord Private Companion (a Discord client mod). Review their key before chatting privately.",
                                      tone: .warning, action: "Review…", then: .reviewKey)
                    } else {
                        setPrivateBar("\(name) has a new key. Accept it before it receives your messages.",
                                      tone: .warning, action: "Review…", then: .reviewKey)
                    }
                } else {
                    setPrivateBar("Waiting for \(name) to set up private chat. They need Duhcord (or the Duhcord Private "
                                  + "Companion) to read private messages.", tone: .info, action: "Re-send My Key",
                                  then: .resendKey)
                }
            case .unconfirmed(let newKey):
                if newKey {
                    setPrivateBar("\(name) has a new key waiting, and hasn't accepted your key yet.", tone: .warning,
                                  action: "Review…", secondaryAction: "Re-send My Key", then: .reviewKey,
                                  thenSecondary: .resendKey)
                } else {
                    setPrivateBar("You have \(name)'s key, but they haven't accepted yours yet, so they can't read you. "
                                  + "Sending is off until they do.", tone: .warning, action: "Re-send My Key",
                                  then: .resendKey)
                }
            case .outdated:
                setPrivateBar("\(name) uses a newer version of private messaging. Update Duhcord to keep chatting privately.",
                              tone: .warning)
            case .ready(let verified, let newKey):
                if newKey {
                    if privateChat.newKeysIncludeCompanion(in: channelID) {
                        setPrivateBar("\(name) uses the Duhcord Private Companion (a Discord client mod). Review their key before chatting privately.",
                                      tone: .warning, action: "Review…", then: .reviewKey)
                    } else {
                        setPrivateBar("\(name) has a new key: a new Mac, a reinstall, or someone in the middle. Verify it before it "
                                      + "receives your messages.", tone: .warning, action: "Review…", then: .reviewKey)
                    }
                } else if privateChat.devices.contains(where: { $0.trust == .pending }) {
                    setPrivateBar("Another Mac on your account wants to read your private messages.", tone: .warning,
                                  action: "Review in Settings…", then: .settings)
                } else if privateChat.usesCompanion(in: channelID) {
                    setPrivateBar("Private chat with \(name), who uses the Duhcord Private Companion. "
                                  + (verified ? "Verified." : "Compare safety numbers…"),
                                  tone: .secure, action: verified ? "Safety Number" : "Verify", then: .verify)
                } else if !verified {
                    setPrivateBar("Private chat with \(name). Compare safety numbers to make sure no one is in the middle.",
                                  tone: .secure, action: "Verify…", then: .verify)
                } else {
                    setPrivateBar("Private chat with \(name). Verified.", tone: .secure, action: "Safety Number", then: .verify)
                }
            }
        } else if privateChat.hasRequest(in: channelID) {
            setPrivateBar("\(name) wants to chat privately.", tone: .info, action: "Chat Privately", then: .accept)
        } else if case .ready = privateChat.status(for: channelID) {
            // Private chat is set up but this is Standard: say plainly that these messages aren't encrypted.
            setPrivateBar("Standard messages to \(name) aren't encrypted.", tone: .warning, action: "Switch to Private",
                          then: .accept)
        } else {
            setPrivateBar(nil)
        }
    }

    private func setPrivateBar(_ text: String?, tone: BannerView.Tone = .info, action: String? = nil,
                               secondaryAction: String? = nil, then: BarAction = .none,
                               thenSecondary: BarAction = .none) {
        barAction = then
        secondaryBarAction = thenSecondary
        if let text { privateBar.show(text, tone: tone, action: action, secondaryAction: secondaryAction) }
        privateBar.isHidden = text == nil
        scrollToBar.isActive = text != nil
        scrollToTop.isActive = text == nil
    }

    private func privateBarAction() {
        guard let channelID, let privateChat else { return }
        switch barAction {
        case .none:
            break
        case .accept:
            privateChat.setMode(.private, for: channelID)
        case .settings:
            NSApp.sendAction(#selector(AppDelegate.showSettings(_:)), to: nil, from: self)
        case .reviewKey:
            reviewNewKey(in: channelID)
        case .retryKeychain:
            privateChat.retryKeychain()
        case .allowStandard:
            privateChat.useStandardWhileLocked(in: channelID)
        case .resendKey:
            privateChat.resendKey(in: channelID)
        case .verify:
            guard let number = privateChat.safetyNumber(for: channelID), let window = view.window else { return }
            let name = privateChat.peer(in: channelID)?.displayName ?? "them"
            let hasCompanion = privateChat.usesCompanion(in: channelID)
                || privateChat.hasDuhcordAndCompanionKeys(in: channelID)
            let alert = NSAlert()
            alert.messageText = "Safety number with \(name)"
            let codes = privateChat.keyCodes(for: channelID)
            func label(_ client: PeerClient) -> String { client == .companion ? "Companion" : "Duhcord" }
            let ours = codes.ours.enumerated().map { index, item in
                "\(index == 0 ? "This Mac" : "Your device") (\(label(item.client))): \(item.code)"
            }
            let theirs = codes.theirs.map { "\(label($0.client)): \($0.code)" }
            alert.informativeText = number + "\n\nCompare this with \(name)'s, in person or in a voice call (Duhcord's calls are end-to-end "
                + "encrypted). It covers every \(hasCompanion ? "device" : "Mac") on both sides: if the numbers match, only your Macs and their "
                + (hasCompanion ? "devices" : "Macs") + " can read your "
                + "private messages. If either of you adds or removes a \(hasCompanion ? "device" : "Mac"), compare again."
                + "\n\nIf the numbers differ, compare these key codes to see which key doesn't match.\n\nYour side:\n"
                + ours.joined(separator: "\n") + "\n\n\(name)'s side:\n" + theirs.joined(separator: "\n")
            alert.addButton(withTitle: "Mark as Verified")
            alert.addButton(withTitle: "Cancel")
            let canChooseDuhcordOnly = privateChat.hasDuhcordAndCompanionKeys(in: channelID)
            if canChooseDuhcordOnly {
                alert.addButton(withTitle: privateChat.isDuhcordOnly(in: channelID)
                                ? "Include Their Companion" : "Only Their Duhcord Macs")
            }
            alert.beginSheetModal(for: window) { [weak self] response in
                switch response {
                case .alertFirstButtonReturn:
                    if !privateChat.markVerified(in: channelID, number: number) { self?.keysChangedWhileComparing() }
                case .alertThirdButtonReturn where canChooseDuhcordOnly:
                    privateChat.setDuhcordOnly(!privateChat.isDuhcordOnly(in: channelID), in: channelID)
                default:
                    break
                }
            }
        }
    }

    private func privateBarSecondaryAction() {
        guard let channelID, let privateChat else { return }
        switch secondaryBarAction {
        case .allowStandard: privateChat.useStandardWhileLocked(in: channelID)
        case .resendKey: privateChat.resendKey(in: channelID)
        default: break
        }
    }

    /// The other person has a key besides the accepted ones: compare the safety number it would make, then accept
    /// or reject it. Either way is confirmed with what it means.
    private func reviewNewKey(in channelID: Snowflake) {
        // Exactly these keys and this number: a key arriving while the sheet is open isn't accepted with them.
        guard let privateChat, let window = view.window else { return }
        let keys = privateChat.newKeys(in: channelID)
        guard !keys.isEmpty, let number = privateChat.safetyNumber(for: channelID, accepting: keys) else { return }
        let name = privateChat.peer(in: channelID)?.displayName ?? "them"
        let companion = privateChat.newKeysIncludeCompanion(in: channelID)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = companion ? "\(name)'s key is from the Duhcord Private Companion" : "\(name) has a new key"
        alert.informativeText = companion
            ? "The Companion is a separate app used with a Discord client mod. It doesn't have Duhcord's protections: on Windows and Linux, other apps on their computer, including Discord's own app, could read its key or your messages.\n\nWith it, your safety number is:\n\(number)\n\nCompare it with \(name)'s, in person or in a voice call. If it matches, the key is theirs."
            : "It could be a new Mac of theirs, a reinstall, or someone in the middle. Until you accept it, "
                + "your private messages go only to the keys you already trust.\n\nWith it, your safety number is:\n\(number)\n\n"
                + "Compare it with \(name)'s, in person or in a voice call. If it matches, the new key is theirs."
        alert.addButton(withTitle: "Numbers Match")
        alert.addButton(withTitle: "Accept Without Comparing…")
        alert.addButton(withTitle: "Reject Key…")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            switch response {
            case .alertFirstButtonReturn:
                if !privateChat.acceptNewKeys(keys, in: channelID, comparedNumber: number) { self?.keysChangedWhileComparing() }
            case .alertSecondButtonReturn:
                self?.confirm("Accept \(name)'s new key without comparing?",
                              detail: "Your private messages will go to it from now on. If it isn't really theirs, whoever "
                                + "holds it can read them. You can compare safety numbers later with Verify."
                                + (companion ? " It's a Companion key, without Duhcord's protections." : ""),
                              button: "Accept Key", destructive: false) {
                    privateChat.acceptNewKeys(keys, in: channelID, comparedNumber: nil)
                }
            case .alertThirdButtonReturn:
                self?.confirm("Reject \(name)'s new key?",
                              detail: "It will never receive your private messages, and anything sent from it is hidden. "
                                + "If it's really a new Mac of theirs, it won't be able to read your messages. This can't be "
                                + "undone; they'd need to set up private messaging again on that Mac.",
                              button: "Reject Key", destructive: true) {
                    privateChat.rejectNewKeys(keys, in: channelID)
                }
            default:
                break
            }
        }
    }

    /// The safety number changed while it was on screen (a key arrived or was approved): what was compared no
    /// longer covers every key, so nothing was marked verified.
    private func keysChangedWhileComparing() {
        DispatchQueue.main.async { [weak self] in
            guard let window = self?.view.window else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "The keys changed while you were comparing"
            alert.informativeText = "A key was added on one side, so the safety number is different now and the chat isn't "
                + "marked verified. Use Verify to compare the new number."
            alert.beginSheetModal(for: window)
        }
    }

    /// A second sheet confirming a choice made in the first.
    private func confirm(_ title: String, detail: String, button: String, destructive: Bool, then action: @escaping () -> Void) {
        // The first sheet is still closing; start the next once it has.
        DispatchQueue.main.async { [weak self] in
            guard let window = self?.view.window else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = title
            alert.informativeText = detail
            alert.addButton(withTitle: button).hasDestructiveAction = destructive
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { response in
                if response == .alertFirstButtonReturn { action() }
            }
        }
    }

    /// Channels came, went or were renamed. If the one on screen only just became known (a DM opened a moment
    /// before Discord announced it), this switches its message box on.
    func channelsChanged() {
        // A DM that only just became known can turn out to be in Private: its draft follows.
        swapDraftIfNeeded()
        refreshInput()
        refreshPrivateBar()
    }

    func messagesChanged(in channelID: Snowflake) {
        guard channelID == self.channelID else { return }
        let oldFirst = rows.first?.idKey
        let wasAtBottom = isAtBottom
        let clip = scrollView.contentView
        let distanceFromBottom = table.bounds.height - clip.bounds.origin.y

        let oldRows = rows
        rebuildRows()
        if !applyChanges(from: oldRows) { table.reloadData() }
        updateEmptyState()
        findOlderPrivateMessages()

        if wasAtBottom || oldFirst == nil {
            scrollToBottom()
        } else if rows.first?.idKey != oldFirst {
            // Older messages were added above: keep what the user was reading in place.
            table.layoutSubtreeIfNeeded()
            clip.scroll(to: NSPoint(x: 0, y: max(0, table.bounds.height - distanceFromBottom)))
            scrollView.reflectScrolledClipView(clip)
        }
        updateJumpToPresentVisibility()
    }

    private func rowChanged(_ old: Row, _ new: Row) -> Bool {
        switch (old, new) {
        case (.message(let a, let gA), .message(let b, let gB)):
            return a.revision != b.revision || gA != gB
        case (.dayDivider(let a), .dayDivider(let b)):
            return a != b
        case (.unreadDivider, .unreadDivider):
            return false
        default:
            return true
        }
    }

    private func applyChanges(from old: [Row]) -> Bool {
        let new = rows
        guard !old.isEmpty, !new.isEmpty else { return false }
        let oldIDs = old.map(\.idKey), newIDs = new.map(\.idKey)
        if oldIDs == newIDs {
            let changed = IndexSet(new.indices.filter { rowChanged(old[$0], new[$0]) })
            redraw(changed)
            return true
        }
        let droppedFront = oldIDs.firstIndex(of: newIDs[0]) ?? 0
        let addedFront = newIDs.firstIndex(of: oldIDs[0]) ?? 0
        guard droppedFront == 0 || addedFront == 0 else { return false }
        let kept = old.count - droppedFront
        guard addedFront + kept <= new.count,
              Array(oldIDs[droppedFront...]) == Array(newIDs[addedFront..<(addedFront + kept)]) else { return false }
        let addedBack = new.count - addedFront - kept
        table.beginUpdates()
        if droppedFront > 0 { table.removeRows(at: IndexSet(integersIn: 0..<droppedFront), withAnimation: []) }
        if addedFront > 0 { table.insertRows(at: IndexSet(integersIn: 0..<addedFront), withAnimation: []) }
        if addedBack > 0 { table.insertRows(at: IndexSet(integersIn: (new.count - addedBack)..<new.count), withAnimation: []) }
        table.endUpdates()
        let changed = IndexSet((0..<kept).compactMap { i -> Int? in
            rowChanged(old[droppedFront + i], new[addedFront + i]) ? addedFront + i : nil
        })
        redraw(changed)
        return true
    }

    private func redraw(_ rows: IndexSet) {
        guard !rows.isEmpty else { return }
        table.reloadData(forRowIndexes: rows, columnIndexes: [0])
        noteHeights(rows)
    }

    private func rebuildRows() {
        guard let channelID, let messages = store.messages(in: channelID) else {
            rows = []
            return
        }
        let privateView = isPrivate
        var result: [Row] = []
        result.reserveCapacity(messages.count + 8)
        var previous: Message?
        var previousDay: String?
        var insertedUnread = false
        let calendar = Calendar.current
        let query = filterText.trimmingCharacters(in: .whitespaces)

        let isV4Private = privateV4?.isChannelPrivate(channelID) == true
        for message in messages {
            if privateView {
                let isV4 = isV4Private && PrivateV4Controller.isV4Carrier(message.content)
                let isV3: Bool
                if case .encrypted = PrivateMessaging.kind(of: message.content) { isV3 = true } else { isV3 = false }
                guard isV4 || isV3 else { continue }
            }
            if !query.isEmpty {
                let text = displayed(message).content + " " + message.author.displayName + " " + message.author.username
                guard text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil else { continue }
                result.append(.message(message, grouped: false))
                continue
            }

            // Day / Date Divider (`M-11`)
            var crossedDay = false
            if let date = message.date {
                let dayLabel: String
                if calendar.isDateInToday(date) {
                    dayLabel = "Today"
                } else if calendar.isDateInYesterday(date) {
                    dayLabel = "Yesterday"
                } else {
                    dayLabel = Theme.dayDividerFormatter.string(from: date)
                }
                if dayLabel != previousDay {
                    result.append(.dayDivider(dayLabel))
                    previousDay = dayLabel
                    crossedDay = true
                }
            }

            // Red "NEW" Unread Divider (`M-11`)
            if !insertedUnread, let boundary = unreadBoundaryID, message.id.snowflakeValue > boundary.snowflakeValue {
                result.append(.unreadDivider)
                insertedUnread = true
                crossedDay = true
            }

            let isSystem = Theme.systemText(for: message) != nil
            var grouped = false
            if !crossedDay, !isSystem, let previous, Theme.systemText(for: previous) == nil,
               previous.author.id == message.author.id, message.referencedMessage == nil,
               let a = previous.date, let b = message.date, b.timeIntervalSince(a) < Self.groupWindow {
                grouped = true
            }
            result.append(.message(message, grouped: grouped))
            previous = message
        }
        rows = result
    }

    private func updateEmptyState() {
        guard let channelID else {
            loadingSpinner.stopAnimation(nil)
            emptyLabel.stringValue = "No Channel Selected"
            emptyLabel.isHidden = false
            return
        }
        if store.messages(in: channelID) == nil {
            // A standard spinner while history loads, like other Mac apps.
            emptyLabel.isHidden = true
            loadingSpinner.startAnimation(nil)
            return
        }
        loadingSpinner.stopAnimation(nil)
        if rows.isEmpty {
            if !filterText.isEmpty {
                emptyLabel.stringValue = "No Matches in Loaded Messages"
            } else {
                emptyLabel.stringValue = privateEmptyText ?? "No Messages Yet"
            }
            emptyLabel.isHidden = false
        } else {
            emptyLabel.isHidden = true
        }
    }

    // MARK: - Scrolling

    private var isAtBottom: Bool {
        let clip = scrollView.contentView
        return clip.bounds.maxY >= table.bounds.height - 40
    }

    private func scrollToBottom() {
        guard !rows.isEmpty else { return }
        table.scrollRowToVisible(rows.count - 1)
    }

    @objc private func didScroll() {
        updateJumpToPresentVisibility()
        guard let channelID, !rows.isEmpty, scrollView.contentView.bounds.minY < 300,
              !session.isLoading(channelID) else { return }
        session.loadOlder(channelID: channelID)
    }

    @objc private func backingPropertiesChanged(_ notification: Notification) {
        guard let changedWindow = notification.object as? NSWindow, changedWindow === view.window else { return }
        layoutCache = [:]
        table.reloadData()
    }

    /// Text size or spacing changed: re-render everything, keeping the scroll position at the bottom if it was.
    @objc private func settingsChanged(_ note: Notification) {
        guard let key = note.userInfo?[Settings.keyInfo] as? String, Settings.messageLayoutKeys.contains(key) else { return }
        input.font = Theme.messageFont
        let wasAtBottom = isAtBottom
        layoutCache = [:]
        table.reloadData()
        if wasAtBottom { scrollToBottom() }
    }

    @objc private func didResize() {
        let width = table.bounds.width
        guard abs(width - lastWidth) > 0.5 else { return }
        lastWidth = width
        layoutCache = [:]
        if table.inLiveResize {
            // While dragging, only the rows on screen are re-laid out; the rest catch up when the drag ends.
            noteHeights(IndexSet(integersIn: Range<Int>(table.rows(in: table.visibleRect)) ?? 0..<0))
        } else {
            updateAllRowHeights()
        }
    }

    private func updateAllRowHeights() {
        noteHeights(IndexSet(integersIn: 0..<rows.count))
    }

    private func noteHeights(_ rows: IndexSet) {
        guard !rows.isEmpty else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            table.noteHeightOfRows(withIndexesChanged: rows)
        }
    }

    // MARK: - Typing tabs

    private func refreshTyping() {
        let wasAtBottom = isAtBottom
        typingTabs.update(session.typing.entries)
        // Keep the newest message clear of the tabs while any are showing.
        let inset = Self.bottomInset + (typingTabs.hasTabs ? TypingTabsView.tabSize.height - 8 : 0)
        if scrollView.contentInsets.bottom != inset {
            scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: inset, right: 0)
            if wasAtBottom { scrollToBottom() }
        }
        // One timer, set for the next tab that needs to lower or leave. None while there are no tabs.
        typingTimer?.invalidate()
        typingTimer = nil
        if let deadline = session.typing.nextDeadline {
            let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.session.typing.tick(at: Date())
                    self.refreshTyping()
                }
            }
            timer.tolerance = 0.5
            RunLoop.main.add(timer, forMode: .common)
            typingTimer = timer
        }
    }

    // MARK: - Sending

    private func send(_ text: String) {
        autocomplete.dismiss()
        guard let channelID, let key = draftKey, !isUploading else { return }
        guard store.canSendMessages(in: channelID) else { return }
        guard privateChat?.mode(for: channelID) != .locked else { return }

        // Edit existing message (`M-02`)
        if let editing = editingMessage {
            guard !text.isEmpty else { return }
            let keep = editing.attachments.map(\.id)
            cancelComposerMode(clearEditText: true)
            session.edit(editing.id, in: editing.channelId, content: text, keepingAttachments: keep) { [weak self] error in
                guard let error, !DiscordSession.isConnectivityError(error) else { return }
                self?.showSendError("Message not edited", detail: error.localizedDescription)
            }
            return
        }

        // Character limit check (`P-05`)
        let limit = (store.premiumType ?? 0) >= 2 ? 4000 : 2000
        if text.count > limit {
            showSendError("Message too long", detail: "Your message is \(text.count) characters (limit: \(limit)).")
            return
        }

        // Images still being prepared go with this message: it waits for them.
        if preparing > 0 {
            sendWhenReady = true
            refreshTray()
            return
        }
        if !attached.isEmpty {
            sendWithImages(text, in: channelID)
            return
        }
        guard !text.isEmpty else { return }

        let replyTarget = replyingTo
        let mentionReplied = mentionToggle.state == .on

        // Audit fix: route text-only v4 Private messages through `privateV4.encryptAndSendText`
        if let privateV4, privateV4.isChannelPrivate(channelID) || privateV4.mustBlockPlaintext(in: channelID) {
            guard privateV4.canSendEncrypted(in: channelID) else {
                showSendError("Private mode required",
                              detail: "Open Private Security in the toolbar to join or initialize encryption before sending.")
                return
            }
            cancelComposerMode(clearEditText: false)
            input.text = ""
            refreshComposerStatus()
            uploading.insert(key)
            refreshInput()
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    self.uploading.remove(key)
                    self.refreshInput()
                }
                do {
                    try await privateV4.encryptAndSendText(text, in: channelID, hasQuotedReply: replyTarget != nil)
                    self.startSlowmodeCountdownIfNeeded(in: channelID)
                } catch {
                    self.reportUnsent(text, images: [], to: key, error: error)
                }
            }
            return
        }

        var content = text
        if isPrivate, let privateChat {
            do {
                content = try privateChat.seal(text, in: channelID)
            } catch {
                let alert = NSAlert()
                alert.messageText = "Private message not sent"
                alert.informativeText = error.localizedDescription
                if let window = view.window { alert.beginSheetModal(for: window) }
                return
            }
        }
        cancelComposerMode(clearEditText: false)
        input.text = ""
        refreshComposerStatus()
        startSlowmodeCountdownIfNeeded(in: channelID)
        session.send(content, replyToMessageID: replyTarget?.id, mentionRepliedUser: mentionReplied,
                     to: channelID) { [weak self] error in
            guard let self, let error else { return }
            self.reportUnsent(text, images: [], to: key, error: error)
        }
    }

    // MARK: - Rendering

    private func layout(for message: Message, grouped: Bool) -> CachedLayout {
        let shown = displayed(message)
        let key = LayoutKey(id: message.id, revision: message.revision, grouped: grouped, shown: shown.content.hashValue)
        if let cached = layoutCache[key] { return cached }
        let resolver = store.resolver(for: message)
        let scale = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let guildID = store.channel(message.channelId)?.guildId
        let displayName = guildID.flatMap { store.memberName(message.author.id, in: $0) } ?? message.author.displayName
        let roleColor = guildID.flatMap { store.highestRoleColor(for: message.author.id, in: $0) }
        let serverAvatarHash = guildID.flatMap { store.memberAvatarHash(message.author.id, in: $0) }
        let serverAvatarURL = guildID.flatMap {
            MediaRequest.guildMemberAvatarURL(guildID: $0, userID: message.author.id, hash: serverAvatarHash,
                                              pixels: Int(MessageLayoutBuilder.avatarSize * scale))
        }
        let built = MessageLayoutBuilder.build(
            message: shown, grouped: grouped, cellWidth: table.bounds.width, sidePadding: Self.sidePadding,
            headerHeight: Self.headerHeight, scale: scale,
            topPadding: MessageCell.topPadding(grouped: grouped),
            bottomPadding: MessageCell.bottomPadding, resolver: resolver,
            privateImages: isPrivate ? privateChat?.images(of: message) ?? [] : [],
            avatarURLOverride: serverAvatarURL)
        let header = (grouped || built.isSystem) ? nil : Theme.header(for: shown, displayName: displayName, roleColor: roleColor,
                                                                      appearance: view.effectiveAppearance)
        let cached = CachedLayout(layout: built, header: header)
        layoutCache[key] = cached
        return cached
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        switch rows[row] {
        case .dayDivider, .unreadDivider:
            return 26
        case .message(let message, let grouped):
            return layout(for: message, grouped: grouped).layout.height
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .dayDivider(let title):
            let cell = tableView.makeView(withIdentifier: DividerCell.identifier, owner: nil) as? DividerCell ?? DividerCell()
            cell.configure(title: title, isUnread: false)
            return cell
        case .unreadDivider:
            let cell = tableView.makeView(withIdentifier: DividerCell.identifier, owner: nil) as? DividerCell ?? DividerCell()
            cell.configure(title: "NEW", isUnread: true)
            return cell
        case .message(let message, let grouped):
            let cell = tableView.makeView(withIdentifier: MessageCell.identifier, owner: nil) as? MessageCell ?? MessageCell()
            let cached = layout(for: message, grouped: grouped)
            cell.filmResolver = { [weak self] video in
                guard let self, let chat = self.privateChat else { return [] }
                return chat.playbackQueue(forFilmOf: video, in: message.channelId)
            }
            cell.reelResolver = { [weak self] video in
                guard let self, let chat = self.privateChat else { return nil }
                return chat.reelChunks(for: video, in: message.channelId)
            }
            let shortTime = grouped ? message.date.map { Theme.shortTimeFormatter.string(from: $0) } : nil
            let isMine = message.author.id == store.me?.id
            let isPlain = !PrivateV4Controller.isV4Carrier(message.content) && PrivateMessaging.kind(of: message.content) == .plain
            let canThread = store.channel(message.channelId)?.guildId != nil
                && !(store.channel(message.channelId)?.isThread ?? true) && isPlain

            cell.configure(cached.layout, header: cached.header, session: session, groupedTime: shortTime,
                           canEdit: isMine && isPlain, canReply: store.canSendMessages(in: message.channelId),
                           canForward: isPlain, canThread: canThread)
            cell.setAccessibilityLabel(spokenText(for: message))
            let guildID = store.channel(message.channelId)?.guildId
            let displayName = guildID.flatMap { store.memberName(message.author.id, in: $0) } ?? message.author.displayName
            cell.authorNameWidth = !grouped && !cached.layout.isSystem
                ? ceil((displayName as NSString).size(withAttributes: [.font: Theme.messageBoldFont]).width) : 0
            cell.onAuthorClicked = { [weak self, weak cell] rect in
                guard let self, let cell else { return }
                self.onShowProfile?(message.author.id, self.store.channel(message.channelId)?.guildId, rect, cell)
            }
            cell.onToggleReaction = { [weak self] emoji in
                self?.session.toggleReaction(emoji, on: message)
            }
            cell.onShowReactionUsers = { [weak self] emoji, anchor in
                self?.showReactionUsers(emoji: emoji, message: message, anchor: anchor)
            }
            cell.onVotePoll = { [weak self] answerID, _ in
                self?.session.togglePollVote(answerID: answerID, on: message) { [weak self] error in
                    guard let error, !DiscordSession.isConnectivityError(error) else { return }
                    self?.showSendError("Couldn't vote on poll", detail: error.localizedDescription)
                }
            }
            cell.onHoverReply = { [weak self] in self?.startReply(to: message) }
            cell.onHoverEdit = { [weak self] in self?.startEdit(message) }
            cell.onHoverForward = { [weak self] in self?.presentForwardSheet(for: message) }
            cell.onHoverThread = { [weak self] in self?.promptCreateThread(from: message) }
            cell.onHoverReact = { [weak self] anchor in self?.showReactionEmojiPicker(on: message, anchor: anchor) }
            cell.onInternalLink = { [weak self, weak cell] url in
                guard let self, let cell else { return }
                self.handleInternalLink(url, message: message, cell: cell)
            }
            cell.contextItems = { [weak self, weak cell] in
                guard let self, let cell else { return [] }
                return self.menuItems(for: message, in: cell)
            }
            cell.setAccessibilityCustomActions([NSAccessibilityCustomAction(name: "Show \(message.author.displayName)'s Profile") {
                [weak cell] in
                guard let cell else { return false }
                cell.onAuthorClicked?(cell.authorAnchor)
                return true
            }])
            return cell
        }
    }

    private func handleInternalLink(_ url: URL, message: Message, cell: MessageCell) {
        switch url.scheme {
        case "duhcord-spoiler":
            let key = (url.host ?? "") + url.path
            if Theme.revealedSpoilers.contains(key) {
                Theme.revealedSpoilers.remove(key)
            } else {
                Theme.revealedSpoilers.insert(key)
            }
            layoutCache = layoutCache.filter { $0.key.id != message.id }
            if let idx = rows.firstIndex(where: { $0.messageValue?.id == message.id }) {
                redraw(IndexSet(integer: idx))
            }
        case "duhcord-user":
            if let uid = url.host, !uid.isEmpty {
                let gid = store.channel(message.channelId)?.guildId
                onShowProfile?(uid, gid, cell.authorAnchor, cell)
            }
        case "duhcord-channel":
            if let cid = url.host, !cid.isEmpty {
                onJumpToChannel?(cid)
            }
        case "duhcord-jump":
            if let mid = url.host, !mid.isEmpty {
                jumpToMessage(mid)
            }
        case "duhcord-copy":
            if let b64 = url.host {
                var padded = b64.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                while padded.count % 4 != 0 { padded.append("=") }
                if let data = Data(base64Encoded: padded), let text = String(data: data, encoding: .utf8) {
                    Pasteboard.copy(text)
                }
            }
        default:
            break
        }
    }

    private func presentForwardSheet(for message: Message) {
        let sheet = ForwardMessageSheetController(message: message, session: session, privateV4: privateV4)
        presentAsSheet(sheet)
    }

    private func promptCreateThread(from message: Message) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = "Create Thread"
        alert.informativeText = "Start a discussion thread from this message."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        let suggested = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        field.stringValue = String(suggested.prefix(40))
        field.placeholderString = "Thread name"
        alert.accessoryView = field
        alert.addButton(withTitle: "Create Thread")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let created = try await self.session.rest.createThread(fromMessage: message.id, in: message.channelId, name: name)
                    self.onJumpToChannel?(created.id)
                } catch {
                    self.showSendError("Couldn't create thread", detail: error.localizedDescription)
                }
            }
        }
    }

    private func showReactionEmojiPicker(on message: Message, anchor: NSView) {
        reactionPopover?.close()
        let gid = store.channel(message.channelId)?.guildId
        let vc = EmojiPickerPopoverController(store: store, preferredGuildID: gid)
        vc.onSelect = { [weak self] selection in
            self?.reactionPopover?.close()
            self?.session.toggleReaction(selection.reactionEmoji, on: message)
        }
        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentViewController = vc
        reactionPopover = pop
        pop.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
    }

    /// Full message context menu: Reply, Add Reaction, Edit, Pin/Unpin, Copy Text/Link/ID, Show Profile, Delete.
    private func menuItems(for message: Message, in cell: MessageCell) -> [NSMenuItem] {
        let guildID = store.channel(message.channelId)?.guildId
        let isMine = message.author.id == store.me?.id
        let isPlain = !PrivateV4Controller.isV4Carrier(message.content) && PrivateMessaging.kind(of: message.content) == .plain
        var items: [NSMenuItem] = []

        if store.canSendMessages(in: message.channelId) {
            items.append(ActionMenuItem("Reply", symbol: "arrowshape.turn.up.left") { [weak self] in
                self?.startReply(to: message)
            })
        }

        // Quick-react submenu (`M-03`)
        let reactMenu = NSMenu(title: "Add Reaction")
        for unicode in ["👍", "❤️", "😂", "😮", "😢", "🔥", "🎉", "✅", "👀", "🙏"] {
            reactMenu.addItem(ActionMenuItem(unicode) { [weak self] in
                self?.session.toggleReaction(ReactionEmoji(name: unicode), on: message)
            })
        }
        reactMenu.addItem(.separator())
        reactMenu.addItem(ActionMenuItem("More Emojis…", symbol: "face.smiling") { [weak self, weak cell] in
            guard let self, let cell else { return }
            self.showReactionEmojiPicker(on: message, anchor: cell)
        })
        let reactItem = NSMenuItem(title: "Add Reaction", action: nil, keyEquivalent: "")
        reactItem.image = NSImage(systemSymbolName: "face.smiling", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        reactItem.submenu = reactMenu
        items.append(reactItem)

        if isMine && isPlain {
            items.append(ActionMenuItem("Edit Message", symbol: "pencil") { [weak self] in
                self?.startEdit(message)
            })
        }

        if isPlain {
            items.append(ActionMenuItem("Forward Message…", symbol: "arrowshape.turn.up.right") { [weak self] in
                self?.presentForwardSheet(for: message)
            })
            if guildID != nil, !(store.channel(message.channelId)?.isThread ?? true) {
                items.append(ActionMenuItem("Create Thread…", symbol: Theme.threadsSymbol) { [weak self] in
                    self?.promptCreateThread(from: message)
                })
            }
        }

        items.append(ActionMenuItem("Mark as Unread", symbol: "envelope.badge") { [weak self] in
            guard let self else { return }
            self.unreadBoundaryID = message.id
            self.session.markUnread(channelID: message.channelId, from: message.id)
            self.rebuildRows()
            self.table.reloadData()
        })

        if store.canPinMessages(in: message.channelId) && !PrivateV4Controller.isV4Carrier(message.content) {
            let currentlyPinned = message.pinned == true
            items.append(ActionMenuItem(currentlyPinned ? "Unpin Message" : "Pin Message",
                                        symbol: currentlyPinned ? "pin.slash" : "pin") { [weak self] in
                self?.session.pinMessage(message.id, in: message.channelId, pinned: !currentlyPinned)
            })
        }

        items += [
            .separator(),
            ActionMenuItem("Copy Text", symbol: "doc.on.clipboard", enabled: !message.content.isEmpty) { [weak self] in
                Pasteboard.copy(self?.displayed(message).content ?? message.content)
            },
            ActionMenuItem("Copy Message Link", symbol: "link") {
                Pasteboard.copy(DiscordLink.message(message.id, channelID: message.channelId, guildID: guildID))
            },
        ]
        if Settings.developerMode {
            items.append(ActionMenuItem("Copy Message ID", symbol: "doc.on.doc") {
                Pasteboard.copy(message.id)
            })
        }
        items += [
            .separator(),
            ActionMenuItem("Show \(message.author.displayName)'s Profile", symbol: "person.crop.circle") { [weak cell] in
                guard let cell else { return }
                cell.onAuthorClicked?(cell.authorAnchor)
            },
        ]

        if isMine {
            let removals = removalItems(for: message)
            if !removals.isEmpty {
                items.append(.separator())
                items.append(contentsOf: removals)
            }
        }
        if isMine || store.canManageMessages(in: message.channelId) {
            items.append(.separator())
            items.append(ActionMenuItem("Delete Message…", symbol: "trash") { [weak self] in
                self?.confirmDelete(message)
            })
        }
        return items
    }

    private func promptCustomReaction(on message: Message) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = "Add Reaction"
        alert.informativeText = "Type or paste any Unicode emoji (you can press ⌃⌘Space for the macOS Emoji picker)."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 180, height: 24))
        field.placeholderString = "😎"
        alert.accessoryView = field
        alert.addButton(withTitle: "React")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            let raw = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return }
            self?.session.toggleReaction(ReactionEmoji(name: raw), on: message)
        }
    }

    private func showReactionUsers(emoji: ReactionEmoji, message: Message, anchor: NSView) {
        reactionPopover?.close()
        let vc = ReactionUsersPopoverController(session: session, message: message, emoji: emoji)
        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentViewController = vc
        reactionPopover = pop
        pop.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
    }

    // MARK: - Removing images and messages

    /// "Remove Image…" for each image (or attachment) of one of our messages: one item, or a submenu for several.
    /// A private message's images are only offered in Private, where they're shown.
    private func removalItems(for message: Message) -> [NSMenuItem] {
        let isEncrypted: Bool
        if case .encrypted = PrivateMessaging.kind(of: message.content) { isEncrypted = true } else { isEncrypted = false }
        var choices: [(title: String, index: Int)] = []
        if isEncrypted {
            guard isPrivate, let privateChat else { return [] }
            // A split video is one film. Deleting the message is how a part comes out.
            if privateChat.isFilm(message) { return [] }
            let images = privateChat.images(of: message).filter { $0.attachment != nil }
            choices = images.map { ("Image \($0.index + 1)", $0.index) }
        } else {
            choices = message.attachments.enumerated().map { index, attachment in (attachment.filename, index) }
        }
        guard !choices.isEmpty else { return [] }
        let noun = isEncrypted || message.attachments.allSatisfy(\.isImage) ? "Image" : "Attachment"
        if choices.count == 1 {
            return [ActionMenuItem("Remove \(noun)…") { [weak self] in self?.confirmRemoval(of: choices[0].index, from: message) }]
        }
        let item = NSMenuItem(title: "Remove \(noun)", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        for choice in choices {
            submenu.addItem(ActionMenuItem(choice.title + "…") { [weak self] in self?.confirmRemoval(of: choice.index, from: message) })
        }
        item.submenu = submenu
        return [item]
    }

    /// Takes one image out of a sent message, for everyone; deletes the message if nothing else is left.
    private func confirmRemoval(of index: Int, from message: Message) {
        guard let window = view.window, message.attachments.indices.contains(index) else { return }
        let isEncrypted: Bool
        if case .encrypted = PrivateMessaging.kind(of: message.content) { isEncrypted = true } else { isEncrypted = false }
        let remaining = message.attachments.count - 1
        let hasText = isEncrypted ? !(privateChat?.plaintext(content: message.content, id: message.id, authorID: message.author.id,
                                                              channelID: message.channelId) ?? "").isEmpty
            : !message.content.isEmpty
        let deletes = remaining == 0 && !hasText
        let alert = NSAlert()
        alert.messageText = deletes ? "Remove the image and delete the message?" : "Remove this image from the message?"
        alert.informativeText = (deletes ? "The message has nothing else in it, so it's deleted. " : "")
            + "It's removed for everyone in the conversation. Anyone who already saw it may have kept a copy."
        alert.addButton(withTitle: deletes ? "Delete Message" : "Remove Image").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.remove(index, from: message)
        }
    }

    private func remove(_ index: Int, from message: Message) {
        let keep = message.attachments.enumerated().filter { $0.offset != index }.map(\.element.id)
        var content: String?
        if case .encrypted = PrivateMessaging.kind(of: message.content) {
            // The image's key is in the message too: seal the text again without it.
            do {
                guard let privateChat else { return }
                content = try privateChat.content(of: message, removingImage: index)
            } catch {
                showSendError("Image not removed", detail: error.localizedDescription)
                return
            }
            if content == nil {
                delete(message)
                return
            }
        } else if keep.isEmpty, message.content.isEmpty {
            delete(message)
            return
        }
        session.edit(message.id, in: message.channelId, content: content, keepingAttachments: keep) { [weak self] error in
            guard let error, !DiscordSession.isConnectivityError(error) else { return }
            self?.showSendError("Image not removed", detail: error.localizedDescription)
        }
    }

    private func confirmDelete(_ message: Message) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = "Delete this message?"
        alert.informativeText = "It's deleted for everyone in the conversation, with its images."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.delete(message) }
        }
    }

    private func delete(_ message: Message) {
        session.delete(message.id, in: message.channelId) { [weak self] error in
            guard let error, !DiscordSession.isConnectivityError(error) else { return }
            self?.showSendError("Message not deleted", detail: error.localizedDescription)
        }
    }

    /// What VoiceOver reads for a message: who, when, and what.
    private func spokenText(for message: Message) -> String {
        var parts = [message.author.displayName]
        if let date = message.date { parts.append(Theme.timeFormatter.string(from: date)) }
        let content = displayed(message).content
        if !content.isEmpty { parts.append(content) }
        let attachments = message.attachments.count
        if attachments > 0 { parts.append("\(attachments) attachment\(attachments == 1 ? "" : "s")") }
        if message.editedTimestamp != nil { parts.append("edited") }
        return parts.joined(separator: ", ")
    }

    /// Rows scrolled out of view stop their image downloads.
    func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
        (rowView.view(atColumn: 0) as? MessageCell)?.cancelMedia()
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
}

/// Tells the messages view when a window or divider drag ends.
@MainActor
private final class LiveResizeView: NSView {
    var onEndLiveResize: (() -> Void)?
    /// Whether dropped images are wanted, and what to do with them.
    var acceptsImages: ((NSPasteboard) -> Bool)?
    var onDropImages: ((NSPasteboard) -> Void)?

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        acceptsImages?(sender.draggingPasteboard) == true ? .copy : []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        acceptsImages?(sender.draggingPasteboard) == true ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard acceptsImages?(sender.draggingPasteboard) == true else { return false }
        onDropImages?(sender.draggingPasteboard)
        return true
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        onEndLiveResize?()
    }
}

/// Date divider or crimson "NEW" unread divider (`M-11`).
@MainActor
private final class DividerCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("DividerCell")

    private let leftLine = NSView()
    private let rightLine = NSView()
    private let pill = NSTextField(labelWithString: "")
    private var isUnread = false

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        leftLine.wantsLayer = true
        rightLine.wantsLayer = true
        pill.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        pill.alignment = .center
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 8
        pill.layer?.masksToBounds = true
        [leftLine, rightLine, pill].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            addSubview($0)
        }
        NSLayoutConstraint.activate([
            pill.centerXAnchor.constraint(equalTo: centerXAnchor),
            pill.centerYAnchor.constraint(equalTo: centerYAnchor),

            leftLine.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Theme.Spacing.edge),
            leftLine.trailingAnchor.constraint(equalTo: pill.leadingAnchor, constant: -8),
            leftLine.centerYAnchor.constraint(equalTo: centerYAnchor),
            leftLine.heightAnchor.constraint(equalToConstant: 1),

            rightLine.leadingAnchor.constraint(equalTo: pill.trailingAnchor, constant: 8),
            rightLine.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Theme.Spacing.edge),
            rightLine.centerYAnchor.constraint(equalTo: centerYAnchor),
            rightLine.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(title: String, isUnread: Bool) {
        self.isUnread = isUnread
        pill.stringValue = isUnread ? "  NEW  " : "  \(title)  "
        refreshColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isUnread {
                leftLine.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.7).cgColor
                rightLine.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.7).cgColor
                pill.textColor = .white
                pill.layer?.backgroundColor = NSColor.systemRed.cgColor
            } else {
                leftLine.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
                rightLine.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
                pill.textColor = .secondaryLabelColor
                pill.layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }
}

/// One message. Laid out by hand from a precomputed MessageLayout: no Auto Layout, so scrolling stays cheap.
@MainActor
private final class MessageCell: NSTableCellView, NSTextViewDelegate {
    static let identifier = NSUserInterfaceItemIdentifier("MessageCell")
    static let bottomPadding: CGFloat = 2
    static func topPadding(grouped: Bool) -> CGFloat { grouped ? 1 : (Settings.compactLayout ? Theme.Spacing.tight : Theme.Spacing.group) }

    private let headerField = NSTextField(labelWithString: "")
    private let avatarView = RemoteImageView()
    private let gutterTimeField = NSTextField(labelWithString: "")
    private let bodyView = NSTextView()
    private let hoverBar = NSVisualEffectView()
    private let hoverReactBtn = HoverIconButton(symbol: "face.smiling", label: "Add Reaction", pointSize: 12)
    private let hoverReplyBtn = HoverIconButton(symbol: "arrowshape.turn.up.left", label: "Reply", pointSize: 12)
    private let hoverEditBtn = HoverIconButton(symbol: "pencil", label: "Edit", pointSize: 12)
    private let hoverForwardBtn = HoverIconButton(symbol: "arrowshape.turn.up.right", label: "Forward", pointSize: 12)
    private let hoverThreadBtn = HoverIconButton(symbol: Theme.threadsSymbol, label: "Create Thread", pointSize: 12)
    private let hoverMoreBtn = HoverIconButton(symbol: "ellipsis", label: "More", pointSize: 12)
    private var tracking: NSTrackingArea?
    private var isHovered = false { didSet { refreshHoverUI() } }

    /// The author's picture or name was clicked; the rect is what was clicked, in this cell.
    var onAuthorClicked: ((NSRect) -> Void)?
    /// Rebuilds a private film from the messages loaded now, for the video view in this row.
    var filmResolver: ((PrivateImage) -> [PrivateImage])?
    var reelResolver: ((PrivateImage) -> [PrivateImage]?)?
    /// The message's own items for the right-click menu.
    var contextItems: (() -> [NSMenuItem])?
    var onToggleReaction: ((ReactionEmoji) -> Void)?
    var onShowReactionUsers: ((ReactionEmoji, NSView) -> Void)?
    var onVotePoll: ((_ answerID: Int, _ currentlyVoted: Bool) -> Void)?
    var onHoverReply: (() -> Void)?
    var onHoverEdit: (() -> Void)?
    var onHoverForward: (() -> Void)?
    var onHoverThread: (() -> Void)?
    var onHoverReact: ((NSView) -> Void)?
    var onInternalLink: ((URL) -> Void)?
    /// How much of the header line is the author's name, which opens their profile like the picture does.
    var authorNameWidth: CGFloat = 0
    /// Reused between rows; only as many as the busiest message needed are ever created.
    private var embedTexts: [NSTextView] = []
    private var mediaViews: [MediaView] = []
    private var fileViews: [FileAttachmentCardView] = []
    private var audioViews: [AudioAttachmentView] = []
    private var pollView: PollCardView?
    private var inviteView: InviteCardView?
    private var reactionViews: [ReactionPillView] = []
    private var current = MessageLayout()
    private var hasGroupedTime = false

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        headerField.lineBreakMode = .byTruncatingTail
        gutterTimeField.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
        gutterTimeField.textColor = .tertiaryLabelColor
        gutterTimeField.alignment = .right
        gutterTimeField.isHidden = true
        setUpText(bodyView)
        avatarView.cornerRadius = MessageLayoutBuilder.avatarSize / 2
        addSubview(avatarView)
        addSubview(gutterTimeField)
        addSubview(headerField)
        addSubview(bodyView)
        setupHoverBar()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func setupHoverBar() {
        hoverBar.material = .popover
        hoverBar.blendingMode = .withinWindow
        hoverBar.state = .active
        hoverBar.wantsLayer = true
        hoverBar.layer?.cornerRadius = 7
        hoverBar.layer?.borderWidth = 1
        hoverBar.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        hoverBar.isHidden = true

        hoverReactBtn.onClick = { [weak self] btn in self?.onHoverReact?(btn) }
        hoverReplyBtn.onClick = { [weak self] _ in self?.onHoverReply?() }
        hoverEditBtn.onClick = { [weak self] _ in self?.onHoverEdit?() }
        hoverForwardBtn.onClick = { [weak self] _ in self?.onHoverForward?() }
        hoverThreadBtn.onClick = { [weak self] _ in self?.onHoverThread?() }
        hoverMoreBtn.onClick = { [weak self] btn in
            guard let self, let items = self.contextItems?(), !items.isEmpty else { return }
            let menu = NSMenu()
            items.forEach { menu.addItem($0) }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: btn.bounds.height + 2), in: btn)
        }

        let stack = NSStackView(views: [hoverReactBtn, hoverReplyBtn, hoverEditBtn, hoverForwardBtn, hoverThreadBtn, hoverMoreBtn])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 2, left: 4, bottom: 2, right: 4)
        stack.translatesAutoresizingMaskIntoConstraints = false
        hoverBar.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: hoverBar.topAnchor),
            stack.bottomAnchor.constraint(equalTo: hoverBar.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: hoverBar.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: hoverBar.trailingAnchor),
        ])
        for btn in [hoverReactBtn, hoverReplyBtn, hoverEditBtn, hoverForwardBtn, hoverThreadBtn, hoverMoreBtn] {
            btn.widthAnchor.constraint(equalToConstant: 22).isActive = true
            btn.heightAnchor.constraint(equalToConstant: 22).isActive = true
        }
        addSubview(hoverBar)
    }

    private func setUpText(_ view: NSTextView) {
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = false
        view.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        view.delegate = self
    }

    func configure(_ layout: MessageLayout, header: NSAttributedString?, session: DiscordSession,
                   groupedTime: String?, canEdit: Bool, canReply: Bool, canForward: Bool, canThread: Bool) {
        current = layout
        headerField.isHidden = header == nil
        if let header { headerField.attributedStringValue = header }
        avatarView.isHidden = layout.avatar == nil
        if let avatar = layout.avatar {
            avatarView.frame = avatar.frame
            avatarView.setImage(avatar.url, pointSize: avatar.frame.size)
        }
        hasGroupedTime = groupedTime != nil && !layout.isSystem
        gutterTimeField.stringValue = groupedTime ?? ""
        gutterTimeField.isHidden = true

        hoverReplyBtn.isHidden = !canReply || layout.isSystem
        hoverEditBtn.isHidden = !canEdit || layout.isSystem
        hoverForwardBtn.isHidden = !canForward || layout.isSystem
        hoverThreadBtn.isHidden = !canThread || layout.isSystem
        hoverReactBtn.isHidden = layout.isSystem

        bodyView.textStorage?.setAttributedString(layout.body.text)
        bodyView.isHidden = layout.body.text.length == 0

        while embedTexts.count < layout.texts.count {
            let view = NSTextView()
            setUpText(view)
            addSubview(view)
            embedTexts.append(view)
        }
        for (i, view) in embedTexts.enumerated() {
            view.isHidden = i >= layout.texts.count
            if i < layout.texts.count { view.textStorage?.setAttributedString(layout.texts[i].text) }
        }

        while mediaViews.count < layout.media.count {
            let view = MediaView()
            addSubview(view)
            mediaViews.append(view)
        }
        for (i, view) in mediaViews.enumerated() {
            if i < layout.media.count {
                view.isHidden = false
                view.frame = layout.media[i].frame
                view.filmResolver = filmResolver
                view.reelResolver = reelResolver
                view.configure(layout.media[i])
            } else {
                view.cancel()
                view.isHidden = true
            }
        }

        while fileViews.count < layout.files.count {
            let card = FileAttachmentCardView()
            addSubview(card)
            fileViews.append(card)
        }
        for (i, card) in fileViews.enumerated() {
            if i < layout.files.count {
                card.isHidden = false
                card.frame = layout.files[i].frame
                card.configure(layout.files[i].attachment)
            } else {
                card.isHidden = true
            }
        }

        while audioViews.count < layout.audio.count {
            let card = AudioAttachmentView()
            addSubview(card)
            audioViews.append(card)
        }
        for (i, card) in audioViews.enumerated() {
            if i < layout.audio.count {
                card.isHidden = false
                card.frame = layout.audio[i].frame
                card.configure(layout.audio[i].attachment)
            } else {
                card.stopPlayback()
                card.isHidden = true
            }
        }

        if let pollCard = layout.poll {
            let v = pollView ?? {
                let p = PollCardView()
                addSubview(p)
                pollView = p
                return p
            }()
            v.isHidden = false
            v.frame = pollCard.frame
            v.configure(pollCard.poll)
            v.onVoteAnswer = { [weak self] answerID, voted in
                self?.onVotePoll?(answerID, voted)
            }
        } else {
            pollView?.isHidden = true
        }

        if let inviteCard = layout.invite {
            let v = inviteView ?? {
                let iv = InviteCardView()
                addSubview(iv)
                inviteView = iv
                return iv
            }()
            v.isHidden = false
            v.frame = inviteCard.frame
            v.configure(code: inviteCard.code, session: session)
        } else {
            inviteView?.isHidden = true
        }

        while reactionViews.count < layout.reactions.count {
            let pill = ReactionPillView()
            addSubview(pill)
            reactionViews.append(pill)
        }
        for (i, pill) in reactionViews.enumerated() {
            if i < layout.reactions.count {
                let item = layout.reactions[i]
                pill.isHidden = false
                pill.frame = item.frame
                pill.configure(item.reaction)
                pill.onClick = { [weak self] in self?.onToggleReaction?(item.reaction.emoji) }
                pill.onInspect = { [weak self, weak pill] in
                    guard let pill else { return }
                    self?.onShowReactionUsers?(item.reaction.emoji, pill)
                }
            } else {
                pill.isHidden = true
                pill.onClick = nil
                pill.onInspect = nil
            }
        }
        // Keep hover bar above all subviews.
        hoverBar.removeFromSuperview()
        addSubview(hoverBar)
        refreshHoverUI()
        needsLayout = true
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    func cancelMedia() {
        mediaViews.forEach { $0.cancel() }
        audioViews.forEach { $0.stopPlayback() }
        avatarView.cancel()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    private func refreshHoverUI() {
        hoverBar.isHidden = !isHovered || current.isSystem
        gutterTimeField.isHidden = !(isHovered && hasGroupedTime)
        needsDisplay = true
    }

    // MARK: Author clicks

    /// Where a profile card opened for the author points: their picture, or the start of a grouped message.
    var authorAnchor: NSRect {
        current.avatar?.frame ?? NSRect(x: 0, y: 0, width: MessageLayoutBuilder.avatarColumn, height: min(bounds.height, 24))
    }

    private var nameRect: NSRect? {
        guard let header = current.header, authorNameWidth > 0, !headerField.isHidden else { return nil }
        return NSRect(x: header.minX, y: header.minY, width: min(authorNameWidth, header.width), height: header.height)
    }

    private func authorRect(at point: NSPoint) -> NSRect? {
        if let avatar = current.avatar?.frame, !avatarView.isHidden, avatar.contains(point) { return avatar }
        if let name = nameRect, name.contains(point) { return name }
        return nil
    }

    /// The picture and name take clicks themselves, rather than the image view and label under them.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        if onAuthorClicked != nil, authorRect(at: local) != nil { return self }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let rect = authorRect(at: point) {
            onAuthorClicked?(rect)
        } else {
            super.mouseDown(with: event)
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if let avatar = current.avatar?.frame, !avatarView.isHidden { addCursorRect(avatar, cursor: .pointingHand) }
        if let name = nameRect { addCursorRect(name, cursor: .pointingHand) }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelMedia()
        isHovered = false
        onAuthorClicked = nil
        filmResolver = nil
        reelResolver = nil
        contextItems = nil
        onToggleReaction = nil
        onShowReactionUsers = nil
        onVotePoll = nil
        onHoverReply = nil
        onHoverEdit = nil
        onHoverForward = nil
        onHoverThread = nil
        onHoverReact = nil
        onInternalLink = nil
    }

    /// Right-click anywhere on the message.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let items = contextItems?(), !items.isEmpty else { return super.menu(for: event) }
        let menu = NSMenu()
        items.forEach { menu.addItem($0) }
        return menu
    }

    /// Right-click on the text: the usual text items (Copy, Look Up, Services), then the message's own.
    func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
        guard let items = contextItems?(), !items.isEmpty else { return menu }
        menu.addItem(.separator())
        items.forEach { menu.addItem($0) }
        return menu
    }

    /// Intercepts internal Duhcord links (spoilers, mentions, reply jump, code copy); all external URLs go to LinkOpener.
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)) else { return true }
        if let scheme = url.scheme, scheme.hasPrefix("duhcord-") {
            onInternalLink?(url)
            return true
        }
        var range = NSRange()
        let storage = textView.textStorage
        _ = storage?.attribute(.link, at: charIndex, effectiveRange: &range)
        let shown = storage.map { ($0.string as NSString).substring(with: range) }
        LinkOpener.open(url, shownText: shown, from: window)
        return true
    }

    override func layout() {
        super.layout()
        if let header = current.header { headerField.frame = header }
        if let avatar = current.avatar { avatarView.frame = avatar.frame }
        bodyView.frame = current.body.frame
        gutterTimeField.frame = NSRect(x: 4, y: current.body.frame.minY + 3, width: Theme.Spacing.edge + MessageLayoutBuilder.avatarColumn - 12, height: 14)
        for (i, text) in current.texts.enumerated() where i < embedTexts.count {
            embedTexts[i].frame = text.frame
        }
        for (i, media) in current.media.enumerated() where i < mediaViews.count {
            mediaViews[i].frame = media.frame
        }
        for (i, file) in current.files.enumerated() where i < fileViews.count {
            fileViews[i].frame = file.frame
        }
        for (i, audio) in current.audio.enumerated() where i < audioViews.count {
            audioViews[i].frame = audio.frame
        }
        if let poll = current.poll { pollView?.frame = poll.frame }
        if let invite = current.invite { inviteView?.frame = invite.frame }
        for (i, pill) in current.reactions.enumerated() where i < reactionViews.count {
            reactionViews[i].frame = pill.frame
        }
        let barSize = hoverBar.fittingSize
        let barHeight = max(24, barSize.height)
        let barY = bounds.height <= barHeight + 4 ? max(0, floor((bounds.height - barHeight) / 2)) : 2
        hoverBar.frame = NSRect(x: max(8, bounds.width - barSize.width - 16), y: barY, width: barSize.width, height: barHeight)
    }

    /// Hover tint + embed cards drawn with dynamic colours.
    override func draw(_ dirtyRect: NSRect) {
        if isHovered && !current.isSystem {
            NSColor.labelColor.withAlphaComponent(0.035).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 0), xRadius: 6, yRadius: 6).fill()
        }
        for box in current.boxes {
            NSColor.labelColor.withAlphaComponent(0.05).setFill()
            NSBezierPath(roundedRect: box.frame, xRadius: 4, yRadius: 4).fill()
            (box.color ?? NSColor.separatorColor).setFill()
            NSBezierPath(roundedRect: NSRect(x: box.frame.minX, y: box.frame.minY, width: 4, height: box.frame.height),
                         xRadius: 2, yRadius: 2).fill()
        }
    }
}

/// Interactive rounded reaction pill (`M-03`): click to toggle, right-click to see who reacted.
@MainActor
private final class ReactionPillView: NSView {
    var onClick: (() -> Void)?
    var onInspect: (() -> Void)?

    private let label = NSTextField(labelWithString: "")
    private var reactedByMe = false
    private var hovered = false { didSet { refreshColors() } }
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        label.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(_ reaction: Reaction) {
        reactedByMe = reaction.me
        label.stringValue = "\(reaction.emoji.displayLabel) \(reaction.count)"
        toolTip = "\(reaction.emoji.displayLabel) · \(reaction.count) reaction\(reaction.count == 1 ? "" : "s") (right-click to see who reacted)"
        setAccessibilityLabel("\(reaction.emoji.displayLabel), \(reaction.count)")
        refreshColors()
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
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onClick?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onInspect?()
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if reactedByMe {
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(hovered ? 0.28 : 0.18).cgColor
                layer?.borderWidth = 1
                layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.65).cgColor
                label.textColor = .controlAccentColor
            } else {
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(hovered ? 0.12 : 0.06).cgColor
                layer?.borderWidth = 1
                layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.4).cgColor
                label.textColor = .labelColor
            }
        }
    }
}

/// Compact popover listing users who reacted with a specific emoji (`M-03`).
@MainActor
private final class ReactionUsersPopoverController: NSViewController {
    private let session: DiscordSession
    private let message: Message
    private let emoji: ReactionEmoji
    private let stack = NSStackView()

    init(session: DiscordSession, message: Message, emoji: ReactionEmoji) {
        self.session = session
        self.message = message
        self.emoji = emoji
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let header = NSTextField(labelWithString: "\(emoji.displayLabel) Reactions")
        header.font = Theme.boldFont
        let loading = NSTextField(labelWithString: "Loading…")
        loading.font = Theme.smallFont
        loading.textColor = .secondaryLabelColor
        stack.addArrangedSubview(header)
        stack.addArrangedSubview(loading)

        let root = NSView()
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            root.widthAnchor.constraint(greaterThanOrEqualToConstant: 210),
        ])
        view = root
        preferredContentSize = root.fittingSize

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let users = try await self.session.rest.reactionUsers(self.emoji, on: self.message.id, in: self.message.channelId)
                self.render(users: users)
            } catch {
                self.renderError(error.localizedDescription)
            }
        }
    }

    private func render(users: [User]) {
        stack.arrangedSubviews.dropFirst().forEach { $0.removeFromSuperview() }
        if users.isEmpty {
            let empty = NSTextField(labelWithString: "No reactions yet.")
            empty.font = Theme.smallFont
            empty.textColor = .secondaryLabelColor
            stack.addArrangedSubview(empty)
        } else {
            let gid = session.store.channel(message.channelId)?.guildId
            for user in users.prefix(25) {
                let name = gid.flatMap { session.store.memberName(user.id, in: $0) } ?? user.displayName
                let lbl = NSTextField(labelWithString: "\(name) (@\(user.username))")
                lbl.font = Theme.smallFont
                lbl.lineBreakMode = .byTruncatingTail
                stack.addArrangedSubview(lbl)
            }
        }
        view.layoutSubtreeIfNeeded()
        preferredContentSize = view.fittingSize
    }

    private func renderError(_ msg: String) {
        stack.arrangedSubviews.dropFirst().forEach { $0.removeFromSuperview() }
        let err = NSTextField(wrappingLabelWithString: msg)
        err.font = Theme.smallFont
        err.textColor = .systemRed
        stack.addArrangedSubview(err)
        view.layoutSubtreeIfNeeded()
        preferredContentSize = view.fittingSize
    }
}
