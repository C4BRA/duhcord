import AppKit
import DuhcordCore

/// Duhcord's design tokens and message rendering. Every view takes its spacing, type, corner radii and icon sizes
/// from here, so the app follows one set of rules instead of each view picking its own numbers.
///
/// The rules come from Apple's Human Interface Guidelines: system text styles, system colours (so dark mode,
/// accent colours and Increase Contrast just work), and the macOS spacing rhythm.
@MainActor
enum Theme {
    /// The macOS spacing rhythm.
    enum Spacing {
        /// Inside one control or between an icon and its label.
        static let tight: CGFloat = 4
        /// Between related items.
        static let related: CGFloat = 8
        /// Between groups, and the inset of sidebar and list content.
        static let group: CGFloat = 12
        /// Window and sheet margins.
        static let edge: CGFloat = 20
    }

    enum Radius {
        static let small: CGFloat = 4
        static let control: CGFloat = 6
        static let card: CGFloat = 8
        static let panel: CGFloat = 12
    }

    enum IconSize {
        /// Sidebar and list icons, and server icons in the sidebar.
        static let sidebar: CGFloat = 18
        /// Profile pictures in lists.
        static let listAvatar: CGFloat = 20
        /// Profile pictures on direct-message rows.
        static let dmAvatar: CGFloat = 28
        /// The account picture at the bottom of the channel list.
        static let accountAvatar: CGFloat = 32
    }

    // Apple's text styles. macOS has no app-level text size, so these follow the system: the same sizes and
    // weights as Mail, Messages and Notes.
    static let bodyFont = NSFont.preferredFont(forTextStyle: .body)
    static let boldFont = NSFont.preferredFont(forTextStyle: .headline)
    static let smallFont = NSFont.preferredFont(forTextStyle: .subheadline)
    static let captionFont = NSFont.preferredFont(forTextStyle: .caption1)
    static let titleFont = NSFont.preferredFont(forTextStyle: .title3)
    /// Window headings, like "Log in to Duhcord".
    static let headingFont = NSFont.preferredFont(forTextStyle: .title2).withWeight(.bold)
    /// The large search field in Jump To, as in Spotlight.
    static let searchFont = NSFont.preferredFont(forTextStyle: .title1)

    static var messageFont: NSFont {
        let size = max(10, bodyFont.pointSize + Settings.fontScale.deltaPoints)
        return NSFont.systemFont(ofSize: size)
    }
    static var messageBoldFont: NSFont {
        let size = max(10, boldFont.pointSize + Settings.fontScale.deltaPoints)
        return NSFont.boldSystemFont(ofSize: size)
    }
    static var messageSmallFont: NSFont {
        let size = max(9.5, smallFont.pointSize + Settings.fontScale.deltaPoints * 0.75)
        return NSFont.systemFont(ofSize: size)
    }
    static var monoFont: NSFont {
        let size = max(9.5, bodyFont.pointSize - 1 + Settings.fontScale.deltaPoints)
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// Sidebar and list text follows System Settings → Appearance → Sidebar icon size (or Duhcord's compact
    /// layout, which picks the small size).
    static func listFont(for size: NSTableView.RowSizeStyle, bold: Bool = false) -> NSFont {
        let pointSize: CGFloat
        switch size {
        case .small: pointSize = NSFont.smallSystemFontSize
        case .large: pointSize = 15
        default: pointSize = NSFont.systemFontSize
        }
        return bold ? .boldSystemFont(ofSize: pointSize) : .systemFont(ofSize: pointSize)
    }

    /// The row size lists use: the system's sidebar setting, or small in compact layout.
    static var listRowSize: NSTableView.RowSizeStyle { Settings.compactLayout ? .small : .default }

    /// SF Symbol name for Threads/Forum icons (falls back cleanly on macOS 13 where `bubble.left.and.text.bubble.right` is unavailable).
    static var threadsSymbol: String {
        if #available(macOS 14.0, *) {
            return "bubble.left.and.text.bubble.right"
        }
        return "bubble.left.and.bubble.right"
    }

