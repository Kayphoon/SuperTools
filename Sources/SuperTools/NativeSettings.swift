import AppKit
import Carbon
import SuperCapture
import SuperClipboard

struct NativeShortcut: Codable, Hashable {
    let keyCode: Int
    let modifiers: Int

    static let capture = NativeShortcut(keyCode: 19, modifiers: 768)
    static let history = NativeShortcut(keyCode: 9, modifiers: 768)

    init(keyCode: Int, modifiers: Int) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    init(keyCode: Int, modifierFlags: NSEvent.ModifierFlags) {
        var carbonModifiers = 0
        if modifierFlags.contains(.command) { carbonModifiers |= 256 }
        if modifierFlags.contains(.shift) { carbonModifiers |= 512 }
        if modifierFlags.contains(.option) { carbonModifiers |= 2048 }
        if modifierFlags.contains(.control) { carbonModifiers |= 4096 }
        self.keyCode = keyCode
        self.modifiers = carbonModifiers
    }

    /// macOS virtual key codes for F1–F20. Function keys do not produce ordinary
    /// text input, so they may be bound globally without Command/Option/Control.
    static let functionKeyCodes: Set<Int> = [
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109,
        103, 111, 105, 107, 113, 106, 64, 79, 80, 90
    ]

    var isFunctionKey: Bool {
        Self.functionKeyCodes.contains(keyCode)
    }

    func validate() throws {
        let hasRequiredModifier = (modifiers & 6400 != 0) || isFunctionKey
        guard (0...127).contains(keyCode), modifiers >= 0,
              modifiers & ~6912 == 0, hasRequiredModifier else {
            throw NativeSettingsError.invalidShortcut
        }
    }

    var menuModifiers: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers & 256 != 0 { flags.insert(.command) }
        if modifiers & 512 != 0 { flags.insert(.shift) }
        if modifiers & 2048 != 0 { flags.insert(.option) }
        if modifiers & 4096 != 0 { flags.insert(.control) }
        return flags
    }

    var keyEquivalent: String {
        let special: [Int: Int] = [
            36: 13, 48: 9, 49: 32, 51: 8, 53: 27, 76: 3,
            71: NSClearLineFunctionKey, 115: NSHomeFunctionKey, 117: NSDeleteFunctionKey,
            119: NSEndFunctionKey, 116: NSPageUpFunctionKey, 121: NSPageDownFunctionKey,
            123: NSLeftArrowFunctionKey, 124: NSRightArrowFunctionKey,
            125: NSDownArrowFunctionKey, 126: NSUpArrowFunctionKey,
            122: NSF1FunctionKey, 120: NSF2FunctionKey, 99: NSF3FunctionKey,
            118: NSF4FunctionKey, 96: NSF5FunctionKey, 97: NSF6FunctionKey,
            98: NSF7FunctionKey, 100: NSF8FunctionKey, 101: NSF9FunctionKey,
            109: NSF10FunctionKey, 103: NSF11FunctionKey, 111: NSF12FunctionKey,
            105: NSF13FunctionKey, 107: NSF14FunctionKey, 113: NSF15FunctionKey,
            106: NSF16FunctionKey, 64: NSF17FunctionKey, 79: NSF18FunctionKey,
            80: NSF19FunctionKey, 90: NSF20FunctionKey
        ]
        if let value = special[keyCode], let scalar = UnicodeScalar(value) { return String(scalar) }
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return "" }
        let data = unsafeBitCast(property, to: CFData.self)
        let layout = unsafeBitCast(CFDataGetBytePtr(data), to: UnsafePointer<UCKeyboardLayout>.self)
        var deadKey: UInt32 = 0
        var characters = [UniChar](repeating: 0, count: 4)
        var length = 0
        let status = UCKeyTranslate(layout, UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0,
                                    UInt32(LMGetKbdType()), UInt32(kUCKeyTranslateNoDeadKeysMask),
                                    &deadKey, characters.count, &length, &characters)
        guard status == noErr else { return "" }
        return String(utf16CodeUnits: characters, count: length).lowercased()
    }

    var conflictsWithMenu: Bool {
        menuModifiers == .command && ["q", ","].contains(keyEquivalent)
    }

    var displayString: String {
        var parts = ""
        if modifiers & 4096 != 0 { parts += "⌃" }
        if modifiers & 2048 != 0 { parts += "⌥" }
        if modifiers & 512 != 0 { parts += "⇧" }
        if modifiers & 256 != 0 { parts += "⌘" }
        let specialNames: [Int: String] = [
            36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "⎋", 76: "⌤",
            71: "Clear", 115: "↖", 116: "⇞", 117: "⌦", 119: "↘", 121: "⇟",
            123: "←", 124: "→", 125: "↓", 126: "↑",
            122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
            98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
            105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18",
            80: "F19", 90: "F20"
        ]
        if let name = specialNames[keyCode] { return parts + name }
        let key = keyEquivalent.uppercased()
        return parts + (key.isEmpty ? "Key\(keyCode)" : key)
    }
}

