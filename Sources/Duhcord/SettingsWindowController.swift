import AppKit
import AVFoundation
import DuhcordCore
import DuhcordVoiceKit

/// ⌘, — native macOS System Settings–style tabbed preferences window.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    /// Log out of the account with this ID (confirmed by the caller).
    var onLogOut: ((Snowflake) -> Void)?
    var onSwitch: ((Snowflake) -> Void)?
    var onAddAccount: (() -> Void)?
    /// "Limit what Discord collects" was switched on: apply it to the account now.
    var onLimitData: (() -> Void)?
    /// One row per saved account, rebuilt each time the window opens.
    private let accountList = NSStackView()
    /// This Mac, then the account's other Macs that private messages may go to.
    private let deviceList = NSStackView()
    private weak var privateChat: PrivateChatController?

    // General
    private let notifications = NSPopUpButton()
    private let sound = NSButton(checkboxWithTitle: "Play a sound", target: nil, action: nil)
    private let dockBadge = NSButton(checkboxWithTitle: "Show mention count on the Dock icon", target: nil, action: nil)
    private let mediaPreviews = NSPopUpButton()
    private let animateGIFs = NSPopUpButton()
    private let compressVideos = NSButton(checkboxWithTitle: "Compress to fit my upload limit", target: nil, action: nil)
    private let savedMediaSummary = NSTextField(labelWithString: "")

    // Appearance (`P-01`, `P-02`, `P-03`)
    private let appearancePopup = NSPopUpButton()
    private let fontScalePopup = NSPopUpButton()
    private let use24HourCheck = NSButton(checkboxWithTitle: "Use 24-hour clock", target: nil, action: nil)
    private let showRoleColorsCheck = NSButton(checkboxWithTitle: "Show role colors in chat & members list", target: nil, action: nil)
    private let compact = NSButton(checkboxWithTitle: "Compact layout", target: nil, action: nil)
    private let showClanTags = NSButton(checkboxWithTitle: "Show server tags in Members List", target: nil, action: nil)
    private let showNameplates = NSButton(checkboxWithTitle: "Show Nitro nameplates in Members List", target: nil, action: nil)
    private let developerModeCheck = NSButton(checkboxWithTitle: "Developer Mode (show Copy ID menu items)", target: nil, action: nil)

    // Voice & Audio (`V-03`)
    private let inputDevicePopup = NSPopUpButton()
    private let inputVolumeSlider = NSSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let outputDevicePopup = NSPopUpButton()
    private let outputVolumeSlider = NSSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let inputModeControl = NSSegmentedControl(labels: ["Voice Activity", "Push-to-Talk"],
                                                      trackingMode: .selectOne, target: nil, action: nil)
    private let vadSlider = NSSlider(value: 0.01, minValue: 0.001, maxValue: 0.12, target: nil, action: nil)
    private let micMeter = MicLevelMeterView()
    private let testMicButton = NSButton(title: "Test Microphone", target: nil, action: nil)
    private let voiceProcessingCheck = NSButton(checkboxWithTitle: "Echo cancellation & noise suppression", target: nil, action: nil)
    private var testAudioEngine: AVAudioEngine?
    private var testingMic = false
    private var suppressAudioSync = false

    // Keybinds (`P-04`)
    private let muteRecorder = KeybindRecorderControl()
    private let deafenRecorder = KeybindRecorderControl()
    private let pttRecorder = KeybindRecorderControl()
    private let accessibilityLabel = NSTextField(wrappingLabelWithString: "")

    // Privacy & Updates
    private let sendTyping = NSButton(checkboxWithTitle: "Show when I'm typing", target: nil, action: nil)
    private let allowCompanionChat = NSButton(
        checkboxWithTitle: "Allow private chat with Duhcord Private Companion users", target: nil, action: nil
    )
    private let limitData = NSButton(checkboxWithTitle: "Limit what Discord collects", target: nil, action: nil)
    private let checkForUpdates = NSButton(checkboxWithTitle: "Check for updates automatically", target: nil, action: nil)
    private let tabs = SettingsTabViewController()
    private static let lastPaneKey = "Settings.lastPane"

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 460),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Settings"
        super.init(window: window)
        window.delegate = self
        buildUI()
        window.center()
        NotificationCenter.default.addObserver(self, selector: #selector(devicesChanged),
                                               name: PrivateChatController.devicesDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(savedMediaChanged),
                                               name: SavedMediaVault.didChange, object: nil)
    }

    func windowWillClose(_ notification: Notification) {
        stopMicTest()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// `premiumType`: the logged-in account's Nitro tier, for the upload limit videos are compressed to (nil when
    /// not logged in).
    func show(accounts: [AccountStore.Account], currentID: Snowflake?, privateChat: PrivateChatController?,
              premiumType: Int?? = nil) {
        self.privateChat = privateChat
        if let premiumType {
            let limit = min(UploadLimit.discordLimit(premiumType: premiumType), UploadLimit.duhcordCap)
            compressVideos.title = "Compress to fit my upload limit ("
                + ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .binary) + ")"
        }
        rebuildDevices()
        accountList.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for account in accounts {
            let current = account.id == currentID
            let name = NSTextField(labelWithString: account.displayName + (current ? " (current)" : ""))
            name.font = current ? Theme.boldFont : Theme.bodyFont
            name.toolTip = "@" + account.username
            var views: [NSView] = [name]
            if !current { views.append(button("Switch") { [weak self] in self?.onSwitch?(account.id) }) }
            views.append(button("Log Out…") { [weak self] in self?.onLogOut?(account.id) })
            accountList.addArrangedSubview(stack(views))
        }
        let add = button("Add Account…") { [weak self] in self?.onAddAccount?() }
        add.isEnabled = accounts.count < AccountStore.maxAccounts
        add.toolTip = add.isEnabled ? nil : "Duhcord keeps up to \(AccountStore.maxAccounts) accounts"
        accountList.addArrangedSubview(add)
        syncFromSettings()
        refreshSavedMediaSummary()
        fitWindow()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// The window fits the selected pane, which grows with the number of accounts and Macs.
    private func fitWindow() {
        guard let window, let item = tabs.tabView.selectedTabViewItem, let content = item.viewController?.view else { return }
        window.title = item.label
        content.layoutSubtreeIfNeeded()
        window.setContentSize(content.fittingSize)
    }

    @objc private func devicesChanged() {
        guard window?.isVisible == true else { return }
        rebuildDevices()
        fitWindow()
    }

    @objc private func savedMediaChanged() {
        refreshSavedMediaSummary()
    }

    private func refreshSavedMediaSummary() {
        let vault = SavedMediaVault.shared
        let count = vault.items.count
        let size = ByteCountFormatter.string(fromByteCount: vault.totalByteSize, countStyle: .file)
        savedMediaSummary.stringValue = "\(count) item\(count == 1 ? "" : "s") · \(size)"
    }

    private func confirmClearSavedMedia() {
        let count = SavedMediaVault.shared.items.count
        guard count > 0, let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Clear Saved Media Library?"
        alert.informativeText = "This removes all \(count) saved GIF\(count == 1 ? "" : "s") and image\(count == 1 ? "" : "s") from your Mac."
        alert.addButton(withTitle: "Clear Library").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn {
                SavedMediaVault.shared.clearAll()
            }
        }
    }

    // MARK: - Private messaging Macs

    private func rebuildDevices() {
        deviceList.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard PrivateChatController.isSupported else {
            deviceList.addArrangedSubview(note("Private messaging needs macOS 14 or later."))
            return
        }
        guard let privateChat else {
            deviceList.addArrangedSubview(note("Log in to see the Macs your private messages go to."))
            return
        }
        guard let code = privateChat.thisMacCode else {
            deviceList.addArrangedSubview(note("Private messaging hasn't been used with this account on this Mac yet."))
            return
        }
        let main = NSTextField(labelWithString: "This Mac (main)")
        main.font = Theme.boldFont
        deviceList.addArrangedSubview(main)
        deviceList.addArrangedSubview(keyCode(code))

        let devices = privateChat.devices
        if devices.isEmpty {
            deviceList.addArrangedSubview(note("No other Macs. When you use private messaging with this account on another "
                                               + "Mac, it appears here for you to approve or deny."))
            return
        }
        for device in devices { deviceList.addArrangedSubview(deviceRow(device, privateChat: privateChat)) }
    }

    private func deviceRow(_ device: PrivateChatController.Device, privateChat: PrivateChatController) -> NSView {
        let added = DateFormatter.localizedString(from: device.added, dateStyle: .medium, timeStyle: .none)
        let kind = device.client == .companion ? "Your Duhcord Private Companion" : "Other Mac"
        let title: String
        switch device.trust {
        case .pending: title = "\(kind) — waiting for approval"
        case .accepted: title = "\(kind) — approved"
        case .rejected: title = "\(kind) — denied"
        }
        let name = NSTextField(labelWithString: title)
        name.toolTip = "First seen \(added)"
        let code = keyCode(device.code)
        // Waiting and denied Macs are greyed out: they get none of your private messages.
        if device.trust != .accepted {
            name.textColor = .secondaryLabelColor
            code.textColor = .tertiaryLabelColor
        }
        let labels = NSStackView(views: [name, code])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 2

        var buttons: [NSView] = []
        let approve = button("Approve…") { [weak self] in self?.confirmApprove(device, privateChat: privateChat) }
        approve.isEnabled = privateChat.canApproveAnotherMac
        approve.toolTip = approve.isEnabled ? nil
            : "Up to \(PrivateChatController.maxOtherMacs) other devices can be approved. Remove one first."
        switch device.trust {
        case .pending:
            buttons = [button("Deny…") { [weak self] in self?.confirmDeny(device, privateChat: privateChat) }, approve]
        case .accepted:
            buttons = [button("Remove…") { [weak self] in self?.confirmDeny(device, privateChat: privateChat) }]
        case .rejected:
            buttons = [approve]
        }
        let row = stack([labels] + buttons)
        row.alignment = .centerY
        return row
    }

    private func confirmApprove(_ device: PrivateChatController.Device, privateChat: PrivateChatController) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        let companion = device.client == .companion
        alert.messageText = companion ? "Approve this Duhcord Private Companion?" : "Approve this Mac?"
        alert.informativeText = (companion
            ? "Only approve a Companion you run yourself (on Vencord, Replugged or BetterDiscord). Its main window shows its "
              + "key code, which must be exactly"
            : "Only approve a Mac you own. Open Duhcord's Settings on it: the code under “This Mac” must be exactly")
            + "\n\n\(device.code)\n\nIt will be able to read every private message you send from now on. Discord "
            + "carries these keys, so a device you don't recognise could be Discord trying to read your messages."
            + (companion ? " The Companion doesn't have Duhcord's protections: on Windows and Linux, other apps on that "
               + "computer could read its key." : "")
            + "\n\nYour safety number with everyone changes, so anyone who verified you will need to compare again."
        alert.addButton(withTitle: "Approve")
        alert.addButton(withTitle: "Cancel")
        present(alert) { privateChat.setTrust(.accepted, forDevice: device.key) }
    }

    private func confirmDeny(_ device: PrivateChatController.Device, privateChat: PrivateChatController) {
        let approved = device.trust == .accepted
        let alert = NSAlert()
        alert.alertStyle = .warning
        let what = device.client == .companion ? "Companion" : "Mac"
        alert.messageText = approved ? "Remove this \(what)?" : "Deny this \(what)?"
        alert.informativeText = (approved ? "It will stop receiving the private messages you send. " : "It won't receive the "
            + "private messages you send. ") + "If it's really yours, it won't be able to read them, and what you send from "
            + "it is marked as not approved here. Duhcord remembers this; you can approve it again later in Settings."
            + (approved ? "\n\nYour safety number with everyone changes, so anyone who verified you will need to compare again." : "")
        alert.addButton(withTitle: approved ? "Remove" : "Deny").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        present(alert) { privateChat.setTrust(.rejected, forDevice: device.key) }
    }

    private func present(_ alert: NSAlert, onConfirm: @escaping () -> Void) {
        guard let window else { return }
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { onConfirm() }
        }
    }

    private func keyCode(_ code: String) -> NSTextField {
        let field = NSTextField(labelWithString: code)
        field.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        field.textColor = .secondaryLabelColor
        field.isSelectable = true
        field.setAccessibilityLabel("Key code " + code)
        return field
    }

    private func note(_ text: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        field.textColor = .secondaryLabelColor
        field.preferredMaxLayoutWidth = 300
        return field
    }

    private func buildUI() {
        notifications.addItems(withTitles: Settings.NotificationLevel.allCases.map(\.title))
        mediaPreviews.addItems(withTitles: Settings.MediaPreviews.allCases.map(\.title))
        mediaPreviews.target = self
        mediaPreviews.action = #selector(changed)
        animateGIFs.addItems(withTitles: Settings.AnimateGIFs.allCases.map(\.title))
        animateGIFs.target = self
        animateGIFs.action = #selector(changed)
        notifications.target = self
        notifications.action = #selector(changed)

        appearancePopup.addItems(withTitles: Settings.AppearanceMode.allCases.map(\.title))
        appearancePopup.target = self
        appearancePopup.action = #selector(changed)
        fontScalePopup.addItems(withTitles: Settings.FontScale.allCases.map(\.title))
        fontScalePopup.target = self
        fontScalePopup.action = #selector(changed)

        limitData.toolTip = "Turns off Discord's data use, tracking and marketing settings on your accounts: usage statistics, "
            + "personalisation, screen reader tracking, game and platform account detection, contact and phone number "
            + "matching, and marketing emails. Applied once per account; change them back in Discord's app if you like."
        compressVideos.toolTip = "Videos are re-encoded with the Mac's hardware encoder so they fit Discord's upload limit "
            + "for your account (10 MB without Nitro). One that already fits is sent at its own quality. Either way, its "
            + "location and other details are left out."
        allowCompanionChat.toolTip = "The Companion lets people on Discord client mods (Vencord, BetterDiscord, Replugged) chat privately with you. "
            + "It doesn't have Duhcord's Mac protections, so you approve each Companion key yourself."
        [sound, dockBadge, compact, showClanTags, showNameplates, use24HourCheck, showRoleColorsCheck,
         developerModeCheck, checkForUpdates, sendTyping, limitData, allowCompanionChat, compressVideos].forEach {
            $0.target = self
            $0.action = #selector(changed)
        }

        // Audio controls setup
        inputDevicePopup.target = self
        inputDevicePopup.action = #selector(audioChanged)
        outputDevicePopup.target = self
        outputDevicePopup.action = #selector(audioChanged)
        [inputVolumeSlider, outputVolumeSlider, vadSlider].forEach {
            $0.target = self
            $0.action = #selector(audioChanged)
            $0.isContinuous = true
            $0.translatesAutoresizingMaskIntoConstraints = false
            $0.widthAnchor.constraint(equalToConstant: 240).isActive = true
        }
        [inputDevicePopup, outputDevicePopup].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            $0.widthAnchor.constraint(equalToConstant: 240).isActive = true
        }
        inputModeControl.target = self
        inputModeControl.action = #selector(audioChanged)
        voiceProcessingCheck.target = self
        voiceProcessingCheck.action = #selector(audioChanged)
        testMicButton.bezelStyle = .rounded
        testMicButton.controlSize = .small
        testMicButton.target = self
        testMicButton.action = #selector(toggleMicTest)
        micMeter.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            micMeter.widthAnchor.constraint(equalToConstant: 240),
            micMeter.heightAnchor.constraint(equalToConstant: 12),
        ])

        // Keybind recorders
        muteRecorder.onChange = { kb in Settings.muteKeybind = kb }
        deafenRecorder.onChange = { kb in Settings.deafenKeybind = kb }
        pttRecorder.onChange = { kb in Settings.pttKeybind = kb }
        accessibilityLabel.font = Theme.smallFont
        accessibilityLabel.preferredMaxLayoutWidth = 310

        accountList.orientation = .vertical
        accountList.alignment = .leading
        accountList.spacing = Theme.Spacing.tight
        deviceList.orientation = .vertical
        deviceList.alignment = .leading
        deviceList.spacing = Theme.Spacing.tight

        savedMediaSummary.font = Theme.smallFont
        savedMediaSummary.textColor = .secondaryLabelColor
        let savedMediaControls = stack([
            savedMediaSummary,
            button("Open Folder") {
                NSWorkspace.shared.open(SavedMediaVault.shared.directoryURL)
            },
            button("Clear…") { [weak self] in
                self?.confirmClearSavedMedia()
            },
        ])
        savedMediaControls.alignment = .centerY

        let general = grid([
            [label("Notifications:"), notifications],
            [NSGridCell.emptyContentView, sound],
            [NSGridCell.emptyContentView, dockBadge],
            [label("Images:"), mediaPreviews],
            [label("Animate GIFs:"), animateGIFs],
            [label("Videos:"), compressVideos],
            [label("Saved Media:"), savedMediaControls],
        ])
        general.row(at: 3).topPadding = Theme.Spacing.group

        let appearance = grid([
            [label("Theme:"), appearancePopup],
            [label("Message Text:"), fontScalePopup],
            [label("Time Format:"), use24HourCheck],
            [label("Display:"), showRoleColorsCheck],
            [NSGridCell.emptyContentView, compact],
            [NSGridCell.emptyContentView, showClanTags],
            [NSGridCell.emptyContentView, showNameplates],
            [label("Advanced:"), developerModeCheck],
        ])
        appearance.row(at: 3).topPadding = Theme.Spacing.group
        appearance.row(at: 7).topPadding = Theme.Spacing.group

        let micTestRow = stack([testMicButton])
        let voiceAudio = grid([
            [label("Input Device:"), inputDevicePopup],
            [label("Input Volume:"), inputVolumeSlider],
            [label("Output Device:"), outputDevicePopup],
            [label("Output Volume:"), outputVolumeSlider],
            [label("Input Mode:"), inputModeControl],
            [label("VAD Threshold:"), vadSlider],
            [label("Mic Level:"), micMeter],
            [NSGridCell.emptyContentView, micTestRow],
            [label("Processing:"), voiceProcessingCheck],
        ])
        voiceAudio.row(at: 2).topPadding = Theme.Spacing.tight
        voiceAudio.row(at: 4).topPadding = Theme.Spacing.group

        let accessButtons = stack([
            button("Grant Global Access…") { [weak self] in
                GlobalKeybindManager.shared.promptAccessibilityPermission()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self?.refreshAccessibilityStatus() }
            },
            button("Reload Hotkeys") { [weak self] in
                GlobalKeybindManager.shared.start()
                self?.refreshAccessibilityStatus()
            },
        ])
        let keybinds = grid([
            [label("Toggle Mute:"), muteRecorder],
            [label("Toggle Deafen:"), deafenRecorder],
            [label("Push-to-Talk:"), pttRecorder],
            [label("Global Hotkeys:"), accessibilityLabel],
            [NSGridCell.emptyContentView, accessButtons],
        ])
        keybinds.row(at: 3).topPadding = Theme.Spacing.group

        let accounts = grid([
            [label("Accounts:"), accountList],
        ])

        let privacy = grid([
            [label("Privacy:"), limitData],
            [NSGridCell.emptyContentView, sendTyping],
            [label("Private messages:"), deviceList],
            [NSGridCell.emptyContentView, allowCompanionChat],
        ])
        privacy.row(at: 2).topPadding = Theme.Spacing.group

        let updates = grid([
            [label("Updates:"), checkForUpdates],
        ])

        tabs.tabStyle = .toolbar
        tabs.selectionChanged = { [weak self] item in
            guard let self, let item else { return }
            if (item.identifier as? String) != "voice & audio" {
                self.stopMicTest()
            } else {
                self.reloadAudioDevices()
            }
            if (item.identifier as? String) == "keybinds" {
                self.refreshAccessibilityStatus()
            }
            self.window?.title = item.label
            UserDefaults.standard.set(item.identifier as? String, forKey: Self.lastPaneKey)
            self.fitWindow()
        }
        addPane("General", symbol: "gearshape", grid: general)
        addPane("Appearance", symbol: "paintbrush", grid: appearance)
        addPane("Voice & Audio", symbol: "mic", grid: voiceAudio)
        addPane("Keybinds", symbol: "keyboard", grid: keybinds)
        addPane("Accounts", symbol: "person.2", grid: accounts)
        addPane("Privacy", symbol: "hand.raised", grid: privacy)
        addPane("Updates", symbol: "arrow.down.circle", grid: updates)
        if let remembered = UserDefaults.standard.string(forKey: Self.lastPaneKey),
           let index = tabs.tabViewItems.firstIndex(where: { $0.identifier as? String == remembered }) {
            tabs.selectedTabViewItemIndex = index
        }
        window?.contentViewController = tabs
    }

    private func grid(_ rows: [[NSView]]) -> NSGridView {
        let grid = NSGridView(views: rows)
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = Theme.Spacing.related
        grid.columnSpacing = Theme.Spacing.related
        return grid
    }

    private func addPane(_ title: String, symbol: String, grid: NSGridView) {
        let content = NSView()
        grid.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: Theme.Spacing.edge),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Theme.Spacing.edge),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -Theme.Spacing.edge),
            grid.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -Theme.Spacing.edge),
        ])
        let controller = NSViewController()
        controller.view = content
        let item = NSTabViewItem(viewController: controller)
        item.label = title
        item.identifier = title.lowercased()
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        tabs.addTabViewItem(item)
    }

    private func label(_ text: String) -> NSTextField { NSTextField(labelWithString: text) }

    private func stack(_ views: [NSView]) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .horizontal
        s.spacing = 12
        return s
    }

    private func syncFromSettings() {
        notifications.selectItem(at: Settings.notifications.rawValue)
        sound.state = Settings.notificationSound ? .on : .off
        dockBadge.state = Settings.dockBadge ? .on : .off
        appearancePopup.selectItem(at: Settings.appearanceMode.rawValue)
        fontScalePopup.selectItem(at: Settings.fontScale.rawValue)
        use24HourCheck.state = Settings.use24HourTime ? .on : .off
        showRoleColorsCheck.state = Settings.showRoleColors ? .on : .off
        compact.state = Settings.compactLayout ? .on : .off
        showClanTags.state = Settings.showClanTags ? .on : .off
        showNameplates.state = Settings.showNameplates ? .on : .off
        developerModeCheck.state = Settings.developerMode ? .on : .off
        checkForUpdates.state = Settings.checkForUpdates ? .on : .off
        mediaPreviews.selectItem(at: Settings.mediaPreviews.rawValue)
        sendTyping.state = Settings.sendTypingIndicator ? .on : .off
        allowCompanionChat.state = Settings.allowCompanionChat ? .on : .off
        limitData.state = Settings.limitDiscordData ? .on : .off
        animateGIFs.selectItem(at: Settings.animateGIFs.rawValue)
        compressVideos.state = Settings.compressVideos ? .on : .off
        sound.isEnabled = Settings.notifications != .off
        muteRecorder.keybind = Settings.muteKeybind
        deafenRecorder.keybind = Settings.deafenKeybind
        pttRecorder.keybind = Settings.pttKeybind
        reloadAudioDevices()
        refreshAccessibilityStatus()
    }

    private func reloadAudioDevices() {
        suppressAudioSync = true
        defer { suppressAudioSync = false }
        populateDevicePopup(inputDevicePopup, input: true, selectedUID: Settings.inputDeviceUID)
        populateDevicePopup(outputDevicePopup, input: false, selectedUID: Settings.outputDeviceUID)
        inputVolumeSlider.doubleValue = Settings.inputVolume
        outputVolumeSlider.doubleValue = Settings.outputVolume
        inputModeControl.selectedSegment = Settings.pushToTalk ? 1 : 0
        vadSlider.doubleValue = Settings.vadThreshold
        vadSlider.isEnabled = !Settings.pushToTalk
        micMeter.threshold = CGFloat(Settings.vadThreshold / 0.12)
        voiceProcessingCheck.state = Settings.voiceProcessing ? .on : .off
    }

    private func populateDevicePopup(_ popup: NSPopUpButton, input: Bool, selectedUID: String?) {
        popup.removeAllItems()
        popup.addItem(withTitle: "System Default")
        popup.lastItem?.representedObject = ""
        var matched = selectedUID == nil
        for dev in AudioDevices.devices(input: input) {
            popup.addItem(withTitle: dev.name)
            popup.lastItem?.representedObject = dev.uid
            if dev.uid == selectedUID {
                popup.select(popup.lastItem)
                matched = true
            }
        }
        if !matched, let selectedUID {
            popup.addItem(withTitle: "Unavailable Device")
            popup.lastItem?.representedObject = selectedUID
            popup.select(popup.lastItem)
        } else if selectedUID == nil {
            popup.selectItem(at: 0)
        }
    }

    @objc private func audioChanged() {
        guard !suppressAudioSync else { return }
        let inRaw = inputDevicePopup.selectedItem?.representedObject as? String
        Settings.inputDeviceUID = (inRaw?.isEmpty == false) ? inRaw : nil
        let outRaw = outputDevicePopup.selectedItem?.representedObject as? String
        Settings.outputDeviceUID = (outRaw?.isEmpty == false) ? outRaw : nil
        Settings.inputVolume = inputVolumeSlider.doubleValue
        Settings.outputVolume = outputVolumeSlider.doubleValue
        Settings.pushToTalk = inputModeControl.selectedSegment == 1
        Settings.vadThreshold = vadSlider.doubleValue
        vadSlider.isEnabled = !Settings.pushToTalk
        micMeter.threshold = CGFloat(Settings.vadThreshold / 0.12)
        Settings.voiceProcessing = voiceProcessingCheck.state == .on
    }

    @objc private func toggleMicTest() {
        if testingMic {
            stopMicTest()
        } else {
            startMicTest()
        }
    }

    private func startMicTest() {
        stopMicTest()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else { return }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let ch = buffer.floatChannelData?[0] else { return }
            let count = Int(buffer.frameLength)
            guard count > 0 else { return }
            var sum: Float = 0
            for i in 0..<count { sum += ch[i] * ch[i] }
            let rms = sqrt(sum / Float(count))
            let normalized = min(1.0, CGFloat(rms) / 0.12)
            DispatchQueue.main.async { [weak self] in
                self?.micMeter.level = normalized
            }
        }
        do {
            try engine.start()
            testAudioEngine = engine
            testingMic = true
            testMicButton.title = "Stop Mic Test"
        } catch {
            input.removeTap(onBus: 0)
            testMicButton.title = "Test Available in Call (Sandboxed)"
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                if self?.testingMic == false { self?.testMicButton.title = "Test Microphone" }
            }
        }
    }

    private func stopMicTest() {
        if let engine = testAudioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        testAudioEngine = nil
        testingMic = false
        testMicButton.title = "Test Microphone"
        micMeter.level = 0
    }

    private func refreshAccessibilityStatus() {
        if GlobalKeybindManager.shared.hasAccessibilityPermission {
            accessibilityLabel.stringValue = "Accessibility granted ✓ Global shortcuts work in the background."
            accessibilityLabel.textColor = .systemGreen
        } else {
            accessibilityLabel.stringValue = "Shortcuts work while Duhcord is focused. Grant Accessibility access for global background hotkeys."
            accessibilityLabel.textColor = .secondaryLabelColor
        }
    }

    @objc private func changed() {
        Settings.notifications = Settings.NotificationLevel(rawValue: notifications.indexOfSelectedItem) ?? .directMessagesAndMentions
        Settings.notificationSound = sound.state == .on
        Settings.dockBadge = dockBadge.state == .on
        Settings.appearanceMode = Settings.AppearanceMode(rawValue: appearancePopup.indexOfSelectedItem) ?? .system
        Settings.fontScale = Settings.FontScale(rawValue: fontScalePopup.indexOfSelectedItem) ?? .default
        Settings.use24HourTime = use24HourCheck.state == .on
        Settings.showRoleColors = showRoleColorsCheck.state == .on
        Settings.compactLayout = compact.state == .on
        Settings.showClanTags = showClanTags.state == .on
        Settings.showNameplates = showNameplates.state == .on
        Settings.developerMode = developerModeCheck.state == .on
        Settings.checkForUpdates = checkForUpdates.state == .on
        Settings.mediaPreviews = Settings.MediaPreviews(rawValue: mediaPreviews.indexOfSelectedItem) ?? .always
        Settings.sendTypingIndicator = sendTyping.state == .on
        Settings.allowCompanionChat = allowCompanionChat.state == .on
        let limitWasOn = Settings.limitDiscordData
        Settings.limitDiscordData = limitData.state == .on
        if Settings.limitDiscordData, !limitWasOn { onLimitData?() }
        Settings.animateGIFs = Settings.AnimateGIFs(rawValue: animateGIFs.indexOfSelectedItem) ?? .onHover
        Settings.compressVideos = compressVideos.state == .on
        sound.isEnabled = Settings.notifications != .off
    }

    private func button(_ title: String, action: @escaping () -> Void) -> NSButton {
        let button = ClosureButton(title: title, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .small
        return button
    }
}

