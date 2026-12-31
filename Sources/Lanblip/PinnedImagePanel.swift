import AppKit
import ImageIO
import UniformTypeIdentifiers

@MainActor
final class PinnedImagePanel: NSPanel {
    var onClose: ((PinnedImagePanel) -> Void)?

    private let pngData: Data
    private let imageAspectRatio: CGFloat
    private let baseSize: NSSize

    private let canvasView: PinnedCanvasView
    private let hoverBar = NSVisualEffectView()
    private let toastLabel = NSTextField(labelWithString: "")
    private let toastContainer = NSView()

    private var currentScale: CGFloat = 1.0
    private var hoverTrackingArea: NSTrackingArea?
    private var isClosing = false

    init?(pngData: Data, frameInScreen: NSRect, preserveExactFrame: Bool = false) {
        guard
            let source = CGImageSourceCreateWithData(pngData as CFData, nil),
            let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil),
            cgImage.width > 0,
            cgImage.height > 0
        else {
            return nil
        }

        self.pngData = pngData
        let aspect = CGFloat(cgImage.width) / CGFloat(cgImage.height)
        self.imageAspectRatio = aspect

        let fittedSize: NSSize
        let origin: NSPoint
        if preserveExactFrame {
            fittedSize = NSSize(
                width: max(frameInScreen.width.rounded(), 20),
                height: max(frameInScreen.height.rounded(), 20)
            )
            origin = NSPoint(
                x: frameInScreen.origin.x.rounded(),
                y: frameInScreen.origin.y.rounded()
            )
        } else {
            // Aspect-fit strictly inside the preview video frame so the pinned image is NEVER enlarged
            let availableW = max(frameInScreen.width, 160)
            let availableH = max(frameInScreen.height, 90)
            if availableW / availableH > aspect {
                let h = availableH.rounded()
                fittedSize = NSSize(width: (h * aspect).rounded(), height: h)
            } else {
                let w = availableW.rounded()
                fittedSize = NSSize(width: w, height: (w / aspect).rounded())
            }
            origin = NSPoint(
                x: (frameInScreen.midX - fittedSize.width / 2).rounded(),
                y: (frameInScreen.midY - fittedSize.height / 2).rounded()
            )
        }
        self.baseSize = fittedSize
        self.canvasView = PinnedCanvasView(
            cgImage: cgImage,
            frame: NSRect(origin: .zero, size: fittedSize),
            cornerRadius: preserveExactFrame ? 2 : 8
        )

        super.init(
            contentRect: NSRect(origin: origin, size: fittedSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        // Handled explicitly in PinnedCanvasView so single-drag and double-click never conflict
        isMovableByWindowBackground = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        setupContent()
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    private func setupContent() {
        canvasView.onDoubleClick = { [weak self] in
            self?.copyAndClose()
        }

        // Subtle hover overlay bar (top-right: Copy + Close)
        hoverBar.material = .hudWindow
        hoverBar.blendingMode = .withinWindow
        hoverBar.state = .active
        hoverBar.wantsLayer = true
        hoverBar.layer?.cornerRadius = 6
        hoverBar.layer?.masksToBounds = true
        hoverBar.layer?.borderWidth = 0.5
        hoverBar.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        hoverBar.alphaValue = 0
        hoverBar.translatesAutoresizingMaskIntoConstraints = false

        let copyButton = HoverOverlayButton(
            symbolName: "doc.on.doc",
            toolTip: "复制图片 (⌘C / 双击复制并关闭)",
            tintColor: .white
        ) { [weak self] in
            self?.copyToPasteboard()
        }

        let closeButton = HoverOverlayButton(
            symbolName: "xmark",
            toolTip: "关闭贴图 (Esc)",
            tintColor: NSColor.white.withAlphaComponent(0.9)
        ) { [weak self] in
            self?.closePinnedPanel()
        }

        let stack = NSStackView(views: [copyButton, closeButton])
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 3, left: 4, bottom: 3, right: 4)
        stack.translatesAutoresizingMaskIntoConstraints = false
        hoverBar.addSubview(stack)
        canvasView.addSubview(hoverBar)

        // Brief toast pill ("已复制" / zoom %)
        toastContainer.wantsLayer = true
        toastContainer.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.7).cgColor
        toastContainer.layer?.cornerRadius = 6
        toastContainer.alphaValue = 0
        toastContainer.translatesAutoresizingMaskIntoConstraints = false

        toastLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        toastLabel.textColor = .white
        toastLabel.alignment = .center
        toastLabel.translatesAutoresizingMaskIntoConstraints = false
        toastContainer.addSubview(toastLabel)
        canvasView.addSubview(toastContainer)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: hoverBar.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: hoverBar.trailingAnchor),
            stack.topAnchor.constraint(equalTo: hoverBar.topAnchor),
            stack.bottomAnchor.constraint(equalTo: hoverBar.bottomAnchor),

