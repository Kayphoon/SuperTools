// Adapted from Disbar (https://github.com/stuible/disbar), MIT License,
// Copyright (c) 2026 Josh Stuible. Full notice in THIRD_PARTY_NOTICES.md.

import Foundation
import SuperCapture

/// What one line of the unified log means for the indicators.
enum OverrideLogEvent: Equatable {
    /// The log stream is attached; lines from here on are not missed.
    case attached
    /// MenuBarAgent reports an active Live Activity.
    case liveActivityActive
    /// MenuBarAgent registered a scene for the fallback icon. `scene` names the
    /// icon and `agent` is MenuBarAgent's pid: both the same means the same icon.
    case iconRegistered(scene: String, agent: Int32, isSnapshot: Bool)
    /// MenuBarAgent created a status item. The line does not say whose; it is the
    /// fallback icon's when it follows that icon's registration.
    case statusItemCreated
    case iconUnregistered
    /// AXVisualSupportAgent put its icon up, or took it away (as when the screen locks).
    case iconShownByOwner
    case iconRemovedByOwner
    /// MenuBarAgent noticed a change of Control Center's list.
    case allowlistChanged

    static let predicate = #"(process == "MenuBarAgent" AND ((category == "SystemItemMenuBarPreferences" AND eventMessage CONTAINS "trackedApplications") OR (category == "ProcessWorkspace" AND eventMessage CONTAINS "AXVisualSupportAgent" AND eventMessage CONTAINS "com.apple.appkit.status-items:" AND (eventMessage CONTAINS "Registered new scene" OR eventMessage CONTAINS "Unregistering scene")) OR (category == "liveActivities" AND eventMessage CONTAINS "active") OR (category == "statusItems" AND eventMessage CONTAINS "Creating status item"))) OR (process == "AXVisualSupportAgent" AND (eventMessage CONTAINS "Showing the menu extra" OR eventMessage CONTAINS "Removed the menu extra"))"#

    private static let sceneMarker = "com.apple.appkit.status-items:"

    /// Parses a line of `log stream --style compact`.
    init?(line: String) {
        // The header repeats the predicate, so it must be recognised before anything else.
        if line.hasPrefix("Filtering the log data") {
            self = .attached
            return
        }
        if line.contains(" AXVisualSupportAgent[") {
            if line.contains("Showing the menu extra") { self = .iconShownByOwner; return }
            if line.contains("Removed the menu extra") { self = .iconRemovedByOwner; return }
            return nil
        }
        guard let agent = Self.pid(of: "MenuBarAgent", in: line) else { return nil }
        if line.contains(OverrideTarget.agentID), let marker = line.range(of: Self.sceneMarker) {
            if line.contains("Registered new scene") {
                // "status-items:<UUID>" and variants "status-items:<UUID>-Snapshot-…" are one icon.
                self = .iconRegistered(scene: String(line[marker.upperBound...].prefix(36)), agent: agent,
                                       isSnapshot: line.contains("Snapshot-"))
                return
            }
            if line.contains("Unregistering scene") { self = .iconUnregistered; return }
        }
        if line.contains("Preferences: changed 'trackedApplications'") { self = .allowlistChanged; return }
        if line.contains("Creating status item") { self = .statusItemCreated; return }
        if line.contains(": active") { self = .liveActivityActive; return }
        return nil
    }

    private static func pid(of process: String, in line: String) -> Int32? {
        guard let prefix = line.range(of: " \(process)["),
              let end = line[prefix.upperBound...].firstIndex(where: { $0 == ":" || $0 == "]" }) else { return nil }
        return Int32(line[prefix.upperBound..<end])
    }
}

/// Runs `/usr/bin/log stream` while the feature is on. Nothing is stored; lines
/// that do not concern the indicators are filtered out by the system.
final class OverrideLogStream: @unchecked Sendable {
    /// Called on the reader's own queue, in log order.
    private let onEvent: (OverrideLogEvent) -> Void
    /// Called when the stream ended and lines may be missed from now on.
    private let onLost: () -> Void
    private let queue = DispatchQueue(label: "com.supertools.override.log", qos: .userInteractive)
    // Everything below is only touched on `queue`.
    private var process: Process?
    private var buffer = Data()
    private var wanted = false
    private var restarts = 0

    init(onEvent: @escaping (OverrideLogEvent) -> Void, onLost: @escaping () -> Void) {
        self.onEvent = onEvent
        self.onLost = onLost
    }

    deinit {
        if let process, process.isRunning { process.terminate() }
    }

    func start() {
        queue.async { [self] in
            guard !wanted else { return }
            wanted = true
            restarts = 0
            launch()
        }
    }

    /// Returns once the `log` process has been told to end.
    func stop() {
        queue.sync {
            wanted = false
            if let process, process.isRunning { process.terminate() }
            process = nil
        }
    }

    private func launch() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = ["stream", "--style", "compact", "--level", "default",
                             "--predicate", OverrideLogEvent.predicate]
        // A new icon has to be caught within a quarter of a second while the Mac is busy waking.
        process.qualityOfService = .userInteractive
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        buffer.removeAll()
        let output = pipe.fileHandleForReading
        let reader = DispatchSource.makeReadSource(fileDescriptor: output.fileDescriptor, queue: queue)
        reader.setEventHandler { [weak self, weak process] in
            let data = output.availableData
            guard !data.isEmpty else {
                reader.cancel()
                return
            }
            guard let self, let process, self.process === process else { return }
            self.consume(data)
        }
        // Also breaks the cycle through the event handler.
        reader.setCancelHandler {
            reader.setEventHandler(handler: nil)
            try? output.close()
        }
        process.terminationHandler = { [weak self] ended in
            self?.queue.async { self?.ended(ended) }
        }
        do {
            try process.run()
            self.process = process
            reader.activate()
        } catch {
            Diagnostics.log("override: log stream not started (\(error.localizedDescription))")
            reader.activate()
            reader.cancel()
            retry()
        }
    }

    private func ended(_ ended: Process) {
        guard process === ended else { return }
        process = nil
        Diagnostics.log("override: log stream ended (status \(ended.terminationStatus))")
        onLost()
        retry()
    }

    private func retry() {
        guard wanted else { return }
        restarts += 1
        let delay = min(pow(2, Double(restarts)), 300)
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.wanted, self.process == nil else { return }
            self.launch()
        }
    }

    private func consume(_ data: Data) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...newline)
            guard let event = OverrideLogEvent(line: line) else { continue }
            if event == .attached { restarts = 0 }
            onEvent(event)
        }
        // Never a whole line of ours; do not let it grow.
        if buffer.count > 1 << 20 { buffer.removeAll() }
    }
}
