import AppKit
import DuhcordCore

/// Built-in curated Unicode emoji catalog for `:shortcode:` autocomplete and the native Emoji Picker (`M-05`, `M-06`).
enum UnicodeEmojiCatalog {
    struct Entry: Sendable {
        let emoji: String
        let shortcode: String
        let category: Category
    }

    enum Category: Int, CaseIterable, Sendable {
        case smileys = 0
        case gestures
        case hearts
        case nature
        case objects

        var title: String {
            switch self {
            case .smileys: return "Smileys"
            case .gestures: return "People"
            case .hearts: return "Symbols"
            case .nature: return "Nature"
            case .objects: return "Objects"
            }
        }
    }

    static let all: [Entry] = [
        // Smileys
        .init(emoji: "😀", shortcode: "grinning", category: .smileys),
        .init(emoji: "😂", shortcode: "joy", category: .smileys),
        .init(emoji: "🤣", shortcode: "rofl", category: .smileys),
        .init(emoji: "😊", shortcode: "blush", category: .smileys),
        .init(emoji: "😍", shortcode: "heart_eyes", category: .smileys),
        .init(emoji: "🥰", shortcode: "smiling_face_with_3_hearts", category: .smileys),
        .init(emoji: "😎", shortcode: "sunglasses", category: .smileys),
        .init(emoji: "🤔", shortcode: "thinking", category: .smileys),
        .init(emoji: "🤨", shortcode: "raised_eyebrow", category: .smileys),
        .init(emoji: "😐", shortcode: "neutral_face", category: .smileys),
        .init(emoji: "🙄", shortcode: "rolling_eyes", category: .smileys),
        .init(emoji: "😏", shortcode: "smirk", category: .smileys),
        .init(emoji: "😮", shortcode: "open_mouth", category: .smileys),
        .init(emoji: "😱", shortcode: "scream", category: .smileys),
        .init(emoji: "😳", shortcode: "flushed", category: .smileys),
        .init(emoji: "🥺", shortcode: "pleading_face", category: .smileys),
        .init(emoji: "😢", shortcode: "cry", category: .smileys),
        .init(emoji: "😭", shortcode: "sob", category: .smileys),
        .init(emoji: "😤", shortcode: "triumph", category: .smileys),
        .init(emoji: "😡", shortcode: "rage", category: .smileys),
        .init(emoji: "🤯", shortcode: "exploding_head", category: .smileys),
        .init(emoji: "🥳", shortcode: "partying_face", category: .smileys),
        .init(emoji: "😴", shortcode: "sleeping", category: .smileys),
        .init(emoji: "🫡", shortcode: "saluting_face", category: .smileys),
        .init(emoji: "💀", shortcode: "skull", category: .smileys),
        .init(emoji: "🤡", shortcode: "clown", category: .smileys),
        .init(emoji: "👻", shortcode: "ghost", category: .smileys),
        .init(emoji: "🤖", shortcode: "robot", category: .smileys),

        // Gestures & People
        .init(emoji: "👍", shortcode: "thumbsup", category: .gestures),
        .init(emoji: "👎", shortcode: "thumbsdown", category: .gestures),
        .init(emoji: "👏", shortcode: "clap", category: .gestures),
        .init(emoji: "🙌", shortcode: "raised_hands", category: .gestures),
        .init(emoji: "🙏", shortcode: "pray", category: .gestures),
        .init(emoji: "🤝", shortcode: "handshake", category: .gestures),
        .init(emoji: "👋", shortcode: "wave", category: .gestures),
        .init(emoji: "✌️", shortcode: "v", category: .gestures),
        .init(emoji: "🤞", shortcode: "crossed_fingers", category: .gestures),
        .init(emoji: "👌", shortcode: "ok_hand", category: .gestures),
        .init(emoji: "🤙", shortcode: "call_me", category: .gestures),
        .init(emoji: "💪", shortcode: "muscle", category: .gestures),
        .init(emoji: "👀", shortcode: "eyes", category: .gestures),
        .init(emoji: "🧠", shortcode: "brain", category: .gestures),
        .init(emoji: "🫶", shortcode: "heart_hands", category: .gestures),
        .init(emoji: "🤷", shortcode: "shrug", category: .gestures),
        .init(emoji: "🤦", shortcode: "facepalm", category: .gestures),

        // Hearts & Symbols
        .init(emoji: "❤️", shortcode: "heart", category: .hearts),
        .init(emoji: "🧡", shortcode: "orange_heart", category: .hearts),
        .init(emoji: "💛", shortcode: "yellow_heart", category: .hearts),
        .init(emoji: "💚", shortcode: "green_heart", category: .hearts),
        .init(emoji: "💙", shortcode: "blue_heart", category: .hearts),
        .init(emoji: "💜", shortcode: "purple_heart", category: .hearts),
        .init(emoji: "🖤", shortcode: "black_heart", category: .hearts),
        .init(emoji: "💔", shortcode: "broken_heart", category: .hearts),
        .init(emoji: "💯", shortcode: "100", category: .hearts),
        .init(emoji: "✅", shortcode: "white_check_mark", category: .hearts),
        .init(emoji: "❌", shortcode: "x", category: .hearts),
        .init(emoji: "⚠️", shortcode: "warning", category: .hearts),
        .init(emoji: "❓", shortcode: "question", category: .hearts),
        .init(emoji: "❗", shortcode: "exclamation", category: .hearts),
        .init(emoji: "⭐", shortcode: "star", category: .hearts),
        .init(emoji: "✨", shortcode: "sparkles", category: .hearts),
        .init(emoji: "🔥", shortcode: "fire", category: .hearts),
        .init(emoji: "⚡", shortcode: "zap", category: .hearts),
        .init(emoji: "💥", shortcode: "boom", category: .hearts),
        .init(emoji: "🎉", shortcode: "tada", category: .hearts),
        .init(emoji: "🚀", shortcode: "rocket", category: .hearts),
        .init(emoji: "🏆", shortcode: "trophy", category: .hearts),
        .init(emoji: "🔒", shortcode: "lock", category: .hearts),
        .init(emoji: "🔑", shortcode: "key", category: .hearts),

        // Nature & Food
        .init(emoji: "🐱", shortcode: "cat", category: .nature),
        .init(emoji: "🐶", shortcode: "dog", category: .nature),
        .init(emoji: "🦊", shortcode: "fox", category: .nature),
        .init(emoji: "🐸", shortcode: "frog", category: .nature),
        .init(emoji: "🐧", shortcode: "penguin", category: .nature),
        .init(emoji: "🦋", shortcode: "butterfly", category: .nature),
        .init(emoji: "🌈", shortcode: "rainbow", category: .nature),
        .init(emoji: "☀️", shortcode: "sunny", category: .nature),
        .init(emoji: "🌙", shortcode: "crescent_moon", category: .nature),
        .init(emoji: "☕", shortcode: "coffee", category: .nature),
        .init(emoji: "🍕", shortcode: "pizza", category: .nature),
        .init(emoji: "🍔", shortcode: "hamburger", category: .nature),
        .init(emoji: "🍣", shortcode: "sushi", category: .nature),
        .init(emoji: "🍰", shortcode: "cake", category: .nature),
        .init(emoji: "🍺", shortcode: "beer", category: .nature),

        // Objects & Tech
        .init(emoji: "💻", shortcode: "laptop", category: .objects),
        .init(emoji: "📱", shortcode: "iphone", category: .objects),
        .init(emoji: "🎮", shortcode: "video_game", category: .objects),
        .init(emoji: "🎧", shortcode: "headphones", category: .objects),
        .init(emoji: "🎵", shortcode: "musical_note", category: .objects),
        .init(emoji: "📸", shortcode: "camera", category: .objects),
        .init(emoji: "🎬", shortcode: "clapper", category: .objects),
        .init(emoji: "📌", shortcode: "pushpin", category: .objects),
        .init(emoji: "📎", shortcode: "paperclip", category: .objects),
        .init(emoji: "🛠️", shortcode: "tools", category: .objects),
        .init(emoji: "🧪", shortcode: "test_tube", category: .objects),
        .init(emoji: "📦", shortcode: "package", category: .objects),
        .init(emoji: "🎁", shortcode: "gift", category: .objects),
        .init(emoji: "💡", shortcode: "bulb", category: .objects),
        .init(emoji: "🔔", shortcode: "bell", category: .objects),
        .init(emoji: "🛑", shortcode: "stop_sign", category: .objects),
    ]
}

