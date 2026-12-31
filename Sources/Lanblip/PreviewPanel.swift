import AppKit
import AVFoundation

@MainActor
final class PreviewPanel: NSPanel {
    var onCapture: (() -> Void)?
    var onPin: (() -> Void)?
    var onCancel: (() -> Void)?

    private static let toolbarHeight: CGFloat = 34
    private static let toolbarGap: CGFloat = 8

    private let previewLayer: AVCaptureVideoPreviewLayer
    private let videoContainer: VideoPreviewView
    private let devicePill = NSView()
    private let deviceLabel = NSTextField(labelWithString: "")
    private let flashView = NSView()
    private let toolbarContainer = NSVisualEffectView()
    private let tooltipContainer = NSVisualEffectView()
    private let tooltipLabel = NSTextField(labelWithString: "")
    private weak var hoveredToolbarButton: NSView?

    init(session: AVCaptureSession, size: NSSize) {
        let layer = AVCaptureVideoPreviewLayer(session: session)
        self.previewLayer = layer
        self.videoContainer = VideoPreviewView(previewLayer: layer)

        let totalSize = NSSize(
            width: size.width,
            height: size.height + Self.toolbarGap + Self.toolbarHeight
        )

        super.init(
            contentRect: NSRect(origin: .zero, size: totalSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isFloatingPanel = true
        level = .statusBar
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        setupContentView(totalSize: totalSize)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// The exact screen rectangle occupied by the live video frame (excluding the bottom toolbar).
    var videoFrameInScreen: NSRect {
        let rectInWindow = videoContainer.convert(videoContainer.bounds, to: nil)
        return convertToScreen(rectInWindow)
    }

    private func setupContentView(totalSize: NSSize) {
        let root = NSView(frame: NSRect(origin: .zero, size: totalSize))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor

        // Video frame container
        videoContainer.layer?.backgroundColor = NSColor.black.cgColor
        videoContainer.layer?.cornerRadius = 10
        videoContainer.layer?.masksToBounds = true
        videoContainer.layer?.borderWidth = 1
        videoContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        videoContainer.translatesAutoresizingMaskIntoConstraints = false

        // Subtle top-left device name pill
        devicePill.wantsLayer = true
        devicePill.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.52).cgColor
        devicePill.layer?.cornerRadius = 6
        devicePill.translatesAutoresizingMaskIntoConstraints = false

        deviceLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        deviceLabel.textColor = NSColor.white.withAlphaComponent(0.90)
        deviceLabel.lineBreakMode = .byTruncatingMiddle
        deviceLabel.translatesAutoresizingMaskIntoConstraints = false
        devicePill.addSubview(deviceLabel)
        videoContainer.addSubview(devicePill)

        // White shutter flash overlay (covers only the video frame)
        flashView.wantsLayer = true
        flashView.layer?.backgroundColor = NSColor.white.cgColor
        flashView.alphaValue = 0
        flashView.translatesAutoresizingMaskIntoConstraints = false
        videoContainer.addSubview(flashView)

        root.addSubview(videoContainer)

        // Compact Snipaste-style icon-only floating toolbar
        toolbarContainer.material = .hudWindow
        toolbarContainer.blendingMode = .behindWindow
        toolbarContainer.state = .active
        toolbarContainer.wantsLayer = true
        toolbarContainer.layer?.cornerRadius = 8
        toolbarContainer.layer?.masksToBounds = true
        toolbarContainer.layer?.borderWidth = 0.75
        toolbarContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        toolbarContainer.translatesAutoresizingMaskIntoConstraints = false

        let pinButton = ToolbarIconButton(
            symbolName: "pin.fill",
            hintText: "贴图 (P)",
            tintColor: NSColor.white.withAlphaComponent(0.92),
            hoverTintColor: NSColor.systemBlue,
            onHoverChange: { [weak self] hovered, button in
                self?.handleToolbarHover(hovered: hovered, button: button, hint: "贴图 (P)")
            },
            onClick: { [weak self] in
                self?.onPin?()
            }
        )

        let copyButton = ToolbarIconButton(
            symbolName: "checkmark",
            hintText: "拍照并复制 (Space)",
            tintColor: NSColor.systemGreen,
            hoverTintColor: NSColor.systemGreen,
            onHoverChange: { [weak self] hovered, button in
                self?.handleToolbarHover(hovered: hovered, button: button, hint: "拍照并复制 (Space)")
            },
            onClick: { [weak self] in
                self?.onCapture?()
            }
        )

        let cancelButton = ToolbarIconButton(
            symbolName: "xmark",
            hintText: "取消 (Esc)",
            tintColor: NSColor.white.withAlphaComponent(0.75),
            hoverTintColor: NSColor.white,
            onHoverChange: { [weak self] hovered, button in
                self?.handleToolbarHover(hovered: hovered, button: button, hint: "取消 (Esc)")
            },
            onClick: { [weak self] in
                self?.onCancel?()
            }
        )

        let divider = makeToolbarDivider()

        let toolbarStack = NSStackView(views: [pinButton, divider, copyButton, cancelButton])
        toolbarStack.orientation = .horizontal
        toolbarStack.alignment = .centerY
        toolbarStack.spacing = 3
        toolbarStack.edgeInsets = NSEdgeInsets(top: 3, left: 5, bottom: 3, right: 5)
        toolbarStack.translatesAutoresizingMaskIntoConstraints = false
        toolbarContainer.addSubview(toolbarStack)

        root.addSubview(toolbarContainer)

        // Instant hover tooltip (manual frame — completely decoupled from toolbar Auto Layout)
        tooltipContainer.material = .hudWindow
        tooltipContainer.blendingMode = .withinWindow
        tooltipContainer.state = .active
        tooltipContainer.wantsLayer = true
        tooltipContainer.layer?.cornerRadius = 6
        tooltipContainer.layer?.masksToBounds = true
        tooltipContainer.layer?.borderWidth = 0.5
        tooltipContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        tooltipContainer.alphaValue = 0

        tooltipLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        tooltipLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        tooltipLabel.alignment = .center
        tooltipContainer.addSubview(tooltipLabel)
        root.addSubview(tooltipContainer)

        NSLayoutConstraint.activate([
            videoContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            videoContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            videoContainer.topAnchor.constraint(equalTo: root.topAnchor),
            videoContainer.bottomAnchor.constraint(
                equalTo: toolbarContainer.topAnchor,
                constant: -Self.toolbarGap
            ),

            deviceLabel.leadingAnchor.constraint(equalTo: devicePill.leadingAnchor, constant: 8),
            deviceLabel.trailingAnchor.constraint(equalTo: devicePill.trailingAnchor, constant: -8),
            deviceLabel.topAnchor.constraint(equalTo: devicePill.topAnchor, constant: 3),
            deviceLabel.bottomAnchor.constraint(equalTo: devicePill.bottomAnchor, constant: -3),

            devicePill.leadingAnchor.constraint(equalTo: videoContainer.leadingAnchor, constant: 10),
            devicePill.topAnchor.constraint(equalTo: videoContainer.topAnchor, constant: 10),
            devicePill.widthAnchor.constraint(lessThanOrEqualTo: videoContainer.widthAnchor, constant: -20),

            flashView.leadingAnchor.constraint(equalTo: videoContainer.leadingAnchor),
            flashView.trailingAnchor.constraint(equalTo: videoContainer.trailingAnchor),
            flashView.topAnchor.constraint(equalTo: videoContainer.topAnchor),
            flashView.bottomAnchor.constraint(equalTo: videoContainer.bottomAnchor),

            toolbarStack.leadingAnchor.constraint(equalTo: toolbarContainer.leadingAnchor),
            toolbarStack.trailingAnchor.constraint(equalTo: toolbarContainer.trailingAnchor),
            toolbarStack.topAnchor.constraint(equalTo: toolbarContainer.topAnchor),
            toolbarStack.bottomAnchor.constraint(equalTo: toolbarContainer.bottomAnchor),

            toolbarContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            toolbarContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            toolbarContainer.heightAnchor.constraint(equalToConstant: Self.toolbarHeight),
        ])

        contentView = root
    }

    private func handleToolbarHover(hovered: Bool, button: NSView, hint: String) {
        if hovered {
            guard let root = contentView else { return }
            hoveredToolbarButton = button
            tooltipLabel.stringValue = hint
            tooltipLabel.sizeToFit()

            let padX: CGFloat = 8
            let padY: CGFloat = 3
            let width = (tooltipLabel.frame.width + padX * 2).rounded()
            let height = (tooltipLabel.frame.height + padY * 2).rounded()
            let buttonMidX = button.convert(button.bounds, to: root).midX
            let x = min(max(buttonMidX - width / 2, 4), root.bounds.width - width - 4).rounded()
            let y = (toolbarContainer.frame.maxY + 6).rounded()

            tooltipContainer.frame = NSRect(x: x, y: y, width: width, height: height)
            tooltipLabel.frame = NSRect(x: padX, y: padY, width: tooltipLabel.frame.width, height: tooltipLabel.frame.height)

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.09
                tooltipContainer.animator().alphaValue = 1
            }
        } else {
            guard hoveredToolbarButton === button else { return }
            hoveredToolbarButton = nil
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                tooltipContainer.animator().alphaValue = 0
            }
        }
    }

