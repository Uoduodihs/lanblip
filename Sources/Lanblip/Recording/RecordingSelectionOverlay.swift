import AppKit
import CoreGraphics

struct RecordingDisplayDescriptor: Sendable {
    let displayID: CGDirectDisplayID
    let screenFrame: CGRect
    /// Dock- and MenuBar-safe area in display-local AppKit coordinates (0,0 = bottom-left).
    let safeLocalFrame: CGRect
    let backingScaleFactor: CGFloat
    let localWindows: [CGRect]

    func detectedWindowRect(atLocalPoint point: CGPoint) -> CGRect? {
        for rect in localWindows where rect.contains(point) {
            return rect
        }
        return nil
    }
}

/// Live (non-frozen) transparent full-display overlay for framing a screen recording region.
@MainActor
final class RecordingSelectionWindow: NSPanel {
    let descriptor: RecordingDisplayDescriptor
    let canvasView: RecordingSelectionCanvasView

    init(descriptor: RecordingDisplayDescriptor, options: RecordingOptions) {
        self.descriptor = descriptor
        self.canvasView = RecordingSelectionCanvasView(descriptor: descriptor, options: options)

        super.init(
            contentRect: descriptor.screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        isFloatingPanel = true
        level = .screenSaver
        hidesOnDeactivate = false
        isMovable = false
        acceptsMouseMovedEvents = true
        ignoresMouseEvents = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        canvasView.frame = NSRect(origin: .zero, size: descriptor.screenFrame.size)
        contentView = canvasView
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        canvasView.handleEscapeKey()
    }
}

@MainActor
final class RecordingSelectionCanvasView: NSView {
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
    }

    var onDidBecomeActiveDisplay: (() -> Void)?
    var onOptionsChanged: ((RecordingOptions) -> Void)?
    var onSelectionChanged: ((RecordingRegion?) -> Void)?
    var onStartRecording: ((RecordingRegion, RecordingOptions) -> Void)?
    var onCancel: (() -> Void)?

    let descriptor: RecordingDisplayDescriptor
    private var options: RecordingOptions

    private(set) var state: InteractionState = .hovering
    private(set) var selectionRect: CGRect = .zero
    private var hoveredWindowRect: CGRect?
    private var dragOperation: DragOperation = .none
    private var trackingAreaRef: NSTrackingArea?

    private let toolbarBar = NSVisualEffectView()
    private let toolbarStack = NSStackView()
    private let tooltipContainer = NSVisualEffectView()
    private let tooltipLabel = NSTextField(labelWithString: "")
    private weak var hoveredToolbarButton: NSView?

    private var fpsButton: SelectionBarToggleButton!
    private var cursorButton: SelectionBarToggleButton!
    private var sysAudioButton: SelectionBarToggleButton!
    private var micButton: SelectionBarToggleButton!
    private var pipButton: SelectionBarToggleButton!
    private var lastRegionButton: SelectionBarToggleButton?

    private static let recordAccent = NSColor(srgbRed: 1.0, green: 0.30, blue: 0.32, alpha: 1.0)
    private static let handleRadius: CGFloat = 4.5
    private static let handleHitRadius: CGFloat = 9.0

