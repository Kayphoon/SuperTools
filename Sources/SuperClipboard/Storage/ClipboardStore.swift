import AppKit
import CryptoKit

public struct ClipboardEntry {
    public enum Kind: String, Codable { case text, image }
    public let id: String
    public let kind: Kind
    public let text: String?
    public internal(set) var ocrText: String?
    public let thumbnail: CGImage?
    public internal(set) var imageURL: URL?
    public internal(set) var createdAt: Date
    /// Bundle identifier of the app that was frontmost when this was first copied.
    public internal(set) var sourceBundleID: String? = nil
}

/// One adjustable cap for the whole history — images and texts counted
/// together, at the user's call (2026-11-26: no per-kind split). The
/// long-standing text cap of 200 is the default. One source of truth — the
/// store clamps with the same helper the settings layer decodes with, so a
/// hand-edited settings file cannot push the store past the range either.
/// Images keep their own disk rules (7 days / 50 MB) regardless of count.
public enum ClipboardLimits {
    public static let range = 20...1000
    public static let defaultLimit = 200

    static func allowsImage(width: Int, height: Int, maxHeight: Int = 16_384) -> Bool {
        width > 0 && height > 0 && width <= 16_384 && height <= maxHeight && width * height <= 64_000_000
    }

    public static func clamped(_ value: Int) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }
}

@MainActor
public final class ClipboardStore {
    public private(set) var entries: [ClipboardEntry] = []
    public private(set) var imagePersistenceEnabled = false
    public private(set) var maxEntries: Int
    public var onError: ((Error) -> Void)?
    private let cache: ImageDiskCache
    private let indexURL: URL
    private let maxTextBytes = 16 * 1024
    private let maxOCRBytes = 32 * 1024

    private struct SavedEntry: Codable {
        let id: String
        let kind: ClipboardEntry.Kind
        let text: String?
        let ocrText: String?
        let createdAt: Date
        let sourceBundleID: String?
    }

    public init(directory: URL,
                historyLimit: Int = ClipboardLimits.defaultLimit) throws {
        maxEntries = ClipboardLimits.clamped(historyLimit)
        cache = ImageDiskCache(directory: directory)
        indexURL = directory.appendingPathComponent("history.json")
        guard FileManager.default.fileExists(atPath: indexURL.path) else { return }
        let size = try indexURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= 8 * 1024 * 1024 else { throw ClipboardError.invalidCache }
        let saved = try JSONDecoder().decode([SavedEntry].self, from: Data(contentsOf: indexURL))
        // Sanity bound against a corrupt index, not the live cap: a file
        // written under a higher cap must still load after the cap is
        // lowered — reconcile() below trims it to maxEntries.
        guard saved.count <= ClipboardLimits.range.upperBound else { throw ClipboardError.invalidCache }
        imagePersistenceEnabled = true
        var seen = Set<String>()
        for row in saved {
            guard seen.insert(row.id).inserted else { continue }
            guard (row.sourceBundleID?.utf8.count ?? 0) <= 255 else { throw ClipboardError.invalidCache }
            switch row.kind {
            case .text:
                guard let text = row.text, !text.isEmpty, text.utf8.count <= maxTextBytes,
                      row.id == "text:" + Self.digest(text) else { throw ClipboardError.invalidCache }
                entries.append(ClipboardEntry(id: row.id, kind: .text, text: text, ocrText: nil,
                                              thumbnail: nil, imageURL: nil, createdAt: row.createdAt,
                                              sourceBundleID: row.sourceBundleID))
            case .image:
                guard row.id.hasPrefix("image:"), (row.ocrText?.utf8.count ?? 0) <= maxOCRBytes else {
                    throw ClipboardError.invalidCache
                }
                let url = try cache.url(for: String(row.id.dropFirst(6)))
                guard FileManager.default.fileExists(atPath: url.path),
                      let thumbnail = cache.thumbnail(at: url) else { continue }
                entries.append(ClipboardEntry(id: row.id, kind: .image, text: nil, ocrText: row.ocrText,
                                              thumbnail: thumbnail, imageURL: url, createdAt: row.createdAt,
                                              sourceBundleID: row.sourceBundleID))
            }
        }
        try reconcile()
    }

