import AppKit
import DuhcordCore
import DuhcordVoiceKit

/// The signed-in account's status & custom status. Discord keeps both on the account, so a phone can change them too:
/// we read them once when the account loads, persist the status in AccountStore so Gateway IDENTIFY preserves
/// Invisible/DND on next launch, and update both REST and Gateway Op 3 on user changes.
@MainActor
final class OwnStatus {
    enum Choice: String, CaseIterable {
        case online, idle, dnd, invisible

        var title: String {
            switch self {
            case .online: return "Online"
            case .idle: return "Idle"
            case .dnd: return "Do Not Disturb"
            case .invisible: return "Invisible"
            }
        }

        var detail: String {
            switch self {
            case .online: return "Visible to everyone"
            case .idle: return "Away from keyboard"
            case .dnd: return "Suppresses desktop notifications"
            case .invisible: return "Appear offline to others"
            }
        }

        /// What the status dot uses. Invisible is shown to other people as offline.
        var presence: Presence.Status {
            switch self {
            case .online: return .online
            case .idle: return .idle
            case .dnd: return .dnd
            case .invisible: return .offline
            }
        }

        init(discord value: String) {
            self = Choice(rawValue: value) ?? .online
        }
    }

    private(set) var choice: Choice = .online
    private(set) var customStatus: CustomStatusSetting?
    var onChange: (() -> Void)?

    private weak var session: DiscordSession?
    /// Bumps on every read or write, so a slow reply can't overwrite a newer choice.
    private var epoch = 0
    private var fetched = false

    init(session: DiscordSession, initialStatus: String = "online") {
        self.session = session
        self.choice = Choice(discord: initialStatus)
    }

    /// One read per account. A failure can be tried again the next time the window reloads.
    func refresh() {
        guard !fetched, let session else { return }
        fetched = true
        epoch += 1
        let token = epoch
        Task { @MainActor [weak self] in
            do {
                let result = try await session.rest.accountStatusAndCustom()
                guard let self, token == self.epoch else { return }
                let next = Choice(discord: result.status)
                if let meID = session.store.me?.id {
                    AccountStore.setLastStatus(meID, next.rawValue)
                }
                let changed = next != self.choice || result.customStatus != self.customStatus
                self.choice = next
                self.customStatus = result.customStatus
                // Sync Gateway presence if our saved status differed from what Discord has.
                session.updatePresence(status: next.rawValue, customStatus: result.customStatus)
                if changed { self.onChange?() }
            } catch {
                if let self, token == self.epoch { self.fetched = false }
            }
        }
    }

    func update(_ choice: Choice) {
        guard choice != self.choice else { return }
        let previous = self.choice
        self.choice = choice
        epoch += 1
        let token = epoch
        if let meID = session?.store.me?.id {
            AccountStore.setLastStatus(meID, choice.rawValue)
        }
        session?.updatePresence(status: choice.rawValue, customStatus: customStatus)
        onChange?()
        guard let session else { return }
        Task { @MainActor [weak self] in
            do {
                try await session.rest.setAccountStatus(choice.rawValue)
            } catch {
                guard let self, token == self.epoch else { return }
                self.choice = previous
                if let meID = session.store.me?.id { AccountStore.setLastStatus(meID, previous.rawValue) }
                session.updatePresence(status: previous.rawValue, customStatus: self.customStatus)
                self.onChange?()
            }
        }
    }

    func updateCustomStatus(_ next: CustomStatusSetting?) {
        let normalized = (next?.isEmpty == true) ? nil : next
        let previous = customStatus
        customStatus = normalized
        epoch += 1
        let token = epoch
        session?.updatePresence(status: choice.rawValue, customStatus: normalized)
        onChange?()
        guard let session else { return }
        Task { @MainActor [weak self] in
            do {
                try await session.rest.setCustomStatus(normalized)
            } catch {
                guard let self, token == self.epoch else { return }
                self.customStatus = previous
                session.updatePresence(status: self.choice.rawValue, customStatus: previous)
                self.onChange?()
            }
        }
    }
}

/// Floating translucent bottom-left user dock (Apple HIG adaptation spanning Server + Channel columns).
/// Displays avatar with status cutout badge, full non-truncated display name + status/custom-status subtitle,
/// segmented red-tinted Mute and Deafen split-pills with device pickers, and Settings.
@MainActor
final class AccountBar: NSVisualEffectView {
    static let height: CGFloat = 54