struct NativeSettings: Codable, Equatable {
    var captureShortcut: NativeShortcut = .capture
    var historyShortcut: NativeShortcut = .history
    var imagePersistenceEnabled = false
    /// Active retention policy for clipboard history: limit by storage space
    /// (default for new installs) or by total entry count.
    var clipboardLimitMode: ClipboardLimitMode = .space
    /// Storage cap in decimal MB (50–4096, default 200) used when `clipboardLimitMode == .space`.
    var clipboardStorageLimitMB = ClipboardLimits.defaultStorageLimitMB
    /// Entry-count cap (20–5000, default 200, images and texts counted together)
    /// used when `clipboardLimitMode == .count`.
    var clipboardHistoryLimit = ClipboardLimits.defaultLimit
    var clipboardTextLimit = ClipboardKindLimit()
    var clipboardImageLimit = ClipboardKindLimit()
    var imageKey: ActionKey = .imageDefault
    var textKey: ActionKey = .textDefault
    var lastSelectionKey: ActionKey = .lastSelectionDefault
    /// Paste the selected history entry straight into the app the panel was opened
    /// from. Needs Accessibility; without the grant the entry is only copied.
    var pasteOnSelect = true
    /// Retained for older settings files and the hosted JSON protocol only.
    var keepMenusOpen = false
    /// Keep every hotkey working but stop drawing the status item. A menu bar app
    /// with no icon needs an escape hatch, so launching the app again asks the
    /// running instance to show the icon and the preferences window.
    var hideMenuBarIcon = false
    /// Check GitHub Releases on launch and daily. Verified updates install
    /// automatically once no capture session is active.
    var autoCheckUpdates = true
    var autoDownloadUpdates = true
    /// Keep a daily total of key presses. Off until the user asks for it, and
    /// ignored in hosted mode.
    var keystrokeStatsEnabled = false
    /// Hide the capsule and the fallback icon macOS 27.3 shows while an app uses
    /// System & App Protection Override, for every app. Changes macOS's own settings,
    /// so it is off until the user asks for it, and ignored in hosted mode.
    var hideProtectionOverride = false

    mutating func resolveMenuConflicts() {
        if captureShortcut.conflictsWithMenu {
            captureShortcut = historyShortcut == .capture ? .history : .capture
        }
        if historyShortcut.conflictsWithMenu {
            historyShortcut = captureShortcut == .history ? .capture : .history
        }
    }

    func validate() throws {
        try captureShortcut.validate()
        try historyShortcut.validate()
        try imageKey.validate()
        try textKey.validate()
        try lastSelectionKey.validate()
        guard captureShortcut != historyShortcut else { throw NativeSettingsError.duplicateShortcuts }
        guard !imageKey.conflicts(with: textKey), !lastSelectionKey.conflicts(with: imageKey),
              !lastSelectionKey.conflicts(with: textKey) else {
            throw NativeSettingsError.duplicateActionKeys
        }
        guard lastSelectionKey.canRestoreSelection(imageKey: imageKey, textKey: textKey) else {
            throw NativeSettingsError.reservedCaptureKey
        }
    }