private final class SettingsTabViewController: NSTabViewController {
    var selectionChanged: ((NSTabViewItem?) -> Void)?

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        selectionChanged?(tabViewItem)
    }
}

/// A button that runs a closure.
@MainActor
private final class ClosureButton: NSButton {
    private var handler: (() -> Void)?

    convenience init(title: String, action: @escaping () -> Void) {
        self.init(title: title, target: nil, action: nil)
        handler = action
        target = self
        self.action = #selector(run)
    }

    @objc private func run() { handler?() }
}

/// Live microphone RMS bar with visual VAD threshold marker (`V-03`).
@MainActor
private final class MicLevelMeterView: NSView {
    var level: CGFloat = 0 { didSet { needsDisplay = true } }
    var threshold: CGFloat = 0.08 { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let track = NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4)
        NSColor.quaternaryLabelColor.setFill()
        track.fill()

        let clampedLevel = min(1, max(0, level))
        if clampedLevel > 0.005 {
            let fillRect = NSRect(x: 0, y: 0, width: bounds.width * clampedLevel, height: bounds.height)
            let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: 4, yRadius: 4)
            (clampedLevel >= threshold ? NSColor.systemGreen : NSColor.systemOrange).setFill()
            fillPath.fill()
        }

        let markerX = min(bounds.width - 2, max(1, bounds.width * min(1, max(0, threshold))))
        NSColor.labelColor.withAlphaComponent(0.75).setFill()
        NSRect(x: markerX, y: 0, width: 2, height: bounds.height).fill()
    }
}

