import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import SuperTools

struct MenuKeyTapTests {
    @Test func testEventFlagsMapToCarbonModifierBits() {
        #expect(MenuKeyTap.carbonModifiers([]) == 0)
        #expect(MenuKeyTap.carbonModifiers([.maskCommand, .maskShift]) == 768)
        #expect(MenuKeyTap.carbonModifiers([.maskAlternate, .maskControl]) == 2048 | 4096)
        // Caps Lock, Fn and the keypad flag never count as modifiers.
        #expect(MenuKeyTap.carbonModifiers([.maskCommand, .maskAlphaShift, .maskSecondaryFn, .maskNumericPad]) == 256)
    }

    @Test func testOnlyTheExactCaptureShortcutMatches() {
        let shortcut = NativeShortcut.capture // ⇧⌘2
        #expect(MenuKeyTap.matches(keyCode: 19, flags: [.maskCommand, .maskShift], shortcut: shortcut))
        #expect(MenuKeyTap.matches(keyCode: 19, flags: [.maskCommand, .maskShift, .maskAlphaShift], shortcut: shortcut))
        // Extra or missing modifiers, or another key, pass through to the menu.
        #expect(!MenuKeyTap.matches(keyCode: 19, flags: [.maskCommand, .maskShift, .maskAlternate], shortcut: shortcut))
        #expect(!MenuKeyTap.matches(keyCode: 19, flags: [.maskCommand], shortcut: shortcut))
        #expect(!MenuKeyTap.matches(keyCode: 20, flags: [.maskCommand, .maskShift], shortcut: shortcut))
        // The same bits as the settings recorder writes for a custom shortcut.
        let custom = NativeShortcut(keyCode: 0, modifierFlags: [.control, .option])
        #expect(MenuKeyTap.matches(keyCode: 0, flags: [.maskControl, .maskAlternate], shortcut: custom))

        // Standalone F1 matches with or without macOS's secondary Fn flag, but not with Command/Shift.
        let f1 = NativeShortcut(keyCode: 122, modifiers: 0)
        #expect(MenuKeyTap.matches(keyCode: 122, flags: [], shortcut: f1))
        #expect(MenuKeyTap.matches(keyCode: 122, flags: [.maskSecondaryFn], shortcut: f1))
        #expect(!MenuKeyTap.matches(keyCode: 122, flags: [.maskCommand], shortcut: f1))
        #expect(!MenuKeyTap.matches(keyCode: 122, flags: [.maskShift], shortcut: f1))
    }

    @Test func testInterceptsWhileActiveOnlyWhenOwnStatusMenuIsOpen() {
        #expect(MenuKeyTap.shouldIntercept(isAppActive: false, allowsWhileActive: false))
        #expect(MenuKeyTap.shouldIntercept(isAppActive: false, allowsWhileActive: true))
        #expect(!MenuKeyTap.shouldIntercept(isAppActive: true, allowsWhileActive: false))
        #expect(MenuKeyTap.shouldIntercept(isAppActive: true, allowsWhileActive: true))
    }

    @Test func testKeepMenusOpenIsOffByDefaultAndSurvivesARoundTrip() throws {
        #expect(NativeSettings().keepMenusOpen == false)
        // A settings.json from an older build has no such key.
        let legacy = Data(#"{"pasteOnSelect":true}"#.utf8)
        #expect(try JSONDecoder().decode(NativeSettings.self, from: legacy).keepMenusOpen == false)
        var settings = NativeSettings()
        settings.keepMenusOpen = true
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(NativeSettings.self, from: data).keepMenusOpen == true)
    }
}