    private func makeToolbarDivider() -> NSView {
        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.heightAnchor.constraint(equalToConstant: 14),
        ])
        return divider
    }

    func disableMirroringIfPossible() {
        if let connection = previewLayer.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = AppPreferences.shared.mirrorCameraPreview
        }
    }

    func updateHint(deviceName: String) {
        deviceLabel.stringValue = deviceName
        disableMirroringIfPossible()
    }

    func updateSize(forAspectRatio aspectRatio: CGFloat, recenterOnScreen: Bool = true) {
        let clampedAspect = min(max(aspectRatio, 0.45), 2.6)
        let maxVideoWidth: CGFloat = 640
        let maxVideoHeight: CGFloat = 540

        let videoWidth: CGFloat
        let videoHeight: CGFloat
        if maxVideoWidth / clampedAspect <= maxVideoHeight {
            videoWidth = maxVideoWidth
            videoHeight = (maxVideoWidth / clampedAspect).rounded()
        } else {
            videoHeight = maxVideoHeight
            videoWidth = (maxVideoHeight * clampedAspect).rounded()
        }

        let totalHeight = videoHeight + Self.toolbarGap + Self.toolbarHeight
        let previousCenter = NSPoint(x: frame.midX, y: frame.midY)

        if abs(frame.width - videoWidth) > 1 || abs(frame.height - totalHeight) > 1 {
            setContentSize(NSSize(width: videoWidth, height: totalHeight))
            layoutIfNeeded()
            previewLayer.frame = videoContainer.bounds
            if recenterOnScreen {
                centerOnActiveScreen()
            } else {
                var nextOrigin = NSPoint(
                    x: (previousCenter.x - frame.width / 2).rounded(),
                    y: (previousCenter.y - frame.height / 2).rounded()
                )
                if let visible = (screen ?? NSScreen.main)?.visibleFrame {
                    nextOrigin.x = min(max(nextOrigin.x, visible.minX), max(visible.minX, visible.maxX - frame.width))
                    nextOrigin.y = min(max(nextOrigin.y, visible.minY), max(visible.minY, visible.maxY - frame.height))
                }
                setFrameOrigin(nextOrigin)
            }
        } else if recenterOnScreen {
            centerOnActiveScreen()
        }
    }

    func centerOnActiveScreen() {
        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) } ?? NSScreen.main
        guard let visibleFrame = screen?.visibleFrame ?? screen?.frame else { return }
        let x = visibleFrame.midX - frame.width / 2
        let y = visibleFrame.midY - frame.height / 2
        setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
    }

    func playShutterFlash(completion: @escaping @MainActor () -> Void) {
        flashView.alphaValue = 0.85
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.11
            flashView.animator().alphaValue = 0
        }, completionHandler: {
            Task { @MainActor in
                completion()
            }
        })
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased()

        switch event.keyCode {
        case 49, 36, 76: // Space, Return, Numpad Enter
            onCapture?()
            return
        case 53: // Esc
            onCancel?()
            return
        default:
            break
        }

        // Pin shortcut: P (Pin) or T (Snipaste 贴图习惯)
        if modifiers.isEmpty && (key == "p" || key == "t") {
            onPin?()
            return
        }

        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