// MARK: - Composer Autocomplete (`M-05`)

/// Floating translucent autocomplete panel anchored above the message composer for `@` mentions,
/// `#` channels, and `:` custom/Unicode emojis.
@MainActor
final class ComposerAutocompleteController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    struct Suggestion {
        enum Leading {
            case avatar(URL?)
            case symbol(String, NSColor)
            case emojiImage(URL?)
            case unicode(String)
        }

        let title: String
        let subtitle: String
        let insertion: String
        let leading: Leading
    }

    var onAccept: ((_ range: NSRange, _ insertion: String) -> Void)?

    private let panel: NSPanel
    private let table = NSTableView()
    private var suggestions: [Suggestion] = []
    private var activeRange: NSRange = NSRange(location: NSNotFound, length: 0)
    nonisolated(unsafe) private var resignObserver: NSObjectProtocol?

    deinit {
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    }

    var isVisible: Bool { panel.isVisible && !suggestions.isEmpty }

    private static let rowHeight: CGFloat = 30
    private static let maxVisibleRows = 7

    override init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating

        let bg = NSVisualEffectView()
        bg.material = .popover
        bg.state = .active
        bg.blendingMode = .behindWindow
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 10
        bg.layer?.masksToBounds = true
        bg.layer?.borderWidth = 1
        bg.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        panel.contentView = bg

        table.addTableColumn(NSTableColumn(identifier: .init("ac")))
        table.fitColumnToWidth()
        table.headerView = nil
        table.style = .sourceList
        table.rowHeight = Self.rowHeight
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)

        let scroll = VerticalScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: bg.topAnchor, constant: 4),
            scroll.bottomAnchor.constraint(equalTo: bg.bottomAnchor, constant: -4),
            scroll.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 4),
            scroll.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -4),
        ])
    }

    func dismiss() {
        suggestions = []
        activeRange = NSRange(location: NSNotFound, length: 0)
        if let parent = panel.parent { parent.removeChildWindow(panel) }
        panel.orderOut(nil)
    }

    /// Inspects the composer's text & caret position and updates/positions the floating autocomplete popup.
    func update(textView: NSTextView, anchorView: NSView, channelID: Snowflake?, store: Store) {
        guard let channelID, let window = anchorView.window else {
            dismiss()
            return
        }
        let caret = textView.selectedRange()
        guard caret.length == 0 else {
            dismiss()
            return
        }
        let full = textView.string as NSString
        guard caret.location <= full.length else {
            dismiss()
            return
        }
        let prefix = full.substring(to: caret.location)
        guard let match = detectTrigger(in: prefix) else {
            dismiss()
            return
        }

        let guildID = store.channel(channelID)?.guildId
        let items = buildSuggestions(trigger: match.trigger, query: match.query, channelID: channelID,
                                     guildID: guildID, store: store)
        guard !items.isEmpty else {
            dismiss()
            return
        }

        activeRange = match.range
        suggestions = items
        table.reloadData()
        table.selectRowIndexes([0], byExtendingSelection: false)

        let visibleRows = min(items.count, Self.maxVisibleRows)
        let height = CGFloat(visibleRows) * Self.rowHeight + 10
        let width = min(max(300, anchorView.bounds.width * 0.72), 420)
        let rectInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let rectOnScreen = window.convertToScreen(rectInWindow)
        var x = rectOnScreen.minX
        var y = rectOnScreen.maxY + 6
        if let vis = (window.screen ?? NSScreen.main)?.visibleFrame {
            x = min(max(vis.minX + 6, x), vis.maxX - width - 6)
            if y + height > vis.maxY - 6 {
                y = max(vis.minY + 6, rectOnScreen.minY - height - 6)
            }
        }
        let frame = NSRect(x: x, y: y, width: width, height: height)
        panel.setFrame(frame, display: true)
        if panel.parent !== window {
            panel.parent?.removeChildWindow(panel)
            window.addChildWindow(panel, ordered: .above)
            if let obs = resignObserver { NotificationCenter.default.removeObserver(obs) }
            resignObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.dismiss() }
            }
        }
        panel.orderFront(nil)
    }

    /// Handles Up/Down/Tab/Return/Escape while visible. Returns true if consumed.
    func handleCommand(_ selector: Selector) -> Bool {
        guard isVisible else { return false }
        switch selector {
        case #selector(NSResponder.moveUp(_:)):
            moveSelection(-1)
            return true
        case #selector(NSResponder.moveDown(_:)):
            moveSelection(1)
            return true
        case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertNewline(_:)):
            acceptSelected()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            dismiss()
            return true
        default:
            return false
        }
    }

    private func moveSelection(_ delta: Int) {
        guard !suggestions.isEmpty else { return }
        let current = table.selectedRow
        let next = (current + delta + suggestions.count) % suggestions.count
        table.selectRowIndexes([next], byExtendingSelection: false)
        table.scrollRowToVisible(next)
    }

    private func acceptSelected() {
        let row = table.selectedRow >= 0 ? table.selectedRow : 0
        guard row >= 0, row < suggestions.count, activeRange.location != NSNotFound else {
            dismiss()
            return
        }
        let insertion = suggestions[row].insertion
        let range = activeRange
        dismiss()
        onAccept?(range, insertion)
    }

    @objc private func rowClicked() {
        let row = table.clickedRow
        guard row >= 0, row < suggestions.count else { return }
        table.selectRowIndexes([row], byExtendingSelection: false)
        acceptSelected()
    }

    private struct TriggerMatch {
        let trigger: Character
        let query: String
        let range: NSRange
    }

    private func detectTrigger(in prefix: String) -> TriggerMatch? {
        // Walk backwards by Swift Characters so multi-unit emoji / surrogate pairs never fail trigger detection.
        var idx = prefix.endIndex
        while idx > prefix.startIndex {
            idx = prefix.index(before: idx)
            let ch = prefix[idx]
            if ch.isWhitespace || ch.isNewline { return nil }
            if ch == "@" || ch == "#" || ch == ":" {
                if idx > prefix.startIndex {
                    let prev = prefix[prefix.index(before: idx)]
                    if !prev.isWhitespace && !prev.isNewline && prev != "(" && prev != "[" {
                        return nil
                    }
                }
                let after = prefix.index(after: idx)
                let query = String(prefix[after...])
                if ch == ":" && query.count < 2 { return nil }
                let nsRange = NSRange(idx..<prefix.endIndex, in: prefix)
                return TriggerMatch(trigger: ch, query: query.lowercased(), range: nsRange)
            }
        }
        return nil
    }

    private func buildSuggestions(trigger: Character, query: String, channelID: Snowflake,
                                  guildID: Snowflake?, store: Store) -> [Suggestion] {
        switch trigger {
        case "@":
            var out: [Suggestion] = []
            var seenUsers = Set<Snowflake>()

            if let guildID {
                let members = store.cachedMembers(in: guildID)
                for m in members {
                    guard let user = m.user, seenUsers.insert(user.id).inserted else { continue }
                    let shownName = m.displayName ?? user.displayName
                    let hay = "\(shownName) \(user.username)".lowercased()
                    if !query.isEmpty && !hay.contains(query) { continue }
                    out.append(Suggestion(
                        title: shownName,
                        subtitle: "@\(user.username)",
                        insertion: "<@\(user.id)> ",
                        leading: .avatar(MediaRequest.avatarURL(for: user, pixels: 40))
                    ))
                }
                if let guild = store.guilds[guildID] {
                    if query.isEmpty || "everyone".contains(query) {
                        out.append(Suggestion(
                            title: "@everyone", subtitle: "Notify everyone in this channel",
                            insertion: "@everyone ", leading: .symbol("bell.badge", .systemOrange)
                        ))
                    }
                    if query.isEmpty || "here".contains(query) {
                        out.append(Suggestion(
                            title: "@here", subtitle: "Notify online members",
                            insertion: "@here ", leading: .symbol("bell", .systemOrange)
                        ))
                    }
                    for role in guild.roles where role.id != guild.id {
                        if !query.isEmpty && !role.name.lowercased().contains(query) { continue }
                        let color = role.color == 0 ? NSColor.secondaryLabelColor : Theme.legibleDiscordColor(role.color)
                        out.append(Suggestion(
                            title: "@\(role.name)", subtitle: "Role",
                            insertion: "<@&\(role.id)> ", leading: .symbol("at.circle.fill", color)
                        ))
                    }
                }
            } else if let ch = store.channel(channelID) {
                var people = ch.recipients ?? []
                if let me = store.me { people.append(me) }
                for user in people where seenUsers.insert(user.id).inserted {
                    let hay = "\(user.displayName) \(user.username)".lowercased()
                    if !query.isEmpty && !hay.contains(query) { continue }
                    out.append(Suggestion(
                        title: user.displayName, subtitle: "@\(user.username)",
                        insertion: "<@\(user.id)> ", leading: .avatar(MediaRequest.avatarURL(for: user, pixels: 40))
                    ))
                }
            }
            return Array(out.prefix(20))

        case "#":
            guard let guildID else { return [] }
            var out: [Suggestion] = []
            for item in store.channelList(guildID: guildID) {
                let ch: Channel
                let sym: String
                switch item {
                case .channel(let c):
                    ch = c
                    sym = c.kind == .announcement ? "megaphone" : "number"
                case .voiceChannel(let c):
                    ch = c
                    sym = "speaker.wave.2"
                case .category:
                    continue
                }
                if !query.isEmpty && !ch.displayName.lowercased().contains(query) { continue }
                out.append(Suggestion(
                    title: ch.displayName,
                    subtitle: ch.topic?.split(separator: "\n").first.map(String.init) ?? "",
                    insertion: "<#\(ch.id)> ",
                    leading: .symbol(sym, .secondaryLabelColor)
                ))
            }
            return Array(out.prefix(20))

        case ":":
            var out: [Suggestion] = []
            for group in store.customEmojis(preferring: guildID) {
                for emoji in group.emojis {
                    let name = emoji.name
                    guard !name.isEmpty, name.lowercased().contains(query) else { continue }
                    out.append(Suggestion(
                        title: ":\(name):",
                        subtitle: group.guildName,
                        insertion: emoji.markup + " ",
                        leading: .emojiImage(MediaRequest.emojiURL(id: emoji.id, animated: false, pixels: 40))
                    ))
                }
            }
            for u in UnicodeEmojiCatalog.all where u.shortcode.contains(query) {
                out.append(Suggestion(
                    title: ":\(u.shortcode):",
                    subtitle: "Emoji",
                    insertion: u.emoji + " ",
                    leading: .unicode(u.emoji)
                ))
            }
            return Array(out.prefix(25))

        default:
            return []
        }
    }

    // MARK: - NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int { suggestions.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: AutocompleteCell.identifier, owner: nil) as? AutocompleteCell
            ?? AutocompleteCell()
        cell.configure(suggestions[row])
        return cell
    }
}

