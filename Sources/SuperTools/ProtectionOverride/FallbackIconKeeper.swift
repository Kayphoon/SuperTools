// Adapted from Disbar (https://github.com/stuible/disbar), MIT License,
// Copyright (c) 2026 Josh Stuible. Full notice in THIRD_PARTY_NOTICES.md.

import AppKit
import ApplicationServices
import Foundation
import SuperCapture

/// Looks for the fallback icon through Accessibility, which SuperTools may
/// already have for other features. Without it the answer is `unknown`.
enum FallbackIconProbe {
    static func look() -> OverrideIconTracker.Presence {
        guard let agent = NSRunningApplication.runningApplications(withBundleIdentifier: OverrideTarget.agentID).first else {
            return .absent
        }
        guard AXIsProcessTrusted() else { return .unknown }
        let pid = agent.processIdentifier
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(app, "AXExtrasMenuBar" as CFString, &value)
        if status == .noValue { return .absent }
        guard status == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return .unknown }
        var childrenValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(value as! AXUIElement, kAXChildrenAttribute as CFString, &childrenValue) == .success,
              let children = childrenValue as? [AXUIElement] else { return .unknown }

        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.2)
        var isCertain = true
        for child in children {
            // macOS keeps the frame of an icon it removed, so ask what is really there.
            guard let frame = frame(of: child), frame.width > 4, frame.height > 4 else {
                isCertain = false
                continue
            }
            var hit: AXUIElement?
            var owner: pid_t = 0
            guard AXUIElementCopyElementAtPosition(system, Float(frame.midX), Float(frame.midY), &hit) == .success,
                  let hit, AXUIElementGetPid(hit, &owner) == .success else {
                isCertain = false
                continue
            }
            if owner == pid { return .visible }
        }
        return isCertain ? .hidden : .unknown
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var position: CFTypeRef?
        var size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
              let position, let size,
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &rect.origin),
              AXValueGetValue(size as! AXValue, .cgSize, &rect.size) else { return nil }
        return rect
    }
}

/// Keeps the fallback icon out of the menu bar: carries out what
/// `OverrideIconTracker` decides, on one queue.
final class FallbackIconKeeper: @unchecked Sendable {
    private let editor: OverrideSettingsEditor
    private let look: () -> OverrideIconTracker.Presence
    private let onPresence: (OverrideIconTracker.Presence) -> Void
    private let queue = DispatchQueue(label: "com.supertools.override.icon", qos: .userInteractive)
    // Only touched on `queue`.
    private var tracker = OverrideIconTracker()
    private var timers: [OverrideIconTracker.Timer: DispatchWorkItem] = [:]
    private var isRunning = false
    /// Keeps App Nap from delaying an app that shows no window.
    private var activity: NSObjectProtocol?

    /// Signalled straight from the log reader, because a flip blocks `queue`.
    private let flipLock = NSLock()
    private var isCancelled = false
    private var allowlistChanges = 0
    private var removals = 0

