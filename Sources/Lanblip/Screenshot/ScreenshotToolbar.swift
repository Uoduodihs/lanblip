import AppKit

@MainActor
final class ScreenshotToolbarController {
    var onSelectTool: ((AnnotationTool?) -> Void)?
    var onSettingsChanged: ((ToolSettings) -> Void)?
    var onUndo: (() -> Void)?
    var onRedo: (() -> Void)?
    var onRecord: (() -> Void)?
    var onPin: (() -> Void)?
    var onSave: (() -> Void)?
    var onCancel: (() -> Void)?
    var onCopy: (() -> Void)?

    private(set) var activeTool: AnnotationTool?
    private(set) var settings: ToolSettings = AppPreferences.shared.loadSavedToolSettings()

    let mainBar = NSVisualEffectView()
    let subBar = NSVisualEffectView()
    let tooltipContainer = NSVisualEffectView()

    private let mainStack = NSStackView()
    private let subStack = NSStackView()
    private let tooltipLabel = NSTextField(labelWithString: "")

    private var toolButtons: [AnnotationTool: ScreenshotToolbarButton] = [:]
    private var undoButton: ScreenshotToolbarButton!
    private var redoButton: ScreenshotToolbarButton!
    private weak var hoveredButton: NSView?
    private weak var hostView: NSView?

    private static let mainBarHeight: CGFloat = 38
    private static let subBarHeight: CGFloat = 34
    private static let barGap: CGFloat = 6
    private static let selectionGap: CGFloat = 8

    private var lastSelectionRect: CGRect = .zero
    private var lastSafeFrame: CGRect = .zero

    init() {
        setupMainBar()
        setupSubBar()
        setupTooltip()
    }

    func attach(to parent: NSView) {
        hostView = parent
        parent.addSubview(mainBar)
        parent.addSubview(subBar)
        parent.addSubview(tooltipContainer)
        setVisible(false)
    }

    func setVisible(_ visible: Bool) {
        mainBar.isHidden = !visible
        subBar.isHidden = !visible || activeTool == nil
        if !visible {
            tooltipContainer.alphaValue = 0
            hoveredButton = nil
        }
    }

    func containsPoint(_ pointInHost: CGPoint) -> Bool {
        if !mainBar.isHidden && mainBar.frame.contains(pointInHost) {
            return true
        }
        if !subBar.isHidden && subBar.frame.contains(pointInHost) {
            return true
        }
        return false
    }

    func setActiveTool(_ tool: AnnotationTool?, notify: Bool = false) {
        activeTool = tool
        for (t, button) in toolButtons {
            button.isSelectedState = (t == tool)
        }
        rebuildSubBar()
        if let hostView, !mainBar.isHidden {
            subBar.isHidden = (tool == nil)
            reposition(for: lastSelectionRect, in: hostView.bounds, safeFrame: lastSafeFrame)
        }
        if notify {
            onSelectTool?(tool)
        }
    }

    func updateSettings(_ nextSettings: ToolSettings) {
        settings = nextSettings
        AppPreferences.shared.saveToolSettings(nextSettings)
        if activeTool != nil {
            rebuildSubBar()
            if let hostView, !mainBar.isHidden {
                reposition(for: lastSelectionRect, in: hostView.bounds, safeFrame: lastSafeFrame)
            }
        }
    }

    func updateHistoryState(canUndo: Bool, canRedo: Bool) {
        undoButton.isEnabledState = canUndo
        redoButton.isEnabledState = canRedo
    }

