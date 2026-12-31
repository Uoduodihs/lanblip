import AppKit
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum AnnotationTool: Int, CaseIterable, Sendable {
    case rectangle = 1
    case ellipse = 2
    case arrow = 3
    case pencil = 4
    case highlighter = 5
    case mosaic = 6
    case text = 7
    case step = 8

    var title: String {
        switch self {
        case .rectangle: return "矩形 (1)"
        case .ellipse: return "椭圆 (2)"
        case .arrow: return "箭头 / 直线 (3)"
        case .pencil: return "画笔 (4)"
        case .highlighter: return "记号笔 (5)"
        case .mosaic: return "马赛克 / 模糊 (6)"
        case .text: return "文字 (7)"
        case .step: return "序号标注 (8)"
        }
    }

    var symbolName: String {
        switch self {
        case .rectangle: return "rectangle"
        case .ellipse: return "circle"
        case .arrow: return "arrow.up.right"
        case .pencil: return "pencil.tip"
        case .highlighter: return "highlighter"
        case .mosaic: return "checkerboard.rectangle"
        case .text: return "character"
        case .step: return "1.circle"
        }
    }

    var usesColor: Bool {
        self != .mosaic
    }
}

enum ShapeFillMode: Equatable, Sendable {
    case stroke
    case fill
}

enum ArrowStyle: Equatable, Sendable {
    case arrow
    case line
}

enum MosaicMode: Equatable, Sendable, Hashable {
    case pixelate
    case blur
}

enum MosaicShape: Equatable, Sendable {
    case rect
    case brush
}

struct PaletteColor: Equatable, Sendable {
    let name: String
    let r: CGFloat
    let g: CGFloat
    let b: CGFloat

    var nsColor: NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }

    var cgColor: CGColor {
        nsColor.cgColor
    }

    var isLight: Bool {
        (0.299 * r + 0.587 * g + 0.114 * b) > 0.72
    }

    static let snipastePalette: [PaletteColor] = [
        PaletteColor(name: "红", r: 1.00, g: 0.23, b: 0.19),
        PaletteColor(name: "橙", r: 1.00, g: 0.58, b: 0.00),
        PaletteColor(name: "黄", r: 1.00, g: 0.80, b: 0.00),
        PaletteColor(name: "绿", r: 0.20, g: 0.78, b: 0.35),
        PaletteColor(name: "蓝", r: 0.00, g: 0.48, b: 1.00),
        PaletteColor(name: "紫", r: 0.69, g: 0.32, b: 0.87),
        PaletteColor(name: "白", r: 1.00, g: 1.00, b: 1.00),
        PaletteColor(name: "黑", r: 0.11, g: 0.11, b: 0.12),
    ]
}

struct ToolSettings: Equatable, Sendable {
    /// 0 = Small, 1 = Medium, 2 = Large, 3 = XL
    var sizeIndex: Int = 1
    var colorIndex: Int = 0
    var shapeFillMode: ShapeFillMode = .stroke
    var arrowStyle: ArrowStyle = .arrow
    var mosaicMode: MosaicMode = .pixelate
    var mosaicShape: MosaicShape = .rect
    var textBold: Bool = true
    var textHasBackground: Bool = false

    var color: PaletteColor {
        let idx = min(max(colorIndex, 0), PaletteColor.snipastePalette.count - 1)
        return PaletteColor.snipastePalette[idx]
    }

    var strokeWidth: CGFloat {
        switch sizeIndex {
        case 0: return 2.0
        case 1: return 3.5
        case 2: return 6.0
        default: return 10.0
        }
    }

    var highlighterWidth: CGFloat {
        switch sizeIndex {
        case 0: return 12.0
        case 1: return 18.0
        case 2: return 26.0
        default: return 36.0
        }
    }

    var mosaicBrushWidth: CGFloat {
        switch sizeIndex {
        case 0: return 16.0
        case 1: return 24.0
        case 2: return 36.0
        default: return 52.0
        }
    }

    var mosaicIntensity: CGFloat {
        switch sizeIndex {
        case 0: return 8.0
        case 1: return 14.0
        case 2: return 22.0
        default: return 32.0
        }
    }

    var fontSize: CGFloat {
        switch sizeIndex {
        case 0: return 14.0
        case 1: return 18.0
        case 2: return 26.0
        default: return 36.0
        }
    }

    var stepRadius: CGFloat {
        switch sizeIndex {
        case 0: return 11.0
        case 1: return 14.0
        case 2: return 17.0
        default: return 21.0
        }
    }

    mutating func adjustSize(delta: Int) {
        sizeIndex = min(max(sizeIndex + delta, 0), 3)
    }
}