/// Interactive keyboard shortcut recorder control (`P-04`).
@MainActor
private final class KeybindRecorderControl: NSStackView {
    var onChange: ((Keybind?) -> Void)?
    var keybind: Keybind? { didSet { refreshTitle() } }

    private let recordButton = NSButton(title: "Record Shortcut", target: nil, action: nil)
    private let clearButton = NSButton(title: "Clear", target: nil, action: nil)
    private var recording = false
    nonisolated(unsafe) private var monitor: Any?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        orientation = .horizontal
        spacing = 8
        recordButton.bezelStyle = .rounded
        recordButton.controlSize = .small
        recordButton.target = self
        recordButton.action = #selector(toggleRecord)
        recordButton.translatesAutoresizingMaskIntoConstraints = false
        recordButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 145).isActive = true

        clearButton.bezelStyle = .rounded
        clearButton.controlSize = .small
        clearButton.target = self
        clearButton.action = #selector(clearShortcut)

        addArrangedSubview(recordButton)
        addArrangedSubview(clearButton)
        refreshTitle()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { stopRecording() }
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    private func refreshTitle() {
        if recording {
            recordButton.title = "Press shortcut… (Esc)"
        } else if let keybind {
            recordButton.title = keybind.displayString
        } else {
            recordButton.title = "Record Shortcut"
        }
        clearButton.isEnabled = keybind != nil && !recording
    }

    @objc private func toggleRecord() {
        if recording {
            stopRecording()
            return
        }
        recording = true
        refreshTitle()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 { // Escape cancels recording
                self.stopRecording()
                return nil
            }
            let kb = Keybind(keyCode: event.keyCode, modifiers: event.modifierFlags)
            self.keybind = kb
            self.stopRecording()
            self.onChange?(kb)
            return nil
        }
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = false
        refreshTitle()
    }

    @objc private func clearShortcut() {
        keybind = nil
        onChange?(nil)
    }
}
