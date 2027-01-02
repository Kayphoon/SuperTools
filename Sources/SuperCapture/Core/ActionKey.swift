import AppKit
import Carbon

/// A key press that confirms a capture or picks a clipboard history entry, with
/// or without modifiers.
///
/// Unlike `NativeShortcut` (a system-wide hotkey, which must carry a real
/// modifier so it cannot swallow ordinary typing), an action key is read only
/// while the capture overlay or the history panel owns the keyboard, so plain
/// `Space` and `Return` are both legal and are the defaults.
public struct ActionKey: Codable, Hashable {
    public let keyCode: Int
    public let modifiers: Int

    public static let imageDefault = ActionKey(keyCode: 49, modifiers: 0) // Space
    public static let textDefault = ActionKey(keyCode: 36, modifiers: 0)  // Return
    public static let lastSelectionDefault = ActionKey(keyCode: 15, modifiers: 512) // ⇧R
    public static let rectangleKey = ActionKey(keyCode: 15, modifiers: 0) // R

    /// Key codes that only exist to modify other keys.
    private static let modifierKeyCodes: Set<Int> = [55, 56, 57, 58, 59, 60, 61, 62, 63]

    public init(keyCode: Int, modifiers: Int) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    public init(keyCode: Int, modifierFlags: NSEvent.ModifierFlags) {
        var carbon = 0
        if modifierFlags.contains(.command) { carbon |= 256 }
        if modifierFlags.contains(.shift) { carbon |= 512 }
        if modifierFlags.contains(.option) { carbon |= 2048 }
        if modifierFlags.contains(.control) { carbon |= 4096 }
        self.keyCode = keyCode
        self.modifiers = carbon
    }

    public func validate() throws {
        guard (0...127).contains(keyCode), modifiers >= 0, modifiers & ~6912 == 0,
              !Self.modifierKeyCodes.contains(keyCode) else {
            throw ActionKeyError.invalidKey
        }
    }

    private var isReturn: Bool { keyCode == 36 || keyCode == 76 }

    public func conflicts(with other: ActionKey) -> Bool {
        modifiers == other.modifiers && (keyCode == other.keyCode || (isReturn && other.isReturn))
    }

    public func matches(_ event: NSEvent) -> Bool {
        conflicts(with: ActionKey(keyCode: Int(event.keyCode), modifierFlags: event.modifierFlags))
    }

    /// Shared by settings, Carbon registration and the local canvas. Return
    /// and keypad Enter must have the same precedence on all three paths.
    public func canRestoreSelection(imageKey: ActionKey, textKey: ActionKey) -> Bool {
        guard (try? validate()) != nil, !conflicts(with: imageKey), !conflicts(with: textKey),
              keyCode != 53, !(123...126).contains(keyCode) else { return false }
        if isReturn && (modifiers == 0 || modifiers & 512 != 0) { return false }
        if self == .imageDefault || (keyCode == 1 && modifiers == 256) { return false } // Space, ⌘S
        if modifiers & 256 != 0 { return keyCode != 8 && keyCode != 6 } // ⌘C, ⌘Z
        // Bare R is an explicit opt-in shared with the rectangle tool.
        // Reserve both cases of M/L/V/P/T, palette keys 1–4 and line widths [ ].
        if modifiers == 0 || modifiers == 512 {
            return ![46, 37, 9, 35, 17, 18, 19, 20, 21, 33, 30].contains(keyCode)
        }
        return true
    }

    public var displayString: String {
        var parts = ""
        if modifiers & 4096 != 0 { parts += "⌃" }
        if modifiers & 2048 != 0 { parts += "⌥" }
        if modifiers & 512 != 0 { parts += "⇧" }
        if modifiers & 256 != 0 { parts += "⌘" }
        let names: [Int: String] = [
            36: "↩", 48: "⇥", 49: "空格", 51: "⌫", 53: "⎋", 76: "⌤"
        ]
        if let name = names[keyCode] { return parts + name }
        if let scalar = UnicodeScalar(keyCodeToCharacter(keyCode)) {
            return parts + String(scalar).uppercased()
        }
        return parts + "键\(keyCode)"
    }

    private func keyCodeToCharacter(_ code: Int) -> Int {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return 0
        }
        let data = unsafeBitCast(property, to: CFData.self)
        let layout = unsafeBitCast(CFDataGetBytePtr(data), to: UnsafePointer<UCKeyboardLayout>.self)
        var deadKey: UInt32 = 0
        var characters = [UniChar](repeating: 0, count: 4)
        var length = 0
        let status = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0,
                                    UInt32(LMGetKbdType()), UInt32(kUCKeyTranslateNoDeadKeysMask),
                                    &deadKey, characters.count, &length, &characters)
        guard status == noErr, length > 0 else { return 0 }
        return Int(characters[0])
    }
}

public enum ActionKeyError: LocalizedError {
    case invalidKey

    public var errorDescription: String? {
        "请按下任意普通按键（可加修饰键），不要只用 Command / Option / Control / Shift 本身。"
    }
}
