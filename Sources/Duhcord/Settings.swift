import AppKit
import DuhcordVoiceKit

/// User preferences, stored in UserDefaults. Posts `Settings.didChange` when one actually changes, with the
/// changed key under `keyInfo` in userInfo.
@MainActor
enum Settings {
    static let didChange = Notification.Name("DuhcordSettingsDidChange")
    static let keyInfo = "key"

    enum NotificationLevel: Int, CaseIterable {
        case directMessagesAndMentions = 0
        case mentionsOnly = 1
        case off = 2

        var title: String {
            switch self {
            case .directMessagesAndMentions: return "DMs and mentions"
            case .mentionsOnly: return "Mentions only"
            case .off: return "Off"
            }
        }
    }

    enum MediaPreviews: Int, CaseIterable {
        case always = 0
        case onClick = 1
        case off = 2

        var title: String {
            switch self {
            case .always: return "Always"
            case .onClick: return "Click to load"
            case .off: return "Off"
            }
        }
    }

    enum AnimateGIFs: Int, CaseIterable {
        case onHover = 0
        case whenVisible = 1
        case never = 2

        var title: String {
            switch self {
            case .onHover: return "On hover"
            case .whenVisible: return "When visible"
            case .never: return "Never"
            }
        }
    }

    enum AppearanceMode: Int, CaseIterable {
        case system = 0
        case light = 1
        case dark = 2

        var title: String {
            switch self {
            case .system: return "System"
            case .light: return "Light"
            case .dark: return "Dark"
            }
        }

        var nsAppearance: NSAppearance? {
            switch self {
            case .system: return nil
            case .light: return NSAppearance(named: .aqua)
            case .dark: return NSAppearance(named: .darkAqua)
            }
        }
    }

    enum FontScale: Int, CaseIterable {
        case small = 0
        case `default` = 1
        case large = 2
        case extraLarge = 3

        var title: String {
            switch self {
            case .small: return "Small"
            case .default: return "Default"
            case .large: return "Large"
            case .extraLarge: return "Extra Large"
            }
        }

        var deltaPoints: CGFloat {
            switch self {
            case .small: return -1.5
            case .default: return 0
            case .large: return 2
            case .extraLarge: return 4
            }
        }
    }

    private static let defaults = UserDefaults.standard

    enum Key {
        static let notifications = "notifications"
        static let sound = "notificationSound"
        static let dockBadge = "dockBadge"
        static let compact = "compactMessages"
        static let checkForUpdates = "checkForUpdates"
        static let mediaPreviews = "mediaPreviews"
        static let animateGIFs = "animateGIFs"
        static let sendTyping = "sendTypingIndicator"
        static let allowCompanionChat = "allowCompanionPrivateChat"
        static let limitDiscordData = "limitDiscordData"
        static let compressVideos = "compressVideos"
        static let inputDevice = "inputDeviceUID"
        static let outputDevice = "outputDeviceUID"
        static let inputVolume = "inputVolume"
        static let outputVolume = "outputVolume"
        static let peerVolumes = "peerVolumes"
        static let vadThreshold = "vadThreshold"
        static let pushToTalk = "pushToTalk"
        static let voiceProcessing = "voiceProcessing"
        static let showClanTags = "showClanTags"
        static let showNameplates = "showNameplates"
        static let showRoleColors = "showRoleColors"
        static let appearanceMode = "appearanceMode"
        static let fontScale = "fontScale"
        static let use24HourTime = "use24HourTime"
        static let developerMode = "developerMode"
        static let inspectorVisible = "inspectorVisible"
        static let inspectorMode = "inspectorMode"
        static let collapsedCategories = "collapsedCategories"
        static let collapsedFolders = "collapsedFolders"
        static let hideMutedChannels = "hideMutedChannels"
        static let muteKeybind = "muteKeybind"
        static let deafenKeybind = "deafenKeybind"
        static let pttKeybind = "pttKeybind"
    }

    static func registerDefaults() {
        defaults.register(defaults: [
            Key.notifications: NotificationLevel.directMessagesAndMentions.rawValue,
            Key.sound: true,
            Key.dockBadge: true,
            Key.compact: false,
            Key.checkForUpdates: true,
            Key.mediaPreviews: MediaPreviews.always.rawValue,
            Key.animateGIFs: AnimateGIFs.onHover.rawValue,
            Key.sendTyping: true,
            Key.allowCompanionChat: false,
            Key.limitDiscordData: true,
            Key.compressVideos: true,
            Key.inputVolume: 1.0,
            Key.outputVolume: 1.0,
            Key.vadThreshold: 0.01,
            Key.pushToTalk: false,
            Key.voiceProcessing: true,
            Key.showClanTags: true,
            Key.showNameplates: false,
            Key.showRoleColors: true,
            Key.appearanceMode: AppearanceMode.system.rawValue,
            Key.fontScale: FontScale.default.rawValue,
            Key.use24HourTime: false,
            Key.developerMode: true,
            Key.inspectorVisible: true,
            Key.inspectorMode: "members",
        ])
        NSApp?.appearance = appearanceMode.nsAppearance
    }