    init(editor: OverrideSettingsEditor,
         look: @escaping () -> OverrideIconTracker.Presence = FallbackIconProbe.look,
         onPresence: @escaping (OverrideIconTracker.Presence) -> Void = { _ in }) {
        self.editor = editor
        self.look = look
        self.onPresence = onPresence
    }

    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    func start() {
        setCancelled(false)
        queue.async { [self] in
            guard !isRunning else { return }
            isRunning = true
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                             reason: "隐藏保护覆盖图标")
        }
    }

    /// Ends a flip in progress early; it still finishes with "not allowed".
    func cancel() { setCancelled(true) }

    /// Returns once nothing is written anymore, or after `timeout` if there is one.
    /// The entry is left not allowed.
    func stop(timeout: TimeInterval? = nil) {
        cancel()
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            if isRunning {
                isRunning = false
                timers.values.forEach { $0.cancel() }
                timers = [:]
                if tracker.stop() { _ = editor.setIconAllowed(false) }
                if let activity { ProcessInfo.processInfo.endActivity(activity) }
                activity = nil
            }
            done.signal()
        }
        let limit = timeout.map { DispatchTime.now() + $0 } ?? .distantFuture
        if done.wait(timeout: limit) == .timedOut { Diagnostics.log("override: icon work did not end in time") }
    }

    func handle(_ event: OverrideLogEvent) {
        let time = Self.now()
        flipLock.lock()
        if event == .allowlistChanged { allowlistChanges += 1 }
        if event == .iconUnregistered { removals += 1 }
        flipLock.unlock()
        queue.async { [self] in
            guard isRunning else { return }
            perform(tracker.handle(event, at: time))
        }
    }

    func streamLost() {
        queue.async { [self] in
            guard isRunning else { return }
            perform(tracker.streamLost(at: Self.now()))
        }
    }

    /// Repairs the preferences if macOS changed them and looks at the menu bar.
    func check(completion: @escaping (Result<Void, Error>) -> Void = { _ in }) {
        queue.async { [self] in
            guard isRunning else { return }
            let result = Result { try editor.turnOffIcon(leaveAllowed: tracker.isArmed) }
            completion(result)
            if case .success = result { perform([.look]) }
        }
    }

    // MARK: - On `queue`

    private func perform(_ actions: [OverrideIconTracker.Action]) {
        var pending = actions
        while !pending.isEmpty {
            switch pending.removeFirst() {
            case .setAllowed(let allowed):
                let written = editor.setIconAllowed(allowed)
                Diagnostics.log("override: \(allowed ? "waiting for the next icon" : "icon caught"), written=\(written)")
            case .flip:
                pending += flip()
            case .look:
                let presence = steadyLook()
                onPresence(presence)
                pending += tracker.saw(presence, at: Self.now())
            case .schedule(let timer, let delay):
                timers[timer]?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.isRunning else { return }
                    self.timers[timer] = nil
                    self.perform(self.tracker.fired(timer, at: Self.now()))
                }
                timers[timer] = work
                queue.asyncAfter(deadline: .now() + delay, execute: work)
            case .cancel(let timer):
                timers.removeValue(forKey: timer)?.cancel()
            }
        }
    }

    /// An icon only counts as visible when it is seen twice.
    private func steadyLook() -> OverrideIconTracker.Presence {
        let first = look()
        guard first == .visible else { return first }
        Thread.sleep(forTimeInterval: 0.2)
        return look()
    }

    /// Allowed, then not allowed: MenuBarAgent removes an icon only on that change.
    private func flip() -> [OverrideIconTracker.Action] {
        guard !cancelled() else { return [] }
        let changesBefore = count(\.allowlistChanges)
        // Writing what is already there changes nothing, so no line follows.
        let wasAllowed = editor.isIconAllowed() == true
        guard editor.setIconAllowed(true) else { return tracker.flipped(removed: false, at: Self.now()) }
        let noticed = wait(upTo: wasAllowed ? 0.5 : 3) { self.count(\.allowlistChanges) > changesBefore }
        let removalsBefore = count(\.removals)
        let written = editor.setIconAllowed(false)
        let time = Self.now()
        let unregistered = wait(upTo: 3) { self.count(\.removals) > removalsBefore }
        guard !cancelled() else { return [] }
        // The menu bar redraws a moment after the line is logged.
        if unregistered { Thread.sleep(forTimeInterval: 0.3) }
        let presence = look()
        onPresence(presence)
        let removed: Bool?
        switch presence {
        case .visible: removed = false
        case .absent, .hidden: removed = true
        case .unknown: removed = unregistered ? true : (tracker.isAttached ? false : nil)
        }
        Diagnostics.log("override: flip noticed=\(noticed) unregistered=\(unregistered) written=\(written) icon=\(presence)")
        return tracker.flipped(removed: removed, at: time)
    }

    private func wait(upTo timeout: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = Self.now() + timeout
        while !condition() {
            guard Self.now() < deadline, !cancelled() else { return false }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return true
    }

    // MARK: - Under `flipLock`

    private func setCancelled(_ value: Bool) {
        flipLock.lock()
        isCancelled = value
        flipLock.unlock()
    }

    private func cancelled() -> Bool {
        flipLock.lock()
        defer { flipLock.unlock() }
        return isCancelled
    }

    private func count(_ counter: KeyPath<FallbackIconKeeper, Int>) -> Int {
        flipLock.lock()
        defer { flipLock.unlock() }
        return self[keyPath: counter]
    }
}
