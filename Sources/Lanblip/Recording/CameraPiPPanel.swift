import AppKit
import AVFoundation

enum CameraPiPShape: Int, CaseIterable, Sendable {
    case circle = 0
    case roundedSquare = 1
    case landscape = 2

    var title: String {
        switch self {
        case .circle: return "圆形"
        case .roundedSquare: return "圆角方形"
        case .landscape: return "16:9 横屏"
        }
    }

    var next: CameraPiPShape {
        let all = Self.allCases
        let nextIdx = (rawValue + 1) % all.count
        return all[nextIdx]
    }
}

@MainActor
final class CameraPiPPanel: NSPanel {
    var onClose: (() -> Void)?

    private let previewLayer: AVCaptureVideoPreviewLayer
    private let pipContentView: CameraPiPContentView
    private let hoverBar = NSVisualEffectView()
    private let statusLabel = NSTextField(labelWithString: "")
    private var hoverTrackingArea: NSTrackingArea?

    private var shape: CameraPiPShape = AppPreferences.shared.pipShape
    private var baseDiameter: CGFloat = AppPreferences.shared.pipDiameter
    private var isMirrored: Bool = AppPreferences.shared.pipMirrored

    init(session: AVCaptureSession, anchorRegion: CGRect?) {
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        self.previewLayer = layer

        let initialSize = NSSize(width: 176, height: 176)
        self.pipContentView = CameraPiPContentView(
            previewLayer: layer,
            frame: NSRect(origin: .zero, size: initialSize)
        )

        let origin = Self.defaultOrigin(for: initialSize, in: anchorRegion)

        super.init(
            contentRect: NSRect(origin: origin, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isFloatingPanel = true
        // Above normal windows so ScreenCaptureKit captures it cleanly inside the recording
        level = .floating
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        setupContent()
        applyShapeAndSizing(preserveCenter: false)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func reposition(inside regionInScreen: CGRect) {
        let origin = Self.defaultOrigin(for: frame.size, in: regionInScreen)
        setFrameOrigin(origin)
    }

    func updateStatusText(_ text: String?) {
        if let text, !text.isEmpty {
            statusLabel.stringValue = text
            statusLabel.isHidden = false
        } else {
            statusLabel.isHidden = true
        }
        applyMirroring()
    }

    func applyMirroring() {
        if let connection = previewLayer.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = isMirrored
        }
    }

    private static func defaultOrigin(for size: NSSize, in regionInScreen: CGRect?) -> NSPoint {
        let margin: CGFloat = 18
        if let region = regionInScreen {
            let screen = NSScreen.screens.first(where: { $0.frame.intersects(region) }) ?? NSScreen.main
            let anchor: CGRect
            if let screen {
                let safe = ScreenSafeArea.globalSafeRect(
                    screenFrame: screen.frame,
                    visibleFrame: screen.visibleFrame,
                    edgeMargin: 12,
                    autoHideBottomBuffer: 56
                )
                let clipped = region.intersection(safe)
                anchor = (!clipped.isNull && clipped.width >= size.width + margin * 2 && clipped.height >= size.height + margin * 2)
                    ? clipped
                    : region
            } else {
                anchor = region
            }
            if anchor.width >= size.width + margin * 2, anchor.height >= size.height + margin * 2 {
                return NSPoint(
                    x: (anchor.maxX - size.width - margin).rounded(),
                    y: (anchor.minY + margin).rounded()
                )
            }
        }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let safe = screen.map {
            ScreenSafeArea.globalSafeRect(
                screenFrame: $0.frame,
                visibleFrame: $0.visibleFrame,
                edgeMargin: 16,
                autoHideBottomBuffer: 56
            )
        } ?? NSRect(x: 16, y: 56, width: 1248, height: 728)
        return NSPoint(
            x: (safe.maxX - size.width - 8).rounded(),
            y: (safe.minY + 8).rounded()
        )
    }

    private func setupContent() {
        pipContentView.onDoubleClick = { [weak self] in
            self?.cycleShape()
        }

        statusLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.9)
        statusLabel.alignment = .center
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.isHidden = true
        pipContentView.addSubview(statusLabel)

        hoverBar.material = .hudWindow
        hoverBar.blendingMode = .withinWindow
        hoverBar.state = .active
        hoverBar.wantsLayer = true
        hoverBar.layer?.cornerRadius = 7
        hoverBar.layer?.masksToBounds = true
        hoverBar.layer?.borderWidth = 0.5
        hoverBar.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        hoverBar.alphaValue = 0
        hoverBar.translatesAutoresizingMaskIntoConstraints = false

        let shapeBtn = PiPHoverButton(symbolName: "circle.square", toolTip: "切换形状（双击也可切换）") { [weak self] in
            self?.cycleShape()
        }
        let mirrorBtn = PiPHoverButton(symbolName: "arrow.left.and.right.righttriangle.left.righttriangle.right", toolTip: "水平镜像") { [weak self] in
            self?.toggleMirror()
        }
        let closeBtn = PiPHoverButton(symbolName: "xmark", toolTip: "关闭摄像头画中画") { [weak self] in
            self?.onClose?()
        }

        let stack = NSStackView(views: [shapeBtn, mirrorBtn, closeBtn])
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 3, left: 4, bottom: 3, right: 4)
        stack.translatesAutoresizingMaskIntoConstraints = false
        hoverBar.addSubview(stack)
        pipContentView.addSubview(hoverBar)

        NSLayoutConstraint.activate([
            statusLabel.centerXAnchor.constraint(equalTo: pipContentView.centerXAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: pipContentView.centerYAnchor),
            statusLabel.widthAnchor.constraint(lessThanOrEqualTo: pipContentView.widthAnchor, constant: -16),

            stack.leadingAnchor.constraint(equalTo: hoverBar.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: hoverBar.trailingAnchor),
            stack.topAnchor.constraint(equalTo: hoverBar.topAnchor),
            stack.bottomAnchor.constraint(equalTo: hoverBar.bottomAnchor),

            hoverBar.centerXAnchor.constraint(equalTo: pipContentView.centerXAnchor),
            hoverBar.bottomAnchor.constraint(equalTo: pipContentView.bottomAnchor, constant: -10),
        ])

        contentView = pipContentView
        installTrackingArea()
        setupContextMenu()
    }