    static var notifications: NotificationLevel {
        get { NotificationLevel(rawValue: defaults.integer(forKey: Key.notifications)) ?? .directMessagesAndMentions }
        set { set(newValue.rawValue, for: Key.notifications) }
    }

    static var notificationSound: Bool {
        get { defaults.bool(forKey: Key.sound) }
        set { set(newValue, for: Key.sound) }
    }

    static var dockBadge: Bool {
        get { defaults.bool(forKey: Key.dockBadge) }
        set { set(newValue, for: Key.dockBadge) }
    }

    /// Tighter spacing everywhere: messages, and small sidebar and list rows.
    static var compactLayout: Bool {
        get { defaults.bool(forKey: Key.compact) }
        set { set(newValue, for: Key.compact) }
    }

    /// Images in link previews and attachments.
    static var mediaPreviews: MediaPreviews {
        get { MediaPreviews(rawValue: defaults.integer(forKey: Key.mediaPreviews)) ?? .always }
        set { set(newValue.rawValue, for: Key.mediaPreviews) }
    }

    /// When GIFs move. Videos always wait for a click.
    static var animateGIFs: AnimateGIFs {
        get { AnimateGIFs(rawValue: defaults.integer(forKey: Key.animateGIFs)) ?? .onHover }
        set { set(newValue.rawValue, for: Key.animateGIFs) }
    }

    /// Let others see "… is typing" while you write a message.
    static var sendTypingIndicator: Bool {
        get { defaults.bool(forKey: Key.sendTyping) }
        set { set(newValue, for: Key.sendTyping) }
    }

    static var allowCompanionChat: Bool {
        get { defaults.bool(forKey: Key.allowCompanionChat) }
        set { set(newValue, for: Key.allowCompanionChat) }
    }

    /// Turn off Discord's data collection, tracking and marketing settings on each account (on by default).
    static var limitDiscordData: Bool {
        get { defaults.bool(forKey: Key.limitDiscordData) }
        set { set(newValue, for: Key.limitDiscordData) }
    }

    /// Videos are re-encoded to fit the account's upload limit before they're sent.
    static var compressVideos: Bool {
        get { defaults.bool(forKey: Key.compressVideos) }
        set { set(newValue, for: Key.compressVideos) }
    }

    /// Check GitHub for a new release at launch and once a day.
    static var checkForUpdates: Bool {
        get { defaults.bool(forKey: Key.checkForUpdates) }
        set { set(newValue, for: Key.checkForUpdates) }
    }

    /// Core Audio device ID for the microphone, or nil for the system default.
    static var inputDeviceUID: String? {
        get { VoiceAudioSettings.uid(defaults.string(forKey: Key.inputDevice)) }
        set { setOptional(VoiceAudioSettings.uid(newValue), for: Key.inputDevice) }
    }

    /// Core Audio device ID for the speakers, or nil for the system default.
    static var outputDeviceUID: String? {
        get { VoiceAudioSettings.uid(defaults.string(forKey: Key.outputDevice)) }
        set { setOptional(VoiceAudioSettings.uid(newValue), for: Key.outputDevice) }
    }

    /// Microphone gain inside a call. 1 leaves the audio as it is; nothing here goes louder than that.
    static var inputVolume: Double {
        get { volume(Key.inputVolume) }
        set { set(min(1, max(0, newValue)), for: Key.inputVolume) }
    }

    /// Speaker gain inside a call. This is not the Mac's volume.
    static var outputVolume: Double {
        get { volume(Key.outputVolume) }
        set { set(min(1, max(0, newValue)), for: Key.outputVolume) }
    }

    /// Show subtle Guild/Clan tag pills next to members in the Members List.
    static var showClanTags: Bool {
        get { defaults.bool(forKey: Key.showClanTags) }
        set { set(newValue, for: Key.showClanTags) }
    }

    /// Show Nitro profile nameplate gradients behind rows in the Members List (off by default to preserve HIG vibrancy).
    static var showNameplates: Bool {
        get { defaults.bool(forKey: Key.showNameplates) }
        set { set(newValue, for: Key.showNameplates) }
    }

    static var inspectorVisible: Bool {
        get { defaults.bool(forKey: Key.inspectorVisible) }
        set { defaults.set(newValue, forKey: Key.inspectorVisible) }
    }

    static var inspectorMode: String {
        get { defaults.string(forKey: Key.inspectorMode) ?? "members" }
        set { defaults.set(newValue, forKey: Key.inspectorMode) }
    }

    static var collapsedCategories: Set<String> {
        get { Set(defaults.stringArray(forKey: Key.collapsedCategories) ?? []) }
        set { defaults.set(Array(newValue), forKey: Key.collapsedCategories) }
    }

    static var hiddenMutedGuilds: Set<String> {
        get { Set(defaults.stringArray(forKey: Key.hideMutedChannels) ?? []) }
        set { set(Array(newValue), for: Key.hideMutedChannels) }
    }

    static var collapsedFolders: Set<String> {
        get { Set(defaults.stringArray(forKey: Key.collapsedFolders) ?? []) }
        set { defaults.set(Array(newValue), forKey: Key.collapsedFolders) }
    }

