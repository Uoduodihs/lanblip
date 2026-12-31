import AppKit
import AVFoundation

@MainActor
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    var onOpenShortcutsSettings: (() -> Void)?
    var onApplyOptionPreset: (() -> Void)?

    private var shortcutValueLabels: [HotKeyAction: NSTextField] = [:]
    private var screenStatusLabel: NSTextField?
    private var cameraStatusLabel: NSTextField?
    private var loginCheckbox: NSButton?

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 470, height: 500),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "欢迎使用 Lanblip"
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true

        super.init(window: window)
        window.delegate = self

        let content = buildContentView()
        window.contentView = content
        content.layoutSubtreeIfNeeded()
        let size = NSSize(width: 470, height: max(content.fittingSize.height, 460))
        window.setContentSize(size)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show() {
        refreshState()
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }

    func refreshState() {
        for action in HotKeyAction.allCases {
            shortcutValueLabels[action]?.stringValue = AppPreferences.shared.displayShortcut(for: action)
        }
        let screenOK = ScreenCaptureEngine.hasPermission()
        screenStatusLabel?.stringValue = screenOK ? "已授权 ✓" : "未授权"
        screenStatusLabel?.textColor = screenOK ? .systemGreen : .systemOrange

        let camStatus = AVCaptureDevice.authorizationStatus(for: .video)
        switch camStatus {
        case .authorized:
            cameraStatusLabel?.stringValue = "已授权 ✓"
            cameraStatusLabel?.textColor = .systemGreen
        case .notDetermined:
            cameraStatusLabel?.stringValue = "使用时申请"
            cameraStatusLabel?.textColor = .secondaryLabelColor
        default:
            cameraStatusLabel?.stringValue = "未授权"
            cameraStatusLabel?.textColor = .systemOrange
        }

        loginCheckbox?.state = LaunchAtLoginController.isEnabled ? .on : .off
    }

    func windowWillClose(_ notification: Notification) {
        AppPreferences.shared.hasCompletedOnboarding = true
    }

    private func buildContentView() -> NSView {
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 14
        root.edgeInsets = NSEdgeInsets(top: 18, left: 24, bottom: 20, right: 24)
        root.translatesAutoresizingMaskIntoConstraints = false

        // Header with app icon
        let iconView = NSImageView()
        iconView.image = NSApp.applicationIconImage
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 56),
            iconView.heightAnchor.constraint(equalToConstant: 56),
        ])

        let titleLabel = NSTextField(labelWithString: "欢迎使用 Lanblip \(AppPreferences.shortVersionString)")
        titleLabel.font = NSFont.systemFont(ofSize: 18, weight: .semibold)

        let subtitleLabel = NSTextField(wrappingLabelWithString: "Lanblip 常驻在屏幕顶部菜单栏（兰花图标），随时待命截屏、贴图、相机快拍与录屏。")
        subtitleLabel.font = NSFont.systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor

        let titleCol = NSStackView(views: [titleLabel, subtitleLabel])
        titleCol.orientation = .vertical
        titleCol.alignment = .leading
        titleCol.spacing = 4

        let headerRow = NSStackView(views: [iconView, titleCol])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 14
        root.addArrangedSubview(headerRow)

        // Shortcuts card
        var shortcutRows: [NSView] = []
        for action in HotKeyAction.allCases {
            let name = NSTextField(labelWithString: action.title)
            name.font = NSFont.systemFont(ofSize: 12.5)

            let badge = NSTextField(labelWithString: AppPreferences.shared.displayShortcut(for: action))
            badge.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
            badge.textColor = .labelColor
            badge.alignment = .right
            shortcutValueLabels[action] = badge

            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

            let row = NSStackView(views: [name, spacer, badge])
            row.orientation = .horizontal
            row.alignment = .centerY
            shortcutRows.append(row)
        }

        let macbookTip = NSTextField(wrappingLabelWithString: "MacBook 用户如果未开启「标准功能键」，可一键改用 ⌥1 – ⌥4，或随时在设置中自定义。")
        macbookTip.font = NSFont.systemFont(ofSize: 11)
        macbookTip.textColor = .secondaryLabelColor

        let useOptBtn = NSButton(title: "改用 ⌥1 – ⌥4", target: self, action: #selector(handleUseOptionPreset))
        useOptBtn.controlSize = .small
        let customBtn = NSButton(title: "自定义快捷键…", target: self, action: #selector(handleCustomizeShortcuts))
        customBtn.controlSize = .small

        let shortcutBtnSpacer = NSView()
        shortcutBtnSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let shortcutBtnRow = NSStackView(views: [useOptBtn, customBtn, shortcutBtnSpacer])
        shortcutBtnRow.orientation = .horizontal
        shortcutBtnRow.spacing = 8

        shortcutRows.append(macbookTip)
        shortcutRows.append(shortcutBtnRow)
        root.addArrangedSubview(makeCard(title: "核心快捷键", views: shortcutRows))

        // Permissions card
        let screenTitle = NSTextField(labelWithString: "屏幕录制权限（截屏与录屏必需）")
        screenTitle.font = NSFont.systemFont(ofSize: 12.5)
        let sStatus = NSTextField(labelWithString: "")
        sStatus.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        screenStatusLabel = sStatus
        let sBtn = NSButton(title: "授权", target: self, action: #selector(handleGrantScreenPermission))
        sBtn.controlSize = .small
        let sSpacer = NSView()
        sSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let screenRow = NSStackView(views: [screenTitle, sSpacer, sStatus, sBtn])
        screenRow.orientation = .horizontal
        screenRow.alignment = .centerY
        screenRow.spacing = 8

        let camTitle = NSTextField(labelWithString: "摄像头权限（相机快拍与画中画）")
        camTitle.font = NSFont.systemFont(ofSize: 12.5)
        let cStatus = NSTextField(labelWithString: "")
        cStatus.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        cameraStatusLabel = cStatus
        let cBtn = NSButton(title: "授权", target: self, action: #selector(handleGrantCameraPermission))
        cBtn.controlSize = .small
        let cSpacer = NSView()
        cSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let camRow = NSStackView(views: [camTitle, cSpacer, cStatus, cBtn])
        camRow.orientation = .horizontal
        camRow.alignment = .centerY
        camRow.spacing = 8

        root.addArrangedSubview(makeCard(title: "权限准备", views: [screenRow, camRow]))

        // Footer: Launch at login + Start button
        let loginCheck = NSButton(
            checkboxWithTitle: "登录 macOS 时自动启动",
            target: self,
            action: #selector(handleToggleLogin(_:))
        )
        loginCheckbox = loginCheck

        let doneBtn = NSButton(title: "开始使用", target: self, action: #selector(handleDone))
        doneBtn.bezelStyle = .rounded
        doneBtn.keyEquivalent = "\r"
        doneBtn.controlSize = .large

        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [loginCheck, footerSpacer, doneBtn])
        footer.orientation = .horizontal
        footer.alignment = .centerY

        root.addArrangedSubview(footer)

        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 470),
            headerRow.widthAnchor.constraint(equalToConstant: 422),
            footer.widthAnchor.constraint(equalToConstant: 422),
        ])

        return root
    }

    private func makeCard(title: String, views: [NSView]) -> NSView {
        let wrapper = NSStackView()
        wrapper.orientation = .vertical
        wrapper.alignment = .leading
        wrapper.spacing = 5

        let header = NSTextField(labelWithString: title)
        header.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        header.textColor = .secondaryLabelColor
        wrapper.addArrangedSubview(header)

        let box = NSBox()
        box.boxType = .custom
        box.cornerRadius = 10
        box.borderWidth = 0.75
        box.borderColor = NSColor.separatorColor.withAlphaComponent(0.6)
        box.fillColor = NSColor.controlBackgroundColor.withAlphaComponent(0.55)
        box.contentViewMargins = NSSize(width: 14, height: 11)
        box.translatesAutoresizingMaskIntoConstraints = false

        let inner = NSStackView(views: views)
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = 8
        inner.translatesAutoresizingMaskIntoConstraints = false
        box.contentView?.addSubview(inner)

        if let content = box.contentView {
            NSLayoutConstraint.activate([
                inner.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                inner.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                inner.topAnchor.constraint(equalTo: content.topAnchor),
                inner.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            ])
        }

        wrapper.addArrangedSubview(box)
        NSLayoutConstraint.activate([
            wrapper.widthAnchor.constraint(equalToConstant: 422),
            box.widthAnchor.constraint(equalToConstant: 422),
        ])
        for v in views where v is NSStackView {
            v.widthAnchor.constraint(equalTo: inner.widthAnchor).isActive = true
        }
        return wrapper
    }

    @objc private func handleUseOptionPreset() {
        onApplyOptionPreset?()
        refreshState()
    }

    @objc private func handleCustomizeShortcuts() {
        AppPreferences.shared.hasCompletedOnboarding = true
        window?.close()
        onOpenShortcutsSettings?()
    }

    @objc private func handleGrantScreenPermission() {
        if !ScreenCaptureEngine.hasPermission() {
            _ = ScreenCaptureEngine.requestPermission()
        }
        ScreenCaptureEngine.openScreenRecordingSettings()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            self?.refreshState()
        }
    }

    @objc private func handleGrantCameraPermission() {
        Task { @MainActor [weak self] in
            let granted = await CameraManager.requestPermission()
            if !granted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                NSWorkspace.shared.open(url)
            }
            self?.refreshState()
        }
    }

    @objc private func handleToggleLogin(_ sender: NSButton) {
        do {
            try LaunchAtLoginController.setEnabled(sender.state == .on)
        } catch {
            sender.state = LaunchAtLoginController.isEnabled ? .on : .off
        }
    }

    @objc private func handleDone() {
        AppPreferences.shared.hasCompletedOnboarding = true
        window?.close()
    }
}