    func reposition(for selectionRect: CGRect, in containerBounds: CGRect, safeFrame: CGRect? = nil) {
        lastSelectionRect = selectionRect
        let safe: CGRect
        if let safeFrame, !safeFrame.isEmpty {
            safe = safeFrame
            lastSafeFrame = safeFrame
        } else if !lastSafeFrame.isEmpty {
            safe = lastSafeFrame
        } else {
            safe = containerBounds.insetBy(dx: 8, dy: 8)
        }

        mainBar.layoutSubtreeIfNeeded()
        let mainSize = NSSize(
            width: max(mainStack.fittingSize.width, 320).rounded(),
            height: Self.mainBarHeight
        )

        var subSize = NSSize.zero
        if activeTool != nil {
            subBar.layoutSubtreeIfNeeded()
            subSize = NSSize(
                width: max(subStack.fittingSize.width, 160).rounded(),
                height: Self.subBarHeight
            )
        }

        let totalNeededHeight = mainSize.height + (activeTool != nil ? (Self.barGap + subSize.height) : 0)

        // Right-align to selectionRect, clamped into Dock- and MenuBar-safe display bounds
        var mainX = selectionRect.maxX - mainSize.width
        mainX = min(max(mainX, safe.minX), max(safe.minX, safe.maxX - mainSize.width))

        let spaceBelow = selectionRect.minY - safe.minY - Self.selectionGap
        let spaceAbove = safe.maxY - selectionRect.maxY - Self.selectionGap

        let mainY: CGFloat
        let subY: CGFloat

        if spaceBelow >= totalNeededHeight {
            // Place below selection (Snipaste default): mainBar on top, subBar underneath
            mainY = selectionRect.minY - Self.selectionGap - mainSize.height
            subY = mainY - Self.barGap - subSize.height
        } else if spaceAbove >= totalNeededHeight {
            // Flip above selection: mainBar closest to selection, subBar above mainBar
            mainY = selectionRect.maxY + Self.selectionGap
            subY = mainY + mainSize.height + Self.barGap
        } else {
            // Selection occupies almost full screen height — tuck inside bottom-right, clear of Dock
            let innerBottom = max(selectionRect.minY + 12, safe.minY)
            if activeTool != nil {
                subY = min(innerBottom, max(safe.minY, safe.maxY - totalNeededHeight))
                mainY = subY + subSize.height + Self.barGap
            } else {
                mainY = min(innerBottom, max(safe.minY, safe.maxY - mainSize.height))
                subY = mainY
            }
        }

        mainBar.frame = NSRect(x: mainX.rounded(), y: mainY.rounded(), width: mainSize.width, height: mainSize.height)

        if activeTool != nil {
            var subX = mainBar.frame.minX
            if subX + subSize.width > safe.maxX {
                subX = safe.maxX - subSize.width
            }
            subX = max(subX, safe.minX)
            subBar.frame = NSRect(x: subX.rounded(), y: subY.rounded(), width: subSize.width, height: subSize.height)
            subBar.isHidden = mainBar.isHidden
        } else {
            subBar.isHidden = true
        }
    }

