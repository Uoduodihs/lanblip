import AppKit
import CoreGraphics

/// Transparent non-interactive frame hugging the outer edge of the recording region.
/// Excluded from ScreenCaptureKit via SCContentFilter so it never appears in the recording.
@MainActor
final class RecordingBorderWindow: NSPanel {
    private static let padding: CGFloat = 5
    private let borderView: RecordingBorderView

    init(regionInScreen: CGRect) {
        let paddedFrame = regionInScreen.insetBy(dx: -Self.padding, dy: -Self.padding)
        self.borderView = RecordingBorderView(frame: NSRect(origin: .zero, size: paddedFrame.size), padding: Self.padding)

        super.init(
            contentRect: paddedFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        isFloatingPanel = true
        level = .statusBar
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        contentView = borderView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func setPaused(_ paused: Bool) {
        borderView.isPaused = paused
    }
}

@MainActor
private final class RecordingBorderView: NSView {
    private let padding: CGFloat
    var isPaused: Bool = false {
        didSet { needsDisplay = true }
    }

    init(frame: NSRect, padding: CGFloat) {
        self.padding = padding
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        let strokeRect = bounds.insetBy(dx: padding - 1.5, dy: padding - 1.5)
        let color = isPaused
            ? NSColor.systemOrange.withAlphaComponent(0.92)
            : NSColor(srgbRed: 1.0, green: 0.27, blue: 0.30, alpha: 0.92)

        ctx.saveGState()
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(2.0)
        if isPaused {
            ctx.setLineDash(phase: 0, lengths: [6, 4])
        }
        ctx.stroke(strokeRect)
        ctx.restoreGState()
    }
}

/// Compact floating HUD bar shown while recording (excluded from ScreenCaptureKit).
@MainActor
final class RecordingControlBarPanel: NSPanel {
    var onTogglePause: (() -> Void)?
    var onTogglePiP: (() -> Void)?
    var onStop: (() -> Void)?
    var onCancel: (() -> Void)?

    private let dotView = NSView()
    private let timeLabel = NSTextField(labelWithString: "00:00")
    private let pauseButton: HUDIconButton
    private let pipButton: HUDIconButton
    private var pulseTimer: Timer?
    private var isPaused = false
    private var pulseHigh = true

    init(regionInScreen: CGRect, displayFrame: CGRect, visibleFrame: CGRect, pipEnabled: Bool) {
        var pauseAction: (() -> Void)?
        var pipAction: (() -> Void)?
        var stopAction: (() -> Void)?
        var cancelAction: (() -> Void)?

        self.pauseButton = HUDIconButton(
            symbolName: "pause.fill",
            toolTip: "暂停 / 继续",
            tintColor: NSColor.white.withAlphaComponent(0.92),
            hoverTintColor: .white,
            activeTintColor: NSColor.systemOrange
        ) {
            pauseAction?()
        }

        self.pipButton = HUDIconButton(
            symbolName: "person.crop.circle.fill",
            toolTip: "开关摄像头画中画",
            tintColor: NSColor.white.withAlphaComponent(0.84),
            hoverTintColor: .white,
            activeTintColor: NSColor(srgbRed: 0.30, green: 0.76, blue: 1.0, alpha: 1.0)
        ) {
            pipAction?()
        }
        self.pipButton.isSelectedState = pipEnabled

        let stopButton = HUDIconButton(
            symbolName: "stop.fill",
            toolTip: "停止录制并预览 (F4)",
            tintColor: .white,
            hoverTintColor: .white,
            activeTintColor: .white,
            fixedBackground: NSColor(srgbRed: 0.94, green: 0.24, blue: 0.27, alpha: 1.0)
        ) {
            stopAction?()
        }

        let cancelButton = HUDIconButton(
            symbolName: "xmark",
            toolTip: "放弃本次录制",
            tintColor: NSColor.white.withAlphaComponent(0.74),
            hoverTintColor: NSColor.systemRed,
            activeTintColor: NSColor.systemRed
        ) {
            cancelAction?()
        }

        let barSize = NSSize(width: 222, height: 38)
        let origin = Self.bestOrigin(
            for: barSize,
            regionInScreen: regionInScreen,
            displayFrame: displayFrame,
            visibleFrame: visibleFrame
        )

        super.init(
            contentRect: NSRect(origin: origin, size: barSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        pauseAction = { [weak self] in self?.onTogglePause?() }
        pipAction = { [weak self] in self?.onTogglePiP?() }
        stopAction = { [weak self] in self?.onStop?() }
        cancelAction = { [weak self] in self?.onCancel?() }

        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isFloatingPanel = true
        level = .statusBar
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        setupContent(stopButton: stopButton, cancelButton: cancelButton)
        startPulseTimer()
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func updateElapsed(_ seconds: TimeInterval, paused: Bool) {
        isPaused = paused
        timeLabel.stringValue = RecordingTimeFormatter.clockString(seconds)
        pauseButton.updateSymbol(paused ? "play.fill" : "pause.fill")
        pauseButton.isSelectedState = paused
        if paused {
            dotView.layer?.backgroundColor = NSColor.systemOrange.cgColor
            dotView.alphaValue = 1.0
        } else {
            dotView.layer?.backgroundColor = NSColor(srgbRed: 1.0, green: 0.25, blue: 0.28, alpha: 1.0).cgColor
        }
    }

    func updatePiPState(_ enabled: Bool) {
        pipButton.isSelectedState = enabled
    }

    func stopTimers() {
        pulseTimer?.invalidate()
        pulseTimer = nil
    }

    private func startPulseTimer() {
        pulseTimer?.invalidate()
        pulseTimer = Timer.scheduledTimer(withTimeInterval: 0.65, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isPaused else { return }
                self.pulseHigh.toggle()
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.45
                    self.dotView.animator().alphaValue = self.pulseHigh ? 1.0 : 0.35
                }
            }
        }
    }

    private static func bestOrigin(
        for size: NSSize,
        regionInScreen: CGRect,
        displayFrame: CGRect,
        visibleFrame: CGRect
    ) -> NSPoint {
        let gap: CGFloat = 12
        let safe = ScreenSafeArea.globalSafeRect(
            screenFrame: displayFrame,
            visibleFrame: visibleFrame,
            edgeMargin: 12,
            autoHideBottomBuffer: 56
        )

        let x = min(
            max(regionInScreen.midX - size.width / 2, safe.minX),
            max(safe.minX, safe.maxX - size.width)
        )

        let yBelow = regionInScreen.minY - gap - size.height
        let yAbove = regionInScreen.maxY + gap
        let y: CGFloat
        if yBelow >= safe.minY {
            y = yBelow
        } else if yAbove + size.height <= safe.maxY {
            y = yAbove
        } else {
            // Full-screen or full-height recording: float centered cleanly above the Dock
            y = safe.minY + 4
        }

        return NSPoint(x: x.rounded(), y: y.rounded())
    }

    private func setupContent(stopButton: HUDIconButton, cancelButton: HUDIconButton) {
        let bg = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        bg.material = .hudWindow
        bg.blendingMode = .behindWindow
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 11
        bg.layer?.masksToBounds = true
        bg.layer?.borderWidth = 0.75
        bg.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        dotView.wantsLayer = true
        dotView.layer?.backgroundColor = NSColor(srgbRed: 1.0, green: 0.25, blue: 0.28, alpha: 1.0).cgColor
        dotView.layer?.cornerRadius = 4.5
        dotView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dotView.widthAnchor.constraint(equalToConstant: 9),
            dotView.heightAnchor.constraint(equalToConstant: 9),
        ])

        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        timeLabel.textColor = .white
        timeLabel.alignment = .left
        timeLabel.translatesAutoresizingMaskIntoConstraints = false
        timeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true

        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.heightAnchor.constraint(equalToConstant: 16),
        ])

