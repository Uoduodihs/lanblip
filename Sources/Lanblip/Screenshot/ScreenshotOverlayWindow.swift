import AppKit
import CoreGraphics

@MainActor
final class ScreenshotOverlayWindow: NSPanel {
    let display: CapturedDisplay
    let canvasView: ScreenshotCanvasView

    init(display: CapturedDisplay) {
        self.display = display
        self.canvasView = ScreenshotCanvasView(display: display)

        super.init(
            contentRect: display.screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isOpaque = true
        backgroundColor = .black
        hasShadow = false
        animationBehavior = .none
        isFloatingPanel = true
        level = .screenSaver
        hidesOnDeactivate = false
        isMovable = false
        acceptsMouseMovedEvents = true
        ignoresMouseEvents = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        canvasView.frame = NSRect(origin: .zero, size: display.screenFrame.size)
        contentView = canvasView
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        canvasView.handleEscapeKey()
    }
}

@MainActor
final class ScreenshotCanvasView: NSView, NSTextViewDelegate {
    enum InteractionState {
        case hovering
        case selecting(anchor: CGPoint, current: CGPoint)
        case selected
    }

    private enum ResizeHandle: CaseIterable {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    }

    private enum DragOperation {
        case none
        case movingSelection(startPoint: CGPoint, originalRect: CGRect)
        case resizingSelection(handle: ResizeHandle, startPoint: CGPoint, originalRect: CGRect)
        case drawingShape(tool: AnnotationTool, anchor: CGPoint)
        case drawingFreehand(tool: AnnotationTool, points: [CGPoint])
    }

    // Callbacks wired by ScreenshotCoordinator
    var onDidBecomeActiveDisplay: (() -> Void)?
    var onCopySelection: ((CapturedDisplay, CGRect, [ScreenshotAnnotation], MosaicImageCache) -> Void)?
    var onRecordSelection: ((CapturedDisplay, CGRect) -> Void)?
    var onPinSelection: ((CapturedDisplay, CGRect, [ScreenshotAnnotation], MosaicImageCache) -> Void)?
    var onSaveSelection: ((CapturedDisplay, CGRect, [ScreenshotAnnotation], MosaicImageCache) -> Void)?
    var onCopyColor: ((String) -> Void)?
    var onCancel: (() -> Void)?

    let display: CapturedDisplay
    private let mosaicCache: MosaicImageCache
    private let toolbar = ScreenshotToolbarController()
    private let loupeView: MagnifierLoupeView

    private(set) var state: InteractionState = .hovering
    private(set) var selectionRect: CGRect = .zero
    private var hoveredWindowRect: CGRect?
    private var dragOperation: DragOperation = .none

    private var annotations: [ScreenshotAnnotation] = []
    private var redoStack: [ScreenshotAnnotation] = []
    private var draftAnnotation: ScreenshotAnnotation?

    // Inline text editor state
    private var textEditorContainer: NSView?
    private var textEditorView: InlineAnnotationTextView?
    private var textEditorOrigin: CGPoint = .zero

    // Toast feedback pill
    private let toastContainer = NSView()
    private let toastLabel = NSTextField(labelWithString: "")

    // Shift-tap detection for toggling HEX/RGB on loupe
    private var shiftPressedAlone = false
    private var scrollWheelAccumulator: CGFloat = 0
    private var trackingAreaRef: NSTrackingArea?

    private static let accentColor = NSColor(srgbRed: 0.0, green: 0.78, blue: 1.0, alpha: 1.0)
    private static let handleRadius: CGFloat = 4.5
    private static let handleHitRadius: CGFloat = 9.0

    init(display: CapturedDisplay) {
        self.display = display
        self.mosaicCache = MosaicImageCache(
            baseImage: display.cgImage,
            backingScale: display.backingScaleFactor
        )
        self.loupeView = MagnifierLoupeView(display: display)

        super.init(frame: NSRect(origin: .zero, size: display.screenFrame.size))
        wantsLayer = true

        setupToolbar()
        addSubview(loupeView)
        setupToast()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func cursorUpdate(with event: NSEvent) {
        refreshCursor()
    }

    func refreshCursor() {
        switch dragOperation {
        case .movingSelection:
            NSCursor.closedHand.set()
            return
        case .resizingSelection(let handle, _, _):
            cursor(for: handle).set()
            return
        case .none, .drawingShape, .drawingFreehand:
            break
        }
        let local = currentLocalMousePoint()
        if case .selected = state, toolbar.containsPoint(local) {
            NSCursor.arrow.set()
            return
        }
        updateCursor(for: local)
    }

    /// Clear transient state when user interacts with a sibling monitor.
    func clearToIdle() {
        cancelTextEditor()
        state = .hovering
        selectionRect = .zero
        hoveredWindowRect = nil
        dragOperation = .none
        annotations.removeAll()
        redoStack.removeAll()
        draftAnnotation = nil
        toolbar.setActiveTool(nil)
        toolbar.setVisible(false)
        toolbar.updateHistoryState(canUndo: false, canRedo: false)
        loupeView.isHidden = true
        needsDisplay = true
    }

    /// Initialize hover loupe immediately on the display containing the mouse at launch.
    func updateInitialHover(mouseInScreen: NSPoint) {
        guard display.screenFrame.contains(mouseInScreen) else { return }
        let local = CGPoint(
            x: mouseInScreen.x - display.screenFrame.origin.x,
            y: mouseInScreen.y - display.screenFrame.origin.y
        )
        hoveredWindowRect = display.detectedWindowRect(atLocalPoint: local) ?? bounds
        loupeView.update(cursorLocalPoint: local, selectionPixelSize: nil, in: bounds)
        needsDisplay = true
    }

    // MARK: - Setup

    private func setupToolbar() {
        toolbar.attach(to: self)
        toolbar.onSelectTool = { [weak self] tool in
            guard let self else { return }
            self.commitTextEditorIfNeeded()
            self.updateCursor(for: self.currentLocalMousePoint())
            self.needsDisplay = true
            if let tool {
                self.showToast(tool.title)
            }
        }
        toolbar.onSettingsChanged = { [weak self] _ in
            self?.syncTextEditorStyling()
        }
        toolbar.onUndo = { [weak self] in self?.performUndo() }
        toolbar.onRedo = { [weak self] in self?.performRedo() }
        toolbar.onRecord = { [weak self] in self?.triggerRecord() }
        toolbar.onPin = { [weak self] in self?.triggerPin() }
        toolbar.onSave = { [weak self] in self?.triggerSave() }
        toolbar.onCancel = { [weak self] in self?.onCancel?() }
        toolbar.onCopy = { [weak self] in self?.triggerCopy() }
    }

    private func setupToast() {
        toastContainer.wantsLayer = true
        toastContainer.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.76).cgColor
        toastContainer.layer?.cornerRadius = 7
        toastContainer.layer?.borderWidth = 0.5
        toastContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        toastContainer.alphaValue = 0

        toastLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        toastLabel.textColor = .white
        toastLabel.alignment = .center
        toastContainer.addSubview(toastLabel)
        addSubview(toastContainer)
    }