@MainActor
private final class AutocompleteCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("AutocompleteCell")

    private let avatar = RemoteImageView()
    private let symbolView = NSImageView()
    private let unicodeLabel = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        avatar.cornerRadius = 10
        symbolView.symbolConfiguration = .init(pointSize: 13, weight: .medium)
        unicodeLabel.font = NSFont.systemFont(ofSize: 16)
        unicodeLabel.alignment = .center
        titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.font = Theme.captionFont
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        [avatar, symbolView, unicodeLabel, titleLabel, subtitleLabel].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            addSubview($0)
        }
        NSLayoutConstraint.activate([
            avatar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            avatar.centerYAnchor.constraint(equalTo: centerYAnchor),
            avatar.widthAnchor.constraint(equalToConstant: 20),
            avatar.heightAnchor.constraint(equalToConstant: 20),

            symbolView.centerXAnchor.constraint(equalTo: avatar.centerXAnchor),
            symbolView.centerYAnchor.constraint(equalTo: avatar.centerYAnchor),
            unicodeLabel.centerXAnchor.constraint(equalTo: avatar.centerXAnchor),
            unicodeLabel.centerYAnchor.constraint(equalTo: avatar.centerYAnchor),

            titleLabel.leadingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: 8),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 8),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            subtitleLabel.firstBaselineAnchor.constraint(equalTo: titleLabel.firstBaselineAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(_ item: ComposerAutocompleteController.Suggestion) {
        titleLabel.stringValue = item.title
        subtitleLabel.stringValue = item.subtitle
        avatar.isHidden = true
        symbolView.isHidden = true
        unicodeLabel.isHidden = true
        avatar.cancel()

        switch item.leading {
        case .avatar(let url):
            avatar.cornerRadius = 10
            avatar.isHidden = false
            avatar.setImage(url, pointSize: NSSize(width: 20, height: 20))
        case .emojiImage(let url):
            avatar.cornerRadius = 3
            avatar.isHidden = false
            avatar.setImage(url, pointSize: NSSize(width: 20, height: 20))
        case .symbol(let name, let color):
            symbolView.isHidden = false
            symbolView.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
            symbolView.contentTintColor = color
        case .unicode(let str):
            unicodeLabel.isHidden = false
            unicodeLabel.stringValue = str
        }
    }
}