    static let customEmojiDidLoad = Notification.Name("DuhcordCustomEmojiDidLoad")
    /// Revealed inline text spoilers keyed by `"messageID/index"`. Cleared on account switch/logout.
    static var revealedSpoilers: Set<String> = []
    private static var requestedEmojiURLs: Set<URL> = []

    static func resetRevealedSpoilers() {
        revealedSpoilers.removeAll()
    }

    static var heading1Font: NSFont {
        NSFont.systemFont(ofSize: messageFont.pointSize + 6, weight: .bold)
    }
    static var heading2Font: NSFont {
        NSFont.systemFont(ofSize: messageFont.pointSize + 3.5, weight: .bold)
    }
    static var heading3Font: NSFont {
        NSFont.systemFont(ofSize: messageFont.pointSize + 1.5, weight: .semibold)
    }
    static var subtextFont: NSFont {
        NSFont.systemFont(ofSize: max(10, messageFont.pointSize - 2), weight: .regular)
    }

    private static let shortTimeFormatter12: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    private static let shortTimeFormatter24: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale.current
        f.dateFormat = DateFormatter.dateFormat(fromTemplate: "HHmm", options: 0, locale: Locale.current) ?? "HH:mm"
        return f
    }()

    static var shortTimeFormatter: DateFormatter {
        Settings.use24HourTime ? shortTimeFormatter24 : shortTimeFormatter12
    }

    static let dayDividerFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .long
        f.timeStyle = .none
        return f
    }()

    /// Formats a Discord system message (`Message.type != 0 && != 19 && != 20 && != 21`) cleanly (`M-14`).
    static func systemText(for message: Message, displayName: String? = nil) -> NSAttributedString? {
        let author = displayName ?? message.author.displayName
        let text: String
        switch message.type ?? 0 {
        case 0, 19, 20, 21, 23:
            return nil
        case 1:
            let names = (message.mentions ?? []).map(\.displayName).joined(separator: ", ")
            text = "➕ \(author) added \(names.isEmpty ? "someone" : names) to the group."
        case 2:
            let names = (message.mentions ?? []).map(\.displayName).joined(separator: ", ")
            text = names == author || names.isEmpty
                ? "➖ \(author) left the group."
                : "➖ \(author) removed \(names) from the group."
        case 3:
            if message.call?.endedTimestamp != nil {
                text = "📞 \(author) started a call (ended)."
            } else {
                text = "📞 \(author) started a call."
            }
        case 4:
            text = "✏️ \(author) changed the channel name: \(message.content)"
        case 5:
            text = "🖼️ \(author) changed the group icon."
        case 6:
            text = "📌 \(author) pinned a message to this channel."
        case 7:
            text = "👋 \(author) joined the server."
        case 8, 9, 10, 11:
            text = "✨ \(author) just boosted the server!"
        case 12:
            text = "📣 \(author) added \(message.content) to this channel."
        case 18:
            text = "🧵 \(author) started a thread: \(message.content)"
        default:
            return nil
        }
        let out = NSMutableAttributedString(string: text, attributes: [
            .font: messageSmallFont,
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        if let date = message.date {
            out.append(NSAttributedString(string: "  " + timeFormatter.string(from: date), attributes: [
                .font: captionFont,
                .foregroundColor: NSColor.tertiaryLabelColor,
            ]))
        }
        return out
    }

    private static let timeFormatter12: DateFormatter = {
        let f = DateFormatter()
        f.doesRelativeDateFormatting = true
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    private static let timeFormatter24: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_GB")
        f.doesRelativeDateFormatting = true
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    static var timeFormatter: DateFormatter {
        Settings.use24HourTime ? timeFormatter24 : timeFormatter12
    }

    /// Adjusts a Discord `0xRRGGBB` role color so it stays comfortably legible in Dark and Light mode.
    static func legibleDiscordColor(_ value: Int, in appearance: NSAppearance? = nil) -> NSColor {
        let base = NSColor(discordColor: value)
        guard let hsb = base.usingColorSpace(.sRGB) else { return base }
        let app = appearance ?? NSApp.effectiveAppearance
        let isDark = app.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        hsb.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        if isDark {
            if b < 0.55 { b = 0.62 }
        } else {
            if b > 0.72 { b = 0.62 }
        }
        return NSColor(hue: h, saturation: s, brightness: b, alpha: a)
    }

    /// Name and timestamp line shown above a group of messages (with server nickname, role color, and APP/BOT badge).
    static func header(for message: Message, displayName: String? = nil, roleColor: Int? = nil,
                       appearance: NSAppearance? = nil) -> NSAttributedString {
        let shownName = displayName ?? message.author.displayName
        let nameColor: NSColor
        if Settings.showRoleColors, let roleColor, roleColor != 0 {
            nameColor = legibleDiscordColor(roleColor, in: appearance)
        } else {
            nameColor = .labelColor
        }
        let s = NSMutableAttributedString(string: shownName, attributes: [
            .font: messageBoldFont,
            .foregroundColor: nameColor,
        ])
        if message.author.bot == true {
            s.append(NSAttributedString(string: "  APP ", attributes: [
                .font: NSFont.systemFont(ofSize: 9.5, weight: .bold),
                .foregroundColor: NSColor.white,
                .backgroundColor: NSColor.controlAccentColor,
            ]))
        }
        if shownName != message.author.username {
            s.append(NSAttributedString(string: " (@\(message.author.username))", attributes: [
                .font: messageFont,
                .foregroundColor: NSColor.secondaryLabelColor,
            ]))
        }
        if let date = message.date {
            s.append(NSAttributedString(string: "  " + timeFormatter.string(from: date), attributes: [
                .font: messageSmallFont,
                .foregroundColor: NSColor.secondaryLabelColor,
            ]))
        }
        return s
    }

    /// Message body: clickable reply line, forwarded snapshot, rich markdown content, edited marker and attachment links.
    static func body(for message: Message, resolver: Markdown.Resolver, inlineAttachments: Set<Snowflake> = [],
                     hasVisuals: Bool = false) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let secondary: [NSAttributedString.Key: Any] = [.font: messageSmallFont, .foregroundColor: NSColor.secondaryLabelColor]

        if let reply = message.referencedMessage {
            let preview = reply.content.replacingOccurrences(of: "\n", with: " ")
            let clipped = preview.count > 80 ? String(preview.prefix(80)) + "…" : preview
            var replyAttrs = secondary
            if let jumpURL = URL(string: "duhcord-jump://\(reply.id)") {
                replyAttrs[.link] = jumpURL
            }
            out.append(NSAttributedString(string: "↪ \(reply.author.displayName): \(clipped.isEmpty ? "(attachment)" : clipped)\n", attributes: replyAttrs))
        }

        if message.isForwarded, let snap = message.messageSnapshots?.first?.message {
            out.append(NSAttributedString(string: "↪ Forwarded\n", attributes: [
                .font: NSFont.systemFont(ofSize: captionFont.pointSize, weight: .semibold),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]))
            if let content = snap.content, !content.isEmpty {
                out.append(render(Markdown.parse(content, resolver: resolver, rich: true), messageID: message.id))
            }
        }

        if !message.content.isEmpty {
            if out.length > 0 && !out.string.hasSuffix("\n") { out.append(NSAttributedString(string: "\n")) }
            out.append(render(Markdown.parse(message.content, resolver: resolver, rich: true), messageID: message.id))
        }

        if message.editedTimestamp != nil {
            out.append(NSAttributedString(string: " (edited)", attributes: secondary))
        }

        for attachment in message.attachments where !inlineAttachments.contains(attachment.id) {
            if out.length > 0 { out.append(NSAttributedString(string: "\n")) }
            var attrs: [NSAttributedString.Key: Any] = [.font: messageFont, .foregroundColor: NSColor.linkColor]
            if let url = URL(string: attachment.url) { attrs[.link] = url }
            let kind = (attachment.contentType ?? "").hasPrefix("image/") ? "image" : "file"
            out.append(NSAttributedString(string: "[\(kind): \(attachment.filename)]", attributes: attrs))
        }

        if out.length == 0, !hasVisuals {
            out.append(NSAttributedString(string: "(no text)", attributes: secondary))
        }
        return out
    }

    /// The text of a link preview or rich card: site, author, title, description, fields (grouping inline fields) and footer.
    static func embedText(_ embed: Embed, resolver: Markdown.Resolver, messageID: Snowflake? = nil) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let embedKey = messageID.map { "\($0)-embed" } ?? "embed"
        func line(_ text: NSAttributedString) {
            if out.length > 0 { out.append(NSAttributedString(string: "\n")) }
            out.append(text)
        }
        func plain(_ text: String, font: NSFont, color: NSColor, link: String? = nil) -> NSAttributedString {
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            if let link, let url = URL(string: link), url.scheme == "https" || url.scheme == "http" {
                attrs[.link] = url
            }
            return NSAttributedString(string: text, attributes: attrs)
        }

        if let provider = embed.provider?.name, !provider.isEmpty {
            line(plain(provider, font: messageSmallFont, color: .secondaryLabelColor, link: embed.provider?.url))
        }
        if let author = embed.author?.name, !author.isEmpty {
            line(plain(author, font: NSFont.boldSystemFont(ofSize: messageSmallFont.pointSize), color: .labelColor, link: embed.author?.url))
        }
        if let title = embed.title, !title.isEmpty {
            line(plain(title, font: messageBoldFont, color: embed.url == nil ? .labelColor : .linkColor, link: embed.url))
        }
        if let description = embed.description, !description.isEmpty {
            line(render(Markdown.parse(description, resolver: resolver, rich: true), messageID: embedKey))
        }
        let fields = embed.fields ?? []
        var idx = 0
        while idx < fields.count {
            if fields[idx].inline == true {
                var group: [EmbedField] = []
                while idx < fields.count, fields[idx].inline == true, group.count < 3 {
                    group.append(fields[idx])
                    idx += 1
                }
                let row = NSMutableAttributedString()
                for (col, f) in group.enumerated() {
                    if col > 0 { row.append(NSAttributedString(string: "   ·   ", attributes: [.font: messageSmallFont, .foregroundColor: NSColor.tertiaryLabelColor])) }
                    row.append(plain(f.name + ": ", font: NSFont.boldSystemFont(ofSize: messageSmallFont.pointSize), color: .labelColor))
                    row.append(render(Markdown.parse(f.value, resolver: resolver, rich: true), messageID: "\(embedKey)-f\(idx)-\(col)"))
                }
                line(row)
            } else {
                let field = fields[idx]
                line(plain(field.name, font: NSFont.boldSystemFont(ofSize: messageSmallFont.pointSize), color: .labelColor))
                line(render(Markdown.parse(field.value, resolver: resolver, rich: true), messageID: "\(embedKey)-f\(idx)"))
                idx += 1
            }
        }
        if let footer = embed.footer?.text, !footer.isEmpty {
            line(plain(footer, font: messageSmallFont, color: .secondaryLabelColor))
        }
        return out
    }

    static func render(_ spans: [Markdown.Span], messageID: Snowflake? = nil) -> NSAttributedString {
        let out = NSMutableAttributedString()
        var spoilerIndex = 0
        for span in spans {
            let style = span.style

            // Inline custom emoji rendering via Discord CDN (`M-06`)
            if style.contains(.customEmoji), let emojiID = span.emojiID,
               let url = MediaRequest.emojiURL(id: emojiID, animated: false, pixels: 48) {
                if let img = MediaLoader.shared.cachedImage(for: url) {
                    let attachment = NSTextAttachment()
                    let iconImg = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
                        img.draw(in: rect)
                        return true
                    }
                    attachment.image = iconImg
                    attachment.bounds = NSRect(x: 0, y: -4, width: 18, height: 18)
                    let emojiAttr = NSMutableAttributedString(attachment: attachment)
                    emojiAttr.addAttribute(.toolTip, value: span.text, range: NSRange(location: 0, length: emojiAttr.length))
                    out.append(emojiAttr)
                    continue
                } else if !requestedEmojiURLs.contains(url) {
                    requestedEmojiURLs.insert(url)
                    MediaLoader.shared.load(url, pointSize: NSSize(width: 18, height: 18), scale: 2) { loaded in
                        if loaded != nil {
                            NotificationCenter.default.post(name: Self.customEmojiDidLoad, object: nil)
                        } else {
                            requestedEmojiURLs.remove(url)
                        }
                    }
                }
            }

            var attrs: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.labelColor]

            var font = messageFont
            if style.contains(.heading1) {
                font = heading1Font
            } else if style.contains(.heading2) {
                font = heading2Font
            } else if style.contains(.heading3) {
                font = heading3Font
            } else if style.contains(.subtext) {
                font = subtextFont
                attrs[.foregroundColor] = NSColor.secondaryLabelColor
            } else if style.contains(.code) || style.contains(.codeBlock) {
                font = monoFont
                attrs[.backgroundColor] = NSColor.quaternaryLabelColor
            }
            var traits: NSFontDescriptor.SymbolicTraits = []
            if style.contains(.bold) { traits.insert(.bold) }
            if style.contains(.italic) { traits.insert(.italic) }
            if !traits.isEmpty {
                let descriptor = font.fontDescriptor.withSymbolicTraits(traits)
                font = NSFont(descriptor: descriptor, size: font.pointSize) ?? font
            }
            attrs[.font] = font

            if style.contains(.underline) { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if style.contains(.strikethrough) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if style.contains(.quote) { attrs[.foregroundColor] = NSColor.secondaryLabelColor }
            if style.contains(.mention) {
                attrs[.foregroundColor] = NSColor.controlAccentColor
                attrs[.font] = NSFont.boldSystemFont(ofSize: font.pointSize)
                if let uid = span.mentionUserID, let url = URL(string: "duhcord-user://\(uid)") {
                    attrs[.link] = url
                } else if let cid = span.mentionChannelID, let url = URL(string: "duhcord-channel://\(cid)") {
                    attrs[.link] = url
                }
            }
            var spoilerHidden = false
            if style.contains(.spoiler) {
                let key = "\(messageID ?? "embed")/\(spoilerIndex)"
                spoilerIndex += 1
                let revealed = revealedSpoilers.contains(key)
                if revealed {
                    attrs[.backgroundColor] = NSColor.labelColor.withAlphaComponent(0.08)
                    attrs[.foregroundColor] = NSColor.labelColor
                } else {
                    spoilerHidden = true
                    attrs[.foregroundColor] = NSColor.clear
                    attrs[.backgroundColor] = NSColor.labelColor.withAlphaComponent(0.22)
                    attrs[.toolTip] = "Click to reveal spoiler"
                }
                if let url = URL(string: "duhcord-spoiler://\(key)") {
                    attrs[.link] = url
                }
            }
            if style.contains(.linkHost) {
                attrs[.foregroundColor] = NSColor.secondaryLabelColor
                attrs[.font] = messageSmallFont
            }
            if !spoilerHidden, let urlString = span.url, let url = URL(string: urlString) {
                attrs[.link] = url
                attrs[.foregroundColor] = NSColor.linkColor
            }

            var text = span.text
            if style.contains(.quote), out.length == 0 || out.string.hasSuffix("\n") { text = "▎ " + text }
            if style.contains(.codeBlock) {
                if out.length > 0, !out.string.hasSuffix("\n") { out.append(NSAttributedString(string: "\n")) }
                let headerLang = span.codeLanguage?.isEmpty == false ? span.codeLanguage! : "code"
                let b64 = Data(span.text.utf8).base64EncodedString()
                    .replacingOccurrences(of: "+", with: "-")
                    .replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: "=", with: "")
                var copyAttrs: [NSAttributedString.Key: Any] = [
                    .font: captionFont,
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]
                if b64.count < 8000, let copyURL = URL(string: "duhcord-copy://\(b64)") {
                    copyAttrs[.link] = copyURL
                }
                out.append(NSAttributedString(string: " \(headerLang) · Copy \n", attributes: copyAttrs))
                text += "\n"
            }
            out.append(NSAttributedString(string: text, attributes: attrs))
        }
        if out.string.hasSuffix("\n") { out.deleteCharacters(in: NSRange(location: out.length - 1, length: 1)) }
        return out
    }

    /// Up to two initials for a guild with no icon loaded.
    static func initials(_ name: String) -> String {
        let words = name.split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "_" })
        let letters = words.prefix(2).compactMap(\.first)
        return letters.isEmpty ? "?" : String(letters).uppercased()
    }
}

