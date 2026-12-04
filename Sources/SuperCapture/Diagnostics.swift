import AppKit

/// Append-only runtime log at ~/Library/Logs/SuperTools/runtime.log.
///
/// The app is an accessory (menu bar) process with no console, and `open -a`
/// swallows stdout, so this log is the only way to observe launch-time hotkey
/// registration, permission state, and panel presentation on a real machine.
public enum Diagnostics {
    public static let directory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/SuperTools", isDirectory: true)

    public static let logURL: URL = directory.appendingPathComponent("runtime.log")

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private static let byteLimit = 256 * 1024

    /// File I/O happens here, never on the caller's thread: the log is written
    /// from the main thread on every key press, capture and stitched scroll
    /// frame, and an open/seek/write/close per line showed up as UI hitches.
    private static let queue = DispatchQueue(label: "com.supertools.diagnostics", qos: .utility)

    public static func log(_ message: String) {
        let date = Date()
        queue.async { write(message, at: date) }
    }

    /// Blocks until every queued line is on disk; call before `exit`.
    public static func flush() { queue.sync {} }

    private static func write(_ message: String, at date: Date) {
        let line = "[\(formatter.string(from: date))] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let size = (try? logURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if size > byteLimit {
            try? FileManager.default.removeItem(at: logURL)
        }

        if let handle = try? FileHandle(forWritingTo: logURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: logURL)
        }
    }
}

/// A panel that can take keyboard focus even though it does not activate the app.
public final class KeyablePanel: NSPanel {
    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }
}