// MARK: - Native Custom & Unicode Emoji Picker Popover (`M-06`)

@MainActor
final class EmojiPickerPopoverController: NSViewController, NSSearchFieldDelegate {
    enum Selection {
        case custom(GuildEmoji)
        case unicode(String)

        var composerText: String {
            switch self {
            case .custom(let e): return e.markup
            case .unicode(let u): return u
            }
        }

        var reactionEmoji: ReactionEmoji {
            switch self {
            case .custom(let e): return ReactionEmoji(id: e.id, name: e.name, animated: e.animated)
            case .unicode(let u): return ReactionEmoji(name: u)
            }
        }
    }

    var onSelect: ((Selection) -> Void)?

    private let store: Store
    private let preferredGuildID: Snowflake?
    private let searchField = NSSearchField()
    private let segmented = NSSegmentedControl(labels: ["Server", "Smileys", "People", "Symbols", "More"],
                                               trackingMode: .selectOne, target: nil, action: nil)
    private let scrollView = NSScrollView()
    private let gridContainer = EmojiGridContainer()
    private let emptyLabel = NSTextField(labelWithString: "")

    private var query = ""
    private var selectedTab = 0

    private static let width: CGFloat = 336
    private static let height: CGFloat = 340

    init(store: Store, preferredGuildID: Snowflake?) {
        self.store = store
        self.preferredGuildID = preferredGuildID
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: Self.width, height: Self.height))

        searchField.controlSize = .small
        searchField.placeholderString = "Search server & standard emoji"
        searchField.delegate = self

        let hasCustom = !store.customEmojis(preferring: preferredGuildID).isEmpty
        selectedTab = hasCustom ? 0 : 1
        segmented.selectedSegment = selectedTab
        segmented.controlSize = .small
        segmented.target = self
        segmented.action = #selector(tabChanged)

        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.documentView = gridContainer

        emptyLabel.font = Theme.smallFont
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        [searchField, segmented, scrollView, emptyLabel].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            searchField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            searchField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),

            segmented.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            segmented.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            segmented.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),

            scrollView.topAnchor.constraint(equalTo: segmented.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),

            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
        ])

        view = root
        preferredContentSize = NSSize(width: Self.width, height: Self.height)
        rebuild()
    }

    @objc private func tabChanged() {
        selectedTab = segmented.selectedSegment
        rebuild()
    }

    func controlTextDidChange(_ obj: Notification) {
        query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        rebuild()
    }

    private func rebuild() {
        gridContainer.subviews.forEach { $0.removeFromSuperview() }

        var items: [(Selection, String)] = []
        if !query.isEmpty {
            for group in store.customEmojis(preferring: preferredGuildID) {
                for emoji in group.emojis where emoji.name.lowercased().contains(query) {
                    items.append((.custom(emoji), ":\(emoji.name): · \(group.guildName)"))
                }
            }
            for u in UnicodeEmojiCatalog.all where u.shortcode.contains(query) || u.emoji == query {
                items.append((.unicode(u.emoji), ":\(u.shortcode):"))
            }
        } else {
            switch selectedTab {
            case 0:
                for group in store.customEmojis(preferring: preferredGuildID) {
                    for emoji in group.emojis {
                        items.append((.custom(emoji), ":\(emoji.name): · \(group.guildName)"))
                    }
                }
            case 1:
                items = UnicodeEmojiCatalog.all.filter { $0.category == .smileys }.map { (.unicode($0.emoji), ":\($0.shortcode):") }
            case 2:
                items = UnicodeEmojiCatalog.all.filter { $0.category == .gestures }.map { (.unicode($0.emoji), ":\($0.shortcode):") }
            case 3:
                items = UnicodeEmojiCatalog.all.filter { $0.category == .hearts }.map { (.unicode($0.emoji), ":\($0.shortcode):") }
            default:
                items = UnicodeEmojiCatalog.all.filter { $0.category == .nature || $0.category == .objects }
                    .map { (.unicode($0.emoji), ":\($0.shortcode):") }
            }
        }

        let cols = 8
        let tile: CGFloat = 36
        let gap: CGFloat = 4
        let inset: CGFloat = 10
        for (idx, entry) in items.prefix(160).enumerated() {
            let r = idx / cols
            let c = idx % cols
            let frame = NSRect(x: inset + CGFloat(c) * (tile + gap), y: 4 + CGFloat(r) * (tile + gap), width: tile, height: tile)
            let btn = EmojiTileButton(frame: frame, selection: entry.0, tip: entry.1) { [weak self] sel in
                self?.onSelect?(sel)
            }
            gridContainer.addSubview(btn)
        }

        let count = min(items.count, 160)
        let rows = (count + cols - 1) / cols
        let h = max(120, CGFloat(rows) * (tile + gap) + 12)
        gridContainer.frame = NSRect(x: 0, y: 0, width: Self.width, height: h)

        emptyLabel.isHidden = !items.isEmpty
        emptyLabel.stringValue = selectedTab == 0 && query.isEmpty ? "No custom server emojis available." : "No matching emojis."
    }
}

