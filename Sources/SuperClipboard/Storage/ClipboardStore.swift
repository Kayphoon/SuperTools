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

public enum ClipboardLimitMode: String, Codable, Hashable, Sendable {
    case space
    case count
}

/// Shared clipboard retention limits. One source of truth: both the store and
/// settings decoder clamp through these helpers so a hand-edited settings file
/// cannot push the store outside supported bounds.
public enum ClipboardLimits {
    /// Entry-count mode range (images and texts counted together).
    public static let range = 20...5000
    public static let defaultLimit = 200
    /// Space-mode storage range in decimal MB (1 MB = 1,000,000 bytes, matching
    /// macOS ByteCountFormatter `.file` display).
    public static let storageRangeMB = 50...4096
    public static let defaultStorageLimitMB = 200
    public static let bytesPerMB = 1_000_000
    /// Entry safety ceiling in space mode so live keystroke search stays fast.
    public static let spaceModeEntryCeiling = 5000
    /// In-memory byte cap when in space mode with disk cache disabled (64 MB).
    public static let memorySpaceCeilingBytes = 64_000_000
    /// Disk byte safety ceiling when in count mode with disk cache enabled (1 GB).
    public static let countModeDiskCeilingBytes = 1_000_000_000
    /// Single-image byte cap for external pasteboard reads and disk caching.
    public static let maxSingleImageBytes = 100_000_000
    /// Image dimension safety guards: scroll captures have no fixed height cap,
    /// while total pixels stay bounded to prevent runaway bitmap allocation.
    public static let maxImageWidth = 16_384
    public static let maxImagePixels = 64_000_000

    static func allowsImage(width: Int, height: Int) -> Bool {
        width > 0 && height > 0 && width <= maxImageWidth && width <= maxImagePixels / height
    }

    public static func clamped(_ value: Int) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }

    public static func clampedStorageMB(_ value: Int) -> Int {
        min(max(value, storageRangeMB.lowerBound), storageRangeMB.upperBound)
    }

    public static func maxSingleImageBytes(forDiskLimit diskBytes: Int) -> Int {
        min(diskBytes / 2, maxSingleImageBytes)
    }
}

public struct ClipboardKindLimit: Codable, Equatable, Sendable {
    public static let range = 1...ClipboardLimits.range.upperBound
    public var isEnabled: Bool
    private var count: Int

    public var recentCount: Int {
        get { Self.clamped(count) }
        set { count = Self.clamped(newValue) }
    }

    public init(isEnabled: Bool = false, count: Int = ClipboardLimits.defaultLimit) {
        self.isEnabled = isEnabled
        self.count = Self.clamped(count)
    }

    private static func clamped(_ count: Int) -> Int {
        min(max(count, range.lowerBound), range.upperBound)
    }
}

@MainActor
public final class ClipboardStore {
    public private(set) var entries: [ClipboardEntry] = []
    public private(set) var imagePersistenceEnabled = false
    public private(set) var limitMode: ClipboardLimitMode
    public private(set) var maxEntries: Int
    public private(set) var storageLimitMB: Int
    private var textLimit: ClipboardKindLimit
    private var imageLimit: ClipboardKindLimit
    public var onError: ((Error) -> Void)?
    /// Internal overrides used by unit tests to exercise byte-budget boundaries
    /// without allocating tens of megabytes of synthetic fixtures.
    var diskByteLimitOverride: Int?
    var memoryByteLimitOverride: Int?
    private let cache: ImageDiskCache
    private let indexURL: URL
    private let maxTextBytes = 16 * 1024
    private let maxOCRBytes = 32 * 1024
    private static let maxIndexFileBytes = 32 * 1024 * 1024

    public var effectiveEntryLimit: Int {
        limitMode == .count ? maxEntries : ClipboardLimits.spaceModeEntryCeiling
    }

    public var effectiveDiskByteLimit: Int {
        diskByteLimitOverride
            ?? (limitMode == .space
                ? storageLimitMB * ClipboardLimits.bytesPerMB
                : ClipboardLimits.countModeDiskCeilingBytes)
    }

    public var effectiveMemoryByteLimit: Int {
        memoryByteLimitOverride
            ?? min(storageLimitMB * ClipboardLimits.bytesPerMB, ClipboardLimits.memorySpaceCeilingBytes)
    }