    var onShowAccount: ((NSView) -> Void)?
    var onMute: (() -> Void)?
    var onDeafen: (() -> Void)?
    var onInputOptions: ((NSView) -> Void)?
    var onOutputOptions: ((NSView) -> Void)?

    private let identityButton = HoverPillButton(cornerRadius: 8)
    private let avatar = RemoteImageView()
    private let statusDot = NSView()
    private let nameLabel = NSTextField(labelWithString: "Account")
    private let statusLabel = NSTextField(labelWithString: OwnStatus.Choice.online.title)
    private let mutePill = SplitAudioPill(symbol: "mic.fill", label: "Mute", optionsLabel: "Input options")
    private let deafenPill = SplitAudioPill(symbol: "headphones", label: "Deafen", optionsLabel: "Output options")
    private let settingsButton = HoverIconButton(symbol: "gearshape", label: "Settings", pointSize: 13.5)

    private var shownUserID: Snowflake?
    private var shownAvatar: String?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .popover
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = Theme.Radius.panel
        layer?.masksToBounds = false

        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.shadowBlurRadius = 10
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.18)
        self.shadow = shadow

        let avatarSide: CGFloat = 34
        avatar.cornerRadius = avatarSide / 2
        avatar.setAccessibilityElement(false)

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 5.5
        statusDot.layer?.borderWidth = 2
        statusDot.setAccessibilityElement(false)

        nameLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setAccessibilityElement(false)
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        statusLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setAccessibilityElement(false)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = NSStackView(views: [nameLabel, statusLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1

        identityButton.onClick = { [weak self] view in self?.onShowAccount?(view) }
        identityButton.setAccessibilityLabel("Account, \(OwnStatus.Choice.online.title)")

        [avatar, statusDot, textStack].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            identityButton.addSubview($0)
        }

        mutePill.onPrimary = { [weak self] in self?.onMute?() }
        mutePill.onOptions = { [weak self] anchor in self?.onInputOptions?(anchor) }
        deafenPill.onPrimary = { [weak self] in self?.onDeafen?() }
        deafenPill.onOptions = { [weak self] anchor in self?.onOutputOptions?(anchor) }
        settingsButton.onClick = { sender in
            NSApp.sendAction(#selector(AppDelegate.showSettings(_:)), to: nil, from: sender)
        }

        let controls = NSStackView(views: [mutePill, deafenPill, settingsButton])
        controls.orientation = .horizontal
        controls.alignment = .centerY
        controls.spacing = 4
        controls.setHuggingPriority(.required, for: .horizontal)
        controls.setContentCompressionResistancePriority(.required, for: .horizontal)

        [identityButton, controls].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            addSubview($0)
        }

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),

            identityButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            identityButton.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            identityButton.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            identityButton.trailingAnchor.constraint(lessThanOrEqualTo: controls.leadingAnchor, constant: -6),

            avatar.leadingAnchor.constraint(equalTo: identityButton.leadingAnchor, constant: 4),
            avatar.centerYAnchor.constraint(equalTo: identityButton.centerYAnchor),
            avatar.widthAnchor.constraint(equalToConstant: avatarSide),
            avatar.heightAnchor.constraint(equalToConstant: avatarSide),

            statusDot.widthAnchor.constraint(equalToConstant: 11),
            statusDot.heightAnchor.constraint(equalToConstant: 11),
            statusDot.trailingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: 1.5),
            statusDot.bottomAnchor.constraint(equalTo: avatar.bottomAnchor, constant: 1.5),

            textStack.leadingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: 8),
            textStack.trailingAnchor.constraint(equalTo: identityButton.trailingAnchor, constant: -6),
            textStack.centerYAnchor.constraint(equalTo: identityButton.centerYAnchor),

            controls.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            controls.centerYAnchor.constraint(equalTo: centerYAnchor),
            settingsButton.widthAnchor.constraint(equalToConstant: 28),
            settingsButton.heightAnchor.constraint(equalToConstant: 28),
        ])
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    func update(user: User?, choice: OwnStatus.Choice, customStatus: CustomStatusSetting? = nil) {
        let name = user?.displayName ?? "Account"
        nameLabel.stringValue = name
        nameLabel.toolTip = name
        let subtitle: String
        if let custom = customStatus, !custom.isEmpty {
            subtitle = custom.displayText
        } else {
            subtitle = choice.title
        }
        statusLabel.stringValue = subtitle
        statusLabel.toolTip = subtitle
        statusDot.layer?.backgroundColor = ProfileText.statusColor(choice.presence).cgColor
        identityButton.setAccessibilityLabel("\(name), \(subtitle)")
        identityButton.toolTip = "\(name) · \(choice.title)"

        let avatarChanged = user?.id != shownUserID || user?.avatar != shownAvatar
        shownUserID = user?.id
        shownAvatar = user?.avatar
        guard avatarChanged else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let side: CGFloat = 34
        if let user {
            avatar.setImage(MediaRequest.avatarURL(for: user, pixels: Int(side * scale)),
                            pointSize: NSSize(width: side, height: side))
        } else {
            avatar.setImage(nil, pointSize: .zero)
        }
    }

    func updateAudio(muted: Bool, deafened: Bool, serverMuted: Bool, serverDeafened: Bool) {
        let micOff = muted || deafened || serverMuted || serverDeafened
        let soundOff = deafened || serverDeafened
        let muteTip = serverDeafened || serverMuted ? "Muted by a moderator" : (micOff ? "Unmute" : "Mute")
        let deafenTip = serverDeafened ? "Deafened by a moderator" : (soundOff ? "Undeafen" : "Deafen")

        mutePill.configure(
            symbol: micOff ? "mic.slash.fill" : "mic.fill",
            activeAlert: micOff,
            label: muteTip
        )
        deafenPill.configure(
            symbol: soundOff ? "speaker.slash.fill" : "headphones",
            activeAlert: soundOff,
            label: deafenTip
        )
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderWidth = 1
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
            avatar.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
            statusDot.layer?.borderColor = NSColor.windowBackgroundColor.cgColor
        }
    }
}