enum ScreenshotAnnotation: Sendable {
    case rectangle(rect: CGRect, color: PaletteColor, lineWidth: CGFloat, filled: Bool)
    case ellipse(rect: CGRect, color: PaletteColor, lineWidth: CGFloat, filled: Bool)
    case arrow(start: CGPoint, end: CGPoint, color: PaletteColor, lineWidth: CGFloat, style: ArrowStyle)
    case freehand(points: [CGPoint], color: PaletteColor, lineWidth: CGFloat, isHighlighter: Bool)
    case mosaicRect(rect: CGRect, mode: MosaicMode, intensity: CGFloat)
    case mosaicBrush(points: [CGPoint], lineWidth: CGFloat, mode: MosaicMode, intensity: CGFloat)
    case text(origin: CGPoint, text: String, color: PaletteColor, fontSize: CGFloat, isBold: Bool, hasBackground: Bool)
    case step(center: CGPoint, number: Int, color: PaletteColor, radius: CGFloat)

    var isStep: Bool {
        if case .step = self { return true }
        return false
    }
}

/// Caches full-display CoreImage filtered images (pixelated / blurred) so mosaic rendering
/// runs smoothly at interactive frame rates and matches Retina export pixel-for-pixel.
@MainActor
final class MosaicImageCache {
    private struct Key: Hashable {
        let mode: MosaicMode
        let intensityBucket: Int
    }

    private let baseImage: CGImage
    private let backingScale: CGFloat
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var cache: [Key: CGImage] = [:]

    init(baseImage: CGImage, backingScale: CGFloat) {
        self.baseImage = baseImage
        self.backingScale = max(backingScale, 1.0)
    }

    func filteredImage(mode: MosaicMode, intensity: CGFloat) -> CGImage? {
        let bucket = Int(intensity.rounded())
        let key = Key(mode: mode, intensityBucket: bucket)
        if let cached = cache[key] {
            return cached
        }

        let input = CIImage(cgImage: baseImage)
        let extent = input.extent
        let scaledIntensity = max(intensity * backingScale, 2.0)

        let output: CIImage?
        switch mode {
        case .pixelate:
            let filter = CIFilter(name: "CIPixellate")
            filter?.setValue(input.clampedToExtent(), forKey: kCIInputImageKey)
            filter?.setValue(scaledIntensity, forKey: kCIInputScaleKey)
            filter?.setValue(CIVector(x: 0, y: 0), forKey: kCIInputCenterKey)
            output = filter?.outputImage?.cropped(to: extent)
        case .blur:
            let filter = CIFilter(name: "CIGaussianBlur")
            filter?.setValue(input.clampedToExtent(), forKey: kCIInputImageKey)
            filter?.setValue(scaledIntensity * 0.7, forKey: kCIInputRadiusKey)
            output = filter?.outputImage?.cropped(to: extent)
        }

        guard let output, let rendered = ciContext.createCGImage(output, from: extent) else {
            return nil
        }
        cache[key] = rendered
        return rendered
    }
}

@MainActor
enum AnnotationRenderer {
    static func draw(
        annotations: [ScreenshotAnnotation],
        in ctx: CGContext,
        displayBounds: CGRect,
        mosaicCache: MosaicImageCache?
    ) {
        for annotation in annotations {
            draw(annotation: annotation, in: ctx, displayBounds: displayBounds, mosaicCache: mosaicCache)
        }
    }