    /// A legacy confirmation key may already use ⇧R. Three distinct, non-tool
    /// shortcuts leave at least one choice free even with both keys customized.
    fileprivate mutating func resetLastSelectionKey() {
        let candidates: [ActionKey] = [
            .lastSelectionDefault,
            ActionKey(keyCode: 48, modifiers: 0),  // Tab
            ActionKey(keyCode: 5, modifiers: 512)  // ⇧G
        ]
        lastSelectionKey = candidates.first {
            $0.canRestoreSelection(imageKey: imageKey, textKey: textKey)
        } ?? .lastSelectionDefault
    }

    // New fields must stay optional so a settings.json written by an older build
    // still loads instead of throwing away the user's hotkeys.
    private enum CodingKeys: String, CodingKey {
        case captureShortcut, historyShortcut, imagePersistenceEnabled,
             clipboardLimitMode, clipboardStorageLimitMB, clipboardHistoryLimit,
             imageKey, textKey, lastSelectionKey, pasteOnSelect, keepMenusOpen, hideMenuBarIcon,
             autoCheckUpdates, autoDownloadUpdates, keystrokeStatsEnabled, hideProtectionOverride
        // Earlier builds used clipboardTextLimit and clipboardImageLimit for bare integers.
        case clipboardTextLimit = "clipboardTextRetention"
        case clipboardImageLimit = "clipboardImageRetention"
    }

    init() {}