    private func setupMainBar() {
        configureHUDStyle(mainBar, cornerRadius: 9)

        mainStack.orientation = .horizontal
        mainStack.alignment = .centerY
        mainStack.spacing = 2
        mainStack.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        mainBar.addSubview(mainStack)

        NSLayoutConstraint.activate([
            mainStack.leadingAnchor.constraint(equalTo: mainBar.leadingAnchor),
            mainStack.trailingAnchor.constraint(equalTo: mainBar.trailingAnchor),
            mainStack.topAnchor.constraint(equalTo: mainBar.topAnchor),
            mainStack.bottomAnchor.constraint(equalTo: mainBar.bottomAnchor),
        ])

        // 1. Annotation tool buttons
        for tool in AnnotationTool.allCases {
            let btn = ScreenshotToolbarButton(
                symbolName: tool.symbolName,
                pointSize: 13.5,
                hintText: tool.title,
                tintColor: NSColor.white.withAlphaComponent(0.90),
                hoverTintColor: .white,
                activeTintColor: NSColor(srgbRed: 0.25, green: 0.72, blue: 1.0, alpha: 1.0),
                onHoverChange: { [weak self] hovered, view in
                    self?.handleHover(hovered: hovered, button: view, hint: tool.title)
                },
                onClick: { [weak self] in
                    guard let self else { return }
                    let next: AnnotationTool? = (self.activeTool == tool) ? nil : tool
                    self.setActiveTool(next, notify: true)
                }
            )
            toolButtons[tool] = btn
            mainStack.addArrangedSubview(btn)
        }

        mainStack.addArrangedSubview(makeDivider(height: 16))

        // 2. Undo / Redo
        undoButton = ScreenshotToolbarButton(
            symbolName: "arrow.uturn.backward",
            pointSize: 13,
            hintText: "撤销 (⌘Z)",
            tintColor: NSColor.white.withAlphaComponent(0.88),
            hoverTintColor: .white,
            activeTintColor: .white,
            onHoverChange: { [weak self] hovered, view in
                self?.handleHover(hovered: hovered, button: view, hint: "撤销 (⌘Z)")
            },
            onClick: { [weak self] in self?.onUndo?() }
        )
        undoButton.isEnabledState = false

        redoButton = ScreenshotToolbarButton(
            symbolName: "arrow.uturn.forward",
            pointSize: 13,
            hintText: "重做 (⌘⇧Z)",
            tintColor: NSColor.white.withAlphaComponent(0.88),
            hoverTintColor: .white,
            activeTintColor: .white,
            onHoverChange: { [weak self] hovered, view in
                self?.handleHover(hovered: hovered, button: view, hint: "重做 (⌘⇧Z)")
            },
            onClick: { [weak self] in self?.onRedo?() }
        )
        redoButton.isEnabledState = false

        mainStack.addArrangedSubview(undoButton)
        mainStack.addArrangedSubview(redoButton)

        mainStack.addArrangedSubview(makeDivider(height: 16))

        // 3. Output actions: Record, Pin, Save, Cancel, Copy/Done
        let recordButton = ScreenshotToolbarButton(
            symbolName: "record.circle",
            pointSize: 13.5,
            hintText: "录制此区域 (GIF / MP4)",
            tintColor: NSColor(srgbRed: 1.0, green: 0.42, blue: 0.44, alpha: 0.95),
            hoverTintColor: NSColor(srgbRed: 1.0, green: 0.30, blue: 0.32, alpha: 1.0),
            activeTintColor: NSColor(srgbRed: 1.0, green: 0.30, blue: 0.32, alpha: 1.0),
            onHoverChange: { [weak self] hovered, view in
                self?.handleHover(hovered: hovered, button: view, hint: "录制此区域 (GIF / MP4)")
            },
            onClick: { [weak self] in self?.onRecord?() }
        )

        let pinButton = ScreenshotToolbarButton(
            symbolName: "pin.fill",
            pointSize: 13,
            hintText: "贴到屏幕上 (P / T)",
            tintColor: NSColor.white.withAlphaComponent(0.92),
            hoverTintColor: NSColor.systemBlue,
            activeTintColor: NSColor.systemBlue,
            onHoverChange: { [weak self] hovered, view in
                self?.handleHover(hovered: hovered, button: view, hint: "贴到屏幕上 (P / T)")
            },
            onClick: { [weak self] in self?.onPin?() }
        )

        let saveButton = ScreenshotToolbarButton(
            symbolName: "square.and.arrow.down",
            pointSize: 13,
            hintText: "保存为 PNG (⌘S)",
            tintColor: NSColor.white.withAlphaComponent(0.90),
            hoverTintColor: NSColor.systemTeal,
            activeTintColor: NSColor.systemTeal,
            onHoverChange: { [weak self] hovered, view in
                self?.handleHover(hovered: hovered, button: view, hint: "保存为 PNG (⌘S)")
            },
            onClick: { [weak self] in self?.onSave?() }
        )

        let cancelButton = ScreenshotToolbarButton(
            symbolName: "xmark",
            pointSize: 13,
            hintText: "退出截屏 (Esc)",
            tintColor: NSColor.white.withAlphaComponent(0.78),
            hoverTintColor: NSColor.systemRed,
            activeTintColor: NSColor.systemRed,
            onHoverChange: { [weak self] hovered, view in
                self?.handleHover(hovered: hovered, button: view, hint: "退出截屏 (Esc)")
            },
            onClick: { [weak self] in self?.onCancel?() }
        )

        let copyButton = ScreenshotToolbarButton(
            symbolName: "checkmark",
            pointSize: 14,
            hintText: "复制并完成 (Space / Enter)",
            tintColor: NSColor.systemGreen,
            hoverTintColor: NSColor.systemGreen,
            activeTintColor: NSColor.systemGreen,
            onHoverChange: { [weak self] hovered, view in
                self?.handleHover(hovered: hovered, button: view, hint: "复制并完成 (Space / Enter)")
            },
            onClick: { [weak self] in self?.onCopy?() }
        )

        mainStack.addArrangedSubview(recordButton)
        mainStack.addArrangedSubview(pinButton)
        mainStack.addArrangedSubview(saveButton)
        mainStack.addArrangedSubview(cancelButton)
        mainStack.addArrangedSubview(copyButton)
    }