    private func showToast(_ text: String) {
        toastLabel.stringValue = text
        toastLabel.sizeToFit()
        let padX: CGFloat = 12
        let padY: CGFloat = 5
        let w = (toastLabel.frame.width + padX * 2).rounded()
        let h = (toastLabel.frame.height + padY * 2).rounded()
        let x: CGFloat
        let y: CGFloat
        if case .selected = state {
            x = min(max(selectionRect.midX - w / 2, 12), bounds.width - w - 12).rounded()
            y = min(max(selectionRect.midY - h / 2, 12), bounds.height - h - 12).rounded()
        } else {
            let p = currentLocalMousePoint()
            x = min(max(p.x - w / 2, 12), bounds.width - w - 12).rounded()
            y = min(max(p.y + 28, 12), bounds.height - h - 12).rounded()
        }
        toastContainer.frame = NSRect(x: x, y: y, width: w, height: h)
        toastLabel.frame = NSRect(x: padX, y: padY, width: toastLabel.frame.width, height: toastLabel.frame.height)
        toastContainer.alphaValue = 1

        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(fadeOutToast), object: nil)
        perform(#selector(fadeOutToast), with: nil, afterDelay: 0.95)
    }

    @objc private func fadeOutToast() {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            toastContainer.animator().alphaValue = 0
        }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // 1. Frozen display screenshot
        ctx.interpolationQuality = .none
        ctx.draw(display.cgImage, in: bounds)

        // 2. Active highlight rect (selection or hovered auto-detected window)
        let activeRect: CGRect?
        let isHoverPreview: Bool
        switch state {
        case .hovering:
            activeRect = hoveredWindowRect
            isHoverPreview = true
        case .selecting(let anchor, let current):
            activeRect = rectBetween(anchor, current).intersection(bounds)
            isHoverPreview = false
        case .selected:
            activeRect = selectionRect
            isHoverPreview = false
        }