    static var peerVolumes: [String: Float] {
        get {
            guard let raw = defaults.dictionary(forKey: Key.peerVolumes) as? [String: NSNumber] else { return [:] }
            return raw.mapValues { VoiceAudioSettings.peerVolume($0.floatValue) }
        }
        set {
            let clean = newValue.filter { abs($0.value - 1.0) > 0.001 }
            defaults.set(clean, forKey: Key.peerVolumes)
            NotificationCenter.default.post(name: didChange, object: nil, userInfo: [keyInfo: Key.peerVolumes])
        }
    }

    static func peerVolume(for userID: String) -> Float {
        peerVolumes[userID] ?? 1.0
    }

    static func setPeerVolume(_ volume: Float, for userID: String) {
        var map = peerVolumes
        let clamped = VoiceAudioSettings.peerVolume(volume)
        if abs(clamped - 1.0) < 0.001 {
            map.removeValue(forKey: userID)
        } else {
            map[userID] = clamped
        }
        peerVolumes = map
    }

    static var vadThreshold: Double {
        get {
            guard defaults.object(forKey: Key.vadThreshold) != nil else { return 0.01 }
            return Double(VoiceAudioSettings.clampVAD(Float(defaults.double(forKey: Key.vadThreshold))))
        }
        set { set(Double(VoiceAudioSettings.clampVAD(Float(newValue))), for: Key.vadThreshold) }
    }

    static var pushToTalk: Bool {
        get { defaults.bool(forKey: Key.pushToTalk) }
        set { set(newValue, for: Key.pushToTalk) }
    }

    static var voiceProcessing: Bool {
        get { defaults.object(forKey: Key.voiceProcessing) == nil ? true : defaults.bool(forKey: Key.voiceProcessing) }
        set { set(newValue, for: Key.voiceProcessing) }
    }

    static var appearanceMode: AppearanceMode {
        get { AppearanceMode(rawValue: defaults.integer(forKey: Key.appearanceMode)) ?? .system }
        set {
            set(newValue.rawValue, for: Key.appearanceMode)
            NSApp?.appearance = newValue.nsAppearance
        }
    }

    static var fontScale: FontScale {
        get { FontScale(rawValue: defaults.integer(forKey: Key.fontScale)) ?? .default }
        set { set(newValue.rawValue, for: Key.fontScale) }
    }

    static var use24HourTime: Bool {
        get { defaults.bool(forKey: Key.use24HourTime) }
        set { set(newValue, for: Key.use24HourTime) }
    }

    static var showRoleColors: Bool {
        get { defaults.object(forKey: Key.showRoleColors) == nil ? true : defaults.bool(forKey: Key.showRoleColors) }
        set { set(newValue, for: Key.showRoleColors) }
    }

    static var developerMode: Bool {
        get { defaults.object(forKey: Key.developerMode) == nil ? true : defaults.bool(forKey: Key.developerMode) }
        set { set(newValue, for: Key.developerMode) }
    }

    static var muteKeybind: Keybind? {
        get { decodeKeybind(Key.muteKeybind) }
        set { encodeKeybind(newValue, for: Key.muteKeybind) }
    }

    static var deafenKeybind: Keybind? {
        get { decodeKeybind(Key.deafenKeybind) }
        set { encodeKeybind(newValue, for: Key.deafenKeybind) }
    }

    static var pttKeybind: Keybind? {
        get { decodeKeybind(Key.pttKeybind) }
        set { encodeKeybind(newValue, for: Key.pttKeybind) }
    }

    private static func decodeKeybind(_ key: String) -> Keybind? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Keybind.self, from: data)
    }

    private static func encodeKeybind(_ value: Keybind?, for key: String) {
        if let value, let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
        NotificationCenter.default.post(name: didChange, object: nil, userInfo: [keyInfo: key])
    }

    /// Settings that change how messages are laid out.
    static let messageLayoutKeys: Set<String> = [
        Key.compact, Key.mediaPreviews, Key.animateGIFs,
        Key.appearanceMode, Key.fontScale, Key.use24HourTime, Key.showRoleColors,
    ]

    /// Settings the voice helper needs to hear about.
    static let audioKeys: Set<String> = [
        Key.inputDevice, Key.outputDevice, Key.inputVolume, Key.outputVolume,
        Key.peerVolumes, Key.vadThreshold, Key.pushToTalk, Key.voiceProcessing,
    ]

    private static func volume(_ key: String) -> Double {
        guard defaults.object(forKey: key) != nil else { return 1 }
        return min(1, max(0, defaults.double(forKey: key)))
    }

    private static func setOptional(_ value: String?, for key: String) {
        let current = VoiceAudioSettings.uid(defaults.string(forKey: key))
        guard current != value else { return }
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        NotificationCenter.default.post(name: didChange, object: nil, userInfo: [keyInfo: key])
    }

    private static func set<T: Equatable>(_ value: T, for key: String) {
        guard defaults.object(forKey: key) as? T != value else { return }
        defaults.set(value, forKey: key)
        NotificationCenter.default.post(name: didChange, object: nil, userInfo: [keyInfo: key])
    }
}