    private func setupSubBar() {
        configureHUDStyle(subBar, cornerRadius: 8)

        subStack.orientation = .horizontal
        subStack.alignment = .centerY
        subStack.spacing = 4
        subStack.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        subStack.translatesAutoresizingMaskIntoConstraints = false
        subBar.addSubview(subStack)

        NSLayoutConstraint.activate([
            subStack.leadingAnchor.constraint(equalTo: subBar.leadingAnchor),
            subStack.trailingAnchor.constraint(equalTo: subBar.trailingAnchor),
            subStack.topAnchor.constraint(equalTo: subBar.topAnchor),
            subStack.bottomAnchor.constraint(equalTo: subBar.bottomAnchor),
        ])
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
    }

    private func rebuildSubBar() {
        if let hoveredButton, hoveredButton.isDescendant(of: subBar) {
            self.hoveredButton = nil
            tooltipContainer.alphaValue = 0
        }
        for view in subStack.arrangedSubviews {
            subStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        guard let tool = activeTool else { return }

        // 1. Size dots (4 tiers; also adjustable via scroll wheel)
        let dotDiameters: [CGFloat] = [4.5, 7.5, 10.5, 13.5]
        let sizeLabels = ["细 / 小", "中", "粗 / 大", "特粗 / 特大"]
        for (idx, diameter) in dotDiameters.enumerated() {
            let dotBtn = SizeDotButton(
                dotDiameter: diameter,
                isSelected: settings.sizeIndex == idx,
                hintText: "\(sizeLabels[idx])（滚轮可调大小）",
                onHoverChange: { [weak self] hovered, view in
                    self?.handleHover(hovered: hovered, button: view, hint: "\(sizeLabels[idx])（滚轮可调大小）")
                },
                onClick: { [weak self] in
                    guard let self else { return }
                    self.settings.sizeIndex = idx
                    AppPreferences.shared.saveToolSettings(self.settings)
                    self.rebuildSubBar()
                    self.onSettingsChanged?(self.settings)
                }
            )
            subStack.addArrangedSubview(dotBtn)
        }

        // 2. Context-specific style toggles
        switch tool {
        case .rectangle, .ellipse:
            subStack.addArrangedSubview(makeDivider(height: 14))
            let strokeSymbol = tool == .rectangle ? "square" : "circle"
            let fillSymbol = tool == .rectangle ? "square.fill" : "circle.fill"
            subStack.addArrangedSubview(makeSubToggleButton(
                symbolName: strokeSymbol,
                hint: "描边",
                isSelected: settings.shapeFillMode == .stroke,
                onClick: { [weak self] in
                    guard let self else { return }
                    self.settings.shapeFillMode = .stroke
                    AppPreferences.shared.saveToolSettings(self.settings)
                    self.rebuildSubBar()
                    self.onSettingsChanged?(self.settings)
                }
            ))
            subStack.addArrangedSubview(makeSubToggleButton(
                symbolName: fillSymbol,
                hint: "实心填充",
                isSelected: settings.shapeFillMode == .fill,
                onClick: { [weak self] in
                    guard let self else { return }
                    self.settings.shapeFillMode = .fill
                    AppPreferences.shared.saveToolSettings(self.settings)
                    self.rebuildSubBar()
                    self.onSettingsChanged?(self.settings)
                }
            ))

        case .arrow:
            subStack.addArrangedSubview(makeDivider(height: 14))
            subStack.addArrangedSubview(makeSubToggleButton(
                symbolName: "arrow.up.right",
                hint: "箭头",
                isSelected: settings.arrowStyle == .arrow,
                onClick: { [weak self] in
                    guard let self else { return }
                    self.settings.arrowStyle = .arrow
                    AppPreferences.shared.saveToolSettings(self.settings)
                    self.rebuildSubBar()
                    self.onSettingsChanged?(self.settings)
                }
            ))
            subStack.addArrangedSubview(makeSubToggleButton(
                symbolName: "line.diagonal",
                hint: "直线",
                isSelected: settings.arrowStyle == .line,
                onClick: { [weak self] in
                    guard let self else { return }
                    self.settings.arrowStyle = .line
                    AppPreferences.shared.saveToolSettings(self.settings)
                    self.rebuildSubBar()
                    self.onSettingsChanged?(self.settings)
                }
            ))

        case .mosaic:
            subStack.addArrangedSubview(makeDivider(height: 14))
            subStack.addArrangedSubview(makeSubToggleButton(
                symbolName: "square.grid.3x3.fill",
                hint: "像素马赛克",
                isSelected: settings.mosaicMode == .pixelate,
                onClick: { [weak self] in
                    guard let self else { return }
                    self.settings.mosaicMode = .pixelate
                    AppPreferences.shared.saveToolSettings(self.settings)
                    self.rebuildSubBar()
                    self.onSettingsChanged?(self.settings)
                }
            ))
            subStack.addArrangedSubview(makeSubToggleButton(
                symbolName: "drop.halffull",
                hint: "高斯模糊",
                isSelected: settings.mosaicMode == .blur,
                onClick: { [weak self] in
                    guard let self else { return }
                    self.settings.mosaicMode = .blur
                    AppPreferences.shared.saveToolSettings(self.settings)
                    self.rebuildSubBar()
                    self.onSettingsChanged?(self.settings)
                }
            ))
            subStack.addArrangedSubview(makeDivider(height: 14))
            subStack.addArrangedSubview(makeSubToggleButton(
                symbolName: "rectangle.dashed",
                hint: "矩形遮挡",
                isSelected: settings.mosaicShape == .rect,
                onClick: { [weak self] in
                    guard let self else { return }
                    self.settings.mosaicShape = .rect
                    AppPreferences.shared.saveToolSettings(self.settings)
                    self.rebuildSubBar()
                    self.onSettingsChanged?(self.settings)
                }
            ))
            subStack.addArrangedSubview(makeSubToggleButton(
                symbolName: "paintbrush.pointed.fill",
                hint: "画笔涂抹",
                isSelected: settings.mosaicShape == .brush,
                onClick: { [weak self] in
                    guard let self else { return }
                    self.settings.mosaicShape = .brush
                    AppPreferences.shared.saveToolSettings(self.settings)
                    self.rebuildSubBar()
                    self.onSettingsChanged?(self.settings)
                }
            ))

        case .text:
            subStack.addArrangedSubview(makeDivider(height: 14))
            subStack.addArrangedSubview(makeSubToggleButton(
                symbolName: "bold",
                hint: "粗体",
                isSelected: settings.textBold,
                onClick: { [weak self] in
                    guard let self else { return }
                    self.settings.textBold.toggle()
                    AppPreferences.shared.saveToolSettings(self.settings)
                    self.rebuildSubBar()
                    self.onSettingsChanged?(self.settings)
                }
            ))
            subStack.addArrangedSubview(makeSubToggleButton(
                symbolName: "rectangle.fill",
                hint: "文字底色标签",
                isSelected: settings.textHasBackground,
                onClick: { [weak self] in
                    guard let self else { return }
                    self.settings.textHasBackground.toggle()
                    AppPreferences.shared.saveToolSettings(self.settings)
                    self.rebuildSubBar()
                    self.onSettingsChanged?(self.settings)
                }
            ))

        case .pencil, .highlighter, .step:
            break
        }

        // 3. Color swatches
        if tool.usesColor {
            subStack.addArrangedSubview(makeDivider(height: 14))
            for (idx, paletteColor) in PaletteColor.snipastePalette.enumerated() {
                let swatch = ColorSwatchButton(
                    paletteColor: paletteColor,
                    isSelected: settings.colorIndex == idx,
                    onHoverChange: { [weak self] hovered, view in
                        self?.handleHover(hovered: hovered, button: view, hint: paletteColor.name)
                    },
                    onClick: { [weak self] in
                        guard let self else { return }
                        self.settings.colorIndex = idx
                        AppPreferences.shared.saveToolSettings(self.settings)
                        self.rebuildSubBar()
                        self.onSettingsChanged?(self.settings)
                    }
                )
                subStack.addArrangedSubview(swatch)
            }
        }
    }

    private func makeSubToggleButton(
        symbolName: String,
        hint: String,
        isSelected: Bool,
        onClick: @escaping () -> Void
    ) -> ScreenshotToolbarButton {
        let btn = ScreenshotToolbarButton(
            symbolName: symbolName,
            pointSize: 12,
            size: 24,
            hintText: hint,
            tintColor: NSColor.white.withAlphaComponent(0.75),
            hoverTintColor: .white,
            activeTintColor: NSColor(srgbRed: 0.25, green: 0.72, blue: 1.0, alpha: 1.0),
            onHoverChange: { [weak self] hovered, view in
                self?.handleHover(hovered: hovered, button: view, hint: hint)
            },
            onClick: onClick
        )
        btn.isSelectedState = isSelected
        return btn
    }

    private func configureHUDStyle(_ view: NSVisualEffectView, cornerRadius: CGFloat) {
        view.material = .hudWindow
        view.blendingMode = .withinWindow
        view.state = .active
        view.wantsLayer = true
        view.layer?.cornerRadius = cornerRadius
        view.layer?.masksToBounds = true
        view.layer?.borderWidth = 0.75
        view.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
    }

    private func makeDivider(height: CGFloat) -> NSView {
        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.heightAnchor.constraint(equalToConstant: height),
        ])
        return divider
    }

    private func handleHover(hovered: Bool, button: NSView, hint: String) {
        guard let hostView else { return }
        if hovered {
            hoveredButton = button
            tooltipLabel.stringValue = hint
            tooltipLabel.sizeToFit()

            let padX: CGFloat = 8
            let padY: CGFloat = 3
            let width = (tooltipLabel.frame.width + padX * 2).rounded()
            let height = (tooltipLabel.frame.height + padY * 2).rounded()

            let buttonFrameInHost = button.convert(button.bounds, to: hostView)
            let parentBarFrame = button.isDescendant(of: subBar) ? subBar.frame : mainBar.frame

            let safe = lastSafeFrame.isEmpty ? hostView.bounds.insetBy(dx: 6, dy: 6) : lastSafeFrame
            let x = min(
                max(buttonFrameInHost.midX - width / 2, safe.minX),
                max(safe.minX, safe.maxX - width)
            ).rounded()

            var y = (parentBarFrame.maxY + 6).rounded()
            if y + height > safe.maxY || (!subBar.isHidden && NSRect(x: x, y: y, width: width, height: height).intersects(subBar.frame)) {
                y = (parentBarFrame.minY - height - 6).rounded()
            }
            if y < safe.minY {
                y = (mainBar.frame.maxY + 6).rounded()
            }

            tooltipContainer.frame = NSRect(x: x, y: y, width: width, height: height)
            tooltipLabel.frame = NSRect(x: padX, y: padY, width: tooltipLabel.frame.width, height: tooltipLabel.frame.height)

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.08
                tooltipContainer.animator().alphaValue = 1
            }
        } else {
            guard hoveredButton === button else { return }
            hoveredButton = nil
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.11
                tooltipContainer.animator().alphaValue = 0
            }
        }
    }
}

