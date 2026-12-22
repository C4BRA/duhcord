import AppKit
import ApplicationServices

/// Configurable local & global shortcut descriptor (`P-04`).
struct Keybind: Codable, Equatable, Sendable {
    var keyCode: UInt16
    var modifiersRaw: UInt

    var modifiers: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: modifiersRaw).intersection([.command, .option, .control, .shift])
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
        case 31: return "O"
        case 32: return "U"
        case 34: return "I"
        case 35: return "P"
        case 37: return "L"
        case 38: return "J"
        case 40: return "K"
        case 45: return "N"
        case 46: return "M"
        case 49: return "Space"
        case 50: return "`"
        case 53: return "Esc"
        case 122: return "F1"
        case 120: return "F2"
        case 99: return "F3"
        case 118: return "F4"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 100: return "F8"
        default: return "Key \(code)"
        }
    }
}

/// Manages local + global keyboard shortcuts for Toggle Mute, Toggle Deafen, and Push-to-Talk (`P-04`, `V-03`).
@MainActor
final class GlobalKeybindManager {
    static let shared = GlobalKeybindManager()

    var onToggleMute: (() -> Void)?
    var onToggleDeafen: (() -> Void)?
    var onPushToTalkChanged: ((Bool) -> Void)?

    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var pttHeld = false

    var hasAccessibilityPermission: Bool {
        AXIsProcessTrusted()
    }

    func promptAccessibilityPermission() {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let opts = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    func start() {
        stop()
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event, isGlobal: false) ? nil : event
        }
        if hasAccessibilityPermission {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                Task { @MainActor [weak self] in
                    _ = self?.handle(event, isGlobal: true)
                }
            }
        }
    }

    func stop() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        localMonitor = nil
        globalMonitor = nil
        if pttHeld {
            pttHeld = false
            onPushToTalkChanged?(false)
        }
    }

    private func handle(_ event: NSEvent, isGlobal: Bool) -> Bool {
        // Don't steal bare typing keys inside text inputs unless modifiers are held.
        if !isGlobal, let first = NSApp.keyWindow?.firstResponder, first is NSTextView {
            let mods = event.modifierFlags.intersection([.command, .option, .control])
            if mods.isEmpty { return false }
        }

        if Settings.pushToTalk, let ptt = Settings.pttKeybind {
            if event.type == .keyDown, !event.isARepeat, ptt.matches(event) {
                if !pttHeld {
                    pttHeld = true
                    onPushToTalkChanged?(true)
                }
                return true
            }
            if event.type == .keyUp, event.keyCode == ptt.keyCode, pttHeld {
                pttHeld = false
                onPushToTalkChanged?(false)
                return true
            }
        }

        guard event.type == .keyDown, !event.isARepeat else { return false }
        if let mute = Settings.muteKeybind, mute.matches(event) {
            onToggleMute?()
            return true
        }
        if let deafen = Settings.deafenKeybind, deafen.matches(event) {
            onToggleDeafen?()
            return true
        }
        return false
    }
}
