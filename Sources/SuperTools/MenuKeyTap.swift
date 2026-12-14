import AppKit
import CoreGraphics
import SuperCapture

/// Catches the capture shortcut before an open menu can.
///
/// While any app tracks a menu (a menu bar menu, a status item menu, a
/// context menu), macOS holds back Carbon hot keys: the key press goes to
/// the menu, the menu closes, and only then does `RegisterEventHotKey`
/// deliver the shortcut. By the time `ScreenGrabber` runs, the menu the
/// user wanted in the picture is gone.
///
/// An active session event tap sees the key press before the menu does. It
/// swallows the capture shortcut (the key-down and its key-up), so the menu
/// never hears it and stays open, and starts the capture itself. Every other
/// key passes through untouched.
///
/// An active tap needs the Accessibility permission. Per the app's
/// on-demand permission rule the tap never asks for it: in standalone mode it
/// installs once permission is already granted and quietly rechecks every few
/// seconds so a later grant or revocation takes effect without a relaunch.
/// Carbon stays registered as the primary path.
@MainActor
final class MenuKeyTap {
    var onCapture: (() -> Void)?
    /// Fired when the periodic Accessibility check observes a change in trust
    /// so open UI (such as the Permissions settings page) updates live.
    var onTrustChange: ((Bool) -> Void)?
    /// Returns true when the capture shortcut should still be swallowed even
    /// while SuperTools is active (e.g. while its own status menu is open, so
    /// the shortcut captures that menu instead of closing it via keyEquivalent).
    var allowsInterceptWhileActive: (() -> Bool)?
    private var shortcut: NativeShortcut = .capture
    private var enabled = false
    private var lastObservedTrust: Bool?
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var timer: Timer?
    /// The key whose key-down was swallowed; its key-up is swallowed too, so
    /// the menu does not see half a key stroke.
    private var swallowedKeyCode: Int?

    static let recheckInterval: TimeInterval = 5

    var isInstalled: Bool { port != nil }

    func update(enabled: Bool, shortcut: NativeShortcut) {
        self.shortcut = shortcut
        self.enabled = enabled
        if enabled {
            reconcile()
            startTimer()
        } else {
            timer?.invalidate()
            timer = nil
            lastObservedTrust = nil
            uninstall()
        }
    }

    // MARK: - Matching (pure, unit tested)

    /// Carbon modifier bits (`cmdKey`, `shiftKey`, `optionKey`, `controlKey`)
    /// for the four modifiers a shortcut may use. Caps Lock, Fn and the
    /// numeric-pad flag are ignored, as Carbon ignores them for hot keys.
    nonisolated static func carbonModifiers(_ flags: CGEventFlags) -> Int {
        var modifiers = 0
        if flags.contains(.maskCommand) { modifiers |= 256 }
        if flags.contains(.maskShift) { modifiers |= 512 }
        if flags.contains(.maskAlternate) { modifiers |= 2048 }
        if flags.contains(.maskControl) { modifiers |= 4096 }
        return modifiers
    }

    /// Whether a key press is exactly `shortcut`: same key, same modifiers,
    /// no extra ones (⌘⇧2 must not fire on ⌘⌥⇧2).
    nonisolated static func matches(keyCode: Int, flags: CGEventFlags, shortcut: NativeShortcut) -> Bool {
        keyCode == shortcut.keyCode && carbonModifiers(flags) == shortcut.modifiers
    }

    /// Whether the tap should swallow a matched shortcut given SuperTools'
    /// active state. Normally skipped while active so the settings shortcut
    /// recorder sees the key, unless an exception (such as an open status menu)
    /// is explicitly active.
    nonisolated static func shouldIntercept(isAppActive: Bool, allowsWhileActive: Bool) -> Bool {
        !isAppActive || allowsWhileActive
    }

    // MARK: - Tap lifecycle

    private func startTimer() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: Self.recheckInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcile() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Install the tap when it may run, drop it when the permission is gone
    /// (a tap whose permission was revoked stops receiving events anyway).
    private func reconcile() {
        guard enabled else { return }
        let trusted = AXIsProcessTrusted()
        let trustChanged = lastObservedTrust != trusted
        lastObservedTrust = trusted
        if trusted, port == nil {
            install()
        } else if !trusted, port != nil {
            Diagnostics.log("menu tap: Accessibility revoked, removing tap")
            uninstall()
        } else if let port, !CGEvent.tapIsEnabled(tap: port) {
            CGEvent.tapEnable(tap: port, enable: true)
        }
        if trustChanged {
            onTrustChange?(trusted)
        }
    }

    private func install() {
        let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue) | (CGEventMask(1) << CGEventType.keyUp.rawValue)
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                           options: .defaultTap, eventsOfInterest: mask,
                                           callback: { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let tap = Unmanaged<MenuKeyTap>.fromOpaque(userInfo).takeUnretainedValue()
            // The source is on the main run loop, so this runs on the main thread.
            let swallow = MainActor.assumeIsolated { tap.handle(type: type, event: event) }
            return swallow ? nil : Unmanaged.passUnretained(event)
        }, userInfo: context) else {
            Diagnostics.log("menu tap: tapCreate failed")
            return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        // Common modes include event tracking, so the tap also runs while
        // SuperTools' own status menu is open.
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        self.port = port
        self.source = source
        Diagnostics.log("menu tap: installed for \(shortcut.displayString)")
    }

    private func uninstall() {
        guard let port else { return }
        CGEvent.tapEnable(tap: port, enable: false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(port)
        self.port = nil
        source = nil
        swallowedKeyCode = nil
        Diagnostics.log("menu tap: removed")
    }

    /// Returns true to swallow the event. Must stay quick: the system turns
    /// off a tap whose callback stalls the event stream.
    private func handle(type: CGEventType, event: CGEvent) -> Bool {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return false
        case .keyDown:
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            guard Self.matches(keyCode: keyCode, flags: event.flags, shortcut: shortcut) else { return false }
            // SuperTools itself in front (settings window, shortcut recorder):
            // leave the key to the Carbon hot key and the app's own handlers,
            // except while SuperTools' own status menu is open to be captured.
            guard Self.shouldIntercept(isAppActive: NSApp.isActive,
                                       allowsWhileActive: allowsInterceptWhileActive?() ?? false) else {
                return false
            }
            swallowedKeyCode = keyCode
            if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                Diagnostics.log("menu tap: capture shortcut caught")
                // Off the callback, so the event stream is released at once.
                DispatchQueue.main.async { [weak self] in self?.onCapture?() }
            }
            return true
        case .keyUp:
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            guard keyCode == swallowedKeyCode else { return false }
            swallowedKeyCode = nil
            return true
        default:
            return false
        }
    }
}