/// Segmented split-pill control `[ Icon | ⌄ ]` matching macOS tactile hover states and subtle red alert capsule.
@MainActor
private final class SplitAudioPill: NSView {
    var onPrimary: (() -> Void)?
    var onOptions: ((NSView) -> Void)?

    private let primary = HoverIconButton(symbol: "mic.fill", label: "", pointSize: 13.5, cornerRadius: 0)
    private let divider = NSView()
    private let options = HoverIconButton(symbol: "chevron.down", label: "", pointSize: 8.5, cornerRadius: 0)
    private var activeAlert = false

    init(symbol: String, label: String, optionsLabel: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.masksToBounds = true

        primary.setSymbol(symbol, label: label)
        options.setSymbol("chevron.down", label: optionsLabel)
        primary.onClick = { [weak self] _ in self?.onPrimary?() }
        options.onClick = { [weak self] btn in self?.onOptions?(btn) }
        divider.wantsLayer = true

        [primary, divider, options].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            addSubview($0)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),
            primary.leadingAnchor.constraint(equalTo: leadingAnchor),
            primary.topAnchor.constraint(equalTo: topAnchor),
            primary.bottomAnchor.constraint(equalTo: bottomAnchor),
            primary.widthAnchor.constraint(equalToConstant: 26),

            divider.leadingAnchor.constraint(equalTo: primary.trailingAnchor),
            divider.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            divider.widthAnchor.constraint(equalToConstant: 1),

            options.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            options.trailingAnchor.constraint(equalTo: trailingAnchor),
            options.topAnchor.constraint(equalTo: topAnchor),
            options.bottomAnchor.constraint(equalTo: bottomAnchor),
            options.widthAnchor.constraint(equalToConstant: 17),
        ])
        refreshColors()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(symbol: String, activeAlert: Bool, label: String) {
        self.activeAlert = activeAlert
        primary.setSymbol(symbol, label: label)
        refreshColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if activeAlert {
                layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.18).cgColor
                layer?.borderWidth = 1
                layer?.borderColor = NSColor.systemRed.withAlphaComponent(0.28).cgColor
                divider.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.32).cgColor
                primary.tintColor = .systemRed
                options.tintColor = .systemRed
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                layer?.borderWidth = 0
                layer?.borderColor = nil
                divider.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.28).cgColor
                primary.tintColor = .secondaryLabelColor
                options.tintColor = .tertiaryLabelColor
            }
        }
    }
}