    private struct SavedEntry: Codable {
        let id: String
        let kind: ClipboardEntry.Kind
        let text: String?
        let ocrText: String?
        let createdAt: Date
        let sourceBundleID: String?
    }

    public init(directory: URL,
                limitMode: ClipboardLimitMode = .count,
                historyLimit: Int = ClipboardLimits.defaultLimit,
                storageLimitMB: Int = ClipboardLimits.defaultStorageLimitMB,
                textLimit: ClipboardKindLimit = .init(),
                imageLimit: ClipboardKindLimit = .init(),
                restoreHistory: Bool = true) throws {
        self.textLimit = textLimit
        self.imageLimit = imageLimit
        self.limitMode = limitMode
        maxEntries = ClipboardLimits.clamped(historyLimit)
        self.storageLimitMB = ClipboardLimits.clampedStorageMB(storageLimitMB)
        cache = ImageDiskCache(directory: directory)
        indexURL = directory.appendingPathComponent("history.json")
        // A disabled cache must not be opened and reconciled just to turn it off.
        guard restoreHistory, FileManager.default.fileExists(atPath: indexURL.path) else { return }
        let size = try indexURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= Self.maxIndexFileBytes else { throw ClipboardError.invalidCache }
        let saved = try JSONDecoder().decode([SavedEntry].self, from: Data(contentsOf: indexURL))
        // Sanity bound against a corrupt index, not the live cap: a file
        // written under a higher cap must still load after the cap is
        // lowered — reconcile() below trims it to the active limit.
        let maxLoadCount = max(ClipboardLimits.range.upperBound, ClipboardLimits.spaceModeEntryCeiling)
        guard saved.count <= maxLoadCount else { throw ClipboardError.invalidCache }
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

    static func estimatedMemoryBytes(for entry: ClipboardEntry) -> Int {
        switch entry.kind {
        case .text:
            return (entry.text?.utf8.count ?? 0) + 256
        case .image:
            let thumbBytes = entry.thumbnail.map { $0.bytesPerRow * $0.height } ?? 0
            return thumbBytes + (entry.ocrText?.utf8.count ?? 0) + 256
        }
    }

    /// Applies a new entry-count cap and reconciles immediately, so lowering it
    /// trims the oldest entries (and their saved files) right away instead
    /// of waiting for the next copy.
    public func setLimit(_ limit: Int) throws {
        maxEntries = ClipboardLimits.clamped(limit)
        try reconcile()
    }

    /// Applies the active retention mode and limits, reconciling immediately so
    /// switching modes or lowering a cap trims oldest entries right away.
    public func setLimits(mode: ClipboardLimitMode, historyLimit: Int, storageLimitMB: Int,
                          textLimit: ClipboardKindLimit? = nil, imageLimit: ClipboardKindLimit? = nil) throws {
        self.textLimit = textLimit ?? self.textLimit
        self.imageLimit = imageLimit ?? self.imageLimit
        self.limitMode = mode
        self.maxEntries = ClipboardLimits.clamped(historyLimit)
        self.storageLimitMB = ClipboardLimits.clampedStorageMB(storageLimitMB)
        try reconcile()
    }

    public struct StorageUsage {
        /// Bytes the clipboard cache directory actually occupies on disk
        /// (saved originals plus the history index). Zero while image
        /// persistence is off — history then lives in memory only.
        public let diskBytes: Int
        public let memoryBytes: Int
        public let imageEntries: Int
        public let savedImageFiles: Int
        public let textEntries: Int
        public let limitMode: ClipboardLimitMode
        public let diskLimitBytes: Int
        public let memoryLimitBytes: Int
        public let entryLimit: Int
    }

    public func storageUsage() -> StorageUsage {
        StorageUsage(
            diskBytes: (try? cache.bytes()) ?? 0,
            memoryBytes: entries.reduce(0) { $0 + Self.estimatedMemoryBytes(for: $1) },
            imageEntries: entries.filter { $0.kind == .image }.count,
            savedImageFiles: entries.filter { $0.imageURL != nil }.count,
            textEntries: entries.filter { $0.kind == .text }.count,
            limitMode: limitMode,
            diskLimitBytes: effectiveDiskByteLimit,
            memoryLimitBytes: effectiveMemoryByteLimit,
            entryLimit: effectiveEntryLimit)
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
            let diskLimit = effectiveDiskByteLimit
            let singleImageCap = ClipboardLimits.maxSingleImageBytes(forDiskLimit: diskLimit)
            url = try cache.save(image, hash: hash, png: prepared.png, maxImageBytes: singleImageCap) { incomingBytes in
                while try cache.bytes() + incomingBytes + 4 * 1024 > diskLimit {
                    guard let index = entries.lastIndex(where: { $0.kind == .image && $0.imageURL != nil }) else {
                        if incomingBytes > diskLimit { throw ClipboardError.imageTooLarge }
                        break
                    }
                    let removed = entries.remove(at: index)
                    if let file = removed.imageURL, FileManager.default.fileExists(atPath: file.path) {
                        try FileManager.default.removeItem(at: file)
                    }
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
        if textLimit.isEnabled || imageLimit.isEnabled {
            var keptText = 0
            var keptImages = 0
            let textCap = textLimit.recentCount
            let imageCap = imageLimit.recentCount
            // Entries are already ordered most recent first, including re-copies.
            entries.removeAll { entry in
                switch entry.kind {
                case .text:
                    keptText += 1
                    return textLimit.isEnabled && keptText > textCap
                case .image:
                    keptImages += 1
                    return imageLimit.isEnabled && keptImages > imageCap
                }
            }
        }
        let entryCap = effectiveEntryLimit
        if entries.count > entryCap {
            entries.removeLast(entries.count - entryCap)
        }
        guard imagePersistenceEnabled else {
            if limitMode == .space {
                let memoryLimit = effectiveMemoryByteLimit
                var totalMemory = entries.reduce(0) { $0 + Self.estimatedMemoryBytes(for: $1) }
                while totalMemory > memoryLimit {
                    if let imageIndex = entries.lastIndex(where: { $0.kind == .image }) {
                        let removed = entries.remove(at: imageIndex)
                        totalMemory -= Self.estimatedMemoryBytes(for: removed)
                    } else if let removed = entries.popLast() {
                        totalMemory -= Self.estimatedMemoryBytes(for: removed)
                    } else {
                        break
                    }
                }
            }
            return
        }
        try cache.ensureDirectory()
        let retainedFiles = Set(entries.compactMap { $0.imageURL?.lastPathComponent })
        var imageFileSizes: [String: Int] = [:]
        var imageFilesBytes = 0
        for file in try cache.files() where file.lastPathComponent != "history.json" {
            let name = file.lastPathComponent
            if !retainedFiles.contains(name) {
                try FileManager.default.removeItem(at: file)
            } else {
                let size = cache.fileSize(at: file)
                imageFileSizes[name] = size
                imageFilesBytes += size
            }
        }
        var saved = entries.compactMap { entry -> SavedEntry? in
            guard entry.kind == .text || entry.imageURL != nil else { return nil }
            return SavedEntry(id: entry.id, kind: entry.kind, text: entry.text, ocrText: entry.ocrText,
                              createdAt: entry.createdAt, sourceBundleID: entry.sourceBundleID)
        }
        var data = try JSONEncoder().encode(saved)
        let diskLimit = effectiveDiskByteLimit
        while imageFilesBytes + data.count > diskLimit || data.count > Self.maxIndexFileBytes {
            // Prefer evicting the oldest saved image when disk space is tight so
            // large screenshots never wipe out recent text history first.
            if imageFilesBytes + data.count > diskLimit,
               let index = entries.lastIndex(where: { $0.kind == .image && $0.imageURL != nil }) {
                let removed = entries.remove(at: index)
                if let file = removed.imageURL {
                    if FileManager.default.fileExists(atPath: file.path) {
                        try FileManager.default.removeItem(at: file)
                    }
                    imageFilesBytes -= imageFileSizes.removeValue(forKey: file.lastPathComponent) ?? 0
                }
                saved.removeAll { $0.id == removed.id }
                data = try JSONEncoder().encode(saved)
                continue
            }
            guard let removed = entries.popLast() else { break }
            if let file = removed.imageURL {
                if FileManager.default.fileExists(atPath: file.path) {
                    try FileManager.default.removeItem(at: file)
                }
                imageFilesBytes -= imageFileSizes.removeValue(forKey: file.lastPathComponent) ?? 0
            }
            saved.removeAll { $0.id == removed.id }
            data = try JSONEncoder().encode(saved)
        }
        try data.write(to: indexURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: indexURL.path)
        guard try cache.bytes() <= diskLimit else { throw ClipboardError.invalidCache }
    }
}