@MainActor
private final class ScreenshotToolbarButton: NSView {
    private let onHoverChange: (Bool, NSView) -> Void
    private let onClick: () -> Void
    private let tintColor: NSColor
    private let hoverTintColor: NSColor
    private let activeTintColor: NSColor
    private let iconView = NSImageView()
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?

    var isSelectedState: Bool = false {
        didSet { refreshAppearance() }
    }

    var isEnabledState: Bool = true {
        didSet { refreshAppearance() }
    }

    init(
        symbolName: String,
        pointSize: CGFloat = 13,
        size: CGFloat = 30,
        hintText: String,
        tintColor: NSColor,
        hoverTintColor: NSColor,
        activeTintColor: NSColor,
        onHoverChange: @escaping (Bool, NSView) -> Void,
        onClick: @escaping () -> Void
    ) {
        self.tintColor = tintColor
        self.hoverTintColor = hoverTintColor
        self.activeTintColor = activeTintColor
        self.onHoverChange = onHoverChange
        self.onClick = onClick
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))

        wantsLayer = true
        layer?.cornerRadius = 6
        translatesAutoresizingMaskIntoConstraints = false

        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: hintText)?
            .withSymbolConfiguration(config)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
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

    private func refreshAppearance() {
        if !isEnabledState {
            layer?.backgroundColor = NSColor.clear.cgColor
            iconView.contentTintColor = tintColor.withAlphaComponent(0.28)
            return
        }
        if isSelectedState {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
            iconView.contentTintColor = activeTintColor
        } else if isHovered {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.13).cgColor
            iconView.contentTintColor = hoverTintColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            iconView.contentTintColor = tintColor
        }
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
        onHoverChange(true, self)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
        onHoverChange(false, self)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabledState else { return }
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.26).cgColor
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabledState else { return }
        let localPoint = convert(event.locationInWindow, from: nil)
        refreshAppearance()
        if bounds.contains(localPoint) {
            onClick()
        }
    }
}