        let stack = NSStackView(views: [dotView, timeLabel, divider, pauseButton, pipButton, stopButton, cancelButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 5, left: 12, bottom: 5, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bg.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: bg.trailingAnchor),
            stack.topAnchor.constraint(equalTo: bg.topAnchor),
            stack.bottomAnchor.constraint(equalTo: bg.bottomAnchor),
        ])

        contentView = bg
        bg.layoutSubtreeIfNeeded()
        let fitted = NSSize(width: max(stack.fittingSize.width, 210).rounded(), height: 38)
        setContentSize(fitted)
    }
}

@MainActor
private final class HUDIconButton: NSView {
    private let onClick: () -> Void
    private let tintColor: NSColor
    private let hoverTintColor: NSColor
    private let activeTintColor: NSColor
    private let fixedBackground: NSColor?
    private let iconView = NSImageView()
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?

    var isSelectedState: Bool = false {
        didSet { refreshAppearance() }
    }

    init(
        symbolName: String,
        toolTip: String,
        tintColor: NSColor,
        hoverTintColor: NSColor,
        activeTintColor: NSColor,
        fixedBackground: NSColor? = nil,
        onClick: @escaping () -> Void
    ) {
        self.tintColor = tintColor
        self.hoverTintColor = hoverTintColor
        self.activeTintColor = activeTintColor
        self.fixedBackground = fixedBackground
        self.onClick = onClick
        super.init(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        self.toolTip = toolTip

        wantsLayer = true
        layer?.cornerRadius = 7
        translatesAutoresizingMaskIntoConstraints = false

        let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: toolTip)?
            .withSymbolConfiguration(cfg)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 28),
            heightAnchor.constraint(equalToConstant: 28),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateSymbol(_ symbolName: String) {
        let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: toolTip)?
            .withSymbolConfiguration(cfg)
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    private func refreshAppearance() {
        if let fixedBackground {
            layer?.backgroundColor = (isHovered ? fixedBackground.blended(withFraction: 0.14, of: .white) ?? fixedBackground : fixedBackground).cgColor
            iconView.contentTintColor = tintColor
            return
        }
        if isSelectedState {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
            iconView.contentTintColor = activeTintColor
        } else if isHovered {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
            iconView.contentTintColor = hoverTintColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            iconView.contentTintColor = tintColor
        }
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.28).cgColor
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        refreshAppearance()
        if bounds.contains(pt) {
            onClick()
        }
    }
}
