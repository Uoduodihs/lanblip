import AppKit
import Carbon
import Foundation
import ServiceManagement

// MARK: - HotKey Actions & Key Combos

enum HotKeyAction: String, CaseIterable, Codable, Sendable {
    case screenshot
    case cameraPreview
    case pinClipboard
    case screenRecording

    var id: UInt32 {
        switch self {
        case .screenshot: return 1
        case .cameraPreview: return 2
        case .pinClipboard: return 3
        case .screenRecording: return 4
        }
    }

    var title: String {
        switch self {
        case .screenshot: return "区域截屏与标注"
        case .cameraPreview: return "相机预览快拍"
        case .pinClipboard: return "剪贴板贴图"
        case .screenRecording: return "录屏 / GIF（开始与停止）"
        }
    }

    var shortTitle: String {
        switch self {
        case .screenshot: return "截屏"
        case .cameraPreview: return "相机"
        case .pinClipboard: return "贴图"
        case .screenRecording: return "录屏"
        }
    }

    var defaultCombo: HotKeyCombo {
        switch self {
        case .screenshot: return HotKeyCombo(keyCode: UInt32(kVK_F1), modifiers: 0)
        case .cameraPreview: return HotKeyCombo(keyCode: UInt32(kVK_F2), modifiers: 0)
        case .pinClipboard: return HotKeyCombo(keyCode: UInt32(kVK_F3), modifiers: 0)
        case .screenRecording: return HotKeyCombo(keyCode: UInt32(kVK_F4), modifiers: 0)
        }
    }
}

enum HotKeyPreset: CaseIterable, Sendable {
    case functionKeys
    case optionNumbers
    case commandShiftNumbers

    var title: String {
        switch self {
        case .functionKeys: return "F1 – F4（默认）"
        case .optionNumbers: return "⌥1 – ⌥4（MacBook 推荐）"
        case .commandShiftNumbers: return "⌘⇧1 – ⌘⇧4"
        }
    }

    func combo(for action: HotKeyAction) -> HotKeyCombo {
        switch self {
        case .functionKeys:
            return action.defaultCombo
        case .optionNumbers:
            let opt = UInt32(optionKey)
            switch action {
            case .screenshot: return HotKeyCombo(keyCode: UInt32(kVK_ANSI_1), modifiers: opt)
            case .cameraPreview: return HotKeyCombo(keyCode: UInt32(kVK_ANSI_2), modifiers: opt)
            case .pinClipboard: return HotKeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: opt)
            case .screenRecording: return HotKeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: opt)
            }
        case .commandShiftNumbers:
            let mods = UInt32(cmdKey | shiftKey)
            switch action {
            case .screenshot: return HotKeyCombo(keyCode: UInt32(kVK_ANSI_1), modifiers: mods)
            case .cameraPreview: return HotKeyCombo(keyCode: UInt32(kVK_ANSI_2), modifiers: mods)
            case .pinClipboard: return HotKeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: mods)
            case .screenRecording: return HotKeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: mods)
            }
        }
    }
}

struct HotKeyCombo: Equatable, Hashable, Codable, Sendable {
    let keyCode: UInt32
    /// Carbon modifier mask: cmdKey / shiftKey / optionKey / controlKey
    let modifiers: UInt32

    static let functionKeyCodes: Set<UInt32> = [
        UInt32(kVK_F1), UInt32(kVK_F2), UInt32(kVK_F3), UInt32(kVK_F4),
        UInt32(kVK_F5), UInt32(kVK_F6), UInt32(kVK_F7), UInt32(kVK_F8),
        UInt32(kVK_F9), UInt32(kVK_F10), UInt32(kVK_F11), UInt32(kVK_F12),
        UInt32(kVK_F13), UInt32(kVK_F14), UInt32(kVK_F15), UInt32(kVK_F16),
        UInt32(kVK_F17), UInt32(kVK_F18), UInt32(kVK_F19), UInt32(kVK_F20),
    ]

    var isFunctionKey: Bool {
        Self.functionKeyCodes.contains(keyCode)
    }

