import AppKit
import CoreGraphics

@MainActor
final class MagnifierLoupeView: NSView {
    private static let cols = 17
    private static let rows = 13
    private static let cellSize: CGFloat = 8
    private static let gridWidth: CGFloat = CGFloat(cols) * cellSize   // 136
    private static let gridHeight: CGFloat = CGFloat(rows) * cellSize  // 104
    private static let infoHeight: CGFloat = 54
    static let loupeSize = NSSize(width: gridWidth, height: gridHeight + infoHeight)

    private let display: CapturedDisplay
    private var centerPixelX: Int = 0
    private var centerPixelY: Int = 0
    private var currentColor: PixelColor = PixelColor(r: 0, g: 0, b: 0)
    private var coordinateText: String = "0, 0"
    var useRGBFormat: Bool = false {
        didSet { needsDisplay = true }
    }

    init(display: CapturedDisplay) {
        self.display = display
        super.init(frame: NSRect(origin: .zero, size: Self.loupeSize))
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil // Completely click-through
    }

    var currentColorString: String {
        useRGBFormat ? "rgb(\(currentColor.rgbString))" : currentColor.hexString
    }

    func update(
        cursorLocalPoint: CGPoint,
        selectionPixelSize: (Int, Int)?,
        in containerBounds: CGRect
    ) {
        let (px, py) = display.pixelPoint(fromLocalPoint: cursorLocalPoint)
        centerPixelX = px
        centerPixelY = py
        currentColor = display.pixelSampler.pixelColor(atPixelX: px, pixelY: py)

        if let (w, h) = selectionPixelSize {
            coordinateText = "\(w) × \(h)"
        } else {
            coordinateText = "\(px), \(py)"
        }

        // Smart placement near cursor (prefer bottom-right; flip cleanly near edges)
        let offset: CGFloat = 20
        let size = Self.loupeSize
        var x = cursorLocalPoint.x + offset
        var y = cursorLocalPoint.y - size.height - offset

        if x + size.width > containerBounds.maxX - 8 {
            x = cursorLocalPoint.x - size.width - offset
        }
        if y < containerBounds.minY + 8 {
            y = cursorLocalPoint.y + offset
        }
        x = min(max(x, containerBounds.minX + 8), containerBounds.maxX - size.width - 8)
        y = min(max(y, containerBounds.minY + 8), containerBounds.maxY - size.height - 8)

        frame = NSRect(origin: NSPoint(x: x.rounded(), y: y.rounded()), size: size)
        isHidden = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // Dark info panel backdrop
        ctx.setFillColor(NSColor(white: 0.09, alpha: 0.94).cgColor)
        ctx.fill(bounds)

        // Draw magnified pixel grid on top portion (y from infoHeight to bounds.height)
        let halfCols = Self.cols / 2
        let halfRows = Self.rows / 2
        let sampler = display.pixelSampler
        let cell = Self.cellSize
        let gridOriginY = Self.infoHeight

        for row in 0..<Self.rows {
            // Row 0 is top of grid visually (highest y in AppKit), corresponding to smallest pixelY
            let sampleY = centerPixelY - halfRows + row
            let drawY = gridOriginY + CGFloat(Self.rows - 1 - row) * cell

            for col in 0..<Self.cols {
                let sampleX = centerPixelX - halfCols + col
                let drawX = CGFloat(col) * cell

                if sampleX >= 0, sampleX < sampler.width, sampleY >= 0, sampleY < sampler.height {
                    let c = sampler.pixelColor(atPixelX: sampleX, pixelY: sampleY)
                    ctx.setFillColor(
                        CGColor(
                            srgbRed: CGFloat(c.r) / 255.0,
                            green: CGFloat(c.g) / 255.0,
                            blue: CGFloat(c.b) / 255.0,
                            alpha: 1.0
                        )
                    )
                } else {
                    ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 1.0))
                }
                ctx.fill(CGRect(x: drawX, y: drawY, width: cell, height: cell))
            }
        }

        // Subtle pixel grid lines
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.08).cgColor)
        ctx.setLineWidth(0.5)
        for col in 1..<Self.cols {
            let x = CGFloat(col) * cell
            ctx.move(to: CGPoint(x: x, y: gridOriginY))
            ctx.addLine(to: CGPoint(x: x, y: bounds.maxY))
        }
        for row in 1..<Self.rows {
            let y = gridOriginY + CGFloat(row) * cell
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: bounds.maxX, y: y))
        }
        ctx.strokePath()

        // Snipaste-style translucent cyan crosshair bands & highlighted center pixel
        let centerX = CGFloat(halfCols) * cell
        let centerY = gridOriginY + CGFloat(halfRows) * cell
        let accent = NSColor(srgbRed: 0.0, green: 0.78, blue: 1.0, alpha: 1.0)

        ctx.setFillColor(accent.withAlphaComponent(0.24).cgColor)
        ctx.fill(CGRect(x: centerX, y: gridOriginY, width: cell, height: Self.gridHeight))
        ctx.fill(CGRect(x: 0, y: centerY, width: Self.gridWidth, height: cell))

        let centerCellRect = CGRect(x: centerX, y: centerY, width: cell, height: cell)
        ctx.setStrokeColor(accent.cgColor)
        ctx.setLineWidth(1.5)
        ctx.stroke(centerCellRect.insetBy(dx: -0.5, dy: -0.5))
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
        ctx.setLineWidth(0.75)
        ctx.stroke(centerCellRect.insetBy(dx: 0.75, dy: 0.75))

        // Divider between pixel grid and info section
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.16).cgColor)
        ctx.fill(CGRect(x: 0, y: gridOriginY - 0.5, width: bounds.width, height: 0.75))

        // Info text section
        let monoFont = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium)
        let coordAttrs: [NSAttributedString.Key: Any] = [
            .font: monoFont,
            .foregroundColor: NSColor.white.withAlphaComponent(0.92),
        ]
        NSAttributedString(string: coordinateText, attributes: coordAttrs)
            .draw(at: NSPoint(x: 8, y: 36))

        // Color swatch + hex/rgb string
        let swatchRect = CGRect(x: 8, y: 20, width: 11, height: 11)
        let swatchPath = CGPath(roundedRect: swatchRect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
        ctx.setFillColor(currentColor.nsColor.cgColor)
        ctx.addPath(swatchPath)
        ctx.fillPath()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.55).cgColor)
        ctx.setLineWidth(0.75)
        ctx.addPath(swatchPath)
        ctx.strokePath()

        let colorText = useRGBFormat ? currentColor.rgbString : currentColor.hexString
        let colorAttrs: [NSAttributedString.Key: Any] = [
            .font: monoFont,
            .foregroundColor: NSColor.white.withAlphaComponent(0.95),
        ]
        NSAttributedString(string: colorText, attributes: colorAttrs)
            .draw(at: NSPoint(x: 24, y: 19))

        // Subtle hotkey legend
        let hintAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.46),
        ]
        NSAttributedString(string: "Shift 格式 · C 复制色值", attributes: hintAttrs)
            .draw(at: NSPoint(x: 8, y: 5))
    }
}
