import AppKit
import CryptoKit
import Testing
@testable import SuperCapture
@testable import SuperClipboard
@testable import SuperTools

struct ClipboardTests {
    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("supertools-test-\(UUID().uuidString)")
    }

    private func cleanup(_ directory: URL) {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        do { try FileManager.default.removeItem(at: directory) }
        catch { Issue.record("Failed to clean owned test directory: \(error)") }
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    private func image(_ seed: Int = 0, width: Int = 512, height: Int = 256) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: width, height: height,
                                             bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: CGFloat((seed * 17) % 256) / 255,
                             green: CGFloat((seed * 31 + 77) % 256) / 255,
                             blue: CGFloat((seed * 53 + 179) % 256) / 255,
                             alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    @Test func testTextHistoryDeduplicatesAndEvictsLeastRecentAt200() async throws {
        try await MainActor.run {
            let directory = temporaryDirectory()
            defer { cleanup(directory) }
            let store = try ClipboardStore(directory: directory)
            for number in 0...200 { store.recordText("row \(number)") }
            store.recordText("row 1")
            #expect(store.entries.count == 200)
            #expect(store.entries.first?.text == "row 1")
            #expect(store.search("row 0").count == 0)
            #expect(!FileManager.default.fileExists(atPath: directory.path))
        }
    }

    @Test func testDefaultImagesKeepThumbnailsWithoutCreatingFiles() async throws {
        try await MainActor.run {
            let directory = temporaryDirectory()
            defer { cleanup(directory) }
            let store = try ClipboardStore(directory: directory)
            for number in 0...25 { try store.recordImage(image(number)) }
            // No per-kind image cap anymore: all 26 sit under the shared
            // 200-entry history limit.
            #expect(store.entries.count == 26)
            #expect(store.entries.allSatisfy { $0.imageURL == nil })
            #expect(store.entries.first?.thumbnail?.width == 128)
            #expect(store.entries.first?.thumbnail?.height == 64)
            #expect(!FileManager.default.fileExists(atPath: directory.path))
        }
    }

    @Test func testExplicitImagePersistenceRestoresMetadataAndCleansOnOptOut() async throws {
        try await MainActor.run {
            let directory = temporaryDirectory()
            defer { cleanup(directory) }
            let store = try ClipboardStore(directory: directory)
            try store.setImagePersistenceEnabled(true)
            let id = try #require(try store.recordImage(image()))
            try store.attachOCR("Hello 中文", to: id)
            let restored = try ClipboardStore(directory: directory)
            #expect(restored.search("中文").map(\.id) == [id])
            #expect(restored.entries.first?.imageURL != nil)
            try restored.setImagePersistenceEnabled(false)
            #expect(!FileManager.default.fileExists(atPath: directory.path))
            #expect(restored.entries.allSatisfy { $0.imageURL == nil })
        }
    }

    @Test func testUnifiedLimitCountsImagesAndTextsTogether() async throws {
        try await MainActor.run {
            let directory = temporaryDirectory()
            defer { cleanup(directory) }
            let store = try ClipboardStore(directory: directory, historyLimit: 30)
            for number in 0..<35 { store.recordText("note \(number)") }
            #expect(store.entries.count == 30)
            #expect(store.entries.first?.text == "note 34")
            for number in 0..<8 { try store.recordImage(image(number)) }
            // One shared cap: the 8 images push the 8 oldest texts out.
            #expect(store.entries.count == 30)
            #expect(store.entries.filter { $0.kind == .image }.count == 8)
            let texts = store.entries.filter { $0.kind == .text }
            #expect(texts.count == 22)
            #expect(texts.last?.text == "note 13")
            try store.setLimit(20)
            #expect(store.entries.count == 20)
            #expect(store.entries.filter { $0.kind == .text }.last?.text == "note 23")
        }
    }

    @Test @MainActor func kindLimitsTrimIndependentlyAndRestoreFromDisk() throws {
        let directory = temporaryDirectory()
        defer { cleanup(directory) }
        let settingsStore = SettingsStore(directory: directory)
        let cache = directory.appendingPathComponent("clipboard")
        var settings = try settingsStore.load()
        #expect(!settings.clipboardTextLimit.isEnabled)
        #expect(!settings.clipboardImageLimit.isEnabled)

        let store = try ClipboardStore(directory: cache, limitMode: .space)
        try store.setImagePersistenceEnabled(true)
        store.recordText("old")
        let firstImageID = try store.recordImage(image(1))
        let oldestImage = try #require(firstImageID)
        let oldestFile = try #require(store.entries.first?.imageURL)
        store.recordText("new")
        let secondImageID = try store.recordImage(image(2))
        let latestImage = try #require(secondImageID)
        store.recordText("old") // Re-copy makes this the most recent text.

        settings.clipboardTextLimit = .init(isEnabled: true, count: 1)
        try store.setLimits(mode: .space, historyLimit: 200, storageLimitMB: 200,
                            textLimit: settings.clipboardTextLimit)
        #expect(store.entries.compactMap(\.text) == ["old"])
        #expect(store.entries.filter { $0.kind == .image }.map(\.id) == [latestImage, oldestImage])

        settings.clipboardImageLimit = .init(isEnabled: true, count: 1)
        try settingsStore.save(settings)
        settings = try settingsStore.load()
        #expect(settings.clipboardTextLimit == .init(isEnabled: true, count: 1))
        #expect(settings.clipboardImageLimit == .init(isEnabled: true, count: 1))
        let restored = try ClipboardStore(directory: cache, limitMode: .count,
                                          textLimit: settings.clipboardTextLimit,
                                          imageLimit: settings.clipboardImageLimit)
        #expect(restored.entries.compactMap(\.text) == ["old"])
        #expect(restored.entries.filter { $0.kind == .image }.map(\.id) == [latestImage])
        #expect(!FileManager.default.fileExists(atPath: oldestFile.path))

        settings.clipboardTextLimit.isEnabled = false
        try restored.setLimits(mode: .count, historyLimit: 200, storageLimitMB: 200,
                               textLimit: settings.clipboardTextLimit)
        restored.recordText("again")
        let thirdImageID = try restored.recordImage(image(3))
        let newImage = try #require(thirdImageID)
        #expect(restored.entries.compactMap(\.text) == ["again", "old"])
        #expect(restored.entries.filter { $0.kind == .image }.map(\.id) == [newImage])
    }

    @Test @MainActor func confirmedKindLimitsOnlyRemoveExcessEntriesAndTheirOwnFiles() throws {
        let directory = temporaryDirectory()
        defer { cleanup(directory) }
        let store = try ClipboardStore(directory: directory, limitMode: .space)
        // Seed in memory so the test doesn't rewrite the disk index 800 times.
        let texts = (0..<800).map { "note \($0)" }
        for text in texts { store.recordText(text) }
        try store.setImagePersistenceEnabled(true)
        try store.recordImage(image(1))
        let older = try #require(store.entries.first?.imageURL)
        try store.recordImage(image(2))
        let newer = try #require(store.entries.first?.imageURL)
        let olderPNG = try Data(contentsOf: older)
        let newerPNG = try Data(contentsOf: newer)

        try store.setLimits(mode: .space, historyLimit: 200, storageLimitMB: 200,
                            textLimit: .init(isEnabled: true, count: 1000))
        #expect(store.entries.compactMap(\.text) == Array(texts.reversed()))
        #expect(store.entries.compactMap(\.imageURL) == [newer, older])

        try store.setLimits(mode: .space, historyLimit: 200, storageLimitMB: 200,
                            textLimit: .init(isEnabled: true, count: 200))
        let retainedTexts = Array(texts.suffix(200).reversed())
        #expect(store.entries.compactMap(\.text) == retainedTexts)
        #expect(store.entries.compactMap(\.imageURL) == [newer, older])
        #expect(try Data(contentsOf: older) == olderPNG)
        #expect(try Data(contentsOf: newer) == newerPNG)

        try store.setLimits(mode: .space, historyLimit: 200, storageLimitMB: 200,
                            imageLimit: .init(isEnabled: true, count: 1))
        #expect(store.entries.compactMap(\.text) == retainedTexts)
        #expect(store.entries.compactMap(\.imageURL) == [newer])
        #expect(!FileManager.default.fileExists(atPath: older.path))
        #expect(try Data(contentsOf: newer) == newerPNG)
        let restored = try ClipboardStore(directory: directory, limitMode: .space)
        #expect(restored.entries.map(\.id) == store.entries.map(\.id))
    }

    @Test func testRaisedLimitSurvivesPersistenceRestoreAndReportUsage() async throws {
        try await MainActor.run {
            let directory = temporaryDirectory()
            defer { cleanup(directory) }
            let store = try ClipboardStore(directory: directory, historyLimit: 300)
            try store.setImagePersistenceEnabled(true)
            for number in 0..<230 { store.recordText("bulk \(number)") }
            let usage = store.storageUsage()
            #expect(usage.textEntries == 230)
            #expect(usage.diskBytes > 0)
            // 230 saved rows exceed the old fixed 225-row restore guard; the
            // guard is now a range-maximum sanity bound, and restoring under
            // a lower cap trims instead of throwing.
            let restored = try ClipboardStore(directory: directory, historyLimit: 300)
            #expect(restored.entries.count == 230)
            let trimmed = try ClipboardStore(directory: directory, historyLimit: 100)
            #expect(trimmed.entries.count == 100)
        }
    }

    @Test func testClipboardLimitDecodesWithDefaultsMigrationAndClamping() throws {
        // Fresh/legacy empty config defaults to space mode (200 MB).
        let legacy = try JSONDecoder().decode(NativeSettings.self, from: Data("{}".utf8))
        #expect(legacy.clipboardLimitMode == .space)
        #expect(legacy.clipboardStorageLimitMB == ClipboardLimits.defaultStorageLimitMB)
        #expect(legacy.clipboardHistoryLimit == ClipboardLimits.defaultLimit)

        // Legacy file with untouched default entry limit upgrades to space mode.
        let untouchedDefault = try JSONDecoder().decode(
            NativeSettings.self,
            from: Data(#"{"clipboardHistoryLimit": 200}"#.utf8))
        #expect(untouchedDefault.clipboardLimitMode == .space)

        // Legacy file with a customized entry limit migrates into count mode so
        // the user's chosen cap stays active.
        let migratedCount = try JSONDecoder().decode(
            NativeSettings.self,
            from: Data(#"{"clipboardHistoryLimit": 500}"#.utf8))
        #expect(migratedCount.clipboardLimitMode == .count)
        #expect(migratedCount.clipboardHistoryLimit == 500)

        // The short-lived per-kind keys are ignored, not carried over.
        let perKind = try JSONDecoder().decode(
            NativeSettings.self,
            from: Data(#"{"clipboardImageLimit": 50, "clipboardTextLimit": 60}"#.utf8))
        #expect(perKind.clipboardLimitMode == .space)
        #expect(perKind.clipboardHistoryLimit == ClipboardLimits.defaultLimit)

        // Out-of-range values clamp cleanly for both modes.
        let clampedCount = try JSONDecoder().decode(
            NativeSettings.self,
            from: Data(#"{"clipboardLimitMode": "count", "clipboardHistoryLimit": 99999}"#.utf8))
        #expect(clampedCount.clipboardLimitMode == .count)
        #expect(clampedCount.clipboardHistoryLimit == ClipboardLimits.range.upperBound)

        let clampedSpaceHigh = try JSONDecoder().decode(
            NativeSettings.self,
            from: Data(#"{"clipboardLimitMode": "space", "clipboardStorageLimitMB": 99999}"#.utf8))
        #expect(clampedSpaceHigh.clipboardLimitMode == .space)
        #expect(clampedSpaceHigh.clipboardStorageLimitMB == ClipboardLimits.storageRangeMB.upperBound)

        let clampedSpaceLow = try JSONDecoder().decode(
            NativeSettings.self,
            from: Data(#"{"clipboardLimitMode": "space", "clipboardStorageLimitMB": 5}"#.utf8))
        #expect(clampedSpaceLow.clipboardStorageLimitMB == ClipboardLimits.storageRangeMB.lowerBound)
    }

    @Test func testSensitivePasteboardsAreIgnoredIncludingMarkersOnAnotherItem() async throws {
        try await MainActor.run {
            let directory = temporaryDirectory()
            let pasteboard = NSPasteboard.withUniqueName()
            defer {
                pasteboard.releaseGlobally()
                cleanup(directory)
            }
            let store = try ClipboardStore(directory: directory)
            let monitor = PasteboardMonitor(store: store, pasteboard: pasteboard)
            for marker in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                           "org.nspasteboard.AutoGeneratedType", "de.petermaurer.TransientPasteboardType"] {
                pasteboard.clearContents()
                let secret = NSPasteboardItem()
                secret.setString("password", forType: .string)
                let metadata = NSPasteboardItem()
                metadata.setData(Data(), forType: NSPasteboard.PasteboardType(marker))
                pasteboard.writeObjects([secret, metadata])
                monitor.poll()
            }
            #expect(store.entries.count == 0)
        }
    }

    @Test func testMonitorDoesNotArchivePreexistingClipboardAndOwnCopiesDoNotDuplicate() async throws {
        try await MainActor.run {
            let directory = temporaryDirectory()
            let pasteboard = NSPasteboard.withUniqueName()
            defer {
                pasteboard.releaseGlobally()
                cleanup(directory)
            }
            pasteboard.setString("preexisting", forType: .string)
            let store = try ClipboardStore(directory: directory)
            let monitor = PasteboardMonitor(store: store, pasteboard: pasteboard)
            monitor.poll()
            #expect(store.entries.count == 0)
            let id = try monitor.copyImage(image())
            monitor.poll()
            let expectedID = try #require(id)
            #expect(store.entries.map(\.id) == [expectedID])
            #expect(pasteboard.data(forType: .png) != nil)
        }
    }

    @MainActor
    @Test func testExternalImageIsPreparedInBackgroundAndKeepsCopyOrder() async throws {
        let directory = temporaryDirectory()
        let pasteboard = NSPasteboard.withUniqueName()
        defer {
            pasteboard.releaseGlobally()
            cleanup(directory)
        }
        let store = try ClipboardStore(directory: directory)
        let monitor = PasteboardMonitor(store: store, pasteboard: pasteboard)
        let sourceImage = try image(7)
        let png = try #require(NSBitmapImageRep(cgImage: sourceImage).representation(using: .png, properties: [:]))
        pasteboard.clearContents()
        pasteboard.setData(png, forType: .png)
        monitor.poll()
        // A text copied while the image is still being prepared lands after it.
        pasteboard.clearContents()
        pasteboard.setString("after the image", forType: .string)
        monitor.poll()
        await monitor.drain()
        #expect(store.entries.map(\.kind) == [.text, .image])
        #expect(store.entries.first?.text == "after the image")
        #expect(store.entries.last?.thumbnail != nil)
    }

    @MainActor
    @Test func testBackgroundCopyWritesPNGAndMatchesSynchronousID() async throws {
        let directory = temporaryDirectory()
        let pasteboard = NSPasteboard.withUniqueName()
        defer {
            pasteboard.releaseGlobally()
            cleanup(directory)
        }
        let store = try ClipboardStore(directory: directory)
        try store.setImagePersistenceEnabled(true)
        let monitor = PasteboardMonitor(store: store, pasteboard: pasteboard)
        let source = try image(3)
        let id = try #require(try await monitor.copyImageInBackground(source))
        monitor.poll()
        #expect(store.entries.map(\.id) == [id])
        #expect(try store.recordImage(source) == id)
        let data = try #require(pasteboard.data(forType: .png))
        // The cached original is the very PNG that went to the pasteboard.
        let cached = try #require(store.entries.first?.imageURL)
        #expect(try Data(contentsOf: cached) == data)
    }

    @MainActor
    @Test(arguments: [16_384, 16_385, 24_000, 30_000], [false, true])
    func testTallScrollCapturesCopyAndEnterHistoryWithoutHeightCap(height: Int, persist: Bool) async throws {
        let directory = temporaryDirectory()
        let pasteboard = NSPasteboard.withUniqueName()
        defer {
            pasteboard.releaseGlobally()
            cleanup(directory)
        }
        let store = try ClipboardStore(directory: directory, limitMode: .space)
        try store.setImagePersistenceEnabled(persist)
        try #require(pasteboard.setString("previous copy", forType: .string))
        let monitor = PasteboardMonitor(store: store, pasteboard: pasteboard)
        let source = try image(3, width: 40, height: height)
        let id = try await monitor.copyImageInBackground(source)
        #expect(pasteboard.string(forType: .string) == nil)
        let data = try #require(pasteboard.data(forType: .png))
        let decoded = try #require(NSBitmapImageRep(data: data))
        #expect(decoded.pixelsWide == source.width)
        #expect(decoded.pixelsHigh == height)
        let expectedData = try ImageDiskCache.pngData(source)
        #expect(data == expectedData)
        monitor.poll()
        await monitor.drain()
        let entryID = try #require(id)
        #expect(store.entries.map(\.id) == [entryID])
        #expect(store.storageUsage().savedImageFiles == (persist ? 1 : 0))
    }

    @MainActor
    @Test func testCopyRejectsImagesBeyondWidthOrPixelBudgetBeforeClearingClipboard() async throws {
        #expect(ClipboardLimits.allowsImage(width: 1_000, height: 64_000))
        #expect(!ClipboardLimits.allowsImage(width: 1_000, height: 64_001))
        #expect(!ClipboardLimits.allowsImage(width: 16_385, height: 10))
        #expect(!ClipboardLimits.allowsImage(width: 0, height: 100))

        let directory = temporaryDirectory()
        let pasteboard = NSPasteboard.withUniqueName()
        defer {
            pasteboard.releaseGlobally()
            cleanup(directory)
        }
        let store = try ClipboardStore(directory: directory)
        try #require(pasteboard.setString("previous copy", forType: .string))
        let monitor = PasteboardMonitor(store: store, pasteboard: pasteboard)
        let source = try image(width: 16_385, height: 4)
        await #expect(throws: ClipboardError.captureTooLarge) {
            try await monitor.copyImageInBackground(source)
        }
        #expect(pasteboard.string(forType: .string) == "previous copy")
        #expect(store.entries.isEmpty)
    }

    @MainActor
    @Test func testCacheFailureAfterCopyLeavesNewPNGWithoutHistoryID() throws {
        let directory = temporaryDirectory()
        let pasteboard = NSPasteboard.withUniqueName()
        defer {
            pasteboard.releaseGlobally()
            cleanup(directory)
        }
        let store = try ClipboardStore(directory: directory)
        try store.setImagePersistenceEnabled(true)
        // Block the cache path with a regular file so saving the original fails.
        try FileManager.default.removeItem(at: directory)
        try Data().write(to: directory)
        let monitor = PasteboardMonitor(store: store, pasteboard: pasteboard)
        let source = try image(7)
        let id = try monitor.copyImage(source)
        #expect(id == nil)
        let expectedData = try ImageDiskCache.pngData(source)
        #expect(pasteboard.data(forType: .png) == expectedData)
        #expect(store.entries.isEmpty)
    }

    @Test func testMonitorArchivesOrdinaryExternalTextAndMovesDuplicatesToFront() async throws {
        try await MainActor.run {
            let directory = temporaryDirectory()
            let pasteboard = NSPasteboard.withUniqueName()
            defer {
                pasteboard.releaseGlobally()
                cleanup(directory)
            }
            let store = try ClipboardStore(directory: directory)
            let monitor = PasteboardMonitor(store: store, pasteboard: pasteboard)
            for text in ["first", "second", "first"] {
                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
                monitor.poll()
            }
            #expect(store.entries.compactMap(\.text) == ["first", "second"])
        }
    }

    @Test @MainActor func conditionalOCRAndRestoreRespectPasteboardOwnership() throws {
        let directory = temporaryDirectory()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); cleanup(directory) }
        let store = try ClipboardStore(directory: directory)
        let monitor = PasteboardMonitor(store: store, pasteboard: board)
        let original = try #require(store.recordText("original"))
        let start = monitor.changeCount
        board.clearContents()
        board.setString("external", forType: .string)
        let external = board.changeCount
        #expect(try !monitor.copyText("stale", ifUnchangedSince: start))
        #expect(board.changeCount == external)
        #expect(board.string(forType: .string) == "external")
        monitor.poll()
        #expect(try monitor.copyText("fresh", ifUnchangedSince: external))
        try monitor.restore(original)
        monitor.poll()
        #expect(board.string(forType: .string) == "original")
        #expect(store.entries.compactMap(\.text) == ["fresh", "external", "original"])
    }

    @Test @MainActor func cachedImagesDoNotExpireAfterSevenDaysAndDeletionLeavesVisionSiblingAlone() throws {
        let parent = temporaryDirectory()
        defer { cleanup(parent) }
        let vision = parent.appendingPathComponent("com.apple.e5rt.e5bundlecache")
        let directory = parent.appendingPathComponent("clipboard")
        let fm = FileManager.default
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        try Data([42]).write(to: vision)
        let store = try ClipboardStore(directory: directory, limitMode: .space)
        try store.setImagePersistenceEnabled(true)
        let id = try #require(try store.recordImage(image()))
        let file = try #require(store.entries.first?.imageURL)
        let index = directory.appendingPathComponent("history.json")
        for url in [directory, index, file] {
            let mode = try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
            #expect(mode == (url == directory ? 0o700 : 0o600))
        }
        // Backdate entry to 30 days ago: images no longer expire by age.
        var rows = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [[String: Any]])
        rows[0]["createdAt"] = Date().timeIntervalSinceReferenceDate - 30 * 86400
        try JSONSerialization.data(withJSONObject: rows).write(to: index)
        let reopened = try ClipboardStore(directory: directory, limitMode: .space)
        #expect(reopened.entries.map(\.id) == [id])
        #expect(fm.fileExists(atPath: file.path))
        try reopened.setImagePersistenceEnabled(false)
        #expect(!fm.fileExists(atPath: directory.path))
        #expect(try Data(contentsOf: vision) == Data([42]))
    }

    @Test func testLateOCRCannotResurrectEvictedImageOrChangePasteboard() async throws {
        try await MainActor.run {
            let directory = temporaryDirectory()
            let pasteboard = NSPasteboard.withUniqueName()
            defer {
                pasteboard.releaseGlobally()
                cleanup(directory)
            }
            // A 25-entry cap stands in for the old per-kind image cap so
            // the copied image is evicted by the 25 that follow it.
            let store = try ClipboardStore(directory: directory, historyLimit: 25)
            let monitor = PasteboardMonitor(store: store, pasteboard: pasteboard)
            let id = try #require(try monitor.copyImage(image()))
            for number in 1...25 { try store.recordImage(image(number)) }
            try monitor.copyText("newer clipboard")
            try store.attachOCR("secret result", to: id)
            #expect(store.search("secret result").count == 0)
            #expect(pasteboard.string(forType: .string) == "newer clipboard")
        }
    }

    @Test func testUncachedImageRestoreFailsWithoutMutatingPasteboard() async throws {
        try await MainActor.run {
            let directory = temporaryDirectory()
            let pasteboard = NSPasteboard.withUniqueName()
            defer {
                pasteboard.releaseGlobally()
                cleanup(directory)
            }
            let store = try ClipboardStore(directory: directory)
            let id = try #require(try store.recordImage(image()))
            pasteboard.setString("untouched", forType: .string)
            #expect(throws: (any Error).self) {
                try store.copy(id, to: pasteboard)
            }
            #expect(pasteboard.string(forType: .string) == "untouched")
        }
    }

    @Test func testSourceAppIsKeptOnRecopyAndPersisted() async throws {
        try await MainActor.run {
            let directory = temporaryDirectory()
            defer { cleanup(directory) }
            let store = try ClipboardStore(directory: directory)
            try store.setImagePersistenceEnabled(true)
            store.recordText("from notes", source: "com.apple.Notes")
            store.recordText("other", source: "com.apple.Safari")
            // Picking the entry again from history must not re-attribute it.
            store.recordText("from notes", source: "com.supertools.app")
            #expect(store.entries.first?.text == "from notes")
            #expect(store.entries.first?.sourceBundleID == "com.apple.Notes")
            let reloaded = try ClipboardStore(directory: directory)
            #expect(reloaded.entries.map(\.sourceBundleID) == ["com.apple.Notes", "com.apple.Safari"])

            // Indexes written before source tracking existed still load.
            let legacy = temporaryDirectory()
            defer { cleanup(legacy) }
            try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
            let text = "legacy row"
            let digest = SHA256Hex.of(text)
            let json = #"[{"id":"text:\#(digest)","kind":"text","text":"legacy row","createdAt":0}]"#
            try Data(json.utf8).write(to: legacy.appendingPathComponent("history.json"))
            let old = try ClipboardStore(directory: legacy)
            #expect(old.entries.count == 1)
            #expect(old.entries.first?.sourceBundleID == nil)
        }
    }

    @Test func testImageLRUEvictionDeletesOriginalsAndClearRemovesHistory() async throws {
        try await MainActor.run {
            let directory = temporaryDirectory()
            defer { cleanup(directory) }
            // A 25-entry cap stands in for the old per-kind image cap so
            // the 26th image evicts the first, original file included.
            let store = try ClipboardStore(directory: directory, historyLimit: 25)
            try store.setImagePersistenceEnabled(true)
            let firstID = try #require(try store.recordImage(image()))
            let firstURL = try #require(store.entries.first?.imageURL)
            for number in 1...25 { try store.recordImage(image(number)) }
            #expect(store.entries.count == 25)
            #expect(!store.entries.contains { $0.id == firstID })
            #expect(!FileManager.default.fileExists(atPath: firstURL.path))
            let cache = ImageDiskCache(directory: directory)
            #expect(try cache.bytes() <= 50_000_000)
            try store.clear()
            #expect(!FileManager.default.fileExists(atPath: directory.path))
            #expect(store.entries.count == 0)
            #expect(try ClipboardStore(directory: directory).entries.count == 0)
        }
    }

    @Test func testSpaceModeEvictsOldestImagesPreferentiallyAndRespectsDynamicBudget() async throws {
        try await MainActor.run {
            let directory = temporaryDirectory()
            defer { cleanup(directory) }
            let store = try ClipboardStore(directory: directory, limitMode: .space, storageLimitMB: 50)
            try store.setImagePersistenceEnabled(true)
            let oldText = try #require(store.recordText("keep this older text"))
            let first = try #require(try store.recordImage(image(1)))
            let firstPath = try #require(store.entries.first(where: { $0.id == first })?.imageURL)
            // 45 MB fits inside a 50 MB budget without the old fixed 8 MiB index waste.
            let file = try FileHandle(forWritingTo: firstPath)
            try file.truncate(atOffset: 45_000_000)
            try file.close()
            let second = try #require(try store.recordImage(image(2)))
            #expect(store.entries.contains { $0.id == first })
            #expect(store.entries.contains { $0.id == second })

            // Push directory past 50 MB: oldest saved image is evicted while older text survives.
            let secondPath = try #require(store.entries.first(where: { $0.id == second })?.imageURL)
            let file2 = try FileHandle(forWritingTo: secondPath)
            try file2.truncate(atOffset: 10_000_000)
            try file2.close()
            let third = try #require(try store.recordImage(image(3)))
            #expect(!store.entries.contains { $0.id == first })
            #expect(!FileManager.default.fileExists(atPath: firstPath.path))
            #expect(store.entries.contains { $0.id == oldText })
            #expect(store.entries.contains { $0.id == second })
            #expect(store.entries.contains { $0.id == third })
            #expect(try ImageDiskCache(directory: directory).bytes() <= 50_000_000)

            // Switching modes or lowering storageLimitMB trims immediately.
            try store.setLimits(mode: .space, historyLimit: 200, storageLimitMB: 200)
            #expect(store.storageUsage().diskLimitBytes == 200_000_000)
            let file3 = try FileHandle(forWritingTo: secondPath)
            try file3.truncate(atOffset: 60_000_000)
            try file3.close()
            try store.setLimits(mode: .space, historyLimit: 200, storageLimitMB: 50)
            #expect(!store.entries.contains { $0.id == second })
            #expect(!FileManager.default.fileExists(atPath: secondPath.path))
            #expect(store.entries.contains { $0.id == oldText })
            #expect(try ImageDiskCache(directory: directory).bytes() <= 50_000_000)
        }
    }

    @Test func testMemoryOnlySpaceModeEvictsOldestImagesBeforeTextWithoutTouchingDisk() async throws {
        try await MainActor.run {
            let directory = temporaryDirectory()
            defer { cleanup(directory) }
            let store = try ClipboardStore(directory: directory, limitMode: .space, storageLimitMB: 200)
            // Effective memory cap in space mode is capped at 64 MB by default.
            #expect(store.effectiveMemoryByteLimit == ClipboardLimits.memorySpaceCeilingBytes)
            // Use a small override to test boundary eviction deterministically.
            store.memoryByteLimitOverride = 70_000
            let textID = try #require(store.recordText("small note"))
            let img1 = try #require(try store.recordImage(image(1, width: 512, height: 512)))
            // One 128x128 RGBA thumbnail is ~65.5 KiB; adding a second pushes over 70 KB.
            let img2 = try #require(try store.recordImage(image(2, width: 512, height: 512)))
            #expect(!store.entries.contains { $0.id == img1 })
            #expect(store.entries.contains { $0.id == img2 })
            #expect(store.entries.contains { $0.id == textID })
            #expect(!FileManager.default.fileExists(atPath: directory.path))
        }
    }

    @Test func testOversizedSingleImageIsRejectedWithoutEvictingExistingHistory() async throws {
        try await MainActor.run {
            let directory = temporaryDirectory()
            defer { cleanup(directory) }
            let store = try ClipboardStore(directory: directory, limitMode: .space, storageLimitMB: 50)
            try store.setImagePersistenceEnabled(true)
            let existing = try #require(try store.recordImage(image(1)))
            let fakeOversizedPNG = Data(count: 26_000_000) // > 50 MB / 2
            let prepared = try ClipboardStore.prepare(image(2), png: fakeOversizedPNG)
            #expect(throws: ClipboardError.imageTooLarge) {
                try store.recordImage(prepared)
            }
            #expect(store.entries.map(\.id) == [existing])
        }
    }

    @Test func testSettingsStoreLoadsDefaultsAndPersistsCustomShortcuts() throws {
        let directory = temporaryDirectory()
        defer { cleanup(directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let store = SettingsStore(fileURL: fileURL)
        #expect(try store.load() == NativeSettings())
        let custom = NativeSettings(
            captureShortcut: NativeShortcut(keyCode: 20, modifiers: 768),
            historyShortcut: NativeShortcut(keyCode: 8, modifiers: 2304),
            imagePersistenceEnabled: true
        )
        try store.save(custom)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        #expect(try store.load() == custom)
        #expect(try store.load() == custom)
    }

    /// Build a synthetic key-down event. `ActionKey.matches` reads only the key code
    /// and modifier flags, so no window or key map is needed.
    private func keyEvent(_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                         windowNumber: 0, context: nil, characters: "",
                         charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode)!
    }

    @Test func testActionKeysDefaultToSpaceAndReturnAndPersist() throws {
        let directory = temporaryDirectory()
        defer { cleanup(directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let store = SettingsStore(fileURL: fileURL)

        let defaults = try store.load()
        #expect(defaults.imageKey == .imageDefault)
        #expect(defaults.textKey == .textDefault)
        #expect(defaults.imageKey.keyCode == 49)
        #expect(defaults.textKey.keyCode == 36)
        #expect(defaults.pasteOnSelect)

        // Choosing the former defaults, or turning pasting off, on this build sticks.
        var custom = defaults
        custom.imageKey = ActionKey(keyCode: 36, modifiers: 0)
        custom.textKey = ActionKey(keyCode: 49, modifiers: 0)
        custom.pasteOnSelect = false
        try store.save(custom)
        #expect(try store.load() == custom)
        try store.save(store.load())
        #expect(try store.load() == custom)
    }

    @Test func testSettingsSavedByOlderBuildsAdoptTheNewKeyDefaultsOnce() throws {
        let directory = temporaryDirectory()
        defer { cleanup(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent("settings.json")
        let store = SettingsStore(fileURL: fileURL)
        let returnKey = ActionKey(keyCode: 36, modifiers: 0)
        let spaceKey = ActionKey(keyCode: 49, modifiers: 0)

        /// What builds up to v0.1.19 wrote: every field, no defaults revision.
        func loadLegacy(image: ActionKey, text: ActionKey, paste: Bool) throws -> NativeSettings {
            var old = NativeSettings(clipboardStorageLimitMB: 300)
            old.imageKey = image
            old.textKey = text
            old.pasteOnSelect = paste
            try JSONEncoder().encode(old).write(to: fileURL)
            return try store.load()
        }

        let untouched = try loadLegacy(image: returnKey, text: spaceKey, paste: false)
        #expect(untouched.imageKey == spaceKey)
        #expect(untouched.textKey == returnKey)
        #expect(untouched.pasteOnSelect)
        #expect(untouched.clipboardStorageLimitMB == 300)

        // Someone who had already swapped them keeps exactly what they had.
        let swapped = try loadLegacy(image: spaceKey, text: returnKey, paste: true)
        #expect(swapped.imageKey == spaceKey)
        #expect(swapped.textKey == returnKey)

        // A recorded key means the pair was chosen, so neither half moves.
        let commandT = ActionKey(keyCode: 17, modifiers: 256)
        let recorded = try loadLegacy(image: returnKey, text: commandT, paste: true)
        #expect(recorded.imageKey == returnKey)
        #expect(recorded.textKey == commandT)
    }

    @Test @MainActor func testLegacyEnterPairPreservesHistoryAndDispatchesDistinctActions() throws {
        let directory = temporaryDirectory()
        defer { cleanup(directory) }
        let store = SettingsStore(directory: directory)
        let history = try ClipboardStore(directory: directory.appendingPathComponent("clipboard"))
        try history.setImagePersistenceEnabled(true)
        let id = try #require(try history.recordImage(image()))
        let json = """
        {"defaultsRevision":1,"imagePersistenceEnabled":true,"pasteOnSelect":false,
         "clipboardTextRetention":{"isEnabled":true,"count":500},
         "clipboardImageRetention":{"isEnabled":true,"count":80},
         "captureShortcut":{"keyCode":20,"modifiers":768},
         "imageKey":{"keyCode":76,"modifiers":0},"textKey":{"keyCode":36,"modifiers":0}}
        """
        try Data(json.utf8).write(to: store.fileURL)
        let (settings, restored) = try CaptureAppDelegate.loadClipboard(settingsStore: store, cacheRoot: directory)
        try settings.validate()
        #expect(settings.imagePersistenceEnabled)
        #expect(restored.imagePersistenceEnabled)
        #expect(restored.entries.first?.id == id)
        #expect(settings.clipboardTextLimit == .init(isEnabled: true, count: 500))
        #expect(settings.clipboardImageLimit == .init(isEnabled: true, count: 80))
        #expect(!settings.pasteOnSelect)
        #expect(settings.captureShortcut == NativeShortcut(keyCode: 20, modifiers: 768))
        #expect(settings.imageKey == ActionKey(keyCode: 76, modifiers: 0))
        #expect(settings.textKey == ActionKey(keyCode: 49, modifiers: 0))
        #expect(settings.lastSelectionKey == .lastSelectionDefault)
        try store.save(settings)
        #expect(try store.load() == settings)

        let suite = "com.supertools.tests.enter.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = OverlayWindowController(prepareUI: false, defaults: defaults)
        controller.imageKey = settings.imageKey
        controller.textKey = settings.textKey
        controller.lastSelectionKey = settings.lastSelectionKey
        let rect = CGRect(x: 0, y: 0, width: 128, height: 128)
        let frame = DisplayFrame(frame: rect, image: try image(width: 128, height: 128))
        let canvas = CanvasView(frame: rect)
        canvas.coordinator = controller
        for (code, characters, textOnly) in [(76, "\u{3}", false), (36, "\r", false), (49, " ", true)] {
            controller.seedForTesting(frames: [frame], selection: rect)
            let bindings = controller.sessionKeyBindings.filter { $0.keyCode == code && $0.modifiers == 0 }
            let expected: SessionHotKeys.Action = textOnly ? .confirmText : .confirmImage
            #expect(bindings.map(\.action) == [expected])
            var captures: [Bool] = []
            controller.onCapture = { _, text in captures.append(text) }
            canvas.keyDown(with: typedKey(UInt16(code), characters))
            #expect(captures == [textOnly])
        }
    }

    @Test func testEnterMigrationHonoursModifiersAndRestoreKey() throws {
        let directory = temporaryDirectory()
        defer { cleanup(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = SettingsStore(directory: directory)
        func load(_ imageMods: Int, _ textMods: Int, restore: ActionKey) throws -> NativeSettings {
            let json = """
            {"defaultsRevision":1,"imageKey":{"keyCode":36,"modifiers":\(imageMods)},
             "textKey":{"keyCode":76,"modifiers":\(textMods)},
             "lastSelectionKey":{"keyCode":\(restore.keyCode),"modifiers":\(restore.modifiers)}}
            """
            try Data(json.utf8).write(to: store.fileURL)
            return try store.load()
        }
        let tab = ActionKey(keyCode: 48, modifiers: 0)
        let shifted = try load(512, 512, restore: tab)
        #expect(shifted.imageKey == .imageDefault)
        #expect(shifted.textKey == ActionKey(keyCode: 76, modifiers: 512))
        #expect(shifted.lastSelectionKey == tab)

        let optionEnter = ActionKey(keyCode: 76, modifiers: 2048)
        let conflict = try load(2048, 2048, restore: optionEnter)
        #expect(conflict.imageKey == ActionKey(keyCode: 36, modifiers: 2048))
        #expect(conflict.textKey == .imageDefault)
        #expect(conflict.lastSelectionKey == .lastSelectionDefault)

        let distinct = try load(0, 2048, restore: tab)
        #expect(distinct.imageKey == .textDefault)
        #expect(distinct.textKey == optionEnter)
        #expect(distinct.lastSelectionKey == tab)
    }

    @Test @MainActor func testInvalidSettingsLeaveClipboardAndOriginalSettingsUntouched() throws {
        let directory = temporaryDirectory()
        defer { cleanup(directory) }
        let store = SettingsStore(directory: directory)
        let cache = directory.appendingPathComponent("clipboard")
        let history = try ClipboardStore(directory: cache)
        try history.setImagePersistenceEnabled(true)
        try history.recordImage(image())
        let original = try #require(history.entries.first?.imageURL)
        let png = try Data(contentsOf: original)
        let index = cache.appendingPathComponent("history.json")
        let savedIndex = try Data(contentsOf: index)
        // Even opening the index would remove an unindexed original during reconciliation.
        let pending = cache.appendingPathComponent(String(repeating: "a", count: 64) + ".png")
        try png.write(to: pending)
        for json in [
            "{",
            #"{"imagePersistenceEnabled":"invalid"}"#,
            #"{"defaultsRevision":1,"imageKey":{"keyCode":36,"modifiers":0},"textKey":{"keyCode":36,"modifiers":0}}"#,
            #"{"defaultsRevision":2,"imageKey":{"keyCode":76,"modifiers":0},"textKey":{"keyCode":36,"modifiers":0}}"#
        ] {
            let data = Data(json.utf8)
            try data.write(to: store.fileURL)
            #expect(throws: (any Error).self) {
                try CaptureAppDelegate.loadClipboard(settingsStore: store, cacheRoot: directory)
            }
            #expect(try Data(contentsOf: store.fileURL) == data)
            #expect(try Data(contentsOf: index) == savedIndex)
            #expect(try Data(contentsOf: original) == png)
            #expect(try Data(contentsOf: pending) == png)
        }
    }

    @Test @MainActor func testDisabledCacheSkipsRestoreAndMissingSettingsInheritHistory() throws {
        let directory = temporaryDirectory()
        defer { cleanup(directory) }
        let store = SettingsStore(directory: directory)
        let cache = directory.appendingPathComponent("clipboard")
        let history = try ClipboardStore(directory: cache)
        try history.setImagePersistenceEnabled(true)
        try history.recordImage(image())
        let original = try #require(history.entries.first?.imageURL)
        try Data("{}".utf8).write(to: store.fileURL)
        let disabled = try CaptureAppDelegate.loadClipboard(settingsStore: store, cacheRoot: directory)
        #expect(!disabled.store.imagePersistenceEnabled)
        #expect(disabled.store.entries.isEmpty)
        disabled.store.recordText("memory only")
        #expect(FileManager.default.fileExists(atPath: original.path))

        try FileManager.default.removeItem(at: store.fileURL)
        let inherited = try CaptureAppDelegate.loadClipboard(settingsStore: store, cacheRoot: directory)
        #expect(inherited.settings.imagePersistenceEnabled)
        #expect(inherited.store.entries.first?.imageURL == original)
        try inherited.store.setImagePersistenceEnabled(false)
        #expect(!FileManager.default.fileExists(atPath: cache.path))
    }

    @Test func testSettingsWithOnlyOneActionKeyStayValid() throws {
        for json in [#"{"imageKey":{"keyCode":36,"modifiers":0}}"#, #"{"textKey":{"keyCode":49,"modifiers":0}}"#] {
            let decoded = try JSONDecoder().decode(NativeSettings.self, from: Data(json.utf8))
            #expect(decoded.imageKey.keyCode == 36)
            #expect(decoded.textKey.keyCode == 49)
            try decoded.validate()
        }
    }

    private func typedKey(_ keyCode: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = [],
                          repeating: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                         windowNumber: 0, context: nil, characters: characters,
                         charactersIgnoringModifiers: characters, isARepeat: repeating, keyCode: keyCode)!
    }

    @Test @MainActor func testHistoryKeysFollowTheCaptureConfirmKeys() {
        let space = typedKey(49, " "), enter = typedKey(36, "\r"), keypadEnter = typedKey(76, "\u{3}")
        var context = HistoryPanel.KeyContext()
        #expect(HistoryPanel.keyCommand(for: space, context: context) == .copyPrimary)
        #expect(HistoryPanel.keyCommand(for: enter, context: context) == .copyText)
        #expect(HistoryPanel.keyCommand(for: keypadEnter, context: context) == .copyText)

        // Re-recorded keys apply here too; Shift+Return always takes the text.
        context.imageKey = ActionKey(keyCode: 36, modifiers: 0)
        context.textKey = ActionKey(keyCode: 49, modifiers: 0)
        #expect(HistoryPanel.keyCommand(for: space, context: context) == .copyText)
        #expect(HistoryPanel.keyCommand(for: enter, context: context) == .copyPrimary)
        #expect(HistoryPanel.keyCommand(for: typedKey(36, "\r", .shift), context: context) == .copyText)

        #expect(HistoryPanel.keyCommand(for: typedKey(18, "1", .command), context: context) == .quickPick(0))
        // Holding a confirm key acts once.
        #expect(HistoryPanel.keyCommand(for: typedKey(49, " ", repeating: true), context: context) == .ignoreRepeat)
        // Arrows and Escape stay with the panel even if recorded as confirm keys.
        context.imageKey = ActionKey(keyCode: 53, modifiers: 0)
        #expect(HistoryPanel.keyCommand(for: typedKey(53, "\u{1b}"), context: context) == nil)
    }

    @Test @MainActor func testHistorySpaceTypesWhileSearchingAndConfirmsAfterNavigation() {
        let space = typedKey(49, " "), enter = typedKey(36, "\r")
        var context = HistoryPanel.KeyContext(query: "release")
        // Typing a query: Space is a character, Return still confirms.
        #expect(HistoryPanel.keyCommand(for: space, context: context) == nil)
        #expect(HistoryPanel.keyCommand(for: typedKey(49, " ", repeating: true), context: context) == nil)
        #expect(HistoryPanel.keyCommand(for: enter, context: context) == .copyText)
        // Up or Down picked a row, so Space confirms again.
        context.hasNavigated = true
        #expect(HistoryPanel.keyCommand(for: space, context: context) == .copyPrimary)

        // An input method composing pinyin owns Space, Return, Backspace and digits.
        context.hasMarkedText = true
        for event in [space, enter, typedKey(51, "\u{7f}"), typedKey(18, "1")] {
            #expect(HistoryPanel.keyCommand(for: event, context: context) == nil)
        }

        // A letter recorded as a confirm key must still be able to start a search.
        context = HistoryPanel.KeyContext(imageKey: ActionKey(keyCode: 8, modifiers: 0))
        #expect(HistoryPanel.keyCommand(for: typedKey(8, "c"), context: context) == nil)
        context.hasNavigated = true
        #expect(HistoryPanel.keyCommand(for: typedKey(8, "c"), context: context) == .copyPrimary)

        // Space presses the button that has keyboard focus.
        context = HistoryPanel.KeyContext(isEditingSearch: false, isControlFocused: true)
        #expect(HistoryPanel.keyCommand(for: space, context: context) == nil)
    }

    @Test @MainActor func testHistoryBackspaceNeverDeletesRecords() throws {
        for query in ["", "release"] {
            for navigated in [false, true] {
                var context = HistoryPanel.KeyContext(query: query, hasNavigated: navigated)
                for editing in [true, false] {
                    context.isEditingSearch = editing
                    for repeating in [false, true] {
                        #expect(HistoryPanel.keyCommand(for: typedKey(51, "\u{7f}", repeating: repeating), context: context) == nil)
                        #expect(HistoryPanel.keyCommand(for: typedKey(117, "\u{f728}", repeating: repeating), context: context) == nil)
                    }
                }
                #expect(HistoryPanel.keyCommand(for: typedKey(51, "\u{7f}", .command), context: context) == .delete)
                // Holding Command+Backspace deletes one record, not the whole list.
                #expect(HistoryPanel.keyCommand(for: typedKey(51, "\u{7f}", .command, repeating: true), context: context) == .ignoreRepeat)
            }
        }

        let directory = temporaryDirectory()
        defer { cleanup(directory) }
        let store = try ClipboardStore(directory: directory)
        for text in ["one", "two", "three"] { store.recordText(text) }
        let panel = HistoryPanel(store: store, monitor: PasteboardMonitor(store: store))
        panel.reload()
        #expect(!panel.handleKeyDown(typedKey(51, "\u{7f}")))
        // The field editor's own command must not fall through to a delete either.
        #expect(!panel.control(NSTextField(), textView: NSTextView(), doCommandBy: #selector(NSResponder.deleteBackward(_:))))
        #expect(store.entries.count == 3)
        #expect(panel.handleKeyDown(typedKey(51, "\u{7f}", .command)))
        #expect(store.entries.compactMap(\.text) == ["two", "one"])
    }

    @Test @MainActor func testHistoryKeysCopyImageOrTextThenPaste() throws {
        let directory = temporaryDirectory()
        defer { cleanup(directory) }
        let store = try ClipboardStore(directory: directory)
        try store.setImagePersistenceEnabled(true)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let monitor = PasteboardMonitor(store: store, pasteboard: pasteboard)
        let indexed = try #require(try store.recordImage(image(7)))
        try store.attachOCR("indexed text", to: indexed)

        let panel = HistoryPanel(store: store, monitor: monitor)
        panel.pasteOnSelect = true
        var pastes = 0
        panel.onAutoPaste = { _ in pastes += 1 }
        panel.reload()

        // Space: the image itself.
        #expect(panel.handleKeyDown(typedKey(49, " ")))
        #expect(pasteboard.data(forType: .png) != nil)
        #expect(pastes == 1)

        // Return: its recognised text.
        #expect(panel.handleKeyDown(typedKey(36, "\r")))
        #expect(pasteboard.string(forType: .string) == "indexed text")
        #expect(pastes == 2)

        // An image that was never indexed is recognised first, then pasted once.
        let fresh = try #require(try store.recordImage(image(8)))
        let entry = try #require(store.entries.first { $0.id == fresh })
        #expect(HistoryPanel.copyAction(for: entry, preferTextOnly: true) == .recognizeText)
        var finish: (@MainActor (Result<String, Error>) -> Void)?
        var requests = 0
        panel.onRecognizeText = { requested, completion in
            #expect(requested.id == fresh)
            requests += 1
            finish = completion
        }
        panel.setFilter(.image)
        panel.reload()
        #expect(panel.control(NSTextField(), textView: NSTextView(), doCommandBy: #selector(NSResponder.moveUp(_:))))
        try #require(panel.selectedEntryID == fresh)
        #expect(panel.handleKeyDown(typedKey(36, "\r")))
        #expect(panel.handleKeyDown(typedKey(36, "\r")))
        #expect(requests == 1)
        #expect(pastes == 2)
        finish?(.success("fresh text"))
        #expect(pasteboard.string(forType: .string) == "fresh text")
        #expect(pastes == 3)
        finish?(.success("late duplicate"))
        #expect(pastes == 3)
    }

    @Test func testHistoryHintsNameTheKeysThatWorkNow() {
        var hints = HistoryActionHints(pasteOnSelect: true)
        #expect(hints.imageHint == "空格 粘贴图片 · ↩ 粘贴文字")
        #expect(hints.textEntryHint == "空格 / ↩ 复制并粘贴")
        // While a query is being typed Space needs an arrow key first.
        hints.primary.needsNavigation = true
        #expect(hints.imageHint == "↩ 粘贴文字 · ↑↓ 后空格 粘贴图片")
        #expect(hints.textEntryHint == "↩ 复制并粘贴")
        #expect(HistoryActionHints().imageHint == "空格 复制图片 · ↩ 复制文字")
    }

    @Test func testActionKeyMatchingHonoursModifiersAndKeypadEnter() {
        let returnKey = ActionKey(keyCode: 36, modifiers: 0)
        #expect(returnKey.matches(keyEvent(36, [])))
        // Keypad Enter is the same intention as Return.
        #expect(returnKey.matches(keyEvent(76, [])))
        // Modifiers must match exactly, so Shift+Return can stay a text shortcut.
        #expect(!returnKey.matches(keyEvent(36, [.shift])))
        #expect(ActionKey(keyCode: 36, modifiers: 512).matches(keyEvent(76, [.shift])))

        let space = ActionKey(keyCode: 49, modifiers: 0)
        #expect(space.matches(keyEvent(49, [])))
        #expect(!space.matches(keyEvent(49, [.option])))
    }

    @Test func testSettingsRejectDuplicateActionKeys() {
        var settings = NativeSettings()
        settings.textKey = settings.imageKey
        #expect(throws: (any Error).self) { try settings.validate() }

        var dupWithImage = NativeSettings()
        dupWithImage.lastSelectionKey = dupWithImage.imageKey
        #expect(throws: (any Error).self) { try dupWithImage.validate() }

        var dupWithText = NativeSettings()
        dupWithText.lastSelectionKey = dupWithText.textKey
        #expect(throws: (any Error).self) { try dupWithText.validate() }
    }

    @Test func testLastSelectionKeyDefaultsToShiftRAndAvoidsLegacyConflicts() throws {
        let defaults = NativeSettings()
        #expect(defaults.lastSelectionKey == ActionKey(keyCode: 15, modifiers: 512))
        try defaults.validate()

        // Existing confirm keys win, even when they occupy both the new
        // default and the first fallback. The old P fallback is a tool key.
        let legacy = #"{"imageKey":{"keyCode":15,"modifiers":512},"textKey":{"keyCode":48,"modifiers":0}}"#
        let decoded = try JSONDecoder().decode(NativeSettings.self, from: Data(legacy.utf8))
        try decoded.validate()
        #expect(decoded.imageKey == .lastSelectionDefault)
        #expect(decoded.textKey == ActionKey(keyCode: 48, modifiers: 0))
        #expect(decoded.lastSelectionKey == ActionKey(keyCode: 5, modifiers: 512))
    }

    @Test func testLastSelectionKeyMigratesOnceAndPreservesCustomizations() throws {
        let directory = temporaryDirectory()
        defer { cleanup(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = SettingsStore(directory: directory)

        func loadRevisionOne(_ keyCode: Int) throws -> NativeSettings {
            let old = """
            {"defaultsRevision":1,"lastSelectionKey":{"keyCode":\(keyCode),"modifiers":0},
             "imageKey":{"keyCode":36,"modifiers":0},"textKey":{"keyCode":49,"modifiers":0},"pasteOnSelect":false}
            """
            try Data(old.utf8).write(to: store.fileURL)
            return try store.load()
        }

        var migrated = try loadRevisionOne(15)
        #expect(migrated.lastSelectionKey == .lastSelectionDefault)
        #expect(migrated.imageKey == .textDefault)
        #expect(migrated.textKey == .imageDefault)
        #expect(!migrated.pasteOnSelect)
        #expect(try loadRevisionOne(35).lastSelectionKey == .lastSelectionDefault) // P
        #expect(try loadRevisionOne(48).lastSelectionKey == ActionKey(keyCode: 48, modifiers: 0))

        // Explicitly recording bare R after the migration is supported.
        migrated.lastSelectionKey = .rectangleKey
        try store.save(migrated)
        #expect(try store.load() == migrated)
        try store.save(store.load())
        #expect(try store.load() == migrated)
    }

    @Test func testLastSelectionKeyRejectsCaptureCommandsAndToolKeys() throws {
        let reserved: [ActionKey] = [
            ActionKey(keyCode: 1, modifiers: 256),  // ⌘S
            ActionKey(keyCode: 8, modifiers: 256),  // ⌘C
            ActionKey(keyCode: 6, modifiers: 256),  // ⌘Z
            ActionKey(keyCode: 36, modifiers: 512), // ⇧↵
            ActionKey(keyCode: 76, modifiers: 512), // ⇧ keypad Enter
            ActionKey(keyCode: 76, modifiers: 0),
            .imageDefault, .textDefault
        ]
        for key in reserved {
            let settings = NativeSettings(lastSelectionKey: key)
            #expect(throws: NativeSettingsError.self) { try settings.validate() }
        }
        for code in [46, 37, 9, 35, 17] { // M, L, V, P, T
            for modifiers in [0, 512] {
                let settings = NativeSettings(lastSelectionKey: ActionKey(keyCode: code, modifiers: modifiers))
                #expect(throws: NativeSettingsError.self) { try settings.validate() }
            }
        }
        let custom = NativeSettings(imageKey: ActionKey(keyCode: 76, modifiers: 2048),
                                    lastSelectionKey: ActionKey(keyCode: 36, modifiers: 2048))
        #expect(throws: NativeSettingsError.self) { try custom.validate() }
        try NativeSettings(lastSelectionKey: .rectangleKey).validate()
    }

    @Test func testHideMenuBarIconDefaultsOffAndPersists() throws {
        let directory = temporaryDirectory()
        defer { cleanup(directory) }
        let store = SettingsStore(fileURL: directory.appendingPathComponent("settings.json"))
        #expect(try store.load().hideMenuBarIcon == false)
        var custom = NativeSettings()
        custom.hideMenuBarIcon = true
        try store.save(custom)
        #expect(try store.load().hideMenuBarIcon)
    }


    @Test func testSettingsFromOlderBuildWithoutActionKeysFallsBackToDefaults() throws {
        // A settings.json written before this feature has no action-key fields.
        let legacy = """
        {"captureShortcut":{"keyCode":19,"modifiers":768},"historyShortcut":{"keyCode":9,"modifiers":768},"imagePersistenceEnabled":true}
        """
        let decoded = try JSONDecoder().decode(NativeSettings.self, from: Data(legacy.utf8))
        #expect(decoded.captureShortcut == NativeShortcut.capture)
        #expect(decoded.historyShortcut == NativeShortcut.history)
        #expect(decoded.imagePersistenceEnabled)
        #expect(decoded.imageKey == .imageDefault)
        #expect(decoded.textKey == .textDefault)
        #expect(decoded.lastSelectionKey == .lastSelectionDefault)
    }

    @Test func testVersionCompareOrdersDottedVersionsNumerically() {
        #expect(VersionCompare.isNewer("1.10.0", than: "1.9.0"))
        #expect(VersionCompare.isNewer("v1.2.0", than: "1.1.9"))
        #expect(VersionCompare.isNewer("2.0", than: "1.9.9"))
        #expect(VersionCompare.isNewer("0.2.0", than: "0.1.0"))
        #expect(!VersionCompare.isNewer("1.2.0", than: "1.2.0"))
        #expect(!VersionCompare.isNewer("1.2", than: "1.2.0"))
        #expect(!VersionCompare.isNewer("0.9.9", than: "1.0.0"))
        #expect(VersionCompare.normalized("v0.3.1") == "0.3.1")
    }

    @Test func testUpdatePreferencesDefaultOnPersistAndFallBack() throws {
        let directory = temporaryDirectory()
        defer { cleanup(directory) }
        let store = SettingsStore(fileURL: directory.appendingPathComponent("settings.json"))
        let defaults = try store.load()
        #expect(defaults.autoCheckUpdates)
        #expect(defaults.autoDownloadUpdates)
        var custom = NativeSettings()
        custom.autoCheckUpdates = false
        custom.autoDownloadUpdates = false
        try store.save(custom)
        let reloaded = try store.load()
        #expect(!reloaded.autoCheckUpdates)
        #expect(!reloaded.autoDownloadUpdates)
        // A settings.json written before the updater existed has neither key.
        let legacy = """
        {"captureShortcut":{"keyCode":19,"modifiers":768},"historyShortcut":{"keyCode":9,"modifiers":768},"imagePersistenceEnabled":false}
        """
        let decoded = try JSONDecoder().decode(NativeSettings.self, from: Data(legacy.utf8))
        #expect(decoded.autoCheckUpdates)
        #expect(decoded.autoDownloadUpdates)
    }

    @Test func testLiquidGlassPanelsAndControlsEmbedNativeGlassEffects() async throws {
        try await MainActor.run {
            let directory = temporaryDirectory()
            defer { cleanup(directory) }
            let store = try ClipboardStore(directory: directory)
            store.recordText("Warm Paper Row")
            let historyPanel = HistoryPanel(store: store, monitor: PasteboardMonitor(store: store))
            historyPanel.reload()
            let settingsPanel = SettingsPanel(settings: NativeSettings())
            // Both persistent panels (History and Settings) now share the warm
            // paper / charcoal palette and deliberately stay out of Liquid Glass.
            #expect(!(historyPanel.window?.contentView is GlassSurfaceView))
            #expect(!(settingsPanel.window?.contentView is GlassSurfaceView))
            #expect(settingsPanel.window?.styleMask.contains(.titled) == true)
            #expect(historyPanel.window?.isOpaque == false)
            let button = NSButton(title: "测试", target: nil, action: nil)
            button.applyLiquidGlassStyle(active: true)
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                #expect(button.bezelStyle == .glass)
            }
            #endif
        }
    }

    @Test func testDeleteEntryRemovesFromMemoryWithoutCreatingDirectoryWhenPersistenceIsOff() async throws {
        try await MainActor.run {
            let directory = temporaryDirectory()
            defer { cleanup(directory) }
            let store = try ClipboardStore(directory: directory)
            let textID = try #require(store.recordText("first note"))
            let imageID = try #require(try store.recordImage(image(1)))
            let keepID = try #require(store.recordText("second note"))

            try store.delete(imageID)
            #expect(store.entries.map(\.id) == [keepID, textID])
            #expect(!FileManager.default.fileExists(atPath: directory.path))

            try store.delete(textID)
            #expect(store.entries.map(\.id) == [keepID])
            #expect(!FileManager.default.fileExists(atPath: directory.path))

            #expect(throws: ClipboardError.missingEntry) {
                try store.delete("nonexistent")
            }
        }
    }

    @Test func testDeleteEntryCleansDiskFileAndIndexWhenPersistenceIsOn() async throws {
        try await MainActor.run {
            let directory = temporaryDirectory()
            defer { cleanup(directory) }
            let store = try ClipboardStore(directory: directory)
            try store.setImagePersistenceEnabled(true)

            let imageA = try #require(try store.recordImage(image(10)))
            let imageB = try #require(try store.recordImage(image(20)))
            let textID = try #require(store.recordText("persisted text"))
            try store.attachOCR("OCR Alpha", to: imageA)

            let urlA = try #require(store.entries.first(where: { $0.id == imageA })?.imageURL)
            let urlB = try #require(store.entries.first(where: { $0.id == imageB })?.imageURL)
            #expect(FileManager.default.fileExists(atPath: urlA.path))
            #expect(FileManager.default.fileExists(atPath: urlB.path))

            try store.delete(imageA)
            #expect(!FileManager.default.fileExists(atPath: urlA.path))
            #expect(FileManager.default.fileExists(atPath: urlB.path))
            #expect(store.entries.map(\.id) == [textID, imageB])

            let dirAttrs = try FileManager.default.attributesOfItem(atPath: directory.path)
            let indexAttrs = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("history.json").path)
            #expect((dirAttrs[.posixPermissions] as? Int) == 0o700)
            #expect((indexAttrs[.posixPermissions] as? Int) == 0o600)

            let restored = try ClipboardStore(directory: directory)
            #expect(restored.entries.map(\.id) == [textID, imageB])
            #expect(restored.search("OCR Alpha").isEmpty)

            // Deleting remaining entries leaves a clean, valid empty index.
            try restored.delete(textID)
            try restored.delete(imageB)
            #expect(!FileManager.default.fileExists(atPath: urlB.path))
            #expect(restored.entries.isEmpty)
            let reloadedEmpty = try ClipboardStore(directory: directory)
            #expect(reloadedEmpty.imagePersistenceEnabled)
            #expect(reloadedEmpty.entries.isEmpty)
        }
    }

    @Test func testHistoryFilterSearchHighlightsAndUncachedImageDegradation() async throws {
        try await MainActor.run {
            let directory = temporaryDirectory()
            defer { cleanup(directory) }
            let store = try ClipboardStore(directory: directory)

            let linkID = try #require(store.recordText("https://ampcode.com/docs?q=Release"))
            let plainID = try #require(store.recordText("Release checklist for v0.1.14"))
            let imgWithOCR = try #require(try store.recordImage(image(3)))
            try store.attachOCR("Release notes 16,384 px", to: imgWithOCR)
            let imgNoOCR = try #require(try store.recordImage(image(4)))

            #expect(HistoryPanel.filterEntries(store.entries, query: "", filter: .all).count == 4)
            #expect(HistoryPanel.filterEntries(store.entries, query: "", filter: .image).map(\.id) == [imgNoOCR, imgWithOCR])
            #expect(HistoryPanel.filterEntries(store.entries, query: "", filter: .link).map(\.id) == [linkID])
            #expect(HistoryPanel.filterEntries(store.entries, query: "", filter: .text).map(\.id) == [plainID])
            #expect(HistoryPanel.filterEntries(store.entries, query: "release", filter: .image).map(\.id) == [imgWithOCR])
            #expect(HistoryPanel.filterEntries(store.entries, query: "release", filter: .link).map(\.id) == [linkID])

            // Case-insensitive search highlight ranges.
            let ranges = EntryFormat.matchRanges(of: "abc", in: "Abc 123 ABC")
            #expect(ranges.count == 2)
            #expect(ranges[0] == NSRange(location: 0, length: 3))
            #expect(ranges[1] == NSRange(location: 8, length: 3))
            #expect(EntryFormat.matchRanges(of: "   ", in: "Abc").isEmpty)

            // Uncached image with OCR degrades gracefully to copying OCR text.
            let uncachedOCR = try #require(store.entries.first(where: { $0.id == imgWithOCR }))
            #expect(HistoryPanel.copyAction(for: uncachedOCR, preferTextOnly: false) == .copyOCRText("Release notes 16,384 px", degradedFromUncachedImage: true))
            #expect(HistoryPanel.copyAction(for: uncachedOCR, preferTextOnly: true) == .copyOCRText("Release notes 16,384 px", degradedFromUncachedImage: false))

            // Uncached image without OCR reports unavailable instead of throwing/mutating.
            let uncachedEmpty = try #require(store.entries.first(where: { $0.id == imgNoOCR }))
            if case .unavailable = HistoryPanel.copyAction(for: uncachedEmpty, preferTextOnly: false) {
                // Expected graceful fallback.
            } else {
                Issue.record("Expected unavailable decision for uncached image with no OCR text")
            }

            // Cached image copies the original on the image key, OCR on the text key.
            try store.setImagePersistenceEnabled(true)
            let cachedImgID = try #require(try store.recordImage(image(5)))
            try store.attachOCR("Cached OCR", to: cachedImgID)
            let cachedEntry = try #require(store.entries.first(where: { $0.id == cachedImgID }))
            #expect(HistoryPanel.copyAction(for: cachedEntry, preferTextOnly: false) == .copyOriginal(.image))
            #expect(HistoryPanel.copyAction(for: cachedEntry, preferTextOnly: true) == .copyOCRText("Cached OCR", degradedFromUncachedImage: false))

            // Live panel filter & delete integration.
            let panel = HistoryPanel(store: store, monitor: PasteboardMonitor(store: store))
            panel.setFilter(.link)
            #expect(panel.rows.map(\.id) == [linkID])
            #expect(panel.deleteSelected())
            #expect(panel.rows.isEmpty)
            #expect(!store.entries.contains(where: { $0.id == linkID }))
        }
    }

    @Test func testCopyNoticeNotchAndFlatLayoutAndExpandedKeyboardRouting() async throws {
        await MainActor.run {
            let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
            let notchLayout = CopyNotice.layout(
                for: screen,
                safeAreaTop: 38,
                auxiliaryLeft: CGRect(x: 0, y: 944, width: 660, height: 38),
                auxiliaryRight: CGRect(x: 852, y: 944, width: 660, height: 38),
                compactWidth: 380,
                compactHeight: 36,
                expandedSize: CGSize(width: 408, height: 270)
            )
            #expect(notchLayout.hasNotch)
            #expect(notchLayout.notchWidth == 192)
            #expect(notchLayout.compactFrame.maxY == screen.maxY)
            #expect(notchLayout.expandedFrame.maxY == screen.maxY)
            #expect(notchLayout.bottomCornerRadius > 0)

            let flatLayout = CopyNotice.layout(
                for: screen,
                safeAreaTop: 0,
                auxiliaryLeft: nil,
                auxiliaryRight: nil,
                compactWidth: 260,
                compactHeight: 34,
                expandedSize: CGSize(width: 408, height: 240)
            )
            #expect(!flatLayout.hasNotch)
            // Without a notch it hangs from the same edge with the same corners.
            #expect(flatLayout.compactFrame.maxY == screen.maxY)
            #expect(flatLayout.expandedFrame.maxY == screen.maxY)
            #expect(flatLayout.bottomCornerRadius == notchLayout.bottomCornerRadius)
            #expect(flatLayout.expandedBottomCornerRadius == notchLayout.expandedBottomCornerRadius)

            // Compact state never hijacks any keys.
            #expect(CopyNotice.resolveExpandedCommand(
                phase: .compact,
                quickLookVisible: false,
                keyCode: 49,
                modifierFlags: [],
                ocrActionKey: .textDefault,
                hasImage: true,
                hasOCR: true,
                hasSave: true,
                hasCopyableText: false
            ) == nil)

            // Expanded state with a Space textKey: bare Space opens Quick Look;
            // Shift+Return and Command+C fall back to triggering OCR.
            let spaceKey = ActionKey(keyCode: 49, modifiers: 0)
            #expect(CopyNotice.resolveExpandedCommand(
                phase: .expanded,
                quickLookVisible: false,
                keyCode: 49,
                modifierFlags: [],
                ocrActionKey: spaceKey,
                hasImage: true,
                hasOCR: true,
                hasSave: true,
                hasCopyableText: false
            ) == .toggleQuickLook)

            #expect(CopyNotice.resolveExpandedCommand(
                phase: .expanded,
                quickLookVisible: false,
                keyCode: 36,
                modifierFlags: .shift,
                ocrActionKey: spaceKey,
                hasImage: true,
                hasOCR: true,
                hasSave: true,
                hasCopyableText: false
            ) == .runOCR)

            #expect(CopyNotice.resolveExpandedCommand(
                phase: .expanded,
                quickLookVisible: false,
                keyCode: 8,
                modifierFlags: .command,
                ocrActionKey: spaceKey,
                hasImage: true,
                hasOCR: true,
                hasSave: true,
                hasCopyableText: false
            ) == .runOCR)

            // Expanded state with the default Enter textKey: Enter triggers OCR directly,
            // and Shift+Return keeps working beside it.
            let enterKey = ActionKey.textDefault
            #expect(CopyNotice.resolveExpandedCommand(
                phase: .expanded,
                quickLookVisible: false,
                keyCode: 36,
                modifierFlags: .shift,
                ocrActionKey: enterKey,
                hasImage: true,
                hasOCR: true,
                hasSave: true,
                hasCopyableText: false
            ) == .runOCR)
            #expect(CopyNotice.resolveExpandedCommand(
                phase: .expanded,
                quickLookVisible: false,
                keyCode: 36,
                modifierFlags: [],
                ocrActionKey: enterKey,
                hasImage: true,
                hasOCR: true,
                hasSave: true,
                hasCopyableText: false
            ) == .runOCR)

            // Command+S saves; Quick Look closes on Space or Escape.
            #expect(CopyNotice.resolveExpandedCommand(
                phase: .expanded,
                quickLookVisible: false,
                keyCode: 1,
                modifierFlags: .command,
                ocrActionKey: enterKey,
                hasImage: true,
                hasOCR: true,
                hasSave: true,
                hasCopyableText: false
            ) == .save)

            #expect(CopyNotice.resolveExpandedCommand(
                phase: .expanded,
                quickLookVisible: true,
                keyCode: 49,
                modifierFlags: [],
                ocrActionKey: enterKey,
                hasImage: true,
                hasOCR: true,
                hasSave: true,
                hasCopyableText: false
            ) == .closeQuickLook)

            #expect(CopyNotice.resolveExpandedCommand(
                phase: .expanded,
                quickLookVisible: false,
                keyCode: 53,
                modifierFlags: [],
                ocrActionKey: enterKey,
                hasImage: true,
                hasOCR: true,
                hasSave: true,
                hasCopyableText: false
            ) == .collapse)
        }
    }
}

private enum SHA256Hex {
    static func of(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
