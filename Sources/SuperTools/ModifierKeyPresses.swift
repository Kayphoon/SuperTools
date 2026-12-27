import AppKit
import SuperCapture

/// Tells presses apart from releases and auto-repeat for the keys that the system's
/// key-down total leaves out: modifiers, Caps Lock, and the volume, brightness and
/// playback keys.
///
/// Those arrive as "the flags changed" and as system-defined events, never as
/// key-downs, so nothing here can be a letter. Only which of these keys are down
/// right now is remembered, and only to avoid counting a press twice.
struct ModifierKeyPresses {
    private static let capsLock: UInt16 = 57
    /// Key codes of both sides of each modifier, with the flag they share.
    private static let modifiers: [UInt16: NSEvent.ModifierFlags] = [
        55: .command, 54: .command, 56: .shift, 60: .shift,
        58: .option, 61: .option, 59: .control, 62: .control, 63: .function
    ]

    private var held: Set<UInt16> = []
    private var heldMedia: Set<Int> = []
    private var capsLockOn: Bool
    private var last: (timestamp: TimeInterval, key: UInt16)?

    init(capsLockOn: Bool = false) { self.capsLockOn = capsLockOn }

    /// A `flagsChanged` event. Returns whether a key went down.
    mutating func flagsChanged(key: UInt16, flags: NSEvent.ModifierFlags, timestamp: TimeInterval) -> Bool {
        // The same event can reach both the global and the local monitor.
        if let last, last.timestamp == timestamp, last.key == key { return false }
        last = (timestamp, key)
        // A release that was never seen (another account, a lost event) must not
        // swallow the next press.
        held = held.filter { Self.modifiers[$0].map(flags.contains) ?? false }

        if key == Self.capsLock {
            // One press flips the lock; its release changes nothing.
            defer { capsLockOn = flags.contains(.capsLock) }
            return capsLockOn != flags.contains(.capsLock)
        }
        guard let flag = Self.modifiers[key], flags.contains(flag) else { return false }
        // The flag stays set while the other side is still down, so a second
        // event for a key that is down is its release.
        if held.remove(key) != nil { return false }
        held.insert(key)
        return true
    }

    /// `data1` of a system-defined event with subtype 8 (`NX_SUBTYPE_AUX_CONTROL_BUTTONS`):
    /// key in the high half, then state (0xA down, 0xB up), then the repeat bit.
    mutating func mediaKey(data1: Int) -> Bool {
        let key = (data1 >> 16) & 0xFFFF
        guard (data1 >> 8) & 0xFF == 0xA else {
            heldMedia.remove(key)
            return false
        }
        // A repeat whose first press was missed is still not a new press.
        guard data1 & 1 == 0 else { return false }
        return heldMedia.insert(key).inserted
    }

    mutating func handle(_ event: NSEvent) -> Bool {
        // Hardware events carry no process; programs that synthesise keys do.
        guard event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) ?? 0 == 0 else { return false }
        switch event.type {
        case .flagsChanged:
            return flagsChanged(key: event.keyCode, flags: event.modifierFlags, timestamp: event.timestamp)
        case .systemDefined where event.subtype.rawValue == 8:
            return mediaKey(data1: event.data1)
        default:
            return false
        }
    }
}

/// Watches for those presses while the statistics switch is on.
///
/// `flagsChanged` and `systemDefined` are the only events asked for. Key-downs are
/// deliberately not: they would need a permission and would show what is typed.
@MainActor
final class ModifierKeyMonitor {
    private var presses = ModifierKeyPresses()
    private var monitors: [Any] = []

    func start(_ onPress: @escaping @MainActor () -> Void) {
        stop()
        presses = ModifierKeyPresses(capsLockOn: NSEvent.modifierFlags.contains(.capsLock))
        let events: NSEvent.EventTypeMask = [.flagsChanged, .systemDefined]
        // The global monitor covers other apps, the local one SuperTools itself.
        let global = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] event in
            MainActor.assumeIsolated { if self?.presses.handle(event) == true { onPress() } }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            MainActor.assumeIsolated { if self?.presses.handle(event) == true { onPress() } }
            return event
        }
        monitors = [global, local].compactMap { $0 }
        if global == nil { Diagnostics.log("keystrokes: modifier monitor unavailable") }
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
    }
}
