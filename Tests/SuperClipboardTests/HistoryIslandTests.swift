import AppKit
import Testing
@testable import SuperClipboard
@testable import SuperTools

struct HistoryIslandTests {
    private static let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)

    private static func notched() -> HistoryIslandLayout {
        HistoryIslandLayout.make(
            screenFrame: screen,
            safeAreaTop: 38,
            auxiliaryLeft: CGRect(x: 0, y: 944, width: 660, height: 38),
            auxiliaryRight: CGRect(x: 852, y: 944, width: 660, height: 38)
        )
    }

    private static func flat(_ frame: CGRect = screen) -> HistoryIslandLayout {
        HistoryIslandLayout.make(screenFrame: frame, safeAreaTop: 0, auxiliaryLeft: nil, auxiliaryRight: nil)
    }

    private static func elements(_ path: CGPath) -> [CGPathElementType] {
        var types: [CGPathElementType] = []
        path.applyWithBlock { types.append($0.pointee.type) }
        return types
    }

    @Test func testPanelHasTheSameShapeWithAndWithoutANotch() {
        let notched = Self.notched()
        #expect(notched.hasNotch)
        #expect(notched.notchWidth == 192)
        #expect(notched.surface.maxY == Self.screen.maxY)
        #expect(notched.surface.midX == 756)
        #expect(notched.barHeight >= 38)
        #expect(notched.closedShape.width == 192)
        #expect(notched.closedShape.height == 38)

        let flat = Self.flat()
        #expect(!flat.hasNotch)
        #expect(flat.surface == notched.surface)
        #expect(flat.openShape == notched.openShape)
        // Closed, nothing of it is left on screen.
        #expect(flat.closedShape.height == 0)

        // A second display with an offset origin, too small for the full panel.
        let small = CGRect(x: -800, y: 300, width: 800, height: 500)
        let fitted = Self.flat(small)
        #expect(small.contains(fitted.surface.insetBy(dx: -fitted.openShape.flare, dy: 0)))
    }

    @Test func testSpringsReachBothEndsAndOnlyBounceALittle() throws {
        for layout in [Self.notched(), Self.flat()] {
            let opening = IslandMotion.frames(from: layout.closedShape, to: layout.openShape, kind: .open)
            #expect(opening.first == layout.closedShape)
            #expect(opening.last == layout.openShape)
            #expect(try #require(opening.map(\.height).max()) <= layout.openShape.height + 12)
            #expect(try #require(opening.map(\.width).max()) <= layout.openShape.width + 1)
            #expect(Double(opening.count) / IslandMotion.frameRate < 0.7)

            // Closing halfway through starts from there, with the speed it had.
            let midway = opening[opening.count / 6]
            let closing = IslandMotion.frames(from: midway, to: layout.closedShape, kind: .close)
            #expect(closing.first == midway)
            #expect(closing.last == layout.closedShape)
            #expect(closing.allSatisfy { $0.width > 0 && $0.height >= layout.closedShape.height })
        }
    }

    /// Core Animation only interpolates paths made of the same elements.
    @Test func testEveryFrameHasTheSamePathElements() {
        for layout in [Self.notched(), Self.flat()] {
            let paths = IslandMotion.frames(from: layout.closedShape, to: layout.openShape, kind: .open)
                .map { $0.path(centerX: 500, top: 600) }
            #expect(Set(paths.map { Self.elements($0).map(\.rawValue) }).count == 1)
        }
    }

    @Test @MainActor func testBulgeZoneIsTheNotchAndGrowsWithIt() {
        let layout = Self.notched()
        let atRest = NotchBulge.hotZone(of: layout, bulged: false)
        #expect(atRest.contains(CGPoint(x: 756, y: 982)))
        #expect(!atRest.contains(CGPoint(x: 640, y: 980)))
        #expect(!atRest.contains(CGPoint(x: 756, y: 940)))
        // Leaving takes a little more than arriving, so the edge does not flicker.
        #expect(NotchBulge.hotZone(of: layout, bulged: true).insetBy(dx: 5, dy: 0).contains(atRest.insetBy(dx: 0, dy: 1)))
    }

    @Test @MainActor func testSearchAndFiltersStayClearOfTheNotch() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("supertools-test-\(UUID().uuidString)")
        let store = try ClipboardStore(directory: directory)
        store.recordText("one")
        let panel = HistoryPanel(store: store, monitor: PasteboardMonitor(store: store))
        panel.reload()

        let notched = Self.notched()
        panel.apply(notched)
        let window = try #require(panel.window)
        #expect(window.frame == HistoryIslandView.windowFrame(for: notched))
        #expect(window.frame.maxY == Self.screen.maxY)
        let notch = (minX: notched.surface.width / 2 - 96, maxX: notched.surface.width / 2 + 96)
        var items = panel.barItemFrames
        #expect(items.search.width > 200)
        #expect(items.search.maxX < notch.minX)
        #expect(items.filters.minX > notch.maxX)

        // Moving to a display without a notch gives the search field that room back.
        panel.apply(Self.flat())
        items = panel.barItemFrames
        #expect(items.search.maxX > notch.maxX)
        #expect(items.search.maxX <= items.filters.minX)
    }
}