/// Translucent hoverable container used for the identity area in `AccountBar`.
@MainActor
private final class HoverPillButton: NSView {
    var onClick: ((NSView) -> Void)?
    private var hovered = false { didSet { refreshFill() } }
    private var tracking: NSTrackingArea?

    init(cornerRadius: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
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
            onClick?(self)
        }
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshFill()
    }

    private func refreshFill() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = hovered ? NSColor.labelColor.withAlphaComponent(0.08).cgColor : NSColor.clear.cgColor
        }
    }
}

/// Crisp hover-highlighted SF Symbol button (no boxy AppKit chrome until hovered).
@MainActor
final class HoverIconButton: NSView {
    var onClick: ((NSView) -> Void)?
    var tintColor: NSColor = .secondaryLabelColor { didSet { iconView.contentTintColor = tintColor } }

    private let iconView = NSImageView()
    private let pointSize: CGFloat
    private var hovered = false { didSet { refreshFill() } }
    private var tracking: NSTrackingArea?

    init(symbol: String, label: String, pointSize: CGFloat = 13, cornerRadius: CGFloat = 6) {
        self.pointSize = pointSize
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.contentTintColor = tintColor
        addSubview(iconView)
        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setSymbol(symbol, label: label)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func setSymbol(_ name: String, label: String) {
        iconView.image = NSImage(systemSymbolName: name, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: .medium))
        iconView.contentTintColor = tintColor
        toolTip = label
        setAccessibilityLabel(label)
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
            onClick?(self)
        }
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshFill()
    }

    private func refreshFill() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = hovered ? NSColor.labelColor.withAlphaComponent(0.09).cgColor : NSColor.clear.cgColor
        }
    }
}

/// Input or output device, and that side's volume. Opened from the account bar. Devices are read when it appears.
@MainActor
final class AudioOptionsViewController: NSViewController {
    private let input: Bool
    private let devices = NSPopUpButton()
    private let volume = NSSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    private var suppress = false

    init(input: Bool) {
        self.input = input
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let title = NSTextField(labelWithString: input ? "Input" : "Output")
        title.font = Theme.smallFont.withWeight(.semibold)
        title.textColor = .secondaryLabelColor
        devices.target = self
        devices.action = #selector(deviceChanged)
        devices.setAccessibilityLabel(input ? "Input device" : "Output device")
        volume.target = self
        volume.action = #selector(volumeChanged)
        volume.isContinuous = true
        volume.setAccessibilityLabel(input ? "Input volume" : "Output volume")

        let stack = NSStackView(views: [title, devices, volume])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Theme.Spacing.related
        stack.edgeInsets = NSEdgeInsets(top: Theme.Spacing.group, left: Theme.Spacing.group,
                                        bottom: Theme.Spacing.group, right: Theme.Spacing.group)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            devices.widthAnchor.constraint(equalToConstant: 240),
            volume.widthAnchor.constraint(equalTo: devices.widthAnchor),
        ])
        view = container
        reloadDevices()
        view.layoutSubtreeIfNeeded()
        preferredContentSize = view.fittingSize
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        reloadDevices()
    }

    private func reloadDevices() {
        suppress = true
        devices.removeAllItems()
        let defaultItem = NSMenuItem(title: "System Default", action: nil, keyEquivalent: "")
        defaultItem.representedObject = ""
        devices.menu?.addItem(defaultItem)
        let selected = input ? Settings.inputDeviceUID : Settings.outputDeviceUID
        var matched = selected == nil
        for device in AudioDevices.devices(input: input) {
            let item = NSMenuItem(title: device.name, action: nil, keyEquivalent: "")
            item.representedObject = device.uid
            devices.menu?.addItem(item)
            if device.uid == selected {
                devices.select(item)
                matched = true
            }
        }
        if !matched, let selected {
            let unavail = NSMenuItem(title: "Unavailable Device", action: nil, keyEquivalent: "")
            unavail.representedObject = selected
            devices.menu?.addItem(unavail)
            devices.select(unavail)
        } else if selected == nil {
            devices.selectItem(at: 0)
        }
        volume.doubleValue = input ? Settings.inputVolume : Settings.outputVolume
        suppress = false
    }

    @objc private func deviceChanged() {
        guard !suppress else { return }
        let raw = devices.selectedItem?.representedObject as? String
        let uid = (raw?.isEmpty == false) ? raw : nil
        if input { Settings.inputDeviceUID = uid } else { Settings.outputDeviceUID = uid }
    }

    @objc private func volumeChanged() {
        guard !suppress else { return }
        if input { Settings.inputVolume = volume.doubleValue } else { Settings.outputVolume = volume.doubleValue }
    }
}