@MainActor
private final class SizeDotButton: NSView {
    private let dotDiameter: CGFloat
    private let isSelected: Bool
    private let onHoverChange: (Bool, NSView) -> Void
    private let onClick: () -> Void
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?

    init(
        dotDiameter: CGFloat,
        isSelected: Bool,
        hintText: String,
        onHoverChange: @escaping (Bool, NSView) -> Void,
        onClick: @escaping () -> Void
    ) {
        self.dotDiameter = dotDiameter
        self.isSelected = isSelected
        self.onHoverChange = onHoverChange
        self.onClick = onClick
        super.init(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
        self.toolTip = hintText
        wantsLayer = true
        layer?.cornerRadius = 5
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 22),
            heightAnchor.constraint(equalToConstant: 22),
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
        isHovered = true
        needsDisplay = true
        onHoverChange(true, self)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
        onHoverChange(false, self)
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if bounds.contains(local) {
            onClick()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        if isSelected {
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.18).cgColor)
            ctx.addPath(CGPath(roundedRect: bounds, cornerWidth: 5, cornerHeight: 5, transform: nil))
            ctx.fillPath()
        } else if isHovered {
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.10).cgColor)
            ctx.addPath(CGPath(roundedRect: bounds, cornerWidth: 5, cornerHeight: 5, transform: nil))
            ctx.fillPath()
        }

        let dotRect = CGRect(
            x: (bounds.width - dotDiameter) / 2,
            y: (bounds.height - dotDiameter) / 2,
            width: dotDiameter,
            height: dotDiameter
        )
        let dotColor = isSelected
            ? NSColor(srgbRed: 0.25, green: 0.72, blue: 1.0, alpha: 1.0)
            : NSColor.white.withAlphaComponent(0.85)
        ctx.setFillColor(dotColor.cgColor)
        ctx.fillEllipse(in: dotRect)
    }
}