    var displayString: String {
        var parts = ""
        if modifiers & UInt32(controlKey) != 0 { parts += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { parts += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { parts += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { parts += "⌘" }
        parts += Self.keyName(for: keyCode)
        return parts
    }

    /// Build a validated global shortcut combo from an NSEvent keyDown.
    /// Returns nil for bare modifier keys or unsafe unmodified regular keys.
    static func from(event: NSEvent) -> HotKeyCombo? {
        let code = UInt32(event.keyCode)
        // Ignore pure modifier key presses
        let modifierOnlyCodes: Set<UInt32> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]
        if modifierOnlyCodes.contains(code) {
            return nil
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var carbonMods: UInt32 = 0
        if flags.contains(.command) { carbonMods |= UInt32(cmdKey) }
        if flags.contains(.shift) { carbonMods |= UInt32(shiftKey) }
        if flags.contains(.option) { carbonMods |= UInt32(optionKey) }
        if flags.contains(.control) { carbonMods |= UInt32(controlKey) }

        let hasPrimaryModifier = (carbonMods & UInt32(cmdKey | optionKey | controlKey)) != 0
        let isFKey = functionKeyCodes.contains(code)

        // Regular keys must include Cmd/Opt/Ctrl so typing is never hijacked
        guard isFKey || hasPrimaryModifier else {
            return nil
        }
        return HotKeyCombo(keyCode: code, modifiers: carbonMods)
    }

    static func keyName(for keyCode: UInt32) -> String {
        switch Int(keyCode) {
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        case kVK_F13: return "F13"
        case kVK_F14: return "F14"
        case kVK_F15: return "F15"
        case kVK_F16: return "F16"
        case kVK_F17: return "F17"
        case kVK_F18: return "F18"
        case kVK_F19: return "F19"
        case kVK_F20: return "F20"
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        case kVK_Space: return "Space"
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_ForwardDelete: return "⌦"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_ANSI_Minus: return "-"
        case kVK_ANSI_Equal: return "="
        case kVK_ANSI_LeftBracket: return "["
        case kVK_ANSI_RightBracket: return "]"
        case kVK_ANSI_Semicolon: return ";"
        case kVK_ANSI_Quote: return "'"
        case kVK_ANSI_Comma: return ","
        case kVK_ANSI_Period: return "."
        case kVK_ANSI_Slash: return "/"
        case kVK_ANSI_Backslash: return "\\"
        case kVK_ANSI_Grave: return "`"
        default: return "Key(\(keyCode))"
        }
    }
}

// MARK: - Launch at Login (macOS 14+ SMAppService)

@MainActor
enum LaunchAtLoginController {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static var statusDescription: String {
        switch SMAppService.mainApp.status {
        case .enabled:
            return "已开启"
        case .requiresApproval:
            return "需在「系统设置 → 通用 → 登录项」中允许"
        case .notRegistered:
            return "未开启"
        case .notFound:
            return "仅在 .app 安装包运行时可用"
        @unknown default:
            return "未知状态"
        }
    }

    static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}

// MARK: - AppPreferences

@MainActor
final class AppPreferences {
    static let shared = AppPreferences()

    static let didChangeNotification = Notification.Name("com.lanblip.preferences.didChange")
    static let hotKeysDidChangeNotification = Notification.Name("com.lanblip.preferences.hotKeysDidChange")

    private let ud = UserDefaults.standard

    private enum Keys {
        static let hasCompletedOnboarding = "com.lanblip.onboarding.completed.v1"
        static let defaultSaveDirectoryPath = "com.lanblip.save.directory.v1"
        static let hotKeys = "com.lanblip.hotkeys.v1"

        static let showHUDOnCopy = "com.lanblip.capture.showHUDOnCopy.v1"
        static let playSoundOnCopy = "com.lanblip.capture.playSoundOnCopy.v1"
        static let includeCursorInScreenshot = "com.lanblip.capture.includeCursor.v1"
        static let rememberAnnotationStyle = "com.lanblip.capture.rememberAnnotationStyle.v1"
        static let savedToolSettings = "com.lanblip.capture.toolSettings.v1"

        static let preferredCamera = "com.lanblip.camera.preferred.v1"
        static let mirrorCameraPreview = "com.lanblip.camera.mirrorPreview.v1"
        static let preferredMicrophoneID = "com.lanblip.recording.preferredMicID.v1"

        static let pipShape = "com.lanblip.pip.shape.v1"
        static let pipDiameter = "com.lanblip.pip.diameter.v1"
        static let pipMirrored = "com.lanblip.pip.mirrored.v1"

        static let lastExportFormat = "com.lanblip.export.format.v1"
        static let lastGifFPS = "com.lanblip.export.gifFPS.v1"
        static let lastGifMaxWidth = "com.lanblip.export.gifMaxWidth.v1"
        static let lastGifSpeed = "com.lanblip.export.gifSpeed.v1"
        static let lastGifEnginePreference = "com.lanblip.export.gifEngine.v1"
        static let lastMp4Speed = "com.lanblip.export.mp4Speed.v1"
        static let customFfmpegPath = "com.lanblip.export.customFfmpegPath.v1"
    }

    private init() {}

    // MARK: - App Metadata

    static var appVersionString: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(short) (\(build))"
    }

    static var shortVersionString: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
    }

    // MARK: - Onboarding

    var hasCompletedOnboarding: Bool {
        get { ud.bool(forKey: Keys.hasCompletedOnboarding) }
        set { ud.set(newValue, forKey: Keys.hasCompletedOnboarding) }
    }

    // MARK: - Save Directory

    var defaultSaveDirectoryPath: String? {
        get { ud.string(forKey: Keys.defaultSaveDirectoryPath) }
        set {
            if let newValue, !newValue.isEmpty {
                ud.set(newValue, forKey: Keys.defaultSaveDirectoryPath)
            } else {
                ud.removeObject(forKey: Keys.defaultSaveDirectoryPath)
            }
            notifyChange()
        }
    }

    var resolvedSaveDirectoryURL: URL {
        if let path = defaultSaveDirectoryPath, !path.isEmpty {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
    }

    // MARK: - HotKeys

    private struct StoredHotKeys: Codable {
        var entries: [String: HotKeyCombo?]
    }

    private func loadHotKeyMap() -> [HotKeyAction: HotKeyCombo?] {
        var map: [HotKeyAction: HotKeyCombo?] = [:]
        for action in HotKeyAction.allCases {
            map[action] = action.defaultCombo
        }
        guard let data = ud.data(forKey: Keys.hotKeys),
              let decoded = try? JSONDecoder().decode(StoredHotKeys.self, from: data)
        else {
            return map
        }
        for action in HotKeyAction.allCases {
            if let stored = decoded.entries[action.rawValue] {
                map[action] = stored
            }
        }
        return map
    }

    private func saveHotKeyMap(_ map: [HotKeyAction: HotKeyCombo?]) {
        var entries: [String: HotKeyCombo?] = [:]
        for (action, combo) in map {
            entries[action.rawValue] = combo
        }
        if let data = try? JSONEncoder().encode(StoredHotKeys(entries: entries)) {
            ud.set(data, forKey: Keys.hotKeys)
        }
        NotificationCenter.default.post(name: Self.hotKeysDidChangeNotification, object: self)
        notifyChange()
    }

    func hotKey(for action: HotKeyAction) -> HotKeyCombo? {
        loadHotKeyMap()[action] ?? action.defaultCombo
    }

    func setHotKey(_ combo: HotKeyCombo?, for action: HotKeyAction) {
        var map = loadHotKeyMap()
        // If another action already holds the exact same combo, clear that duplicate first
        if let combo {
            for other in HotKeyAction.allCases where other != action {
                if map[other] == combo {
                    map[other] = nil
                }
            }
        }
        map[action] = combo
        saveHotKeyMap(map)
    }

    func applyHotKeyPreset(_ preset: HotKeyPreset) {
        var map: [HotKeyAction: HotKeyCombo?] = [:]
        for action in HotKeyAction.allCases {
            map[action] = preset.combo(for: action)
        }
        saveHotKeyMap(map)
    }

    func displayShortcut(for action: HotKeyAction) -> String {
        hotKey(for: action)?.displayString ?? "未设置"
    }

    // MARK: - Screenshot & Pin

    var showHUDOnCopy: Bool {
        get { ud.object(forKey: Keys.showHUDOnCopy) as? Bool ?? true }
        set { ud.set(newValue, forKey: Keys.showHUDOnCopy); notifyChange() }
    }

    var playSoundOnCopy: Bool {
        get { ud.object(forKey: Keys.playSoundOnCopy) as? Bool ?? false }
        set { ud.set(newValue, forKey: Keys.playSoundOnCopy); notifyChange() }
    }

    var includeCursorInScreenshot: Bool {
        get { ud.object(forKey: Keys.includeCursorInScreenshot) as? Bool ?? false }
        set { ud.set(newValue, forKey: Keys.includeCursorInScreenshot); notifyChange() }
    }

    var rememberAnnotationStyle: Bool {
        get { ud.object(forKey: Keys.rememberAnnotationStyle) as? Bool ?? true }
        set { ud.set(newValue, forKey: Keys.rememberAnnotationStyle); notifyChange() }
    }

    func loadSavedToolSettings() -> ToolSettings {
        guard rememberAnnotationStyle,
              let dict = ud.dictionary(forKey: Keys.savedToolSettings)
        else {
            return ToolSettings()
        }
        var settings = ToolSettings()
        if let size = dict["sizeIndex"] as? Int {
            settings.sizeIndex = min(max(size, 0), 3)
        }
        if let color = dict["colorIndex"] as? Int {
            settings.colorIndex = min(max(color, 0), PaletteColor.snipastePalette.count - 1)
        }
        if let fill = dict["shapeFillMode"] as? String {
            settings.shapeFillMode = (fill == "fill") ? .fill : .stroke
        }
        if let arrow = dict["arrowStyle"] as? String {
            settings.arrowStyle = (arrow == "line") ? .line : .arrow
        }
        if let mosaic = dict["mosaicMode"] as? String {
            settings.mosaicMode = (mosaic == "blur") ? .blur : .pixelate
        }
        if let shape = dict["mosaicShape"] as? String {
            settings.mosaicShape = (shape == "brush") ? .brush : .rect
        }
        if let bold = dict["textBold"] as? Bool {
            settings.textBold = bold
        }
        if let bg = dict["textHasBackground"] as? Bool {
            settings.textHasBackground = bg
        }
        return settings
    }

    func saveToolSettings(_ settings: ToolSettings) {
        guard rememberAnnotationStyle else { return }
        let dict: [String: Any] = [
            "sizeIndex": settings.sizeIndex,
            "colorIndex": settings.colorIndex,
            "shapeFillMode": settings.shapeFillMode == .fill ? "fill" : "stroke",
            "arrowStyle": settings.arrowStyle == .line ? "line" : "arrow",
            "mosaicMode": settings.mosaicMode == .blur ? "blur" : "pixelate",
            "mosaicShape": settings.mosaicShape == .brush ? "brush" : "rect",
            "textBold": settings.textBold,
            "textHasBackground": settings.textHasBackground,
        ]
        ud.set(dict, forKey: Keys.savedToolSettings)
    }

    // MARK: - Camera & Microphone

    var preferredCamera: CameraPreference? {
        get {
            guard let dict = ud.dictionary(forKey: Keys.preferredCamera),
                  let uniqueID = dict["uniqueID"] as? String
            else {
                return nil
            }
            return CameraPreference(
                uniqueID: uniqueID,
                modelID: dict["modelID"] as? String ?? "",
                localizedName: dict["localizedName"] as? String ?? ""
            )
        }
        set {
            if let newValue {
                let dict: [String: Any] = [
                    "uniqueID": newValue.uniqueID,
                    "modelID": newValue.modelID,
                    "localizedName": newValue.localizedName,
                ]
                ud.set(dict, forKey: Keys.preferredCamera)
            } else {
                ud.removeObject(forKey: Keys.preferredCamera)
            }
            notifyChange()
        }
    }

    var mirrorCameraPreview: Bool {
        get { ud.object(forKey: Keys.mirrorCameraPreview) as? Bool ?? false }
        set { ud.set(newValue, forKey: Keys.mirrorCameraPreview); notifyChange() }
    }

    /// nil means follow macOS default microphone
    var preferredMicrophoneID: String? {
        get { ud.string(forKey: Keys.preferredMicrophoneID) }
        set {
            if let newValue, !newValue.isEmpty {
                ud.set(newValue, forKey: Keys.preferredMicrophoneID)
            } else {
                ud.removeObject(forKey: Keys.preferredMicrophoneID)
            }
            notifyChange()
        }
    }

    // MARK: - Camera PiP Preferences

    var pipShape: CameraPiPShape {
        get {
            guard let raw = ud.object(forKey: Keys.pipShape) as? Int,
                  let shape = CameraPiPShape(rawValue: raw)
            else {
                return .circle
            }
            return shape
        }
        set { ud.set(newValue.rawValue, forKey: Keys.pipShape) }
    }

    var pipDiameter: CGFloat {
        get {
            let val = ud.double(forKey: Keys.pipDiameter)
            return val >= 110 ? min(max(CGFloat(val), 110), 340) : 176
        }
        set { ud.set(Double(min(max(newValue, 110), 340)), forKey: Keys.pipDiameter) }
    }

    var pipMirrored: Bool {
        get { ud.object(forKey: Keys.pipMirrored) as? Bool ?? true }
        set { ud.set(newValue, forKey: Keys.pipMirrored) }
    }

    // MARK: - Recording Export Defaults & FFmpeg

    var lastExportFormat: RecordingExportFormat {
        get {
            guard let raw = ud.string(forKey: Keys.lastExportFormat),
                  let fmt = RecordingExportFormat(rawValue: raw)
            else {
                return .gif
            }
            return fmt
        }
        set { ud.set(newValue.rawValue, forKey: Keys.lastExportFormat) }
    }

    var lastGifFPS: Int {
        get {
            let fps = ud.integer(forKey: Keys.lastGifFPS)
            return [10, 15, 20, 24].contains(fps) ? fps : 15
        }
        set { ud.set(newValue, forKey: Keys.lastGifFPS) }
    }

    /// Stored with 0 representing nil ("原始")
    var lastGifMaxWidth: Int? {
        get {
            guard let obj = ud.object(forKey: Keys.lastGifMaxWidth) as? Int else {
                return 960
            }
            return obj <= 0 ? nil : obj
        }
        set {
            ud.set(newValue ?? 0, forKey: Keys.lastGifMaxWidth)
        }
    }

    var lastGifSpeed: Double {
        get {
            let v = ud.double(forKey: Keys.lastGifSpeed)
            return v >= 0.5 ? v : 1.0
        }
        set { ud.set(newValue, forKey: Keys.lastGifSpeed) }
    }

    var lastGifEnginePreference: GifEncoderPreference {
        get {
            guard let raw = ud.string(forKey: Keys.lastGifEnginePreference),
                  let pref = GifEncoderPreference(rawValue: raw)
            else {
                return .auto
            }
            return pref
        }
        set { ud.set(newValue.rawValue, forKey: Keys.lastGifEnginePreference); notifyChange() }
    }

    var lastMp4Speed: Double {
        get {
            let v = ud.double(forKey: Keys.lastMp4Speed)
            return v >= 0.5 ? v : 1.0
        }
        set { ud.set(newValue, forKey: Keys.lastMp4Speed) }
    }

    var customFfmpegPath: String? {
        get { ud.string(forKey: Keys.customFfmpegPath) }
        set {
            if let newValue, !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ud.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Keys.customFfmpegPath)
            } else {
                ud.removeObject(forKey: Keys.customFfmpegPath)
            }
            notifyChange()
        }
    }

    private func notifyChange() {
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }
}