/// Refined Apple HIG Control Center–style Account Popover:
/// Banner + cutout avatar + identity + inline Custom Status card + grouped inset menu rows
/// (expandable Status picker, Edit Server Nickname, Switch Accounts, Copy User ID).
@MainActor
final class AccountCardViewController: NSViewController {
    var onOpenProfile: (() -> Void)?
    var onEditProfile: ((Snowflake?) -> Void)?
    var onEditServerNickname: ((Snowflake) -> Void)?
    var currentGuildID: Snowflake?

    private let session: DiscordSession
    private let status: OwnStatus
    private unowned let profiles: ProfileController
    private let header = ProfileHeaderView(avatarSize: 74, bannerHeight: 92)
    private let stack = NSStackView()
    private var profile: UserProfile?
    private var statusExpanded = false
    private var editingCustomStatus = false
    private var copiedFlash = false
    private static let width: CGFloat = 308

    // Inline custom status editor fields
    private let emojiField = NSTextField()
    private let customTextField = NSTextField()
    private let expiryPopup = NSPopUpButton()

    init(session: DiscordSession, status: OwnStatus, profiles: ProfileController) {
        self.session = session
        self.status = status
        self.profiles = profiles
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        header.onAvatarClick = { [weak self] in self?.onOpenProfile?() }
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 16, right: 16)

        emojiField.placeholderString = "😊"
        emojiField.alignment = .center
        emojiField.controlSize = .small
        customTextField.placeholderString = "What's going on?"
        customTextField.controlSize = .small
        expiryPopup.controlSize = .small
        expiryPopup.addItems(withTitles: ["Don't clear", "Clear in 30 minutes", "Clear in 1 hour", "Clear in 4 hours", "Clear today"])

