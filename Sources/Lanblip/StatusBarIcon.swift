import AppKit

/// Vector monochrome status-bar template icon derived from Lanblip's "一笔兰心" AppIcon.
enum StatusBarIcon {
    static func makeIdleIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: true) { _ in
            // Template images must draw with opaque black so overlapping paths stay uniform;
            // AppKit tints the alpha mask automatically for light/dark menu bars.
            NSColor.black.setFill()

            // Map the AppIcon.svg emblem box (248..788, 236..782) cleanly into 18x18pt with 1.5pt optical margin
            let transform = NSAffineTransform()
            transform.translateX(by: 1.5, yBy: 1.4)
            transform.scale(by: 15.0 / 546.0)
            transform.translateX(by: -248.0, yBy: -236.0)

            // Stroke 1: Slender upright-left orchid leaf
            let leftBlade = NSBezierPath()
            leftBlade.move(to: NSPoint(x: 302, y: 724))
            leftBlade.curve(
                to: NSPoint(x: 266, y: 382),
                controlPoint1: NSPoint(x: 260, y: 622),
                controlPoint2: NSPoint(x: 242, y: 498)
            )
            leftBlade.curve(
                to: NSPoint(x: 342, y: 236),
                controlPoint1: NSPoint(x: 280, y: 322),
                controlPoint2: NSPoint(x: 305, y: 274)
            )
            leftBlade.curve(
                to: NSPoint(x: 307, y: 414),
                controlPoint1: NSPoint(x: 321, y: 290),
                controlPoint2: NSPoint(x: 308, y: 348)
            )
            leftBlade.curve(
                to: NSPoint(x: 340, y: 708),
                controlPoint1: NSPoint(x: 304, y: 514),
                controlPoint2: NSPoint(x: 322, y: 618)
            )
            leftBlade.curve(
                to: NSPoint(x: 302, y: 724),
                controlPoint1: NSPoint(x: 334, y: 728),
                controlPoint2: NSPoint(x: 311, y: 736)
            )
            leftBlade.close()
            leftBlade.transform(using: transform as AffineTransform)
            leftBlade.fill()

            // Stroke 2: Primary sweeping orchid arch framing the Phoenix Eye
            let mainBlade = NSBezierPath()
            mainBlade.move(to: NSPoint(x: 316, y: 768))
            mainBlade.curve(
                to: NSPoint(x: 406, y: 392),
                controlPoint1: NSPoint(x: 310, y: 636),
                controlPoint2: NSPoint(x: 336, y: 496)
            )
            mainBlade.curve(
                to: NSPoint(x: 732, y: 262),
                controlPoint1: NSPoint(x: 478, y: 288),
                controlPoint2: NSPoint(x: 586, y: 242)
            )
            mainBlade.curve(
                to: NSPoint(x: 458, y: 434),
                controlPoint1: NSPoint(x: 612, y: 284),
                controlPoint2: NSPoint(x: 520, y: 342)
            )
            mainBlade.curve(
                to: NSPoint(x: 356, y: 758),
                controlPoint1: NSPoint(x: 398, y: 518),
                controlPoint2: NSPoint(x: 364, y: 630)
            )
            mainBlade.curve(
                to: NSPoint(x: 316, y: 768),
                controlPoint1: NSPoint(x: 352, y: 780),
                controlPoint2: NSPoint(x: 320, y: 784)
            )
            mainBlade.close()
            mainBlade.transform(using: transform as AffineTransform)
            mainBlade.fill()

            // Stroke 3: Lower sweeping horizontal-diagonal blade
            let lowerBlade = NSBezierPath()
            lowerBlade.move(to: NSPoint(x: 374, y: 754))
            lowerBlade.curve(
                to: NSPoint(x: 642, y: 700),
                controlPoint1: NSPoint(x: 456, y: 762),
                controlPoint2: NSPoint(x: 552, y: 746)
            )
            lowerBlade.curve(
                to: NSPoint(x: 792, y: 562),
                controlPoint1: NSPoint(x: 708, y: 666),
                controlPoint2: NSPoint(x: 758, y: 618)
            )
            lowerBlade.curve(
                to: NSPoint(x: 604, y: 664),
                controlPoint1: NSPoint(x: 740, y: 604),
                controlPoint2: NSPoint(x: 678, y: 638)
            )
            lowerBlade.curve(
                to: NSPoint(x: 376, y: 706),
                controlPoint1: NSPoint(x: 526, y: 692),
                controlPoint2: NSPoint(x: 448, y: 702)
            )
            lowerBlade.curve(
                to: NSPoint(x: 374, y: 754),
                controlPoint1: NSPoint(x: 356, y: 709),
                controlPoint2: NSPoint(x: 354, y: 750)
            )
            lowerBlade.close()
            lowerBlade.transform(using: transform as AffineTransform)
            lowerBlade.fill()

            // The Blip dot cradled inside the Phoenix Eye
            let blipCenter = NSPoint(x: 607, y: 482)
            let blipRadius: CGFloat = 56
            let blip = NSBezierPath(ovalIn: NSRect(
                x: blipCenter.x - blipRadius,
                y: blipCenter.y - blipRadius,
                width: blipRadius * 2,
                height: blipRadius * 2
            ))
            blip.transform(using: transform as AffineTransform)
            blip.fill()

            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Lanblip"
        return image
    }
}
