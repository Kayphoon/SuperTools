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

    /// The previous log, kept when the current one reaches `byteLimit`.
    public static let previousLogURL: URL = directory.appendingPathComponent("runtime.1.log")

    private static func write(_ message: String, at date: Date) {
        let line = "[\(formatter.string(from: date))] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // The size comes from the open file, not from URL resource values,
        // which can be cached on the URL object and go stale. A stale size
        // over the limit deleted the file on every line, and even a correct
        // one threw a whole session's lines away at the limit.
        if let handle = try? FileHandle(forWritingTo: logURL) {
            let size = (try? handle.seekToEnd()) ?? 0
            if size < UInt64(byteLimit) {
                try? handle.write(contentsOf: data)
                try? handle.close()
                return
            }
            try? handle.close()
            rotate()
        }
        try? data.write(to: logURL)
    }

    /// Keeps the full log as the previous one instead of deleting it, so the
    /// lines of a long session (a scroll capture logs every frame) survive.
    private static func rotate() {
        let manager = FileManager.default
        try? manager.removeItem(at: previousLogURL)
        try? manager.moveItem(at: logURL, to: previousLogURL)
    }
}

/// A panel that can take keyboard focus even though it does not activate the app.
public final class KeyablePanel: NSPanel {
    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }
}