        let document = CardView()
        document.onAppearance = { [weak self] in self?.render() }
        header.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(header)
        document.addSubview(stack)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: document.topAnchor),
            header.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            header.widthAnchor.constraint(equalToConstant: Self.width),
            stack.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 6),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])
        view = document
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        statusExpanded = false
        editingCustomStatus = false
        copiedFlash = false
        render()
        guard let id = session.store.me?.id else { return }
        profiles.loadProfile(userID: id, guildID: currentGuildID) { [weak self] result in
            if case .success(let profile) = result { self?.profile = profile }
            self?.render()
        }
    }

    func render() {
        let user = session.store.me
        let choice = status.choice
        let scale = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let contentWidth = Self.width - 32

        header.configure(
            bannerURL: profile.flatMap { MediaRequest.bannerURL(for: $0, guildID: currentGuildID, pixels: Int(Self.width * scale)) },
            accentColor: profile?.accentColor,
            avatarURL: profile.flatMap { MediaRequest.profileAvatarURL(for: $0, guildID: currentGuildID, pixels: Int(74 * scale)) }
                ?? user.flatMap { MediaRequest.avatarURL(for: $0, pixels: Int(74 * scale)) },
            status: choice.presence,
            avatarHint: "Show Full Profile",
            statusTitle: choice.title
        )

        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        if let user {
            let identity = ProfileParts.identity(user: user, profile: profile, nameFont: Theme.titleFont.withWeight(.bold))
            for row in identity {
                stack.addArrangedSubview(row)
                if row is NSTextField {
                    row.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
                }
            }
            if let first = identity.first, identity.count > 1 {
                stack.setCustomSpacing(2, after: first)
            }
        }

        // Custom Status Inset Card
        let customCard = buildCustomStatusCard(width: contentWidth)
        stack.addArrangedSubview(customCard)

        // Grouped Inset Menu Card (Control Center style)
        let menuCard = buildActionCard(user: user, choice: choice, width: contentWidth)
        stack.addArrangedSubview(menuCard)

        view.layoutSubtreeIfNeeded()
        preferredContentSize = view.fittingSize
    }

    private func buildCustomStatusCard(width: CGFloat) -> NSView {
        let card = InsetGroupCard(width: width)
        if editingCustomStatus {
            emojiField.stringValue = status.customStatus?.emojiName ?? ""
            customTextField.stringValue = status.customStatus?.text ?? ""
            let inputRow = NSStackView(views: [emojiField, customTextField])
            inputRow.orientation = .horizontal
            inputRow.spacing = 6
            emojiField.translatesAutoresizingMaskIntoConstraints = false
            emojiField.widthAnchor.constraint(equalToConstant: 42).isActive = true

            let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelCustomStatus))
            cancel.controlSize = .small
            let save = NSButton(title: "Save", target: self, action: #selector(saveCustomStatus))
            save.controlSize = .small
            save.keyEquivalent = "\r"
            let buttons = NSStackView(views: [NSView(), cancel, save])
            buttons.orientation = .horizontal
            buttons.spacing = 6

            let editor = NSStackView(views: [inputRow, expiryPopup, buttons])
            editor.orientation = .vertical
            editor.alignment = .leading
            editor.spacing = 8
            editor.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
            [inputRow, expiryPopup, buttons].forEach {
                $0.translatesAutoresizingMaskIntoConstraints = false
                $0.widthAnchor.constraint(equalToConstant: width - 20).isActive = true
            }
            card.setContent(editor)
            return card
        }

        let current = status.customStatus
        let hasCustom = current != nil && !(current?.isEmpty ?? true)
        let row = PopoverMenuRow(
            leadingSymbol: hasCustom ? "face.smiling" : "plus.circle",
            leadingTint: hasCustom ? .controlAccentColor : .secondaryLabelColor,
            title: hasCustom ? (current?.displayText ?? "") : "Set a Custom Status…",
            titleColor: hasCustom ? .labelColor : .secondaryLabelColor,
            trailingText: nil,
            showsChevron: !hasCustom
        ) { [weak self] _ in
            self?.editingCustomStatus = true
            self?.render()
            DispatchQueue.main.async {
                self?.view.window?.makeFirstResponder(self?.customTextField)
            }
        }
        if hasCustom {
            let clear = HoverIconButton(symbol: "xmark.circle.fill", label: "Clear Custom Status", pointSize: 12)
            clear.tintColor = .tertiaryLabelColor
            clear.onClick = { [weak self] _ in self?.status.updateCustomStatus(nil) }
            row.setAccessory(clear, width: 22)
        }
        card.setRows([row])
        return card
    }

    private func buildActionCard(user: User?, choice: OwnStatus.Choice, width: CGFloat) -> NSView {
        let card = InsetGroupCard(width: width)
        var rows: [NSView] = []

        // 1. Expandable Status row (replaces garish orange NSPopUpButton)
        let statusRow = PopoverMenuRow(
            statusColor: ProfileText.statusColor(choice.presence),
            title: choice.title,
            trailingText: nil,
            showsChevron: true,
            chevronRotated: statusExpanded
        ) { [weak self] _ in
            self?.statusExpanded.toggle()
            self?.render()
        }
        rows.append(statusRow)

        if statusExpanded {
            for option in OwnStatus.Choice.allCases {
                let pick = PopoverMenuRow(
                    statusColor: ProfileText.statusColor(option.presence),
                    title: option.title,
                    subtitle: option.detail,
                    trailingSymbol: option == choice ? "checkmark" : nil,
                    trailingTint: .controlAccentColor,
                    indented: true
                ) { [weak self] _ in
                    self?.statusExpanded = false
                    self?.status.update(option)
                }
                rows.append(pick)
            }
        }

        // 2. Edit Profile / Server Nickname (`S-02`)
        rows.append(PopoverMenuRow(
            leadingSymbol: "person.text.rectangle",
            title: "Edit Profile…",
            showsChevron: false
        ) { [weak self] _ in
            guard let self else { return }
            self.onEditProfile?(self.currentGuildID)
        })
        if let guildID = currentGuildID, let guildName = session.store.guilds[guildID]?.name {
            rows.append(PopoverMenuRow(
                leadingSymbol: "pencil",
                title: "Edit Nickname in \(guildName)…",
                showsChevron: false
            ) { [weak self] _ in
                self?.onEditServerNickname?(guildID)
            })
        }

        // 3. Switch Accounts (cascading native NSMenu)
        rows.append(PopoverMenuRow(
            leadingSymbol: "person.2",
            title: "Switch Accounts",
            showsChevron: true
        ) { sender in
            let menu = NSMenu()
            menu.delegate = NSApp.delegate as? NSMenuDelegate
            menu.popUp(positioning: nil, at: NSPoint(x: sender.bounds.maxX - 4, y: 0), in: sender)
        })

        // 4. Copy User ID
        let copyRow = PopoverMenuRow(
            leadingSymbol: copiedFlash ? "checkmark.circle.fill" : "doc.on.doc",
            leadingTint: copiedFlash ? .systemGreen : .secondaryLabelColor,
            title: copiedFlash ? "Copied User ID" : "Copy User ID",
            showsChevron: false
        ) { [weak self] _ in
            guard let self, let id = user?.id, !id.isEmpty else { return }
            Pasteboard.copy(id)
            self.copiedFlash = true
            self.render()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
                guard let self, self.copiedFlash else { return }
                self.copiedFlash = false
                self.render()
            }
        }
        rows.append(copyRow)

        card.setRows(rows)
        return card
    }

    @objc private func cancelCustomStatus() {
        editingCustomStatus = false
        render()
    }

    @objc private func saveCustomStatus() {
        let text = customTextField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let emoji = emojiField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let expiry: String?
        let now = Date()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        switch expiryPopup.indexOfSelectedItem {
        case 1: expiry = iso.string(from: now.addingTimeInterval(30 * 60))
        case 2: expiry = iso.string(from: now.addingTimeInterval(60 * 60))
        case 3: expiry = iso.string(from: now.addingTimeInterval(4 * 60 * 60))
        case 4:
            let tomorrow = Calendar.current.startOfDay(for: now.addingTimeInterval(24 * 3600))
            expiry = iso.string(from: tomorrow)
        default: expiry = nil
        }
        editingCustomStatus = false
        if text.isEmpty && emoji.isEmpty {
            status.updateCustomStatus(nil)
        } else {
            status.updateCustomStatus(CustomStatusSetting(
                text: text.isEmpty ? nil : text,
                emojiName: emoji.isEmpty ? nil : emoji,
                emojiId: nil,
                expiresAt: expiry
            ))
        }
    }
}

