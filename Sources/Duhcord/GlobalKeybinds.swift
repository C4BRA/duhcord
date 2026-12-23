import AppKit
import Carbon.HIToolbox

/// Configurable local & global shortcut descriptor (`P-04`).
struct Keybind: Codable, Equatable, Sendable {
    var keyCode: UInt16
    var modifiersRaw: UInt

    var modifiers: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: modifiersRaw).intersection([.command, .option, .control, .shift])
    }

    var carbonModifiers: UInt32 {
        var flags: UInt32 = 0
        let m = modifiers
        if m.contains(.command) { flags |= UInt32(cmdKey) }
        if m.contains(.option) { flags |= UInt32(optionKey) }
        if m.contains(.control) { flags |= UInt32(controlKey) }
        if m.contains(.shift) { flags |= UInt32(shiftKey) }
        return flags
    }

    init(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        self.keyCode = keyCode
        self.modifiersRaw = modifiers.intersection([.command, .option, .control, .shift]).rawValue
    }

    func matches(_ event: NSEvent) -> Bool {
        event.keyCode == keyCode && event.modifierFlags.intersection([.command, .option, .control, .shift]) == modifiers
    }

    var displayString: String {
        var parts = ""
        let m = modifiers
        if m.contains(.control) { parts += "⌃" }
        if m.contains(.option) { parts += "⌥" }
        if m.contains(.shift) { parts += "⇧" }
        if m.contains(.command) { parts += "⌘" }
        parts += Self.keyName(for: keyCode)
        return parts
    }

    private static func keyName(for code: UInt16) -> String {
        switch code {
        case 0: return "A"
        case 1: return "S"
        case 2: return "D"
        case 3: return "F"
        case 4: return "H"
        case 5: return "G"
        case 6: return "Z"
        case 7: return "X"
        case 8: return "C"
        case 9: return "V"
        case 11: return "B"
        case 12: return "Q"
        case 13: return "W"
        case 14: return "E"
        case 15: return "R"
        case 16: return "Y"
        case 17: return "T"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 22: return "6"
        case 23: return "5"
        case 24: return "="
        case 25: return "9"
        case 26: return "7"
        case 27: return "-"
        case 28: return "8"
        case 29: return "0"
        case 30: return "]"
        case 31: return "O"
        case 32: return "U"
        case 33: return "["
        case 34: return "I"
        case 35: return "P"
        case 36: return "Return"
        case 37: return "L"
        case 38: return "J"
        case 39: return "'"
        case 40: return "K"
        case 41: return ";"
        case 42: return "\\"
        case 43: return ","
        case 44: return "/"
        case 45: return "N"
        case 46: return "M"
        case 47: return "."
        case 48: return "Tab"
        case 49: return "Space"
        case 50: return "`"
        case 51: return "Delete"
        case 53: return "Esc"
        case 122: return "F1"
        case 120: return "F2"
        case 99: return "F3"
        case 118: return "F4"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 100: return "F8"
        case 101: return "F9"
        case 109: return "F10"
        case 103: return "F11"
        case 111: return "F12"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        default: return "Key \(code)"
        }
    }
}

/// Manages local + App Sandbox–compatible global keyboard shortcuts for Toggle Mute, Toggle Deafen,
/// and Push-to-Talk using Carbon `RegisterEventHotKey` (works natively inside App Sandbox without Accessibility).
@MainActor
final class GlobalKeybindManager {
    static let shared = GlobalKeybindManager()

    var onToggleMute: (() -> Void)?
    var onToggleDeafen: (() -> Void)?
    var onPushToTalkChanged: ((Bool) -> Void)?

    /// Paused while the user is actively recording a new shortcut in Settings.
    var isRecordingSuspended = false {
        didSet {
            if isRecordingSuspended { releasePTTIfHeld() }
        }
    }

    private enum HotKeyID: UInt32 {
        case mute = 1
        case deafen = 2
        case ptt = 3
    }

    private static let hotKeySignature: OSType = 0x4448_434B // 'DHCK'

    private var localMonitor: Any?
    private var eventHandlerRef: EventHandlerRef?
    private var registeredRefs: [HotKeyID: EventHotKeyRef] = [:]
    private var settingsObserver: NSObjectProtocol?
    private var resignObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var started = false
    private var pttHeld = false

    /// Carbon global hotkeys work inside macOS App Sandbox with zero Accessibility entitlements.
    var hasGlobalHotkeysReady: Bool { started && eventHandlerRef != nil }