@MainActor
private final class VideoPreviewView: NSView {
    private let previewLayer: AVCaptureVideoPreviewLayer

    init(previewLayer: AVCaptureVideoPreviewLayer) {
        self.previewLayer = previewLayer
        super.init(frame: .zero)
        wantsLayer = true
        previewLayer.videoGravity = .resizeAspect
        layer?.addSublayer(previewLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.frame = bounds
        CATransaction.commit()
    }
}

@MainActor
private final class ToolbarIconButton: NSView {
    private let onHoverChange: (Bool, NSView) -> Void
    private let onClick: () -> Void
    private let tintColor: NSColor
    private let hoverTintColor: NSColor
    private let iconView = NSImageView()
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?

    init(
        symbolName: String,
        hintText: String,
        tintColor: NSColor,
        hoverTintColor: NSColor,
        onHoverChange: @escaping (Bool, NSView) -> Void,
        onClick: @escaping () -> Void
    ) {
        self.tintColor = tintColor
        self.hoverTintColor = hoverTintColor
        self.onHoverChange = onHoverChange
        self.onClick = onClick
        super.init(frame: NSRect(x: 0, y: 0, width: 28, height: 28))

        wantsLayer = true
        layer?.cornerRadius = 6
        translatesAutoresizingMaskIntoConstraints = false

        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: hintText)?
            .withSymbolConfiguration(config)
        iconView.contentTintColor = tintColor
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 28),
            heightAnchor.constraint(equalToConstant: 28),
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
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        iconView.contentTintColor = hoverTintColor
        onHoverChange(true, self)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        layer?.backgroundColor = NSColor.clear.cgColor
        iconView.contentTintColor = tintColor
        onHoverChange(false, self)
    }

    override func mouseDown(with event: NSEvent) {
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.24).cgColor
    }

    override func mouseUp(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        layer?.backgroundColor = isHovered
            ? NSColor.white.withAlphaComponent(0.14).cgColor
            : NSColor.clear.cgColor
        if bounds.contains(localPoint) {
            onClick()
        }
    }
}
