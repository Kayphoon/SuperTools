import CoreGraphics
import Foundation

/// Windows that a single click in the capture overlay selects whole.
///
/// The window list is read at the same moment as the frozen frames, so the
/// rectangles match what the overlay shows even if windows move afterwards.
/// Rectangles are kept front to back (the order `CGWindowListCopyWindowInfo`
/// returns), so the first one containing a point is the window the user sees
/// there.
public enum WindowTargets {
    /// Pointer travel (points) between press and release that still counts as
    /// a click rather than the start of a drag-to-select.
    public static let clickTolerance: CGFloat = 4
    /// Smaller windows (stray helper windows, zero-sized placeholders) are not
    /// offered as click targets.
    public static let minimumSide: CGFloat = 20

    /// Window-server layers whose windows a click can select: ordinary app
    /// windows, pop-up menus (menu bar menus, status item menus, context
    /// menus, pop-up buttons) and help tags. The menu bar strip, the Dock,
    /// status items and this app's own capture panels sit on other layers.
    public static let selectableLayers: Set<Int> = [
        Int(CGWindowLevelForKey(.normalWindow)),
        Int(CGWindowLevelForKey(.popUpMenuWindow)),
        Int(CGWindowLevelForKey(.helpWindow))
    ]

    /// Converts `CGWindowListCopyWindowInfo` entries into global AppKit
    /// rectangles (bottom-left origin), clipped to `desktop`.
    ///
    /// - Parameters:
    ///   - list: window info dictionaries, front to back.
    ///   - primaryHeight: height of the primary display (`NSScreen.screens[0]`),
    ///     whose top-left corner is the origin of window-server coordinates.
    ///   - desktop: union of all captured display frames.
    public static func targets(fromWindowList list: [[String: Any]], primaryHeight: CGFloat,
                               desktop: CGRect) -> [CGRect] {
        list.compactMap { info in
            // Menus and help tags are front-most in the list, so a click on an
            // open menu frozen into the frames picks the menu, not the window
            // behind it.
            guard let layer = info[kCGWindowLayer as String] as? Int, selectableLayers.contains(layer) else {
                return nil
            }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0 { return nil }
            guard let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary as CFDictionary) else { return nil }
            let frame = appKitFrame(fromWindowServer: bounds, primaryHeight: primaryHeight).intersection(desktop)
            guard !frame.isNull, frame.width >= minimumSide, frame.height >= minimumSide else { return nil }
            return frame
        }
    }

    /// Window-server bounds use a top-left origin on the primary display;
    /// AppKit screen coordinates use a bottom-left origin.
    public static func appKitFrame(fromWindowServer bounds: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: bounds.minX, y: primaryHeight - bounds.maxY, width: bounds.width, height: bounds.height)
    }

    /// The front-most target under `point`, if any.
    public static func window(at point: CGPoint, in targets: [CGRect]) -> CGRect? {
        targets.first { $0.contains(point) }
    }

    /// Whether a press at `start` released at `end` is a click, not a drag.
    public static func isClick(from start: CGPoint, to end: CGPoint) -> Bool {
        hypot(end.x - start.x, end.y - start.y) < clickTolerance
    }
}