/// Rounded translucent inset card (Control Center / System Settings style).
@MainActor
private final class InsetGroupCard: NSView {
    private let width: CGFloat

    init(width: CGFloat) {
        self.width = width
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: width).isActive = true
        refreshColors()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func setContent(_ content: NSView) {
        subviews.forEach { $0.removeFromSuperview() }
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    func setRows(_ rows: [NSView]) {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        for (idx, row) in rows.enumerated() {
            if idx > 0 {
                let sep = NSBox()
                sep.boxType = .separator
                sep.translatesAutoresizingMaskIntoConstraints = false
                let wrap = NSView()
                wrap.translatesAutoresizingMaskIntoConstraints = false
                wrap.addSubview(sep)
                NSLayoutConstraint.activate([
                    wrap.widthAnchor.constraint(equalToConstant: width),
                    wrap.heightAnchor.constraint(equalToConstant: 1),
                    sep.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 12),
                    sep.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -12),
                    sep.centerYAnchor.constraint(equalTo: wrap.centerYAnchor),
                ])
                stack.addArrangedSubview(wrap)
            }
            row.translatesAutoresizingMaskIntoConstraints = false
            row.widthAnchor.constraint(equalToConstant: width).isActive = true
            stack.addArrangedSubview(row)
        }
        setContent(stack)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.055).cgColor
            layer?.borderWidth = 1
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.4).cgColor
        }
    }
}

/// Interactive Control Center–style menu row with subtle hover fill, leading SF Symbol or status dot, and trailing indicator.
@MainActor
private final class PopoverMenuRow: NSView {
    private let onClick: (NSView) -> Void
    private var hovered = false { didSet { refreshFill() } }
    private var tracking: NSTrackingArea?
    private let trailingContainer = NSStackView()