            hoverBar.topAnchor.constraint(equalTo: canvasView.topAnchor, constant: 8),
            hoverBar.trailingAnchor.constraint(equalTo: canvasView.trailingAnchor, constant: -8),

            toastLabel.leadingAnchor.constraint(equalTo: toastContainer.leadingAnchor, constant: 10),
            toastLabel.trailingAnchor.constraint(equalTo: toastContainer.trailingAnchor, constant: -10),
            toastLabel.topAnchor.constraint(equalTo: toastContainer.topAnchor, constant: 4),
            toastLabel.bottomAnchor.constraint(equalTo: toastContainer.bottomAnchor, constant: -4),

            toastContainer.centerXAnchor.constraint(equalTo: canvasView.centerXAnchor),
            toastContainer.bottomAnchor.constraint(equalTo: canvasView.bottomAnchor, constant: -10),
        ])

        contentView = canvasView
        installTrackingArea()
        setupContextMenu()
    }

    private func installTrackingArea() {
        if let hoverTrackingArea {
            canvasView.removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        canvasView.addTrackingArea(area)
        hoverTrackingArea = area
    }

    private func setupContextMenu() {
        let menu = NSMenu()

        let copyCloseItem = NSMenuItem(
            title: "复制并关闭（双击）",
            action: #selector(handleMenuCopyAndClose),
            keyEquivalent: ""
        )
        copyCloseItem.target = self
        menu.addItem(copyCloseItem)

        let copyItem = NSMenuItem(title: "仅复制图片", action: #selector(handleMenuCopy), keyEquivalent: "c")
        copyItem.target = self
        menu.addItem(copyItem)

        let saveItem = NSMenuItem(title: "另存为 PNG…", action: #selector(handleMenuSave), keyEquivalent: "s")
        saveItem.target = self
        menu.addItem(saveItem)

        menu.addItem(.separator())

        let resetZoomItem = NSMenuItem(title: "重置大小", action: #selector(handleMenuResetSize), keyEquivalent: "0")
        resetZoomItem.target = self
        menu.addItem(resetZoomItem)

        let resetOpacityItem = NSMenuItem(title: "重置不透明度", action: #selector(handleMenuResetOpacity), keyEquivalent: "")
        resetOpacityItem.target = self
        menu.addItem(resetOpacityItem)

        menu.addItem(.separator())

        let closeItem = NSMenuItem(title: "关闭贴图", action: #selector(handleMenuClose), keyEquivalent: "w")
        closeItem.target = self
        menu.addItem(closeItem)

        canvasView.menu = menu
    }

    override func mouseEntered(with event: NSEvent) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            hoverBar.animator().alphaValue = 1
        }
    }

    override func mouseExited(with event: NSEvent) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            hoverBar.animator().alphaValue = 0
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY
        guard delta != 0 else { return }

        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command) || modifiers.contains(.control) {
            let step: CGFloat = event.hasPreciseScrollingDeltas ? delta * 0.005 : delta * 0.05
            let nextAlpha = min(max(alphaValue + step, 0.25), 1.0)
            alphaValue = nextAlpha
            showToast("不透明度 \(Int((nextAlpha * 100).rounded()))%")
            return
        }

        let zoomFactor: CGFloat = event.hasPreciseScrollingDeltas
            ? (1.0 + delta * 0.006)
            : (1.0 + delta * 0.06)
        applyScale(currentScale * zoomFactor)
    }

    private func applyScale(_ proposedScale: CGFloat) {
        let clamped = min(max(proposedScale, 0.25), 3.0)
        guard abs(clamped - currentScale) > 0.001 else { return }
        currentScale = clamped

        let newWidth = (baseSize.width * currentScale).rounded()
        let newHeight = (newWidth / imageAspectRatio).rounded()
        let center = NSPoint(x: frame.midX, y: frame.midY)
        let newFrame = NSRect(
            x: (center.x - newWidth / 2).rounded(),
            y: (center.y - newHeight / 2).rounded(),
            width: newWidth,
            height: newHeight
        )
        setFrame(newFrame, display: true)
        showToast("\(Int((currentScale * 100).rounded()))%")
    }

    private func writePNGToPasteboard() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setData(pngData, forType: .png)
    }

    func copyToPasteboard() {
        writePNGToPasteboard()
        showToast("已复制到剪贴板")
    }

    func copyAndClose() {
        guard !isClosing else { return }
        isClosing = true

        // Copy immediately so Cmd+V right after double-clicking always has the image
        writePNGToPasteboard()

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.08
            self.animator().alphaValue = 0
        }, completionHandler: {
            Task { @MainActor [weak self] in
                self?.closePinnedPanel()
            }
        })
    }

    private func saveAsPNG() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.directoryURL = AppPreferences.shared.resolvedSaveDirectoryURL
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        panel.nameFieldStringValue = "Lanblip-\(formatter.string(from: Date())).png"

        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try pngData.write(to: url, options: .atomic)
                showToast("已保存 PNG")
            } catch {
                showToast("保存失败")
            }
        }
    }

    func closePinnedPanel() {
        orderOut(nil)
        onClose?(self)
    }

    private func showToast(_ text: String) {
        toastLabel.stringValue = text
        toastContainer.alphaValue = 1
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(fadeOutToast), object: nil)
        perform(#selector(fadeOutToast), with: nil, afterDelay: 0.9)
    }

    @objc private func fadeOutToast() {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            toastContainer.animator().alphaValue = 0
        }
    }

    @objc private func handleMenuCopyAndClose() {
        copyAndClose()
    }

    @objc private func handleMenuCopy() {
        copyToPasteboard()
    }

    @objc private func handleMenuSave() {
        saveAsPNG()
    }

    @objc private func handleMenuResetSize() {
        applyScale(1.0)
    }

    @objc private func handleMenuResetOpacity() {
        alphaValue = 1.0
        showToast("不透明度 100%")
    }

    @objc private func handleMenuClose() {
        closePinnedPanel()
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased()

        if event.keyCode == 53 { // Esc
            closePinnedPanel()
            return
        }

        if modifiers.contains(.command) {
            switch key {
            case "c":
                copyToPasteboard()
                return
            case "s":
                saveAsPNG()
                return
            case "w":
                closePinnedPanel()
                return
            case "0":
                applyScale(1.0)
                return
            case "=", "+":
                applyScale(currentScale * 1.15)
                return
            case "-":
                applyScale(currentScale / 1.15)
                return
            default:
                break
            }
        } else {
            switch key {
            case "=", "+":
                applyScale(currentScale * 1.15)
                return
            case "-":
                applyScale(currentScale / 1.15)
                return
            case "0":
                applyScale(1.0)
                return
            default:
                break
            }
        }

        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        closePinnedPanel()
    }
}