    init(descriptor: RecordingDisplayDescriptor, options: RecordingOptions) {
        self.descriptor = descriptor
        self.options = options
        super.init(frame: NSRect(origin: .zero, size: descriptor.screenFrame.size))
        wantsLayer = true
        setupToolbar()
        setupTooltip()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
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
        case .none:
            break
        }
        let mouseScreen = NSEvent.mouseLocation
        let local = CGPoint(
            x: mouseScreen.x - descriptor.screenFrame.origin.x,
            y: mouseScreen.y - descriptor.screenFrame.origin.y
        )
        updateCursor(for: local)
    }

    private func updateCursor(for local: CGPoint) {
        switch state {
        case .hovering, .selecting:
            NSCursor.crosshair.set()
        case .selected:
            if !toolbarBar.isHidden && toolbarBar.frame.contains(local) {
                NSCursor.arrow.set()
            } else if let handle = hitTestHandle(at: local) {
                cursor(for: handle).set()
            } else if selectionRect.contains(local) {
                NSCursor.openHand.set()
            } else {
                NSCursor.crosshair.set()
            }
        }
    }

    func updateOptions(_ next: RecordingOptions) {
        options = next
        syncToolbarButtons()
    }

    func clearToIdle() {
        state = .hovering
        selectionRect = .zero
        hoveredWindowRect = nil
        dragOperation = .none
        toolbarBar.isHidden = true
        tooltipContainer.alphaValue = 0
        needsDisplay = true
    }

    func updateInitialHover(mouseInScreen: NSPoint) {
        guard descriptor.screenFrame.contains(mouseInScreen) else { return }
        let local = CGPoint(
            x: mouseInScreen.x - descriptor.screenFrame.origin.x,
            y: mouseInScreen.y - descriptor.screenFrame.origin.y
        )
        hoveredWindowRect = descriptor.detectedWindowRect(atLocalPoint: local) ?? bounds
        needsDisplay = true
    }

    func preselect(localRect: CGRect) {
        let clamped = localRect.intersection(bounds)
        guard !clamped.isNull, clamped.width >= 32, clamped.height >= 32 else { return }
        selectionRect = CGRect(
            x: clamped.origin.x.rounded(),
            y: clamped.origin.y.rounded(),
            width: clamped.width.rounded(),
            height: clamped.height.rounded()
        )
        state = .selected
        toolbarBar.isHidden = false
        repositionToolbar()
        onSelectionChanged?(currentRegion())
        needsDisplay = true
    }

    func handleEscapeKey() {
        if case .selected = state {
            state = .hovering
            selectionRect = .zero
            toolbarBar.isHidden = true
            tooltipContainer.alphaValue = 0
            onSelectionChanged?(nil)
            needsDisplay = true
            return
        }
        onCancel?()
    }

    private func currentRegion() -> RecordingRegion? {
        guard case .selected = state, selectionRect.width >= 16, selectionRect.height >= 16 else {
            return nil
        }
        return RecordingRegion(
            displayID: descriptor.displayID,
            screenFrame: descriptor.screenFrame,
            backingScaleFactor: descriptor.backingScaleFactor,
            localRect: selectionRect
        )
    }

    // MARK: - Toolbar Setup

    private func setupToolbar() {
        toolbarBar.material = .hudWindow
        toolbarBar.blendingMode = .withinWindow
        toolbarBar.state = .active
        toolbarBar.wantsLayer = true
        toolbarBar.layer?.cornerRadius = 10
        toolbarBar.layer?.masksToBounds = true
        toolbarBar.layer?.borderWidth = 0.75
        toolbarBar.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        toolbarBar.isHidden = true

        toolbarStack.orientation = .horizontal
        toolbarStack.alignment = .centerY
        toolbarStack.spacing = 4
        toolbarStack.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
        toolbarStack.translatesAutoresizingMaskIntoConstraints = false
        toolbarBar.addSubview(toolbarStack)

        NSLayoutConstraint.activate([
            toolbarStack.leadingAnchor.constraint(equalTo: toolbarBar.leadingAnchor),
            toolbarStack.trailingAnchor.constraint(equalTo: toolbarBar.trailingAnchor),
            toolbarStack.topAnchor.constraint(equalTo: toolbarBar.topAnchor),
            toolbarStack.bottomAnchor.constraint(equalTo: toolbarBar.bottomAnchor),
        ])

        if RecordingRegionStore.loadLocalRect(for: descriptor.displayID, displaySize: descriptor.screenFrame.size) != nil {
            let lastBtn = SelectionBarToggleButton(
                symbolName: "clock.arrow.circlepath",
                text: nil,
                hintText: "恢复上次录屏区域",
                onHover: { [weak self] h, v in self?.handleHover(h, v, "恢复上次录屏区域") },
                onClick: { [weak self] in self?.restoreLastRegion() }
            )
            lastRegionButton = lastBtn
            toolbarStack.addArrangedSubview(lastBtn)
        }

        let fullScreenBtn = SelectionBarToggleButton(
            symbolName: "arrow.up.left.and.arrow.down.right",
            text: nil,
            hintText: "选择整个屏幕",
            onHover: { [weak self] h, v in self?.handleHover(h, v, "选择整个屏幕") },
            onClick: { [weak self] in self?.selectFullScreen() }
        )
        toolbarStack.addArrangedSubview(fullScreenBtn)
        toolbarStack.addArrangedSubview(makeDivider())

        fpsButton = SelectionBarToggleButton(
            symbolName: nil,
            text: "\(options.fps)fps",
            hintText: "切换录制帧率 (30 / 60 fps)",
            onHover: { [weak self] h, v in self?.handleHover(h, v, "切换录制帧率 (30 / 60 fps)") },
            onClick: { [weak self] in
                guard let self else { return }
                self.options.fps = (self.options.fps == 30) ? 60 : 30
                self.emitOptionsChanged()
            }
        )
        toolbarStack.addArrangedSubview(fpsButton)

        cursorButton = SelectionBarToggleButton(
            symbolName: "cursorarrow",
            text: nil,
            hintText: "显示鼠标指针",
            onHover: { [weak self] h, v in self?.handleHover(h, v, "显示鼠标指针") },
            onClick: { [weak self] in
                guard let self else { return }
                self.options.showsCursor.toggle()
                self.emitOptionsChanged()
            }
        )
        toolbarStack.addArrangedSubview(cursorButton)

        sysAudioButton = SelectionBarToggleButton(
            symbolName: "speaker.wave.2.fill",
            text: nil,
            hintText: "录制系统声音",
            onHover: { [weak self] h, v in self?.handleHover(h, v, "录制系统声音") },
            onClick: { [weak self] in
                guard let self else { return }
                self.options.capturesSystemAudio.toggle()
                self.emitOptionsChanged()
            }
        )
        toolbarStack.addArrangedSubview(sysAudioButton)

        micButton = SelectionBarToggleButton(
            symbolName: "mic.fill",
            text: nil,
            hintText: "录制麦克风声音",
            onHover: { [weak self] h, v in self?.handleHover(h, v, "录制麦克风声音") },
            onClick: { [weak self] in
                guard let self else { return }
                self.options.capturesMicrophone.toggle()
                self.emitOptionsChanged()
            }
        )
        toolbarStack.addArrangedSubview(micButton)

        pipButton = SelectionBarToggleButton(
            symbolName: "person.crop.circle.fill",
            text: nil,
            hintText: "开启摄像头画中画 (PiP)",
            onHover: { [weak self] h, v in self?.handleHover(h, v, "开启摄像头画中画 (PiP)") },
            onClick: { [weak self] in
                guard let self else { return }
                self.options.enableCameraPiP.toggle()
                self.emitOptionsChanged()
            }
        )
        toolbarStack.addArrangedSubview(pipButton)
        toolbarStack.addArrangedSubview(makeDivider())

        let cancelBtn = SelectionBarToggleButton(
            symbolName: "xmark",
            text: nil,
            hintText: "取消 (Esc)",
            onHover: { [weak self] h, v in self?.handleHover(h, v, "取消 (Esc)") },
            onClick: { [weak self] in self?.onCancel?() }
        )
        toolbarStack.addArrangedSubview(cancelBtn)

        let recordBtn = SelectionBarRecordButton(
            onHover: { [weak self] h, v in self?.handleHover(h, v, "开始录制 (Space / Enter)") },
            onClick: { [weak self] in self?.triggerStartRecording() }
        )
        toolbarStack.addArrangedSubview(recordBtn)

        addSubview(toolbarBar)
        syncToolbarButtons()
    }

    private func setupTooltip() {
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
        addSubview(tooltipContainer)
    }

    private func makeDivider() -> NSView {
        let d = NSView()
        d.wantsLayer = true
        d.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        d.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            d.widthAnchor.constraint(equalToConstant: 1),
            d.heightAnchor.constraint(equalToConstant: 16),
        ])
        return d
    }

    private func syncToolbarButtons() {
        fpsButton.updateText("\(options.fps)fps")
        fpsButton.isSelectedState = (options.fps == 60)
        cursorButton.isSelectedState = options.showsCursor
        sysAudioButton.isSelectedState = options.capturesSystemAudio
        micButton.isSelectedState = options.capturesMicrophone
        pipButton.isSelectedState = options.enableCameraPiP
        if !toolbarBar.isHidden {
            repositionToolbar()
        }
    }

    private func emitOptionsChanged() {
        options.save()
        syncToolbarButtons()
        onOptionsChanged?(options)
    }

    private func restoreLastRegion() {
        guard let saved = RecordingRegionStore.loadLocalRect(
            for: descriptor.displayID,
            displaySize: descriptor.screenFrame.size
        ) else {
            return
        }
        preselect(localRect: saved)
    }

    private func selectFullScreen() {
        preselect(localRect: bounds)
    }

    private func triggerStartRecording() {
        guard let region = currentRegion() else { return }
        RecordingRegionStore.save(region)
        onStartRecording?(region, options)
    }

    private func repositionToolbar() {
        toolbarBar.layoutSubtreeIfNeeded()
        let barSize = NSSize(width: max(toolbarStack.fittingSize.width, 320).rounded(), height: 40)
        let gap: CGFloat = 10
        let safe = descriptor.safeLocalFrame

        var x = selectionRect.midX - barSize.width / 2
        x = min(max(x, safe.minX), max(safe.minX, safe.maxX - barSize.width))

        let yBelow = selectionRect.minY - gap - barSize.height
        let yAbove = selectionRect.maxY + gap
        let y: CGFloat
        if yBelow >= safe.minY {
            y = yBelow
        } else if yAbove + barSize.height <= safe.maxY {
            y = yAbove
        } else {
            y = min(max(selectionRect.minY + 14, safe.minY), max(safe.minY, safe.maxY - barSize.height))
        }

        toolbarBar.frame = NSRect(x: x.rounded(), y: y.rounded(), width: barSize.width, height: barSize.height)
    }

    private func handleHover(_ hovered: Bool, _ button: NSView, _ hint: String) {
        if hovered {
            hoveredToolbarButton = button
            tooltipLabel.stringValue = hint
            tooltipLabel.sizeToFit()
            let padX: CGFloat = 8
            let padY: CGFloat = 3
            let w = (tooltipLabel.frame.width + padX * 2).rounded()
            let h = (tooltipLabel.frame.height + padY * 2).rounded()
            let safe = descriptor.safeLocalFrame
            let btnRect = button.convert(button.bounds, to: self)
            let x = min(max(btnRect.midX - w / 2, safe.minX), max(safe.minX, safe.maxX - w)).rounded()
            var y = (toolbarBar.frame.maxY + 6).rounded()
            if y + h > safe.maxY {
                y = (toolbarBar.frame.minY - h - 6).rounded()
            }
            tooltipContainer.frame = NSRect(x: x, y: y, width: w, height: h)
            tooltipLabel.frame = NSRect(x: padX, y: padY, width: tooltipLabel.frame.width, height: tooltipLabel.frame.height)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.08
                tooltipContainer.animator().alphaValue = 1
            }
        } else {
            guard hoveredToolbarButton === button else { return }
            hoveredToolbarButton = nil
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.11
                tooltipContainer.animator().alphaValue = 0
            }
        }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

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

        // Translucent dark scrim outside selection (live desktop remains visible!)
        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.38).cgColor)
        if let activeRect, activeRect.width >= 1, activeRect.height >= 1 {
            let path = CGMutablePath()
            path.addRect(bounds)
            path.addRect(activeRect)
            ctx.addPath(path)
            ctx.fillPath(using: .evenOdd)
        } else {
            ctx.fill(bounds)
        }
        ctx.restoreGState()

        if let activeRect, activeRect.width >= 1, activeRect.height >= 1 {
            drawSelectionChrome(ctx: ctx, rect: activeRect, isHoverPreview: isHoverPreview)
        }

        // Top helper banner when hovering before selection
        if case .hovering = state {
            drawHoverHintBanner(ctx: ctx)
        }
    }

    private func drawHoverHintBanner(ctx: CGContext) {
        let hasLast = lastRegionButton != nil
        let text = hasLast
            ? "拖拽框选或点击窗口以录屏 · 按 R 恢复上次选区 · Esc 取消"
            : "拖拽框选或点击窗口以录屏 · 双击全屏 · Esc 取消"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.95),
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let sz = attrStr.size()
        let padX: CGFloat = 14
        let padY: CGFloat = 7
        let w = (sz.width + padX * 2).rounded()
        let h = (sz.height + padY * 2).rounded()
        let pill = CGRect(x: ((bounds.width - w) / 2).rounded(), y: bounds.maxY - h - 46, width: w, height: h)

        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.72).cgColor)
        ctx.addPath(CGPath(roundedRect: pill, cornerWidth: 9, cornerHeight: 9, transform: nil))
        ctx.fillPath()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
        ctx.setLineWidth(0.75)
        ctx.addPath(CGPath(roundedRect: pill, cornerWidth: 9, cornerHeight: 9, transform: nil))
        ctx.strokePath()
        ctx.restoreGState()

        attrStr.draw(at: NSPoint(x: pill.minX + padX, y: pill.minY + padY))
    }

    private func drawSelectionChrome(ctx: CGContext, rect: CGRect, isHoverPreview: Bool) {
        ctx.saveGState()
        defer { ctx.restoreGState() }

        let lineWidth: CGFloat = isHoverPreview ? 2.5 : 1.75
        ctx.setStrokeColor(Self.recordAccent.cgColor)
        ctx.setLineWidth(lineWidth)
        ctx.stroke(rect.insetBy(dx: -lineWidth / 2, dy: -lineWidth / 2))

        if case .selected = state {
            for handle in ResizeHandle.allCases {
                let pt = handlePoint(handle, for: rect)
                let r = Self.handleRadius
                let circle = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
                ctx.setFillColor(Self.recordAccent.cgColor)
                ctx.fillEllipse(in: circle)
                ctx.setStrokeColor(NSColor.white.cgColor)
                ctx.setLineWidth(1.5)
                ctx.strokeEllipse(in: circle)
            }
        }

        // Dimension badge
        let scale = options.useNativeRetina ? max(descriptor.backingScaleFactor, 1.0) : 1.0
        let pw = max(16, Int((rect.width * scale).rounded()) & ~1)
        let ph = max(16, Int((rect.height * scale).rounded()) & ~1)
        let label = "REC  \(pw) × \(ph)"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.96),
        ]
        let attrStr = NSAttributedString(string: label, attributes: attrs)
        let textSize = attrStr.size()
        let padX: CGFloat = 8
        let padY: CGFloat = 3
        let pillW = (textSize.width + padX * 2).rounded()
        let pillH = (textSize.height + padY * 2).rounded()

        var pillX = rect.minX
        if pillX + pillW > bounds.maxX - 8 { pillX = bounds.maxX - pillW - 8 }
        pillX = max(pillX, bounds.minX + 8)
        let pillY = (rect.maxY + 6 + pillH <= bounds.maxY - 6)
            ? (rect.maxY + 6)
            : max(rect.maxY - pillH - 6, bounds.minY + 6)

        let pillRect = CGRect(x: pillX.rounded(), y: pillY.rounded(), width: pillW, height: pillH)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.76).cgColor)
        ctx.addPath(CGPath(roundedRect: pillRect, cornerWidth: 5, cornerHeight: 5, transform: nil))
        ctx.fillPath()
        attrStr.draw(at: NSPoint(x: pillRect.minX + padX, y: pillRect.minY + padY))
    }

    // MARK: - Mouse & Keyboard

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        switch state {
        case .hovering:
            hoveredWindowRect = descriptor.detectedWindowRect(atLocalPoint: local) ?? bounds
            NSCursor.crosshair.set()
            needsDisplay = true
        case .selected:
            updateCursor(for: local)
        case .selecting:
            break
        }
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if !toolbarBar.isHidden && toolbarBar.frame.contains(local) {
            return
        }

        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)
        onDidBecomeActiveDisplay?()

        switch state {
        case .hovering:
            if event.clickCount == 2 {
                selectFullScreen()
                return
            }
            state = .selecting(anchor: local, current: local)
            needsDisplay = true

        case .selected:
            if let handle = hitTestHandle(at: local) {
                dragOperation = .resizingSelection(handle: handle, startPoint: local, originalRect: selectionRect)
                cursor(for: handle).set()
            } else if selectionRect.contains(local) {
                dragOperation = .movingSelection(startPoint: local, originalRect: selectionRect)
                NSCursor.closedHand.set()
            } else {
                // Start a fresh selection
                toolbarBar.isHidden = true
                state = .selecting(anchor: local, current: local)
                needsDisplay = true
            }

        case .selecting:
            break
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let local = clampPoint(convert(event.locationInWindow, from: nil))

        switch state {
        case .selecting(let anchor, _):
            state = .selecting(anchor: anchor, current: local)
            needsDisplay = true

        case .selected:
            switch dragOperation {
            case .none:
                break
            case .movingSelection(let startPoint, let orig):
                let dx = local.x - startPoint.x
                let dy = local.y - startPoint.y
                let nextX = min(max(orig.origin.x + dx, bounds.minX), bounds.maxX - orig.width).rounded()
                let nextY = min(max(orig.origin.y + dy, bounds.minY), bounds.maxY - orig.height).rounded()
                selectionRect = CGRect(x: nextX, y: nextY, width: orig.width, height: orig.height)
                repositionToolbar()
                onSelectionChanged?(currentRegion())
                needsDisplay = true

            case .resizingSelection(let handle, _, let orig):
                selectionRect = resizedRect(from: orig, handle: handle, to: local)
                repositionToolbar()
                onSelectionChanged?(currentRegion())
                needsDisplay = true
            }

        case .hovering:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        let local = clampPoint(convert(event.locationInWindow, from: nil))

        switch state {
        case .selecting(let anchor, _):
            let dragged = rectBetween(anchor, local).intersection(bounds)
            if dragged.width >= 24 && dragged.height >= 24 {
                preselect(localRect: dragged)
            } else if let hovered = hoveredWindowRect, hovered.width >= 24, hovered.height >= 24 {
                preselect(localRect: hovered)
            } else {
                state = .hovering
                needsDisplay = true
            }

        case .selected:
            dragOperation = .none
            if selectionRect.contains(local) {
                NSCursor.openHand.set()
            }

        case .hovering:
            break
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        handleEscapeKey()
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased()

        switch event.keyCode {
        case 53: // Esc
            handleEscapeKey()
            return
        case 49, 36, 76: // Space, Return, Enter
            if case .selected = state {
                triggerStartRecording()
                return
            }
        case 123, 124, 125, 126: // Arrow keys nudge
            if case .selected = state {
                let step: CGFloat = modifiers.contains(.shift) ? 10 : 1
                var r = selectionRect
                switch event.keyCode {
                case 123: r.origin.x = max(bounds.minX, r.origin.x - step)
                case 124: r.origin.x = min(bounds.maxX - r.width, r.origin.x + step)
                case 125: r.origin.y = max(bounds.minY, r.origin.y - step)
                case 126: r.origin.y = min(bounds.maxY - r.height, r.origin.y + step)
                default: break
                }
                selectionRect = r
                repositionToolbar()
                onSelectionChanged?(currentRegion())
                needsDisplay = true
                return
            }
        default:
            break
        }

        if modifiers.isEmpty && key == "r" {
            restoreLastRegion()
            return
        }
        if modifiers.isEmpty && key == "f" {
            selectFullScreen()
            return
        }

        super.keyDown(with: event)
    }

    // MARK: - Geometry Helpers

    private func clampPoint(_ pt: CGPoint) -> CGPoint {
        CGPoint(
            x: min(max(pt.x, bounds.minX), bounds.maxX),
            y: min(max(pt.y, bounds.minY), bounds.maxY)
        )
    }

    private func rectBetween(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(
            x: min(a.x, b.x).rounded(),
            y: min(a.y, b.y).rounded(),
            width: abs(b.x - a.x).rounded(),
            height: abs(b.y - a.y).rounded()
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

    private func hitTestHandle(at point: CGPoint) -> ResizeHandle? {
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
        case .left, .right: return ResizeCursor.horizontal
        case .top, .bottom: return ResizeCursor.vertical
        case .topLeft, .bottomRight: return ResizeCursor.diagonalNWSE
        case .topRight, .bottomLeft: return ResizeCursor.diagonalNESW
        }
    }

    private func resizedRect(from orig: CGRect, handle: ResizeHandle, to point: CGPoint) -> CGRect {
        let minDim: CGFloat = 32
        var minX = orig.minX
        var maxX = orig.maxX
        var minY = orig.minY
        var maxY = orig.maxY

        switch handle {
        case .topLeft:
            minX = min(point.x, maxX - minDim)
            maxY = max(point.y, minY + minDim)
        case .top:
            maxY = max(point.y, minY + minDim)
        case .topRight:
            maxX = max(point.x, minX + minDim)
            maxY = max(point.y, minY + minDim)
        case .right:
            maxX = max(point.x, minX + minDim)
        case .bottomRight:
            maxX = max(point.x, minX + minDim)
            minY = min(point.y, maxY - minDim)
        case .bottom:
            minY = min(point.y, maxY - minDim)
        case .bottomLeft:
            minX = min(point.x, maxX - minDim)
            minY = min(point.y, maxY - minDim)
        case .left:
            minX = min(point.x, maxX - minDim)
        }

        return CGRect(
            x: max(bounds.minX, minX).rounded(),
            y: max(bounds.minY, minY).rounded(),
            width: max(minDim, min(bounds.maxX, maxX) - max(bounds.minX, minX)).rounded(),
            height: max(minDim, min(bounds.maxY, maxY) - max(bounds.minY, minY)).rounded()
        )
    }
}

@MainActor
private final class SelectionBarToggleButton: NSView {
    private let onHover: (Bool, NSView) -> Void
    private let onClick: () -> Void
    private var iconView: NSImageView?
    private var textLabel: NSTextField?
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?

    var isSelectedState: Bool = false {
        didSet { refreshAppearance() }
    }

    init(
        symbolName: String?,
        text: String?,
        hintText: String,
        onHover: @escaping (Bool, NSView) -> Void,
        onClick: @escaping () -> Void
    ) {
        self.onHover = onHover
        self.onClick = onClick
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        translatesAutoresizingMaskIntoConstraints = false

        if let symbolName {
            let iv = NSImageView()
            let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            iv.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: hintText)?
                .withSymbolConfiguration(cfg)
            iv.translatesAutoresizingMaskIntoConstraints = false
            addSubview(iv)
            iconView = iv
            NSLayoutConstraint.activate([
                widthAnchor.constraint(equalToConstant: 30),
                heightAnchor.constraint(equalToConstant: 30),
                iv.centerXAnchor.constraint(equalTo: centerXAnchor),
                iv.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        } else if let text {
            let label = NSTextField(labelWithString: text)
            label.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
            label.alignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            textLabel = label
            NSLayoutConstraint.activate([
                heightAnchor.constraint(equalToConstant: 30),
                label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
                label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
                label.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }

        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateText(_ text: String) {
        textLabel?.stringValue = text
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    private func refreshAppearance() {
        let activeColor = NSColor(srgbRed: 0.30, green: 0.76, blue: 1.0, alpha: 1.0)
        if isSelectedState {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
            iconView?.contentTintColor = activeColor
            textLabel?.textColor = activeColor
        } else if isHovered {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.13).cgColor
            iconView?.contentTintColor = .white
            textLabel?.textColor = .white
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            iconView?.contentTintColor = NSColor.white.withAlphaComponent(0.82)
            textLabel?.textColor = NSColor.white.withAlphaComponent(0.86)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
        onHover(true, self)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
        onHover(false, self)
    }

    override func mouseDown(with event: NSEvent) {
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.26).cgColor
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        refreshAppearance()
        if bounds.contains(pt) {
            onClick()
        }
    }
}

@MainActor
private final class SelectionBarRecordButton: NSView {
    private let onHover: (Bool, NSView) -> Void
    private let onClick: () -> Void
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?

    init(
        onHover: @escaping (Bool, NSView) -> Void,
        onClick: @escaping () -> Void
    ) {
        self.onHover = onHover
        self.onClick = onClick
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7
        translatesAutoresizingMaskIntoConstraints = false

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.backgroundColor = NSColor.white.cgColor
        dot.layer?.cornerRadius = 4
        dot.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: "录制")
        label.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [dot, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 11)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        refreshAppearance()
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

    private func refreshAppearance() {
        let base = NSColor(srgbRed: 0.94, green: 0.24, blue: 0.27, alpha: 1.0)
        layer?.backgroundColor = (isHovered ? (base.blended(withFraction: 0.14, of: .white) ?? base) : base).cgColor
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
        onHover(true, self)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
        onHover(false, self)
    }

    override func mouseDown(with event: NSEvent) {
        layer?.backgroundColor = NSColor(srgbRed: 0.78, green: 0.18, blue: 0.20, alpha: 1.0).cgColor
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        refreshAppearance()
        if bounds.contains(pt) {
            onClick()
        }
    }
}