    private static func digest(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Applies a new history cap and reconciles immediately, so lowering it
    /// trims the oldest entries (and their saved files) right away instead
    /// of waiting for the next copy.
    public func setLimit(_ limit: Int) throws {
        maxEntries = ClipboardLimits.clamped(limit)
        try reconcile()
    }

    public struct StorageUsage {
        /// Bytes the clipboard cache directory actually occupies on disk
        /// (saved originals plus the history index). Zero while image
        /// persistence is off — history then lives in memory only.
        public let diskBytes: Int
        public let imageEntries: Int
        public let savedImageFiles: Int
        public let textEntries: Int
    }

    public func storageUsage() -> StorageUsage {
        StorageUsage(
            diskBytes: (try? cache.bytes()) ?? 0,
            imageEntries: entries.filter { $0.kind == .image }.count,
            savedImageFiles: entries.filter { $0.imageURL != nil }.count,
            textEntries: entries.filter { $0.kind == .text }.count)
    }

    public func setImagePersistenceEnabled(_ enabled: Bool) throws {
        guard enabled != imagePersistenceEnabled else { return }
        if enabled {
            // Enabling applies to future copies; do not fetch old originals from
            // the system pasteboard or synthesize them from thumbnails.
            try cache.ensureDirectory()
            imagePersistenceEnabled = true
            do { try reconcile() } catch { imagePersistenceEnabled = false; throw error }
        } else {
            // This directory belongs exclusively to this module.
            if FileManager.default.fileExists(atPath: cache.directory.path) {
                try FileManager.default.removeItem(at: cache.directory)
            }
            imagePersistenceEnabled = false
            for index in entries.indices { entries[index].imageURL = nil }
        }
    }

    @discardableResult
    public func recordText(_ text: String, source: String? = nil) -> String? {
        guard !text.isEmpty, text.utf8.count <= maxTextBytes else { return nil }
        let id = "text:" + Self.digest(text)
        let source = existingSource(for: id) ?? source
        entries.removeAll { $0.id == id }
        entries.insert(ClipboardEntry(id: id, kind: .text, text: text, ocrText: nil,
                                      thumbnail: nil, imageURL: nil, createdAt: Date(),
                                      sourceBundleID: source), at: 0)
        do { try reconcile() } catch { onError?(error) }
        return id
    }

    /// Everything about an image that is expensive to derive — the pixel hash
    /// (a full bitmap copy plus SHA-256), the thumbnail and optionally the PNG
    /// bytes — computed once, off the main thread, by `prepare(_:encodePNG:)`.
    public struct PreparedImage: @unchecked Sendable {
        public let image: CGImage
        public let hash: String
        public let thumbnail: CGImage
        public let png: Data?
    }

    /// Thread-safe: touches only the image passed in. Run it from a detached
    /// task so a multi-megapixel capture does not stall the main thread.
    public nonisolated static func prepare(_ image: CGImage, encodePNG: Bool = false,
                                           png: Data? = nil) throws -> PreparedImage {
        let hash = try ImageDiskCache.hash(image)
        let thumbnail = try ImageDiskCache.thumbnail(image)
        let data = try png ?? (encodePNG ? ImageDiskCache.pngData(image) : nil)
        return PreparedImage(image: image, hash: hash, thumbnail: thumbnail, png: data)
    }

    @discardableResult
    public func recordImage(_ image: CGImage, source: String? = nil) throws -> String? {
        try recordImage(Self.prepare(image), source: source)
    }

    @discardableResult
    public func recordImage(_ prepared: PreparedImage, source: String? = nil) throws -> String? {
        let image = prepared.image, hash = prepared.hash, thumbnail = prepared.thumbnail
        let id = "image:" + hash
        let previousOCR = entries.first(where: { $0.id == id })?.ocrText
        let source = existingSource(for: id) ?? source
        let url: URL?
        if imagePersistenceEnabled {
            url = try cache.save(image, hash: hash, png: prepared.png) { incomingBytes in
                while try cache.bytes() + incomingBytes > ImageDiskCache.byteLimit - 8 * 1024 * 1024 {
                    guard let index = entries.lastIndex(where: { $0.kind == .image && $0.imageURL != nil }) else {
                        throw ClipboardError.imageTooLarge
                    }
                    let removed = entries.remove(at: index)
                    if let file = removed.imageURL { try FileManager.default.removeItem(at: file) }
                }
            }
        } else { url = nil }
        entries.removeAll { $0.id == id }
        entries.insert(ClipboardEntry(id: id, kind: .image, text: nil, ocrText: previousOCR,
                                      thumbnail: thumbnail, imageURL: url, createdAt: Date(),
                                      sourceBundleID: source), at: 0)
        try reconcile()
        return entries.contains(where: { $0.id == id }) ? id : nil
    }

    /// Re-copying an entry (e.g. picking it from the history panel) keeps the app
    /// it originally came from instead of attributing it to whoever is frontmost.
    private func existingSource(for id: String) -> String? {
        entries.first(where: { $0.id == id })?.sourceBundleID
    }

    public func attachOCR(_ text: String, to id: String) throws {
        guard text.utf8.count <= maxOCRBytes,
              let index = entries.firstIndex(where: { $0.id == id && $0.kind == .image }) else { return }
        entries[index].ocrText = text
        try reconcile()
    }

    public func search(_ query: String) -> [ClipboardEntry] {
        guard !query.isEmpty else { return entries }
        // Runs on every keystroke over up to 1000 entries of up to 16 KiB each;
        // a plain case-insensitive scan is several times cheaper than the
        // locale-aware variant and matches the same for Chinese and English.
        func matches(_ text: String?) -> Bool {
            guard let text else { return false }
            return text.range(of: query, options: .caseInsensitive) != nil
        }
        return entries.filter { matches($0.text) || matches($0.ocrText) }
    }

    @discardableResult
    public func copy(_ id: String, to pasteboard: NSPasteboard) throws -> Int {
        guard let entry = entries.first(where: { $0.id == id }) else { throw ClipboardError.missingEntry }
        let change: Int
        switch entry.kind {
        case .text:
            guard let text = entry.text else { throw ClipboardError.missingEntry }
            change = pasteboard.clearContents()
            guard pasteboard.setString(text, forType: .string) else { throw ClipboardError.pasteboardWriteFailed }
        case .image:
            guard let url = entry.imageURL else { throw ClipboardError.originalNotSaved }
            guard FileManager.default.fileExists(atPath: url.path) else { throw ClipboardError.missingEntry }
            // PNG bytes are transient; the history holds only its path/thumbnail.
            let data = try Data(contentsOf: url)
            change = pasteboard.clearContents()
            guard pasteboard.setData(data, forType: .png) else { throw ClipboardError.pasteboardWriteFailed }
        }
        guard pasteboard.changeCount == change else { throw ClipboardError.pasteboardWriteFailed }
        return change
    }

    public func delete(_ id: String) throws {
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            throw ClipboardError.missingEntry
        }
        entries.remove(at: index)
        try reconcile()
    }