    init(captureShortcut: NativeShortcut = .capture,
         historyShortcut: NativeShortcut = .history,
         imagePersistenceEnabled: Bool = false,
         clipboardLimitMode: ClipboardLimitMode = .space,
         clipboardStorageLimitMB: Int = ClipboardLimits.defaultStorageLimitMB,
         clipboardHistoryLimit: Int = ClipboardLimits.defaultLimit,
         imageKey: ActionKey = .imageDefault,
         textKey: ActionKey = .textDefault,
         lastSelectionKey: ActionKey = .lastSelectionDefault,
         pasteOnSelect: Bool = true,
         keepMenusOpen: Bool = false,
         hideMenuBarIcon: Bool = false,
         autoCheckUpdates: Bool = true,
         autoDownloadUpdates: Bool = true,
         keystrokeStatsEnabled: Bool = false,
         hideProtectionOverride: Bool = false) {
        self.captureShortcut = captureShortcut
        self.historyShortcut = historyShortcut
        self.imagePersistenceEnabled = imagePersistenceEnabled
        self.clipboardLimitMode = clipboardLimitMode
        self.clipboardStorageLimitMB = ClipboardLimits.clampedStorageMB(clipboardStorageLimitMB)
        self.clipboardHistoryLimit = ClipboardLimits.clamped(clipboardHistoryLimit)
        self.imageKey = imageKey
        self.textKey = textKey
        self.lastSelectionKey = lastSelectionKey
        self.pasteOnSelect = pasteOnSelect
        self.keepMenusOpen = keepMenusOpen
        self.hideMenuBarIcon = hideMenuBarIcon
        self.autoCheckUpdates = autoCheckUpdates
        self.autoDownloadUpdates = autoDownloadUpdates
        self.keystrokeStatsEnabled = keystrokeStatsEnabled
        self.hideProtectionOverride = hideProtectionOverride
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        captureShortcut = try container.decodeIfPresent(NativeShortcut.self, forKey: .captureShortcut) ?? .capture
        historyShortcut = try container.decodeIfPresent(NativeShortcut.self, forKey: .historyShortcut) ?? .history
        imagePersistenceEnabled = try container.decodeIfPresent(Bool.self, forKey: .imagePersistenceEnabled) ?? false
        clipboardTextLimit = try container.decodeIfPresent(ClipboardKindLimit.self, forKey: .clipboardTextLimit) ?? .init()
        clipboardImageLimit = try container.decodeIfPresent(ClipboardKindLimit.self, forKey: .clipboardImageLimit) ?? .init()
        let decodedMode = try container.decodeIfPresent(ClipboardLimitMode.self, forKey: .clipboardLimitMode)
        let decodedHistoryLimit = try container.decodeIfPresent(Int.self, forKey: .clipboardHistoryLimit)
        let decodedStorageLimitMB = try container.decodeIfPresent(Int.self, forKey: .clipboardStorageLimitMB)
        clipboardHistoryLimit = ClipboardLimits.clamped(decodedHistoryLimit ?? ClipboardLimits.defaultLimit)
        clipboardStorageLimitMB = ClipboardLimits.clampedStorageMB(
            decodedStorageLimitMB ?? ClipboardLimits.defaultStorageLimitMB)
        if let decodedMode {
            clipboardLimitMode = decodedMode
        } else if let decodedHistoryLimit, decodedHistoryLimit != ClipboardLimits.defaultLimit {
            // Preserve customized entry-count caps from earlier versions on upgrade.
            clipboardLimitMode = .count
        } else {
            clipboardLimitMode = .space
        }
        // When only one key is given, the other must not default to the same key.
        let decodedImageKey = try container.decodeIfPresent(ActionKey.self, forKey: .imageKey)
        let decodedTextKey = try container.decodeIfPresent(ActionKey.self, forKey: .textKey)
        let decodedLastSelectionKey = try container.decodeIfPresent(ActionKey.self, forKey: .lastSelectionKey)
        imageKey = decodedImageKey ?? (decodedTextKey == .imageDefault ? .textDefault : .imageDefault)
        textKey = decodedTextKey ?? (decodedImageKey?.conflicts(with: .textDefault) == true ? .imageDefault : .textDefault)
        if let decodedLastSelectionKey {
            lastSelectionKey = decodedLastSelectionKey
        } else {
            resetLastSelectionKey()
        }
        pasteOnSelect = try container.decodeIfPresent(Bool.self, forKey: .pasteOnSelect) ?? true
        keepMenusOpen = try container.decodeIfPresent(Bool.self, forKey: .keepMenusOpen) ?? false
        hideMenuBarIcon = try container.decodeIfPresent(Bool.self, forKey: .hideMenuBarIcon) ?? false
        autoCheckUpdates = try container.decodeIfPresent(Bool.self, forKey: .autoCheckUpdates) ?? true
        autoDownloadUpdates = try container.decodeIfPresent(Bool.self, forKey: .autoDownloadUpdates) ?? true
        keystrokeStatsEnabled = try container.decodeIfPresent(Bool.self, forKey: .keystrokeStatsEnabled) ?? false
        hideProtectionOverride = try container.decodeIfPresent(Bool.self, forKey: .hideProtectionOverride) ?? false
    }
}

/// `settings.json` on disk: the settings plus the revision of the built-in
/// defaults they were saved under. The revision stays out of `NativeSettings`
/// because the hosted JSON protocol shares that type.
///
/// Every save writes every field, so an old file holds the old defaults even if
/// the user never touched them. Files without a revision adopt the new defaults
/// once; anything saved afterwards is the user's own choice and is left alone.
private struct StoredSettings: Codable {
    /// 1: Space copies the image and Return the text (was the reverse), and
    /// picking a history entry pastes it (was copy only).
    /// 2: ⇧R restores the previous capture. Return and keypad Enter now share a binding.
    static let currentDefaultsRevision = 2

    private enum CodingKeys: String, CodingKey { case defaultsRevision }

    var settings: NativeSettings

    init(_ settings: NativeSettings) { self.settings = settings }