@MainActor
private final class ColorSwatchButton: NSView {
    private let paletteColor: PaletteColor
    private let isSelected: Bool
    private let onHoverChange: (Bool, NSView) -> Void
    private let onClick: () -> Void
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?

    init(
        paletteColor: PaletteColor,
        isSelected: Bool,
        onHoverChange: @escaping (Bool, NSView) -> Void,
        onClick: @escaping () -> Void
    ) {
        self.paletteColor = paletteColor
        self.isSelected = isSelected
        self.onHoverChange = onHoverChange
        self.onClick = onClick
        super.init(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 20),
            heightAnchor.constraint(equalToConstant: 20),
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
        isHovered = true
        needsDisplay = true
        onHoverChange(true, self)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
        onHoverChange(false, self)
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if bounds.contains(local) {
            onClick()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        if isSelected {
            let ringRect = bounds.insetBy(dx: 1.5, dy: 1.5)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: ringRect)
        } else if isHovered {
            let ringRect = bounds.insetBy(dx: 1.5, dy: 1.5)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.45).cgColor)
            ctx.setLineWidth(1.0)
            ctx.strokeEllipse(in: ringRect)
        }

        let inset: CGFloat = isSelected ? 4.0 : 3.5
        let circleRect = bounds.insetBy(dx: inset, dy: inset)
        ctx.setFillColor(paletteColor.cgColor)
        ctx.fillEllipse(in: circleRect)

        // Subtle border for dark/light colors so black and white swatches always pop cleanly
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.28).cgColor)
        ctx.setLineWidth(0.75)
        ctx.strokeEllipse(in: circleRect)
    }
}