    public func clear() throws {
        if FileManager.default.fileExists(atPath: cache.directory.path) {
            try FileManager.default.removeItem(at: cache.directory)
        }
        entries.removeAll()
    }

    // The monitor calls maintenance only after a pasteboard change. No display
    // timer or periodic directory scan runs while the system is idle.
    public func prune() throws { try reconcile() }

    private func reconcile() throws {
        let cutoff = Date().addingTimeInterval(-7 * 24 * 60 * 60)
        var kept: [ClipboardEntry] = []
        for entry in entries {
            guard kept.count < maxEntries else { break }
            // Image entries expire after 7 days, as before; texts do not.
            if entry.kind == .image, entry.createdAt < cutoff { continue }
            kept.append(entry)
        }
        entries = kept
        guard imagePersistenceEnabled else { return }
        try cache.ensureDirectory()
        var retainedFiles = Set(entries.compactMap { $0.imageURL?.lastPathComponent })
        for file in try cache.files() where file.lastPathComponent != "history.json" {
            if !retainedFiles.contains(file.lastPathComponent) { try FileManager.default.removeItem(at: file) }
        }
        // Reserve enough for the largest possible bounded metadata index before
        // committing it, so the final directory can never exceed 50 MB.
        while try cache.bytes() > ImageDiskCache.byteLimit - 8 * 1024 * 1024,
              let index = entries.lastIndex(where: { $0.kind == .image && $0.imageURL != nil }) {
            let removed = entries.remove(at: index)
            if let file = removed.imageURL {
                try FileManager.default.removeItem(at: file)
                retainedFiles.remove(file.lastPathComponent)
            }
        }
        var saved = entries.compactMap { entry -> SavedEntry? in
            guard entry.kind == .text || entry.imageURL != nil else { return nil }
            return SavedEntry(id: entry.id, kind: entry.kind, text: entry.text, ocrText: entry.ocrText,
                              createdAt: entry.createdAt, sourceBundleID: entry.sourceBundleID)
        }
        var data = try JSONEncoder().encode(saved)
        while data.count > 8 * 1024 * 1024, let removed = entries.popLast() {
            if let file = removed.imageURL, FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
            }
            saved.removeAll { $0.id == removed.id }
            data = try JSONEncoder().encode(saved)
        }
        try data.write(to: indexURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: indexURL.path)
        guard try cache.bytes() <= ImageDiskCache.byteLimit else { throw ClipboardError.invalidCache }
    }
}