    static func draw(
        annotation: ScreenshotAnnotation,
        in ctx: CGContext,
        displayBounds: CGRect,
        mosaicCache: MosaicImageCache?
    ) {
        ctx.saveGState()
        defer { ctx.restoreGState() }

        switch annotation {
        case .rectangle(let rect, let color, let lineWidth, let filled):
            let normalized = rect.standardized
            guard normalized.width >= 1, normalized.height >= 1 else { return }
            let cornerRadius: CGFloat = min(2.0, min(normalized.width, normalized.height) * 0.15)
            let path = CGPath(roundedRect: normalized, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
            if filled {
                ctx.setFillColor(color.cgColor)
                ctx.addPath(path)
                ctx.fillPath()
            } else {
                ctx.setStrokeColor(color.cgColor)
                ctx.setLineWidth(lineWidth)
                ctx.setLineJoin(.round)
                ctx.addPath(path)
                ctx.strokePath()
            }

        case .ellipse(let rect, let color, let lineWidth, let filled):
            let normalized = rect.standardized
            guard normalized.width >= 1, normalized.height >= 1 else { return }
            if filled {
                ctx.setFillColor(color.cgColor)
                ctx.fillEllipse(in: normalized)
            } else {
                ctx.setStrokeColor(color.cgColor)
                ctx.setLineWidth(lineWidth)
                ctx.strokeEllipse(in: normalized)
            }

        case .arrow(let start, let end, let color, let lineWidth, let style):
            let dx = end.x - start.x
            let dy = end.y - start.y
            let length = hypot(dx, dy)
            guard length >= 2 else { return }

            switch style {
            case .line:
                ctx.setStrokeColor(color.cgColor)
                ctx.setLineWidth(lineWidth)
                ctx.setLineCap(.round)
                ctx.move(to: start)
                ctx.addLine(to: end)
                ctx.strokePath()

            case .arrow:
                // Snipaste-style sleek tapered solid arrow
                let ux = dx / length
                let uy = dy / length
                let nx = -uy
                let ny = ux

                let headLen = min(max(lineWidth * 4.8, 15.0), length * 0.58)
                let headHalfW = headLen * 0.44
                let neckBack = headLen * 0.78
                let neckHalfW = max(lineWidth * 0.85, 2.2)
                let tailHalfW = max(lineWidth * 0.28, 0.9)

                let neck = CGPoint(x: end.x - ux * neckBack, y: end.y - uy * neckBack)
                let headBase = CGPoint(x: end.x - ux * headLen, y: end.y - uy * headLen)

                let path = CGMutablePath()
                path.move(to: CGPoint(x: start.x + nx * tailHalfW, y: start.y + ny * tailHalfW))
                path.addLine(to: CGPoint(x: neck.x + nx * neckHalfW, y: neck.y + ny * neckHalfW))
                path.addLine(to: CGPoint(x: headBase.x + nx * headHalfW, y: headBase.y + ny * headHalfW))
                path.addLine(to: end)
                path.addLine(to: CGPoint(x: headBase.x - nx * headHalfW, y: headBase.y - ny * headHalfW))
                path.addLine(to: CGPoint(x: neck.x - nx * neckHalfW, y: neck.y - ny * neckHalfW))
                path.addLine(to: CGPoint(x: start.x - nx * tailHalfW, y: start.y - ny * tailHalfW))
                path.closeSubpath()

                ctx.setFillColor(color.cgColor)
                ctx.addPath(path)
                ctx.fillPath()
            }

        case .freehand(let points, let color, let lineWidth, let isHighlighter):
            guard !points.isEmpty else { return }
            let drawColor = isHighlighter
                ? color.nsColor.withAlphaComponent(0.38).cgColor
                : color.cgColor

            if points.count == 1 {
                let p = points[0]
                ctx.setFillColor(drawColor)
                ctx.fillEllipse(in: CGRect(
                    x: p.x - lineWidth / 2,
                    y: p.y - lineWidth / 2,
                    width: lineWidth,
                    height: lineWidth
                ))
                return
            }

            let path = smoothPath(from: points)
            if isHighlighter {
                ctx.setBlendMode(.multiply)
            }
            ctx.setStrokeColor(drawColor)
            ctx.setLineWidth(lineWidth)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.addPath(path)
            ctx.strokePath()

        case .mosaicRect(let rect, let mode, let intensity):
            let normalized = rect.standardized
            guard normalized.width >= 1, normalized.height >= 1 else { return }
            guard let filtered = mosaicCache?.filteredImage(mode: mode, intensity: intensity) else { return }
            ctx.clip(to: normalized)
            ctx.interpolationQuality = mode == .pixelate ? .none : .high
            ctx.draw(filtered, in: displayBounds)

        case .mosaicBrush(let points, let lineWidth, let mode, let intensity):
            guard !points.isEmpty else { return }
            guard let filtered = mosaicCache?.filteredImage(mode: mode, intensity: intensity) else { return }
            let clipPath: CGPath
            if points.count == 1 {
                let p = points[0]
                clipPath = CGPath(
                    ellipseIn: CGRect(x: p.x - lineWidth / 2, y: p.y - lineWidth / 2, width: lineWidth, height: lineWidth),
                    transform: nil
                )
            } else {
                let basePath = smoothPath(from: points)
                clipPath = basePath.copy(
                    strokingWithWidth: lineWidth,
                    lineCap: .round,
                    lineJoin: .round,
                    miterLimit: 4
                )
            }
            ctx.addPath(clipPath)
            ctx.clip()
            ctx.interpolationQuality = mode == .pixelate ? .none : .high
            ctx.draw(filtered, in: displayBounds)

        case .text(let origin, let text, let color, let fontSize, let isBold, let hasBackground):
            guard !text.isEmpty else { return }
            let font = isBold
                ? NSFont.systemFont(ofSize: fontSize, weight: .bold)
                : NSFont.systemFont(ofSize: fontSize, weight: .medium)

            let textColor: NSColor = hasBackground
                ? (color.isLight ? NSColor(white: 0.1, alpha: 1) : .white)
                : color.nsColor

            let shadow = NSShadow()
            if !hasBackground {
                shadow.shadowColor = color.isLight
                    ? NSColor.black.withAlphaComponent(0.65)
                    : NSColor.black.withAlphaComponent(0.30)
                shadow.shadowOffset = NSSize(width: 0, height: -1)
                shadow.shadowBlurRadius = 2.5
            }

            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: textColor,
                .shadow: shadow,
            ]

            let attrString = NSAttributedString(string: text, attributes: attrs)
            let textSize = attrString.size()
            let padX: CGFloat = hasBackground ? 8 : 0
            let padY: CGFloat = hasBackground ? 4 : 0

            // origin is the top-left corner of the text box in AppKit coordinates (y grows up)
            let boxRect = CGRect(
                x: origin.x,
                y: origin.y - textSize.height - padY * 2,
                width: textSize.width + padX * 2,
                height: textSize.height + padY * 2
            )

            if hasBackground {
                let bgPath = CGPath(roundedRect: boxRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
                ctx.setFillColor(color.nsColor.withAlphaComponent(0.92).cgColor)
                ctx.addPath(bgPath)
                ctx.fillPath()
            }

            NSGraphicsContext.saveGraphicsState()
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.current = nsCtx
            attrString.draw(at: NSPoint(x: boxRect.minX + padX, y: boxRect.minY + padY))
            NSGraphicsContext.restoreGraphicsState()

        case .step(let center, let number, let color, let radius):
            let circleRect = CGRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2,
                height: radius * 2
            )

            ctx.setShadow(
                offset: CGSize(width: 0, height: -1.5),
                blur: 4,
                color: NSColor.black.withAlphaComponent(0.35).cgColor
            )
            ctx.setFillColor(color.cgColor)
            ctx.fillEllipse(in: circleRect)
            ctx.setShadow(offset: .zero, blur: 0, color: nil)

            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
            ctx.setLineWidth(1.8)
            ctx.strokeEllipse(in: circleRect.insetBy(dx: 0.9, dy: 0.9))

            let label = "\(number)"
            let fontSize = label.count >= 2 ? radius * 0.96 : radius * 1.18
            let font = NSFont.systemFont(ofSize: fontSize, weight: .bold)
            let textColor: NSColor = color.isLight ? NSColor(white: 0.1, alpha: 1) : .white
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: textColor,
            ]
            let attrString = NSAttributedString(string: label, attributes: attrs)
            let textSize = attrString.size()
            let textOrigin = NSPoint(
                x: center.x - textSize.width / 2,
                y: center.y - textSize.height / 2
            )

            NSGraphicsContext.saveGraphicsState()
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.current = nsCtx
            attrString.draw(at: textOrigin)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private static func smoothPath(from points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)
        if points.count == 2 {
            path.addLine(to: points[1])
            return path
        }
        for i in 1..<(points.count - 1) {
            let current = points[i]
            let next = points[i + 1]
            let mid = CGPoint(x: (current.x + next.x) * 0.5, y: (current.y + next.y) * 0.5)
            path.addQuadCurve(to: mid, control: current)
        }
        if let last = points.last {
            path.addLine(to: last)
        }
        return path
    }