    init(leadingSymbol: String? = nil, leadingTint: NSColor = .secondaryLabelColor,
         statusColor: NSColor? = nil, title: String, titleColor: NSColor = .labelColor,
         subtitle: String? = nil, trailingText: String? = nil, trailingSymbol: String? = nil,
         trailingTint: NSColor = .tertiaryLabelColor, showsChevron: Bool = false,
         chevronRotated: Bool = false, indented: Bool = false,
         onClick: @escaping (NSView) -> Void) {
        self.onClick = onClick
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)

        let leadingView: NSView
        if let statusColor {
            let dot = NSView()
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 4.5
            dot.layer?.backgroundColor = statusColor.cgColor
            dot.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                dot.widthAnchor.constraint(equalToConstant: 9),
                dot.heightAnchor.constraint(equalToConstant: 9),
            ])
            let holder = NSView()
            holder.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(dot)
            NSLayoutConstraint.activate([
                holder.widthAnchor.constraint(equalToConstant: 16),
                holder.heightAnchor.constraint(equalToConstant: 16),
                dot.centerXAnchor.constraint(equalTo: holder.centerXAnchor),
                dot.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
            ])
            leadingView = holder
        } else if let leadingSymbol {
            let img = NSImageView()
            img.image = NSImage(systemSymbolName: leadingSymbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
            img.contentTintColor = leadingTint
            img.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                img.widthAnchor.constraint(equalToConstant: 16),
                img.heightAnchor.constraint(equalToConstant: 16),
            ])
            leadingView = img
        } else {
            leadingView = NSView()
        }

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: indented ? 12.5 : 13, weight: .regular)
        titleLabel.textColor = titleColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = NSStackView(views: [titleLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        if let subtitle, !subtitle.isEmpty {
            let sub = NSTextField(labelWithString: subtitle)
            sub.font = NSFont.systemFont(ofSize: 10.5)
            sub.textColor = .secondaryLabelColor
            sub.lineBreakMode = .byTruncatingTail
            textStack.addArrangedSubview(sub)
        }

        trailingContainer.orientation = .horizontal
        trailingContainer.alignment = .centerY
        trailingContainer.spacing = 4
        trailingContainer.setHuggingPriority(.required, for: .horizontal)
        if let trailingText {
            let lbl = NSTextField(labelWithString: trailingText)
            lbl.font = Theme.smallFont
            lbl.textColor = .secondaryLabelColor
            trailingContainer.addArrangedSubview(lbl)
        }
        if let trailingSymbol {
            let img = NSImageView()
            img.image = NSImage(systemSymbolName: trailingSymbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
            img.contentTintColor = trailingTint
            trailingContainer.addArrangedSubview(img)
        }
        if showsChevron {
            let chevron = NSImageView()
            chevron.image = NSImage(systemSymbolName: chevronRotated ? "chevron.down" : "chevron.right",
                                    accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
            chevron.contentTintColor = .tertiaryLabelColor
            trailingContainer.addArrangedSubview(chevron)
        }

        [leadingView, textStack, trailingContainer].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            addSubview($0)
        }
        let leftInset: CGFloat = indented ? 26 : 12
        let verticalPad: CGFloat = subtitle == nil ? 9 : 7
        NSLayoutConstraint.activate([
            leadingView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leftInset),
            leadingView.centerYAnchor.constraint(equalTo: centerYAnchor),
            textStack.leadingAnchor.constraint(equalTo: leadingView.trailingAnchor, constant: 9),
            textStack.topAnchor.constraint(equalTo: topAnchor, constant: verticalPad),
            textStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -verticalPad),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingContainer.leadingAnchor, constant: -8),
            trailingContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            trailingContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func setAccessory(_ view: NSView, width: CGFloat) {
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: width),
            view.heightAnchor.constraint(equalToConstant: width),
        ])
        trailingContainer.addArrangedSubview(view)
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
            onClick(self)
        }
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshFill()
    }

    private func refreshFill() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = hovered ? NSColor.labelColor.withAlphaComponent(0.075).cgColor : NSColor.clear.cgColor
        }
    }
}

/// The account card's root view, so dynamic colors redraw when appearance changes.
@MainActor
private final class CardView: NSView {
    var onAppearance: (() -> Void)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearance?()
    }
}
