import AppKit
import CoreGraphics

/// Shared directional resize cursors & border/corner hit-testing for screenshot,
/// screen recording selection, and video crop overlays.
@MainActor
enum ResizeCursor {
    /// E–W horizontal bidirectional arrow (left / right border).
    static var horizontal: NSCursor {
        if #available(macOS 15.0, *) {
            return .frameResize(position: .left, directions: .all)
        }
        return .resizeLeftRight
    }

    /// N–S vertical bidirectional arrow (top / bottom border).
    static var vertical: NSCursor {
        if #available(macOS 15.0, *) {
            return .frameResize(position: .top, directions: .all)
        }
        return .resizeUpDown
    }

    /// NW–SE diagonal bidirectional arrow (top-left / bottom-right corner).
    static var diagonalNWSE: NSCursor {
        if #available(macOS 15.0, *) {
            return .frameResize(position: .topLeft, directions: .all)
        }
        return fallbackNWSE
    }

    /// NE–SW diagonal bidirectional arrow (top-right / bottom-left corner).
    static var diagonalNESW: NSCursor {
        if #available(macOS 15.0, *) {
            return .frameResize(position: .topRight, directions: .all)
        }
        return fallbackNESW
    }

    // MARK: - macOS 14 Vector Fallbacks

    private static let fallbackNWSE: NSCursor = makeDiagonalCursor(nwse: true)
    private static let fallbackNESW: NSCursor = makeDiagonalCursor(nwse: false)

    private static func makeDiagonalCursor(nwse: Bool) -> NSCursor {
        let size = NSSize(width: 20, height: 20)
        let image = NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.translateBy(x: rect.midX, y: rect.midY)
            // Base double-arrow drawn along horizontal X axis, then rotated +/- 45 deg
            ctx.rotate(by: nwse ? -.pi / 4.0 : .pi / 4.0)

            let arrow = CGMutablePath()
            // Shaft + two arrowheads centered at (0, 0), spanning [-7.5, +7.5]
            arrow.move(to: CGPoint(x: -7.5, y: 0))
            arrow.addLine(to: CGPoint(x: -3.2, y: 3.6))
            arrow.addLine(to: CGPoint(x: -3.2, y: 1.3))
            arrow.addLine(to: CGPoint(x: 3.2, y: 1.3))
            arrow.addLine(to: CGPoint(x: 3.2, y: 3.6))
            arrow.addLine(to: CGPoint(x: 7.5, y: 0))
            arrow.addLine(to: CGPoint(x: 3.2, y: -3.6))
            arrow.addLine(to: CGPoint(x: 3.2, y: -1.3))
            arrow.addLine(to: CGPoint(x: -3.2, y: -1.3))
            arrow.addLine(to: CGPoint(x: -3.2, y: -3.6))
            arrow.closeSubpath()

            ctx.setLineJoin(.round)
            ctx.setLineCap(.round)
            ctx.addPath(arrow)
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(2.4)
            ctx.strokePath()

            ctx.addPath(arrow)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.fillPath()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 10, y: 10))
    }
}