    init(from decoder: Decoder) throws {
        settings = try NativeSettings(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let revision = try container.decodeIfPresent(Int.self, forKey: .defaultsRevision) ?? 0
        if revision < 1 {
            // Only the exact old pair is a default; a pair with a recorded key stays.
            let returnKey = ActionKey(keyCode: 36, modifiers: 0)
            let spaceKey = ActionKey(keyCode: 49, modifiers: 0)
            if settings.imageKey == returnKey, settings.textKey == spaceKey {
                settings.imageKey = .imageDefault
                settings.textKey = .textDefault
            }
            settings.pasteOnSelect = true
        }
        if revision < 2 {
            // Older builds allowed distinct Return/Enter codes with identical modifiers.
            // Keep the image binding unless Shift makes this a built-in text command.
            // Plain Space is free in either case and cannot be a valid restore key.
            if settings.imageKey != settings.textKey, settings.imageKey.conflicts(with: settings.textKey) {
                if settings.imageKey.modifiers & 512 != 0 {
                    settings.imageKey = .imageDefault
                } else {
                    settings.textKey = .imageDefault
                }
            }
            // Early builds saved bare R by default and could fall back to P,
            // now reserved for tools. Preserve any other usable customization.
            if settings.lastSelectionKey == .rectangleKey ||
                !settings.lastSelectionKey.canRestoreSelection(imageKey: settings.imageKey, textKey: settings.textKey) {
                settings.resetLastSelectionKey()
            }
        }
    }

    func encode(to encoder: Encoder) throws {
        try settings.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentDefaultsRevision, forKey: .defaultsRevision)
    }
}

struct SettingsStore {
    static let bundleIdentifier = "com.supertools.app"
    let fileURL: URL
    var url: URL { fileURL }

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    init(url: URL) {
        self.fileURL = url
    }

    init(directory: URL) {
        self.fileURL = directory.appendingPathComponent("settings.json")
    }

    init() throws {
        self.fileURL = try Self.defaultURL()
    }

    static func defaultURL() throws -> URL {
        let appSupport = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: false)
        return appSupport.appendingPathComponent(bundleIdentifier, isDirectory: true)
            .appendingPathComponent("settings.json")
    }

    func load() throws -> NativeSettings {
        try loadIfPresent() ?? NativeSettings()
    }

    func loadIfPresent() throws -> NativeSettings? {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        let settings = try JSONDecoder().decode(StoredSettings.self, from: data).settings
        try settings.validate()
        return settings
    }

    func save(_ settings: NativeSettings) throws {
        try settings.validate()
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(StoredSettings(settings))
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}

struct NativeRequest: Decodable {
    let id: Int
    let action: String
    let settings: NativeSettings?
}

struct NativeRequestID: Decodable {
    let id: Int
}

struct NativeResponse: Encodable {
    let id: Int
    let ok: Bool
    var settings: NativeSettings?
    var error: String?
}

enum NativeSettingsError: LocalizedError {
    case reservedMenuShortcut, reservedCaptureKey
    case invalidRequest, invalidShortcut, duplicateShortcuts, duplicateActionKeys, lineTooLong, unavailable

    var errorDescription: String? {
        switch self {
        case .reservedMenuShortcut: return "⌘Q 和 ⌘, 已用于退出和偏好设置，请换一组快捷键。"
        case .reservedCaptureKey: return "该按键已用于截图操作，请避开保存、取字、撤销和工具键。"
        case .invalidRequest: return "设置请求无效。请使用正整数作为请求编号，并指定受支持的操作。"
        case .invalidShortcut: return "请使用 0 到 127 范围内的键码，并至少按住 ⌘、⌥ 或 ⌃ 中的一个键（F1–F20 功能键可单独使用）。仅支持 ⌘、⇧、⌥ 和 ⌃ 修饰键。"
        case .duplicateShortcuts: return "截图和剪贴板历史不能使用同一组快捷键。"
        case .duplicateActionKeys: return "「复制图片」、「识别文字」和「上次截图位置」不能是同一个键。"
        case .lineTooLong: return "设置请求超过单行 8192 字节的上限。"
        case .unavailable: return "剪贴板历史暂不可用。"
        }
    }
}