    private func installTrackingArea() {
        if let hoverTrackingArea {
            pipContentView.removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        pipContentView.addTrackingArea(area)
        hoverTrackingArea = area
    }

    private func setupContextMenu() {
        let menu = NSMenu()
        for candidate in CameraPiPShape.allCases {
            let item = NSMenuItem(title: "形状：\(candidate.title)", action: #selector(selectShapeMenu(_:)), keyEquivalent: "")
            item.target = self
            item.tag = candidate.rawValue
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let mirrorItem = NSMenuItem(title: "切换水平镜像", action: #selector(handleMenuToggleMirror), keyEquivalent: "")
        mirrorItem.target = self
        menu.addItem(mirrorItem)

        let closeItem = NSMenuItem(title: "关闭画中画", action: #selector(handleMenuClose), keyEquivalent: "")
        closeItem.target = self
        menu.addItem(closeItem)
        pipContentView.menu = menu
    }

    @objc private func selectShapeMenu(_ sender: NSMenuItem) {
        if let next = CameraPiPShape(rawValue: sender.tag) {
            shape = next
            AppPreferences.shared.pipShape = next
            applyShapeAndSizing(preserveCenter: true)
        }
    }

    @objc private func handleMenuToggleMirror() {
        toggleMirror()
    }

    @objc private func handleMenuClose() {
        onClose?()
    }

    private func cycleShape() {
        shape = shape.next
        AppPreferences.shared.pipShape = shape
        applyShapeAndSizing(preserveCenter: true)
    }

    private func toggleMirror() {
        isMirrored.toggle()
        AppPreferences.shared.pipMirrored = isMirrored
        applyMirroring()
    }

    private func applyShapeAndSizing(preserveCenter: Bool) {
        let size: NSSize
        let cornerRadius: CGFloat
        switch shape {
        case .circle:
            size = NSSize(width: baseDiameter, height: baseDiameter)
            cornerRadius = baseDiameter / 2.0
        case .roundedSquare:
            size = NSSize(width: baseDiameter, height: baseDiameter)
            cornerRadius = 22
        case .landscape:
            let w = (baseDiameter * 1.42).rounded()
            let h = (w * 9.0 / 16.0).rounded()
            size = NSSize(width: w, height: h)
            cornerRadius = 16
        }

        let center = NSPoint(x: frame.midX, y: frame.midY)
        let origin = preserveCenter
            ? NSPoint(x: (center.x - size.width / 2).rounded(), y: (center.y - size.height / 2).rounded())
            : frame.origin

        setFrame(NSRect(origin: origin, size: size), display: true)
        pipContentView.layer?.cornerRadius = cornerRadius
        invalidateShadow()
    }

    override func mouseEntered(with event: NSEvent) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            hoverBar.animator().alphaValue = 1
        }
    }

    override func mouseExited(with event: NSEvent) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            hoverBar.animator().alphaValue = 0
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY
        guard delta != 0 else { return }
        let step: CGFloat = event.hasPreciseScrollingDeltas ? delta * 0.7 : delta * 6.0
        let next = min(max(baseDiameter + step, 110), 340).rounded()
        guard abs(next - baseDiameter) >= 1 else { return }
        baseDiameter = next
        AppPreferences.shared.pipDiameter = next
        applyShapeAndSizing(preserveCenter: true)
    }
}

@MainActor
private final class CameraPiPContentView: NSView {
    var onDoubleClick: (() -> Void)?

    private let previewLayer: AVCaptureVideoPreviewLayer
    private var dragStartMouse: NSPoint?
    private var dragStartOrigin: NSPoint?

    init(previewLayer: AVCaptureVideoPreviewLayer, frame: NSRect) {
        self.previewLayer = previewLayer
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0.09, green: 0.09, blue: 0.11, alpha: 1.0).cgColor
        layer?.masksToBounds = true
        layer?.borderWidth = 2.0
        layer?.borderColor = NSColor.white.withAlphaComponent(0.32).cgColor

        previewLayer.frame = bounds
        layer?.addSublayer(previewLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.frame = bounds
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            dragStartMouse = nil
            dragStartOrigin = nil
            onDoubleClick?()
            return
        }
        dragStartMouse = NSEvent.mouseLocation
        dragStartOrigin = window?.frame.origin
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let startMouse = dragStartMouse, let startOrigin = dragStartOrigin else {
            return
        }
        let current = NSEvent.mouseLocation
        window.setFrameOrigin(NSPoint(
            x: (startOrigin.x + current.x - startMouse.x).rounded(),
            y: (startOrigin.y + current.y - startMouse.y).rounded()
        ))
    }

    override func mouseUp(with event: NSEvent) {
        dragStartMouse = nil
        dragStartOrigin = nil
    }
}

@MainActor
private final class PiPHoverButton: NSView {
    private let onClick: () -> Void
    private let iconView = NSImageView()
    private var trackingAreaRef: NSTrackingArea?

    init(symbolName: String, toolTip: String, onClick: @escaping () -> Void) {
        self.onClick = onClick
        super.init(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
        self.toolTip = toolTip
        wantsLayer = true
        layer?.cornerRadius = 4
        translatesAutoresizingMaskIntoConstraints = false

        let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: toolTip)?
            .withSymbolConfiguration(cfg)
        iconView.contentTintColor = .white
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 22),
            heightAnchor.constraint(equalToConstant: 22),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.20).cgColor
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    override func mouseDown(with event: NSEvent) {
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.30).cgColor
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        layer?.backgroundColor = NSColor.clear.cgColor
        if bounds.contains(pt) {
            onClick()
        }
    }
}