    func start() {
        stop()
        started = true
        installCarbonHandler()
        registerGlobalHotKeys()

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            return self.handleLocal(event) ? nil : event
        }
        settingsObserver = NotificationCenter.default.addObserver(
            forName: Settings.didChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.started else { return }
                if !Settings.pushToTalk { self.releasePTTIfHeld() }
                self.registerGlobalHotKeys()
            }
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                // If PTT wasn't globally registered (e.g. bare key), don't leave mic stuck open when switching apps.
                guard let self, self.registeredRefs[.ptt] == nil else { return }
                self.releasePTTIfHeld()
            }
        }
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.releasePTTIfHeld() }
        }
    }

    func stop() {
        started = false
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        localMonitor = nil
        if let obs = settingsObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = resignObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(obs) }
        settingsObserver = nil
        resignObserver = nil
        sleepObserver = nil
        unregisterGlobalHotKeys()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
        releasePTTIfHeld()
    }

    private func releasePTTIfHeld() {
        guard pttHeld else { return }
        pttHeld = false
        onPushToTalkChanged?(false)
    }

    // MARK: - Carbon Global HotKeys (Sandbox-Safe)

    private func installCarbonHandler() {
        guard eventHandlerRef == nil else { return }
        var specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        let callback: EventHandlerUPP = { _, eventRef, _ in
            guard let eventRef else { return OSStatus(eventNotHandledErr) }
            var hkID = EventHotKeyID()
            let status = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkID
            )
            guard status == noErr, hkID.signature == GlobalKeybindManager.hotKeySignature else {
                return OSStatus(eventNotHandledErr)
            }
            let kind = GetEventKind(eventRef)
            let isPressed = (kind == UInt32(kEventHotKeyPressed))
            let rawID = hkID.id
            Task { @MainActor in
                GlobalKeybindManager.shared.handleCarbonHotKey(rawID: rawID, pressed: isPressed)
            }
            return noErr
        }
        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            specs.count,
            &specs,
            nil,
            &eventHandlerRef
        )
    }

    private func unregisterGlobalHotKeys() {
        for (_, ref) in registeredRefs {
            UnregisterEventHotKey(ref)
        }
        registeredRefs.removeAll()
    }

    private func registerGlobalHotKeys() {
        unregisterGlobalHotKeys()
        // Only register shortcuts with a modifier or function key globally so plain typing keys aren't hijacked system-wide.
        if let mute = Settings.muteKeybind, isSafeForGlobalRegistration(mute) {
            register(mute, id: .mute)
        }
        if let deafen = Settings.deafenKeybind, isSafeForGlobalRegistration(deafen) {
            register(deafen, id: .deafen)
        }
        if Settings.pushToTalk, let ptt = Settings.pttKeybind, isSafeForGlobalRegistration(ptt) {
            register(ptt, id: .ptt)
        }
    }

    private func isSafeForGlobalRegistration(_ bind: Keybind) -> Bool {
        if !bind.modifiers.isEmpty { return true }
        // Bare F1–F12 keys are safe to register globally; bare letters/backtick remain in-app only.
        return [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111].contains(bind.keyCode)
    }

    private func register(_ bind: Keybind, id: HotKeyID) {
        var ref: EventHotKeyRef?
        let hkID = EventHotKeyID(signature: Self.hotKeySignature, id: id.rawValue)
        let status = RegisterEventHotKey(
            UInt32(bind.keyCode),
            bind.carbonModifiers,
            hkID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            registeredRefs[id] = ref
        }
    }

    private func handleCarbonHotKey(rawID: UInt32, pressed: Bool) {
        guard !isRecordingSuspended, let id = HotKeyID(rawValue: rawID) else { return }
        switch id {
        case .mute:
            if pressed { onToggleMute?() }
        case .deafen:
            if pressed { onToggleDeafen?() }
        case .ptt:
            guard Settings.pushToTalk else {
                releasePTTIfHeld()
                return
            }
            if pressed && !pttHeld {
                pttHeld = true
                onPushToTalkChanged?(true)
            } else if !pressed && pttHeld {
                pttHeld = false
                onPushToTalkChanged?(false)
            }
        }
    }

    // MARK: - Local In-App Monitor (Fallback for Bare Keys)

    private func handleLocal(_ event: NSEvent) -> Bool {
        guard !isRecordingSuspended else { return false }

        // Always handle PTT release BEFORE text-input guards so releasing PTT never leaves mic stuck open.
        if event.type == .keyUp, pttHeld, let ptt = Settings.pttKeybind, event.keyCode == ptt.keyCode {
            if registeredRefs[.ptt] == nil {
                pttHeld = false
                onPushToTalkChanged?(false)
                return true
            }
            return false
        }

        // Don't steal bare typing keys inside text inputs unless modifiers are held.
        if let first = NSApp.keyWindow?.firstResponder, first is NSTextView {
            let mods = event.modifierFlags.intersection([.command, .option, .control])
            if mods.isEmpty { return false }
        }

        // Shortcuts already handled by Carbon global hotkeys shouldn't double-fire locally.
        if Settings.pushToTalk, registeredRefs[.ptt] == nil, let ptt = Settings.pttKeybind {
            if event.type == .keyDown, !event.isARepeat, ptt.matches(event) {
                if !pttHeld {
                    pttHeld = true
                    onPushToTalkChanged?(true)
                }
                return true
            }
        }

        guard event.type == .keyDown, !event.isARepeat else { return false }
        if registeredRefs[.mute] == nil, let mute = Settings.muteKeybind, mute.matches(event) {
            onToggleMute?()
            return true
        }
        if registeredRefs[.deafen] == nil, let deafen = Settings.deafenKeybind, deafen.matches(event) {
            onToggleDeafen?()
            return true
        }
        return false
    }
}