        // 3. Dimmed overlay outside activeRect
        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.44).cgColor)
        if let activeRect, activeRect.width >= 1, activeRect.height >= 1 {
            let scrimPath = CGMutablePath()
            scrimPath.addRect(bounds)
            scrimPath.addRect(activeRect)
            ctx.addPath(scrimPath)
            ctx.fillPath(using: .evenOdd)
        } else {
            ctx.fill(bounds)
        }
        ctx.restoreGState()

        // 4. Committed + draft annotations clipped inside selectionRect
        if case .selected = state, (!annotations.isEmpty || draftAnnotation != nil) {
            ctx.saveGState()
            ctx.clip(to: selectionRect)
            AnnotationRenderer.draw(
                annotations: annotations,
                in: ctx,
                displayBounds: bounds,
                mosaicCache: mosaicCache
            )
            if let draftAnnotation {
                AnnotationRenderer.draw(
                    annotation: draftAnnotation,
                    in: ctx,
                    displayBounds: bounds,
                    mosaicCache: mosaicCache
                )
            }
            ctx.restoreGState()
        }

        // 5. Selection / hover border, resize handles, and pixel dimension badge
        if let activeRect, activeRect.width >= 1, activeRect.height >= 1 {
            drawSelectionChrome(ctx: ctx, rect: activeRect, isHoverPreview: isHoverPreview)
        }
    }

    private func drawSelectionChrome(ctx: CGContext, rect: CGRect, isHoverPreview: Bool) {
        ctx.saveGState()
        defer { ctx.restoreGState() }

        // Crisp Snipaste-style bright cyan border
        let borderWidth: CGFloat = isHoverPreview ? 2.5 : 1.5
        ctx.setStrokeColor(Self.accentColor.cgColor)
        ctx.setLineWidth(borderWidth)
        ctx.stroke(rect.insetBy(dx: -borderWidth / 2, dy: -borderWidth / 2))

        // Subtle inner white hairline for contrast on dark backgrounds
        if !isHoverPreview {
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.35).cgColor)
            ctx.setLineWidth(0.5)
            ctx.stroke(rect.insetBy(dx: 0.25, dy: 0.25))
        }

        // 8 resize handles when locked and no drawing tool is active
        if case .selected = state, toolbar.activeTool == nil {
            for handle in ResizeHandle.allCases {
                let pt = handlePoint(handle, for: rect)
                let r = Self.handleRadius
                let handleRect = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
                ctx.setFillColor(Self.accentColor.cgColor)
                ctx.fillEllipse(in: handleRect)
                ctx.setStrokeColor(NSColor.white.cgColor)
                ctx.setLineWidth(1.5)
                ctx.strokeEllipse(in: handleRect)
            }
        }

        // Pixel dimension badge above top-left of selection (or tucked inside if near top edge)
        let (pw, ph) = pixelDimensions(of: rect)
        let label = "\(pw) × \(ph)"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.96),
        ]
        let attrStr = NSAttributedString(string: label, attributes: attrs)
        let textSize = attrStr.size()
        let padX: CGFloat = 7
        let padY: CGFloat = 3
        let pillW = (textSize.width + padX * 2).rounded()
        let pillH = (textSize.height + padY * 2).rounded()

        var pillX = rect.minX
        var pillY = rect.maxY + 6
        if pillY + pillH > bounds.maxY - 6 {
            pillY = max(rect.maxY - pillH - 6, bounds.minY + 6)
            pillX = rect.minX + 6
        }
        pillX = min(max(pillX, bounds.minX + 6), bounds.maxX - pillW - 6)

        let pillRect = CGRect(x: pillX.rounded(), y: pillY.rounded(), width: pillW, height: pillH)
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 5, cornerHeight: 5, transform: nil)
        ctx.setFillColor(NSColor(white: 0.08, alpha: 0.84).cgColor)
        ctx.addPath(pillPath)
        ctx.fillPath()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
        ctx.setLineWidth(0.5)
        ctx.addPath(pillPath)
        ctx.strokePath()

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        attrStr.draw(at: NSPoint(x: pillRect.minX + padX, y: pillRect.minY + padY))
        NSGraphicsContext.restoreGraphicsState()
    }

    // MARK: - Mouse Events

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        guard bounds.contains(local) else { return }

        if case .hovering = state {
            if window?.isKeyWindow == false {
                window?.makeKey()
                onDidBecomeActiveDisplay?()
            }
            hoveredWindowRect = display.detectedWindowRect(atLocalPoint: local) ?? bounds
            loupeView.update(cursorLocalPoint: local, selectionPixelSize: nil, in: bounds)
            NSCursor.crosshair.set()
            needsDisplay = true
        } else if case .selected = state {
            if toolbar.containsPoint(local) {
                NSCursor.arrow.set()
            } else {
                updateCursor(for: local)
            }
        }
    }

    override func mouseExited(with event: NSEvent) {
        if case .hovering = state {
            hoveredWindowRect = nil
            loupeView.isHidden = true
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        let local = convert(event.locationInWindow, from: nil)

        // Let toolbar subviews handle their own clicks
        if toolbar.containsPoint(local) {
            return
        }

        // If user is currently editing inline text, clicking outside commits it first
        if let container = textEditorContainer {
            if container.frame.contains(local) {
                return
            }
            commitTextEditorIfNeeded()
            if toolbar.activeTool == .text, selectionRect.contains(local) {
                beginTextEditor(at: local)
            }
            return
        }

        switch state {
        case .hovering:
            onDidBecomeActiveDisplay?()
            state = .selecting(anchor: local, current: local)
            loupeView.update(cursorLocalPoint: local, selectionPixelSize: nil, in: bounds)
            needsDisplay = true

        case .selecting:
            break

        case .selected:
            // Active annotation tool
            if let tool = toolbar.activeTool {
                guard selectionRect.contains(local) else { return }
                beginAnnotationInteraction(tool: tool, at: local)
                return
            }

            // Check corners & edges first so dragging near edges always resizes cleanly
            if let handle = hitTestResizeHandle(at: local) {
                dragOperation = .resizingSelection(handle: handle, startPoint: local, originalRect: selectionRect)
                cursor(for: handle).set()
                toolbar.setVisible(false)
                loupeView.update(
                    cursorLocalPoint: local,
                    selectionPixelSize: pixelDimensions(of: selectionRect),
                    in: bounds
                )
                return
            }

            // Double-click inside selection copies & finishes (classic Snipaste)
            if event.clickCount == 2, selectionRect.contains(local) {
                triggerCopy()
                return
            }

            // Drag inside selection to reposition it
            if selectionRect.contains(local) {
                dragOperation = .movingSelection(startPoint: local, originalRect: selectionRect)
                NSCursor.closedHand.set()
                return
            }

            // Clicking outside selection starts a brand-new selection
            annotations.removeAll()
            redoStack.removeAll()
            draftAnnotation = nil
            toolbar.updateHistoryState(canUndo: false, canRedo: false)
            toolbar.setVisible(false)
            state = .selecting(anchor: local, current: local)
            loupeView.update(cursorLocalPoint: local, selectionPixelSize: nil, in: bounds)
            needsDisplay = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let local = clampPoint(convert(event.locationInWindow, from: nil), to: bounds)
        shiftPressedAlone = false

        switch state {
        case .selecting(let anchor, _):
            state = .selecting(anchor: anchor, current: local)
            let previewRect = rectBetween(anchor, local).intersection(bounds)
            loupeView.update(
                cursorLocalPoint: local,
                selectionPixelSize: pixelDimensions(of: previewRect),
                in: bounds
            )
            needsDisplay = true

        case .selected:
            switch dragOperation {
            case .none:
                break

            case .movingSelection(let startPoint, let originalRect):
                let dx = local.x - startPoint.x
                let dy = local.y - startPoint.y
                var moved = originalRect.offsetBy(dx: dx, dy: dy)
                moved.origin.x = min(max(moved.origin.x, bounds.minX), bounds.maxX - moved.width)
                moved.origin.y = min(max(moved.origin.y, bounds.minY), bounds.maxY - moved.height)
                selectionRect = CGRect(
                    x: moved.origin.x.rounded(),
                    y: moved.origin.y.rounded(),
                    width: moved.width.rounded(),
                    height: moved.height.rounded()
                )
                toolbar.reposition(for: selectionRect, in: bounds, safeFrame: display.safeLocalFrame)
                needsDisplay = true

            case .resizingSelection(let handle, let startPoint, let originalRect):
                let dx = local.x - startPoint.x
                let dy = local.y - startPoint.y
                selectionRect = resizedRect(from: originalRect, handle: handle, dx: dx, dy: dy)
                loupeView.update(
                    cursorLocalPoint: local,
                    selectionPixelSize: pixelDimensions(of: selectionRect),
                    in: bounds
                )
                needsDisplay = true

            case .drawingShape(let tool, let anchor):
                let constrained = clampPoint(local, to: selectionRect)
                let shiftDown = event.modifierFlags.contains(.shift)
                draftAnnotation = makeShapeAnnotation(tool: tool, anchor: anchor, current: constrained, constrain: shiftDown)
                needsDisplay = true

            case .drawingFreehand(let tool, var points):
                let constrained = clampPoint(local, to: selectionRect)
                if let last = points.last, hypot(constrained.x - last.x, constrained.y - last.y) < 1.5 {
                    return
                }
                points.append(constrained)
                dragOperation = .drawingFreehand(tool: tool, points: points)
                draftAnnotation = makeFreehandAnnotation(tool: tool, points: points)
                needsDisplay = true
            }

        case .hovering:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        let local = clampPoint(convert(event.locationInWindow, from: nil), to: bounds)

        switch state {
        case .selecting(let anchor, _):
            let dragDist = hypot(local.x - anchor.x, local.y - anchor.y)
            let chosen: CGRect
            if dragDist < 4, let hovered = hoveredWindowRect, hovered.width >= 8, hovered.height >= 8 {
                chosen = hovered.intersection(bounds)
            } else {
                chosen = rectBetween(anchor, local).intersection(bounds)
            }

            if chosen.width >= 6, chosen.height >= 6 {
                lockSelection(chosen)
            } else {
                state = .hovering
                hoveredWindowRect = display.detectedWindowRect(atLocalPoint: local) ?? bounds
                loupeView.update(cursorLocalPoint: local, selectionPixelSize: nil, in: bounds)
                needsDisplay = true
            }

        case .selected:
            switch dragOperation {
            case .none:
                break
            case .movingSelection:
                dragOperation = .none
                updateCursor(for: local)
            case .resizingSelection:
                dragOperation = .none
                loupeView.isHidden = true
                toolbar.setVisible(true)
                toolbar.reposition(for: selectionRect, in: bounds, safeFrame: display.safeLocalFrame)
                updateCursor(for: local)
                needsDisplay = true
            case .drawingShape, .drawingFreehand:
                if let draft = draftAnnotation {
                    commitAnnotation(draft)
                    draftAnnotation = nil
                }
                dragOperation = .none
                needsDisplay = true
            }

        case .hovering:
            break
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        // Authentic Snipaste right-click step-back behavior:
        // Editing text -> cancel text | Active tool -> exit tool | Selected -> reset to hover | Hovering -> exit screenshot
        if textEditorContainer != nil {
            cancelTextEditor()
            return
        }
        if case .selected = state {
            if toolbar.activeTool != nil {
                toolbar.setActiveTool(nil, notify: true)
                return
            }
            // Reset back to hover window detection
            clearToIdle()
            let local = convert(event.locationInWindow, from: nil)
            hoveredWindowRect = display.detectedWindowRect(atLocalPoint: local) ?? bounds
            loupeView.update(cursorLocalPoint: local, selectionPixelSize: nil, in: bounds)
            NSCursor.crosshair.set()
            needsDisplay = true
            return
        }
        onCancel?()
    }

    override func scrollWheel(with event: NSEvent) {
        guard case .selected = state, let tool = toolbar.activeTool else { return }
        let delta = event.scrollingDeltaY
        guard delta != 0 else { return }

        let threshold: CGFloat = event.hasPreciseScrollingDeltas ? 14.0 : 0.8
        scrollWheelAccumulator += delta
        guard abs(scrollWheelAccumulator) >= threshold else { return }

        let step = scrollWheelAccumulator > 0 ? 1 : -1
        scrollWheelAccumulator = 0

        var next = toolbar.settings
        let previousSize = next.sizeIndex
        next.adjustSize(delta: step)
        guard next.sizeIndex != previousSize else { return }

        toolbar.updateSettings(next)
        syncTextEditorStyling()

        let labels = ["小", "中", "大", "特大"]
        let detail: String
        switch tool {
        case .text:
            detail = "字号 \(Int(next.fontSize))pt"
        case .mosaic:
            detail = "强度 \(labels[next.sizeIndex])"
        default:
            detail = "粗细 \(labels[next.sizeIndex])"
        }
        showToast(detail)
    }

    // MARK: - Keyboard Events

    override func flagsChanged(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods == [.shift] {
            shiftPressedAlone = true
        } else if mods.isEmpty && shiftPressedAlone {
            shiftPressedAlone = false
            if !loupeView.isHidden {
                loupeView.useRGBFormat.toggle()
            }
        } else {
            shiftPressedAlone = false
        }
        super.flagsChanged(with: event)
    }

    override func keyDown(with event: NSEvent) {
        shiftPressedAlone = false

        // If typing in inline text editor, let the text view handle keys (Esc/Enter handled inside delegate)
        if textEditorContainer != nil {
            super.keyDown(with: event)
            return
        }

        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""

        // Esc
        if event.keyCode == 53 {
            handleEscapeKey()
            return
        }

        // Command shortcuts
        if mods.contains(.command) {
            switch key {
            case "z":
                if mods.contains(.shift) {
                    performRedo()
                } else {
                    performUndo()
                }
                return
            case "y":
                performRedo()
                return
            case "c":
                if case .selected = state {
                    triggerCopy()
                } else if !loupeView.isHidden {
                    copyHoveredColor()
                }
                return
            case "s":
                if case .selected = state {
                    triggerSave()
                }
                return
            case "a":
                selectFullDisplay()
                return
            default:
                break
            }
        }

        // Color picker shortcut 'C' while loupe is visible (before locking selection)
        if mods.isEmpty, key == "c", !loupeView.isHidden {
            copyHoveredColor()
            return
        }

        // Fullscreen selection shortcut when hovering
        if case .hovering = state {
            if event.keyCode == 49 || event.keyCode == 36 || event.keyCode == 76 {
                // Pressing Space/Enter on a hovered auto-detected window selects & copies immediately
                if let hovered = hoveredWindowRect, hovered.width >= 6, hovered.height >= 6 {
                    lockSelection(hovered)
                    triggerCopy()
                }
                return
            }
            return
        }

        guard case .selected = state else { return }

        // Confirm / copy: Space, Return, Numpad Enter
        if mods.isEmpty, event.keyCode == 49 || event.keyCode == 36 || event.keyCode == 76 {
            triggerCopy()
            return
        }

        // Pin: P or T (Snipaste shortcut)
        if mods.isEmpty, (key == "p" || key == "t") {
            triggerPin()
            return
        }

        // Tool hotkeys 1..8
        if mods.isEmpty, let digit = Int(key), let tool = AnnotationTool(rawValue: digit) {
            let next: AnnotationTool? = (toolbar.activeTool == tool) ? nil : tool
            toolbar.setActiveTool(next, notify: true)
            return
        }

        // Pixel-accurate selection nudging with arrow keys when no annotation tool is active
        if toolbar.activeTool == nil {
            let step: CGFloat = mods.contains(.shift) ? 10 : 1
            switch event.keyCode {
            case 123: // Left
                nudgeSelection(dx: -step, dy: 0)
                return
            case 124: // Right
                nudgeSelection(dx: step, dy: 0)
                return
            case 125: // Down
                nudgeSelection(dx: 0, dy: -step)
                return
            case 126: // Up
                nudgeSelection(dx: 0, dy: step)
                return
            default:
                break
            }
        }
    }

    func handleEscapeKey() {
        if textEditorContainer != nil {
            cancelTextEditor()
            return
        }
        onCancel?()
    }

    // MARK: - Selection & Actions

    private func lockSelection(_ rect: CGRect) {
        selectionRect = CGRect(
            x: rect.origin.x.rounded(),
            y: rect.origin.y.rounded(),
            width: rect.width.rounded(),
            height: rect.height.rounded()
        ).intersection(bounds)
        state = .selected
        hoveredWindowRect = nil
        loupeView.isHidden = true
        toolbar.setVisible(true)
        toolbar.reposition(for: selectionRect, in: bounds, safeFrame: display.safeLocalFrame)
        updateCursor(for: currentLocalMousePoint())
        needsDisplay = true
    }

    private func selectFullDisplay() {
        onDidBecomeActiveDisplay?()
        lockSelection(bounds)
    }

    private func nudgeSelection(dx: CGFloat, dy: CGFloat) {
        var next = selectionRect.offsetBy(dx: dx, dy: dy)
        next.origin.x = min(max(next.origin.x, bounds.minX), bounds.maxX - next.width)
        next.origin.y = min(max(next.origin.y, bounds.minY), bounds.maxY - next.height)
        selectionRect = next
        toolbar.reposition(for: selectionRect, in: bounds, safeFrame: display.safeLocalFrame)
        needsDisplay = true
    }

    private func copyHoveredColor() {
        let colorStr = loupeView.currentColorString
        showToast("已复制色值 \(colorStr)")
        onCopyColor?(colorStr)
    }

    private func triggerCopy() {
        commitTextEditorIfNeeded()
        guard case .selected = state else { return }
        onCopySelection?(display, selectionRect, annotations, mosaicCache)
    }

    private func triggerRecord() {
        commitTextEditorIfNeeded()
        guard case .selected = state else { return }
        onRecordSelection?(display, selectionRect)
    }

    private func triggerPin() {
        commitTextEditorIfNeeded()
        guard case .selected = state else { return }
        onPinSelection?(display, selectionRect, annotations, mosaicCache)
    }

    private func triggerSave() {
        commitTextEditorIfNeeded()
        guard case .selected = state else { return }
        onSaveSelection?(display, selectionRect, annotations, mosaicCache)
    }

    // MARK: - Annotations & Undo/Redo

    private func beginAnnotationInteraction(tool: AnnotationTool, at point: CGPoint) {
        let s = toolbar.settings
        switch tool {
        case .rectangle, .ellipse, .arrow:
            dragOperation = .drawingShape(tool: tool, anchor: point)

        case .pencil, .highlighter:
            let points = [point]
            dragOperation = .drawingFreehand(tool: tool, points: points)
            draftAnnotation = makeFreehandAnnotation(tool: tool, points: points)
            needsDisplay = true

        case .mosaic:
            switch s.mosaicShape {
            case .rect:
                dragOperation = .drawingShape(tool: .mosaic, anchor: point)
            case .brush:
                let points = [point]
                dragOperation = .drawingFreehand(tool: .mosaic, points: points)
                draftAnnotation = makeFreehandAnnotation(tool: .mosaic, points: points)
                needsDisplay = true
            }

        case .text:
            beginTextEditor(at: point)

        case .step:
            let nextNumber = annotations.filter(\.isStep).count + 1
            let annotation = ScreenshotAnnotation.step(
                center: point,
                number: nextNumber,
                color: s.color,
                radius: s.stepRadius
            )
            commitAnnotation(annotation)
        }
    }

    private func makeShapeAnnotation(
        tool: AnnotationTool,
        anchor: CGPoint,
        current: CGPoint,
        constrain: Bool
    ) -> ScreenshotAnnotation? {
        let s = toolbar.settings
        switch tool {
        case .rectangle:
            let rect = constrainedRect(from: anchor, to: current, square: constrain)
            guard rect.width >= 2, rect.height >= 2 else { return nil }
            return .rectangle(
                rect: rect,
                color: s.color,
                lineWidth: s.strokeWidth,
                filled: s.shapeFillMode == .fill
            )

        case .ellipse:
            let rect = constrainedRect(from: anchor, to: current, square: constrain)
            guard rect.width >= 2, rect.height >= 2 else { return nil }
            return .ellipse(
                rect: rect,
                color: s.color,
                lineWidth: s.strokeWidth,
                filled: s.shapeFillMode == .fill
            )

        case .arrow:
            let endPt = constrain ? snapAngle45(from: anchor, to: current) : current
            guard hypot(endPt.x - anchor.x, endPt.y - anchor.y) >= 3 else { return nil }
            return .arrow(
                start: anchor,
                end: endPt,
                color: s.color,
                lineWidth: s.strokeWidth,
                style: s.arrowStyle
            )

        case .mosaic:
            let rect = rectBetween(anchor, current)
            guard rect.width >= 2, rect.height >= 2 else { return nil }
            return .mosaicRect(
                rect: rect,
                mode: s.mosaicMode,
                intensity: s.mosaicIntensity
            )

        default:
            return nil
        }
    }

    private func makeFreehandAnnotation(tool: AnnotationTool, points: [CGPoint]) -> ScreenshotAnnotation? {
        let s = toolbar.settings
        switch tool {
        case .pencil:
            return .freehand(points: points, color: s.color, lineWidth: s.strokeWidth, isHighlighter: false)
        case .highlighter:
            return .freehand(points: points, color: s.color, lineWidth: s.highlighterWidth, isHighlighter: true)
        case .mosaic:
            return .mosaicBrush(
                points: points,
                lineWidth: s.mosaicBrushWidth,
                mode: s.mosaicMode,
                intensity: s.mosaicIntensity
            )
        default:
            return nil
        }
    }

    private func commitAnnotation(_ annotation: ScreenshotAnnotation) {
        annotations.append(annotation)
        redoStack.removeAll()
        toolbar.updateHistoryState(canUndo: !annotations.isEmpty, canRedo: !redoStack.isEmpty)
        needsDisplay = true
    }

    private func performUndo() {
        commitTextEditorIfNeeded()
        guard let last = annotations.popLast() else { return }
        redoStack.append(last)
        toolbar.updateHistoryState(canUndo: !annotations.isEmpty, canRedo: !redoStack.isEmpty)
        needsDisplay = true
    }

    private func performRedo() {
        commitTextEditorIfNeeded()
        guard let restored = redoStack.popLast() else { return }
        annotations.append(restored)
        toolbar.updateHistoryState(canUndo: !annotations.isEmpty, canRedo: !redoStack.isEmpty)
        needsDisplay = true
    }

    // MARK: - Inline Text Editor

    private func beginTextEditor(at point: CGPoint) {
        commitTextEditorIfNeeded()

        let s = toolbar.settings
        let lineH = max(s.fontSize * 1.35 + 12, 30)
        let initW = min(max(selectionRect.maxX - point.x - 4, 140), max(selectionRect.width - 12, 140))
        let topY = min(max(point.y + lineH * 0.45, selectionRect.minY + lineH), selectionRect.maxY - 2)
        let originX = min(max(point.x, selectionRect.minX + 2), max(selectionRect.minX + 2, selectionRect.maxX - initW - 2))

        textEditorOrigin = CGPoint(x: originX, y: topY)

        let container = NSView(frame: NSRect(x: originX, y: topY - lineH, width: initW, height: lineH))
        container.wantsLayer = true
        container.layer?.cornerRadius = 6
        container.layer?.borderWidth = 1.2
        container.layer?.borderColor = Self.accentColor.withAlphaComponent(0.9).cgColor

        let textView = InlineAnnotationTextView(frame: container.bounds.insetBy(dx: 4, dy: 3))
        textView.delegate = self
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.textContainerInset = NSSize(width: 2, height: 2)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: max(selectionRect.maxX - originX - 12, 120), height: CGFloat.greatestFiniteMagnitude)
        textView.onCommit = { [weak self] in
            self?.commitTextEditorIfNeeded()
        }
        textView.onCancel = { [weak self] in
            self?.cancelTextEditor()
        }

        container.addSubview(textView)
        addSubview(container)

        textEditorContainer = container
        textEditorView = textView
        syncTextEditorStyling()
        window?.makeFirstResponder(textView)
    }

    private func syncTextEditorStyling() {
        guard let container = textEditorContainer, let textView = textEditorView else { return }
        let s = toolbar.settings
        let font = s.textBold
            ? NSFont.systemFont(ofSize: s.fontSize, weight: .bold)
            : NSFont.systemFont(ofSize: s.fontSize, weight: .medium)
        let fg: NSColor = s.textHasBackground
            ? (s.color.isLight ? NSColor(white: 0.1, alpha: 1) : .white)
            : s.color.nsColor

        textView.font = font
        textView.textColor = fg
        textView.insertionPointColor = fg

        if s.textHasBackground {
            container.layer?.backgroundColor = s.color.nsColor.withAlphaComponent(0.90).cgColor
        } else {
            container.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
        }
        resizeTextEditorToFit()
    }

    func textDidChange(_ notification: Notification) {
        resizeTextEditorToFit()
    }

    private func resizeTextEditorToFit() {
        guard let container = textEditorContainer, let textView = textEditorView else { return }
        guard let layoutManager = textView.layoutManager, let textContainer = textView.textContainer else { return }
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        let minW: CGFloat = 120
        let maxW = max(selectionRect.maxX - textEditorOrigin.x - 4, minW)
        let width = min(max(ceil(used.width) + 24, minW), maxW)
        let height = max(ceil(used.height) + 14, toolbar.settings.fontSize * 1.35 + 12)

        let nextY = max(textEditorOrigin.y - height, selectionRect.minY + 2)
        container.frame = NSRect(x: textEditorOrigin.x, y: nextY, width: width, height: height)
        textView.frame = container.bounds.insetBy(dx: 4, dy: 3)
    }

    private func commitTextEditorIfNeeded() {
        guard let container = textEditorContainer, let textView = textEditorView else { return }
        let rawText = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        container.removeFromSuperview()
        textEditorContainer = nil
        textEditorView = nil
        window?.makeFirstResponder(self)

        if !rawText.isEmpty {
            let s = toolbar.settings
            let annotation = ScreenshotAnnotation.text(
                origin: textEditorOrigin,
                text: rawText,
                color: s.color,
                fontSize: s.fontSize,
                isBold: s.textBold,
                hasBackground: s.textHasBackground
            )
            commitAnnotation(annotation)
        }
    }

    private func cancelTextEditor() {
        guard let container = textEditorContainer else { return }
        container.removeFromSuperview()
        textEditorContainer = nil
        textEditorView = nil
        window?.makeFirstResponder(self)
    }

    // MARK: - Geometry & Cursor Helpers

    private func currentLocalMousePoint() -> CGPoint {
        let mouseScreen = NSEvent.mouseLocation
        return CGPoint(
            x: mouseScreen.x - display.screenFrame.origin.x,
            y: mouseScreen.y - display.screenFrame.origin.y
        )
    }

    private func pixelDimensions(of rect: CGRect) -> (Int, Int) {
        let scaleX = CGFloat(display.cgImage.width) / max(bounds.width, 1)
        let scaleY = CGFloat(display.cgImage.height) / max(bounds.height, 1)
        return (
            max(Int((rect.width * scaleX).rounded()), 1),
            max(Int((rect.height * scaleY).rounded()), 1)
        )
    }

    private func rectBetween(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(b.x - a.x),
            height: abs(b.y - a.y)
        )
    }

    private func constrainedRect(from anchor: CGPoint, to current: CGPoint, square: Bool) -> CGRect {
        guard square else { return rectBetween(anchor, current) }
        let dx = current.x - anchor.x
        let dy = current.y - anchor.y
        let side = max(abs(dx), abs(dy))
        let end = CGPoint(
            x: anchor.x + (dx >= 0 ? side : -side),
            y: anchor.y + (dy >= 0 ? side : -side)
        )
        return rectBetween(anchor, clampPoint(end, to: selectionRect))
    }

    private func snapAngle45(from anchor: CGPoint, to current: CGPoint) -> CGPoint {
        let dx = current.x - anchor.x
        let dy = current.y - anchor.y
        let dist = hypot(dx, dy)
        guard dist > 0 else { return current }
        let angle = atan2(dy, dx)
        let snapped = (angle / (.pi / 4)).rounded() * (.pi / 4)
        let candidate = CGPoint(x: anchor.x + cos(snapped) * dist, y: anchor.y + sin(snapped) * dist)
        return clampPoint(candidate, to: selectionRect)
    }

    private func clampPoint(_ pt: CGPoint, to rect: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(pt.x, rect.minX), rect.maxX),
            y: min(max(pt.y, rect.minY), rect.maxY)
        )
    }

    private func handlePoint(_ handle: ResizeHandle, for rect: CGRect) -> CGPoint {
        switch handle {
        case .topLeft: return CGPoint(x: rect.minX, y: rect.maxY)
        case .top: return CGPoint(x: rect.midX, y: rect.maxY)
        case .topRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        case .right: return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.minY)
        case .bottom: return CGPoint(x: rect.midX, y: rect.minY)
        case .bottomLeft: return CGPoint(x: rect.minX, y: rect.minY)
        case .left: return CGPoint(x: rect.minX, y: rect.midY)
        }
    }

    private func hitTestResizeHandle(at point: CGPoint) -> ResizeHandle? {
        // 1. Check the 4 corners first (prioritized over edges)
        let cornerRadius = min(Self.handleHitRadius, max(min(selectionRect.width, selectionRect.height) * 0.35, 5.0))
        let corners: [ResizeHandle] = [.topLeft, .topRight, .bottomRight, .bottomLeft]
        var bestCorner: (handle: ResizeHandle, dist: CGFloat)?
        for corner in corners {
            let hp = handlePoint(corner, for: selectionRect)
            let dist = hypot(point.x - hp.x, point.y - hp.y)
            if dist <= cornerRadius, bestCorner == nil || dist < bestCorner!.dist {
                bestCorner = (corner, dist)
            }
        }
        if let bestCorner {
            return bestCorner.handle
        }

        // 2. Check the entire length of the 4 borders (top, bottom, left, right)
        let edgeTolerance: CGFloat = 6.0
        let inHorizontalSpan = point.x >= selectionRect.minX - edgeTolerance && point.x <= selectionRect.maxX + edgeTolerance
        let inVerticalSpan = point.y >= selectionRect.minY - edgeTolerance && point.y <= selectionRect.maxY + edgeTolerance

        var bestEdge: (handle: ResizeHandle, dist: CGFloat)?
        if inHorizontalSpan {
            let dTop = abs(point.y - selectionRect.maxY)
            if dTop <= edgeTolerance, bestEdge == nil || dTop < bestEdge!.dist {
                bestEdge = (.top, dTop)
            }
            let dBottom = abs(point.y - selectionRect.minY)
            if dBottom <= edgeTolerance, bestEdge == nil || dBottom < bestEdge!.dist {
                bestEdge = (.bottom, dBottom)
            }
        }
        if inVerticalSpan {
            let dLeft = abs(point.x - selectionRect.minX)
            if dLeft <= edgeTolerance, bestEdge == nil || dLeft < bestEdge!.dist {
                bestEdge = (.left, dLeft)
            }
            let dRight = abs(point.x - selectionRect.maxX)
            if dRight <= edgeTolerance, bestEdge == nil || dRight < bestEdge!.dist {
                bestEdge = (.right, dRight)
            }
        }
        return bestEdge?.handle
    }

    private func cursor(for handle: ResizeHandle) -> NSCursor {
        switch handle {
        case .left, .right:
            return ResizeCursor.horizontal
        case .top, .bottom:
            return ResizeCursor.vertical
        case .topLeft, .bottomRight:
            return ResizeCursor.diagonalNWSE
        case .topRight, .bottomLeft:
            return ResizeCursor.diagonalNESW
        }
    }

    private func resizedRect(from original: CGRect, handle: ResizeHandle, dx: CGFloat, dy: CGFloat) -> CGRect {
        var minX = original.minX
        var maxX = original.maxX
        var minY = original.minY
        var maxY = original.maxY

        switch handle {
        case .topLeft:
            minX += dx; maxY += dy
        case .top:
            maxY += dy
        case .topRight:
            maxX += dx; maxY += dy
        case .right:
            maxX += dx
        case .bottomRight:
            maxX += dx; minY += dy
        case .bottom:
            minY += dy
        case .bottomLeft:
            minX += dx; minY += dy
        case .left:
            minX += dx
        }

        let x0 = min(max(min(minX, maxX), bounds.minX), bounds.maxX)
        let x1 = min(max(max(minX, maxX), bounds.minX), bounds.maxX)
        let y0 = min(max(min(minY, maxY), bounds.minY), bounds.maxY)
        let y1 = min(max(max(minY, maxY), bounds.minY), bounds.maxY)

        return CGRect(
            x: x0.rounded(),
            y: y0.rounded(),
            width: max((x1 - x0).rounded(), 8),
            height: max((y1 - y0).rounded(), 8)
        )
    }

    private func updateCursor(for local: CGPoint) {
        guard case .selected = state else {
            NSCursor.crosshair.set()
            return
        }
        if let tool = toolbar.activeTool {
            if selectionRect.contains(local) {
                if tool == .text {
                    NSCursor.iBeam.set()
                } else {
                    NSCursor.crosshair.set()
                }
            } else {
                NSCursor.arrow.set()
            }
            return
        }

        if let handle = hitTestResizeHandle(at: local) {
            cursor(for: handle).set()
        } else if selectionRect.contains(local) {
            NSCursor.openHand.set()
        } else {
            NSCursor.crosshair.set()
        }
    }
}

@MainActor
private final class InlineAnnotationTextView: NSTextView {
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc
            onCancel?()
            return
        }
        if (event.keyCode == 36 || event.keyCode == 76) && !event.modifierFlags.contains(.shift) {
            onCommit?()
            return
        }
        super.keyDown(with: event)
    }
}