/// Custom layer-backed image canvas that:
/// - Has no intrinsic content size (never blows up the panel to raw camera pixel dimensions)
/// - Handles single-click dragging cleanly (even on first click while inactive)
/// - Handles double-click reliably to copy and close
@MainActor
private final class PinnedCanvasView: NSView {
    var onDoubleClick: (() -> Void)?

    private let imageLayer = CALayer()
    private var dragStartMouseScreen: NSPoint?
    private var dragStartWindowOrigin: NSPoint?

    init(cgImage: CGImage, frame: NSRect, cornerRadius: CGFloat = 8) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.cornerRadius = cornerRadius
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor

        imageLayer.contents = cgImage
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.magnificationFilter = .trilinear
        imageLayer.minificationFilter = .trilinear
        imageLayer.frame = bounds
        layer?.addSublayer(imageLayer)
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
        imageLayer.frame = bounds
        imageLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            dragStartMouseScreen = nil
            dragStartWindowOrigin = nil
            onDoubleClick?()
            return
        }

        window?.makeKey()
        dragStartMouseScreen = NSEvent.mouseLocation
        dragStartWindowOrigin = window?.frame.origin
    }

    override func mouseDragged(with event: NSEvent) {
        guard
            let window,
            let startMouse = dragStartMouseScreen,
            let startOrigin = dragStartWindowOrigin
        else {
            return
        }
        let current = NSEvent.mouseLocation
        let newOrigin = NSPoint(
            x: (startOrigin.x + (current.x - startMouse.x)).rounded(),
            y: (startOrigin.y + (current.y - startMouse.y)).rounded()
        )
        window.setFrameOrigin(newOrigin)
    }

    override func mouseUp(with event: NSEvent) {
        dragStartMouseScreen = nil
        dragStartWindowOrigin = nil
    }
}

@MainActor
private final class HoverOverlayButton: NSView {
    private let onClick: () -> Void
    private let iconView = NSImageView()
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?

    init(symbolName: String, toolTip: String, tintColor: NSColor, onClick: @escaping () -> Void) {
        self.onClick = onClick
        super.init(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
        self.toolTip = toolTip

        wantsLayer = true
        layer?.cornerRadius = 4
        translatesAutoresizingMaskIntoConstraints = false

        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: toolTip)?
            .withSymbolConfiguration(config)
        iconView.contentTintColor = tintColor
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 24),
            heightAnchor.constraint(equalToConstant: 24),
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
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    override func mouseDown(with event: NSEvent) {
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.30).cgColor
    }

    override func mouseUp(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        layer?.backgroundColor = isHovered
            ? NSColor.white.withAlphaComponent(0.18).cgColor
            : NSColor.clear.cgColor
        if bounds.contains(localPoint) {
            onClick()
        }
    }
}