extension NSTableView {
    /// Makes the single column always exactly as wide as the visible table.
    ///
    /// A new NSTableColumn starts 100pt wide, and a table inside a scroll view never gets narrower than
    /// its columns. Autoresizing alone therefore can't shrink it: in the 64pt guild strip every row stayed
    /// 100pt wide, so cells were centred 18pt too far right and clipped by the column edge. Starting the
    /// column at zero width lets the table take the clip view's width, and autoresizing then grows the
    /// column to match (and keeps it matched as the view resizes).
    func fitColumnToWidth() {
        for column in tableColumns {
            column.minWidth = 0
            column.width = 0
            column.resizingMask = .autoresizingMask
        }
        columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        sizeLastColumnToFit()
    }
}

extension NSFont {
    /// The same font at another weight.
    func withWeight(_ weight: NSFont.Weight) -> NSFont {
        let descriptor = fontDescriptor.addingAttributes([.traits: [NSFontDescriptor.TraitKey.weight: weight]])
        return NSFont(descriptor: descriptor, size: pointSize) ?? self
    }
}

/// A scroll view for lists, which only ever scroll up and down. Lists fit their width to the view, so there's
/// nothing to the side; this also stops a sideways swipe on the trackpad from nudging or bouncing the list.
/// Resize the sidebar or column to see more of a long name.
@MainActor
final class VerticalScrollView: NSScrollView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        contentView = VerticalClipView()
        hasHorizontalScroller = false
        horizontalScrollElasticity = .none
    }

    required init?(coder: NSCoder) { fatalError("not used") }
}

@MainActor
private final class VerticalClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var bounds = super.constrainBoundsRect(proposedBounds)
        bounds.origin.x = 0
        return bounds
    }
}

/// A menu item that runs a closure, for context menus built on the fly.
@MainActor
final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, symbol: String? = nil, enabled: Bool = true, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: enabled ? #selector(run) : nil, keyEquivalent: "")
        target = self
        isEnabled = enabled
        if let symbol {
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        }
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func run() { handler() }
}

@MainActor
enum Pasteboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// Links to Discord's web app, the same ones "Copy Link" gives in the official client.
@MainActor
enum DiscordLink {
    static func channel(_ channelID: Snowflake, guildID: Snowflake?) -> String {
        "https://discord.com/channels/\(guildID ?? "@me")/\(channelID)"
    }

    static func message(_ messageID: Snowflake, channelID: Snowflake, guildID: Snowflake?) -> String {
        channel(channelID, guildID: guildID) + "/" + messageID
    }
}