    /// Render the selected region + all annotations at full native Retina pixel resolution as PNG data.
    static func renderFinalPNG(
        display: CapturedDisplay,
        selectionRect: CGRect,
        annotations: [ScreenshotAnnotation],
        mosaicCache: MosaicImageCache?
    ) -> Data? {
        let displayBounds = CGRect(origin: .zero, size: display.screenFrame.size)
        let clampedSelection = selectionRect.standardized.intersection(displayBounds)
        guard !clampedSelection.isNull, clampedSelection.width >= 1, clampedSelection.height >= 1 else {
            return nil
        }

        let scaleX = CGFloat(display.cgImage.width) / max(displayBounds.width, 1)
        let scaleY = CGFloat(display.cgImage.height) / max(displayBounds.height, 1)

        let pixelWidth = max(Int((clampedSelection.width * scaleX).rounded()), 1)
        let pixelHeight = max(Int((clampedSelection.height * scaleY).rounded()), 1)

        let colorSpace = display.cgImage.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        // Transform into display-local AppKit point coordinates aligned so clampedSelection maps onto (0,0)-(pixelWidth,pixelHeight)
        ctx.scaleBy(x: scaleX, y: scaleY)
        ctx.translateBy(x: -clampedSelection.minX, y: -clampedSelection.minY)

        // Draw base frozen screenshot
        ctx.draw(display.cgImage, in: displayBounds)

        // Draw all annotations clipped to selection bounds
        ctx.clip(to: clampedSelection)
        draw(
            annotations: annotations,
            in: ctx,
            displayBounds: displayBounds,
            mosaicCache: mosaicCache
        )

        guard let outputImage = ctx.makeImage() else {
            return nil
        }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        let dpi = 72.0 * Double(display.backingScaleFactor)
        let properties: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
        ]
        CGImageDestinationAddImage(destination, outputImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return data as Data
    }
}