@MainActor
private final class EmojiGridContainer: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class EmojiTileButton: NSView {
    private let selection: EmojiPickerPopoverController.Selection
    private let onClick: (EmojiPickerPopoverController.Selection) -> Void
    private var hovered = false { didSet { refresh() } }
    private var tracking: NSTrackingArea?

    init(frame: NSRect, selection: EmojiPickerPopoverController.Selection, tip: String,
         onClick: @escaping (EmojiPickerPopoverController.Selection) -> Void) {
        self.selection = selection
        self.onClick = onClick
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 6
        toolTip = tip
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(tip)

        switch selection {
        case .custom(let emoji):
            let img = RemoteImageView(frame: bounds.insetBy(dx: 5, dy: 5))
            img.cornerRadius = 3
            img.setImage(MediaRequest.emojiURL(id: emoji.id, animated: false, pixels: 64),
                         pointSize: NSSize(width: 26, height: 26))
            addSubview(img)
        case .unicode(let str):
            let lbl = NSTextField(labelWithString: str)
            lbl.font = NSFont.systemFont(ofSize: 22)
            lbl.alignment = .center
            lbl.frame = NSRect(x: 0, y: 4, width: bounds.width, height: bounds.height - 6)
            addSubview(lbl)
        }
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
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onClick(selection)
        }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    private func refresh() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = hovered ? NSColor.labelColor.withAlphaComponent(0.10).cgColor : NSColor.clear.cgColor
        }
    }
}
