import CoreGraphics
import Foundation
import Testing
@testable import SuperCapture

struct WindowTargetsTests {
    private func info(_ bounds: CGRect, layer: Int = 0, alpha: Double = 1) -> [String: Any] {
        [
            kCGWindowLayer as String: layer,
            kCGWindowAlpha as String: alpha,
            kCGWindowBounds as String: NSDictionary(dictionary: [
                "X": bounds.minX, "Y": bounds.minY, "Width": bounds.width, "Height": bounds.height
            ])
        ]
    }

    @Test func testWindowServerBoundsFlipToAppKitOrigin() {
        // Primary display 1440 × 900: a window 100 pt below the top edge.
        #expect(WindowTargets.appKitFrame(fromWindowServer: CGRect(x: 40, y: 100, width: 300, height: 200),
                                          primaryHeight: 900) ==
                CGRect(x: 40, y: 600, width: 300, height: 200))
    }

    @Test func testOnlyOrdinaryVisibleWindowsBecomeTargets() {
        let desktop = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let list = [
            info(CGRect(x: 0, y: 0, width: 1440, height: 24), layer: 25),   // menu bar
            info(CGRect(x: 100, y: 100, width: 400, height: 300)),          // app window
            info(CGRect(x: 200, y: 200, width: 400, height: 300), alpha: 0), // invisible
            info(CGRect(x: 10, y: 10, width: 8, height: 8)),                 // tiny helper
            info(CGRect(x: 0, y: 0, width: 1440, height: 900), layer: 1000)  // screen-saver level
        ]
        #expect(WindowTargets.targets(fromWindowList: list, primaryHeight: 900, desktop: desktop) ==
                [CGRect(x: 100, y: 500, width: 400, height: 300)])
    }

    @Test func testTargetsAreClippedToTheDesktop() {
        let desktop = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let list = [info(CGRect(x: 1300, y: -50, width: 400, height: 300))]
        #expect(WindowTargets.targets(fromWindowList: list, primaryHeight: 900, desktop: desktop) ==
                [CGRect(x: 1300, y: 650, width: 140, height: 250)])
    }

    @Test func testSecondaryDisplayAboveAndLeftUsesNegativeCoordinates() {
        // A 1920 × 1080 display left of the 1440 × 900 primary, its top edge
        // 180 pt higher, so its windows have negative window-server y.
        let desktop = CGRect(x: -1920, y: 0, width: 3360, height: 1080)
        let list = [info(CGRect(x: -1800, y: -150, width: 600, height: 400))]
        #expect(WindowTargets.targets(fromWindowList: list, primaryHeight: 900, desktop: desktop) ==
                [CGRect(x: -1800, y: 650, width: 600, height: 400)])
    }

    @Test func testFrontMostWindowWinsWhereWindowsOverlap() {
        let front = CGRect(x: 100, y: 100, width: 300, height: 300)
        let back = CGRect(x: 0, y: 0, width: 800, height: 600)
        #expect(WindowTargets.window(at: CGPoint(x: 150, y: 150), in: [front, back]) == front)
        #expect(WindowTargets.window(at: CGPoint(x: 600, y: 500), in: [front, back]) == back)
        #expect(WindowTargets.window(at: CGPoint(x: 900, y: 700), in: [front, back]) == nil)
    }

    @Test func testSmallPointerTravelIsAClickAndLargerIsADrag() {
        let start = CGPoint(x: 200, y: 200)
        #expect(WindowTargets.isClick(from: start, to: start))
        #expect(WindowTargets.isClick(from: start, to: CGPoint(x: 202, y: 202)))
        #expect(!WindowTargets.isClick(from: start, to: CGPoint(x: 205, y: 200)))
        #expect(!WindowTargets.isClick(from: start, to: CGPoint(x: 260, y: 240)))
    }
}
