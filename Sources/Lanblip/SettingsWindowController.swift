import AppKit
import AVFoundation
import Carbon
import UniformTypeIdentifiers

enum SettingsTab: String, CaseIterable {
    case general
    case shortcuts
    case capture
    case recording

    var title: String {
        switch self {
        case .general: return "通用"
        case .shortcuts: return "快捷键"
        case .capture: return "截屏与贴图"
        case .recording: return "相机与录屏"
        }
    }

    var symbolName: String {
        switch self {
        case .general: return "gearshape"
        case .shortcuts: return "command"
        case .capture: return "crop"
        case .recording: return "video"
        }
    }

    var toolbarIdentifier: NSToolbarItem.Identifier {
        NSToolbarItem.Identifier("com.lanblip.settings.\(rawValue)")
    }
}

@MainActor
final class SettingsWindowController: NSWindowController, NSToolbarDelegate, NSWindowDelegate {
    var onHotKeysChanged: (() -> Void)?
    var onSuspendHotKeys: ((Bool) -> Void)?
    var onCameraPreferenceChanged: ((CameraPreference?) -> Void)?
    var onOpenOnboarding: (() -> Void)?
    var failedHotKeyIDsProvider: (() -> Set<UInt32>)?

    private var activeTab: SettingsTab = .general
    private let contentHost = NSView()
    private weak var activeRecorder: ShortcutRecorderButton?

    // Retained references for live refresh
    private var launchAtLoginCheckbox: NSButton?
    private var launchAtLoginNoteLabel: NSTextField?
    private var saveDirectoryLabel: NSTextField?

    private var screenPermDot: NSView?
    private var screenPermStatusLabel: NSTextField?
    private var cameraPermDot: NSView?
    private var cameraPermStatusLabel: NSTextField?
    private var micPermDot: NSView?
    private var micPermStatusLabel: NSTextField?

    private var recorderButtons: [HotKeyAction: ShortcutRecorderButton] = [:]
    private var conflictLabels: [HotKeyAction: NSTextField] = [:]

    private var cameraPopup: NSPopUpButton?
    private var cameraDevices: [CameraDeviceInfo] = []
    private var micPopup: NSPopUpButton?
    private var micDevices: [AVCaptureDevice] = []

    private var ffmpegStatusDot: NSView?
    private var ffmpegStatusLabel: NSTextField?
    private var ffmpegDetailLabel: NSTextField?
    private var ffmpegEnginePopup: NSPopUpButton?
    private var copyBrewButton: NSButton?

    private static let windowWidth: CGFloat = 540

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: Self.windowWidth, height: 420),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Lanblip 设置"
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed

        super.init(window: window)
        window.delegate = self

        let toolbar = NSToolbar(identifier: "com.lanblip.settings.toolbar")
        toolbar.delegate = self
        toolbar.allowsUserCustomization = false
        toolbar.displayMode = .iconAndLabel
        toolbar.selectedItemIdentifier = SettingsTab.general.toolbarIdentifier
        window.toolbar = toolbar

        contentHost.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = contentHost

        selectTab(.general, animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(tab: SettingsTab? = nil) {
        if let tab {
            selectTab(tab, animated: false)
            window?.toolbar?.selectedItemIdentifier = tab.toolbarIdentifier
        } else {
            refreshCurrentTab()
        }
        NSApp.activate(ignoringOtherApps: true)
        if window?.isVisible != true {
            window?.center()
        }
        window?.makeKeyAndOrderFront(nil)
    }

    func refreshConflictBadges() {
        let failed = failedHotKeyIDsProvider?() ?? []
        for action in HotKeyAction.allCases {
            guard let label = conflictLabels[action] else { continue }
            let hasConflict = AppPreferences.shared.hotKey(for: action) != nil && failed.contains(action.id)
            label.isHidden = !hasConflict
        }
    }

    func windowWillClose(_ notification: Notification) {
        stopAnyRecording()
    }

    func windowDidResignKey(_ notification: Notification) {
        stopAnyRecording()
    }

    private func stopAnyRecording() {
        if let activeRecorder {
            activeRecorder.cancelRecording()
            self.activeRecorder = nil
            onSuspendHotKeys?(false)
        }
    }

    // MARK: - NSToolbarDelegate

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        SettingsTab.allCases.map(\.toolbarIdentifier)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        SettingsTab.allCases.map(\.toolbarIdentifier)
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        SettingsTab.allCases.map(\.toolbarIdentifier)
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let tab = SettingsTab.allCases.first(where: { $0.toolbarIdentifier == itemIdentifier }) else {
            return nil
        }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = tab.title
        item.image = NSImage(systemSymbolName: tab.symbolName, accessibilityDescription: tab.title)
        item.target = self
        item.action = #selector(handleToolbarItemClick(_:))
        return item
    }

    @objc private func handleToolbarItemClick(_ sender: NSToolbarItem) {
        guard let tab = SettingsTab.allCases.first(where: { $0.toolbarIdentifier == sender.itemIdentifier }) else {
            return
        }
        selectTab(tab, animated: true)
    }

    private func selectTab(_ tab: SettingsTab, animated: Bool) {
        stopAnyRecording()
        activeTab = tab
        window?.title = "Lanblip — \(tab.title)"

        for subview in contentHost.subviews {
            subview.removeFromSuperview()
        }

        let pane: NSView
        switch tab {
        case .general: pane = buildGeneralPane()
        case .shortcuts: pane = buildShortcutsPane()
        case .capture: pane = buildCapturePane()
        case .recording: pane = buildRecordingPane()
        }

        pane.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(pane)
        NSLayoutConstraint.activate([
            pane.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            pane.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            pane.topAnchor.constraint(equalTo: contentHost.topAnchor),
            pane.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
            pane.widthAnchor.constraint(equalToConstant: Self.windowWidth),
        ])

        pane.layoutSubtreeIfNeeded()
        let targetContentSize = NSSize(
            width: Self.windowWidth,
            height: max(pane.fittingSize.height, 260)
        )

        if let window {
            let currentFrame = window.frame
            let nextFrameRect = window.frameRect(forContentRect: NSRect(origin: .zero, size: targetContentSize))
            let newOriginY = currentFrame.maxY - nextFrameRect.height
            let targetFrame = NSRect(
                x: currentFrame.origin.x,
                y: newOriginY,
                width: nextFrameRect.width,
                height: nextFrameRect.height
            )
            window.setFrame(targetFrame, display: true, animate: animated)
        }

        refreshCurrentTab()
    }

    private func refreshCurrentTab() {
        switch activeTab {
        case .general:
            refreshLaunchAtLoginUI()
            refreshSaveDirectoryUI()
            refreshPermissionsUI()
        case .shortcuts:
            refreshShortcutButtons()
            refreshConflictBadges()
        case .capture:
            break
        case .recording:
            refreshCameraPopup()
            refreshMicPopup()
            refreshFfmpegUI()
        }
    }

    // MARK: - Tab 1: General

    private func buildGeneralPane() -> NSView {
        let root = makePaneStack()

        // Launch at login
        let loginCheck = NSButton(
            checkboxWithTitle: "登录 macOS 时自动启动 Lanblip",
            target: self,
            action: #selector(handleToggleLaunchAtLogin(_:))
        )
        launchAtLoginCheckbox = loginCheck

        let loginNote = makeSecondaryLabel("")
        launchAtLoginNoteLabel = loginNote

        root.addArrangedSubview(makeSectionCard(title: "启动与行为", views: [
            loginCheck,
            loginNote,
        ]))

        // Default save directory
        let dirLabel = NSTextField(labelWithString: "")
        dirLabel.font = NSFont.systemFont(ofSize: 12)
        dirLabel.lineBreakMode = .byTruncatingMiddle
        dirLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        saveDirectoryLabel = dirLabel

        let chooseDirBtn = NSButton(title: "选择目录…", target: self, action: #selector(handleChooseSaveDirectory))
        chooseDirBtn.controlSize = .small

        let resetDirBtn = NSButton(title: "恢复桌面", target: self, action: #selector(handleResetSaveDirectory))
        resetDirBtn.controlSize = .small

        let dirRow = makeHorizontalRow([dirLabel, makeSpacer(), chooseDirBtn, resetDirBtn], spacing: 8)
        let dirHint = makeSecondaryLabel("截屏保存（⌘S）与录屏另存为时默认定位到此目录。")

        root.addArrangedSubview(makeSectionCard(title: "默认保存位置", views: [
            dirRow,
            dirHint,
        ]))

        // Permissions overview
        let (screenRow, sDot, sLabel) = makePermissionRow(
            title: "屏幕录制",
            detail: "用于区域截屏、窗口识别与录屏",
            action: #selector(handleOpenScreenSettings)
        )
        screenPermDot = sDot
        screenPermStatusLabel = sLabel

        let (camRow, cDot, cLabel) = makePermissionRow(
            title: "摄像头",
            detail: "用于相机快拍预览与录屏画中画",
            action: #selector(handleOpenCameraSettings)
        )
        cameraPermDot = cDot
        cameraPermStatusLabel = cLabel

        let (micRow, mDot, mLabel) = makePermissionRow(
            title: "麦克风",
            detail: "用于录屏时同步录制人声解说（可选）",
            action: #selector(handleOpenMicSettings)
        )
        micPermDot = mDot
        micPermStatusLabel = mLabel

        let refreshPermBtn = NSButton(title: "刷新权限状态", target: self, action: #selector(handleRefreshPermissions))
        refreshPermBtn.controlSize = .small

        let permFooter = makeHorizontalRow([
            makeSecondaryLabel("修改系统权限后，若仍提示未授权可重启 Lanblip。"),
            makeSpacer(),
            refreshPermBtn,
        ], spacing: 8)

        root.addArrangedSubview(makeSectionCard(title: "系统权限", views: [
            screenRow,
            makeSeparator(),
            camRow,
            makeSeparator(),
            micRow,
            permFooter,
        ]))

        // Version & Onboarding link
        let versionLabel = makeSecondaryLabel("Lanblip 版本 \(AppPreferences.appVersionString)")
        let onboardingBtn = NSButton(title: "打开新手引导", target: self, action: #selector(handleReopenOnboarding))
        onboardingBtn.controlSize = .small
        let footerRow = makeHorizontalRow([versionLabel, makeSpacer(), onboardingBtn], spacing: 8)
        root.addArrangedSubview(footerRow)

        return root
    }

    private func makePermissionRow(title: String, detail: String, action: Selector) -> (NSView, NSView, NSTextField) {
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4.5
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 9),
            dot.heightAnchor.constraint(equalToConstant: 9),
        ])

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)

        let detailLabel = makeSecondaryLabel(detail)

        let textCol = NSStackView(views: [titleLabel, detailLabel])
        textCol.orientation = .vertical
        textCol.alignment = .leading
        textCol.spacing = 1

        let statusLabel = NSTextField(labelWithString: "")
        statusLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        statusLabel.alignment = .right

        let openBtn = NSButton(title: "系统设置", target: self, action: action)
        openBtn.controlSize = .small

        let row = makeHorizontalRow([dot, textCol, makeSpacer(), statusLabel, openBtn], spacing: 8)
        return (row, dot, statusLabel)
    }

    private func refreshLaunchAtLoginUI() {
        launchAtLoginCheckbox?.state = LaunchAtLoginController.isEnabled ? .on : .off
        launchAtLoginNoteLabel?.stringValue = "当前状态：\(LaunchAtLoginController.statusDescription)"
    }

    private func refreshSaveDirectoryUI() {
        let url = AppPreferences.shared.resolvedSaveDirectoryURL
        let displayPath = (url.path as NSString).abbreviatingWithTildeInPath
        saveDirectoryLabel?.stringValue = displayPath
    }

    private func refreshPermissionsUI() {
        let screenOK = ScreenCaptureEngine.hasPermission()
        applyPermissionBadge(
            dot: screenPermDot,
            label: screenPermStatusLabel,
            state: screenOK ? .granted : .missing,
            text: screenOK ? "已授权" : "未授权"
        )

        let camStatus = AVCaptureDevice.authorizationStatus(for: .video)
        switch camStatus {
        case .authorized:
            applyPermissionBadge(dot: cameraPermDot, label: cameraPermStatusLabel, state: .granted, text: "已授权")
        case .notDetermined:
            applyPermissionBadge(dot: cameraPermDot, label: cameraPermStatusLabel, state: .pending, text: "首次使用时申请")
        default:
            applyPermissionBadge(dot: cameraPermDot, label: cameraPermStatusLabel, state: .missing, text: "未授权")
        }

        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        switch micStatus {
        case .authorized:
            applyPermissionBadge(dot: micPermDot, label: micPermStatusLabel, state: .granted, text: "已授权")
        case .notDetermined:
            applyPermissionBadge(dot: micPermDot, label: micPermStatusLabel, state: .pending, text: "按需申请")
        default:
            applyPermissionBadge(dot: micPermDot, label: micPermStatusLabel, state: .missing, text: "未授权")
        }
    }

    private enum PermVisualState { case granted, pending, missing }

    private func applyPermissionBadge(dot: NSView?, label: NSTextField?, state: PermVisualState, text: String) {
        let color: NSColor
        switch state {
        case .granted: color = .systemGreen
        case .pending: color = .systemOrange
        case .missing: color = .systemRed
        }
        dot?.layer?.backgroundColor = color.cgColor
        label?.stringValue = text
        label?.textColor = color
    }

    @objc private func handleToggleLaunchAtLogin(_ sender: NSButton) {
        let desired = (sender.state == .on)
        do {
            try LaunchAtLoginController.setEnabled(desired)
        } catch {
            sender.state = LaunchAtLoginController.isEnabled ? .on : .off
            let alert = NSAlert()
            alert.messageText = "无法更改开机自启动"
            alert.informativeText = "请确认已将 Lanblip.app 放入「应用程序」文件夹后重试。\n\n详细原因：\(error.localizedDescription)"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "好")
            if let window {
                alert.beginSheetModal(for: window)
            } else {
                alert.runModal()
            }
        }
        refreshLaunchAtLoginUI()
    }

    @objc private func handleChooseSaveDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = AppPreferences.shared.resolvedSaveDirectoryURL
        panel.prompt = "设为默认目录"

        if panel.runModal() == .OK, let url = panel.url {
            AppPreferences.shared.defaultSaveDirectoryPath = url.path
            refreshSaveDirectoryUI()
        }
    }

    @objc private func handleResetSaveDirectory() {
        AppPreferences.shared.defaultSaveDirectoryPath = nil
        refreshSaveDirectoryUI()
    }

    @objc private func handleOpenScreenSettings() {
        ScreenCaptureEngine.openScreenRecordingSettings()
    }

    @objc private func handleOpenCameraSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func handleOpenMicSettings() {
        ScreenRecordingEngine.openMicrophoneSettings()
    }

    @objc private func handleRefreshPermissions() {
        refreshPermissionsUI()
    }

    @objc private func handleReopenOnboarding() {
        onOpenOnboarding?()
    }

    // MARK: - Tab 2: Shortcuts

    private func buildShortcutsPane() -> NSView {
        let root = makePaneStack()
        recorderButtons.removeAll()
        conflictLabels.removeAll()

        var rows: [NSView] = []
        for (idx, action) in HotKeyAction.allCases.enumerated() {
            let titleLabel = NSTextField(labelWithString: action.title)
            titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .regular)

            let conflictLabel = NSTextField(labelWithString: "快捷键冲突")
            conflictLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
            conflictLabel.textColor = .systemRed
            conflictLabel.isHidden = true
            conflictLabels[action] = conflictLabel

            let recorder = ShortcutRecorderButton(combo: AppPreferences.shared.hotKey(for: action))
            recorder.onBeginRecording = { [weak self, weak recorder] in
                guard let self, let recorder else { return }
                if let prev = self.activeRecorder, prev !== recorder {
                    prev.cancelRecording()
                }
                self.activeRecorder = recorder
                self.onSuspendHotKeys?(true)
            }
            recorder.onEndRecording = { [weak self, weak recorder] in
                guard let self else { return }
                if self.activeRecorder === recorder {
                    self.activeRecorder = nil
                    self.onSuspendHotKeys?(false)
                }
            }
            recorder.onComboCaptured = { [weak self] newCombo in
                guard let self else { return }
                AppPreferences.shared.setHotKey(newCombo, for: action)
                self.onHotKeysChanged?()
                self.refreshShortcutButtons()
                self.refreshConflictBadges()
            }
            recorderButtons[action] = recorder

            let row = makeHorizontalRow([titleLabel, makeSpacer(), conflictLabel, recorder], spacing: 10)
            rows.append(row)
            if idx < HotKeyAction.allCases.count - 1 {
                rows.append(makeSeparator())
            }
        }

        root.addArrangedSubview(makeSectionCard(title: "全局快捷键", views: rows))

        // Quick preset buttons
        var presetButtons: [NSView] = [makeSecondaryLabel("快捷预设：")]
        for (idx, preset) in HotKeyPreset.allCases.enumerated() {
            let btn = NSButton(title: preset.title, target: self, action: #selector(handleApplyPreset(_:)))
            btn.controlSize = .small
            btn.tag = idx
            presetButtons.append(btn)
        }
        presetButtons.append(makeSpacer())

        let presetRow = makeHorizontalRow(presetButtons, spacing: 6)
        let tipLabel = makeSecondaryLabel("点击右侧按钮后直接按下新组合键即可修改，按 ⌫ 清除，按 Esc 取消。\nMacBook 若未开启「将 F1、F2 等键用作标准功能键」，建议使用 ⌥1 – ⌥4 预设。")
        tipLabel.maximumNumberOfLines = 3

        root.addArrangedSubview(makeSectionCard(title: "一键预设与说明", views: [
            presetRow,
            tipLabel,
        ]))

        return root
    }

    private func refreshShortcutButtons() {
        for action in HotKeyAction.allCases {
            recorderButtons[action]?.combo = AppPreferences.shared.hotKey(for: action)
        }
    }

    @objc private func handleApplyPreset(_ sender: NSButton) {
        stopAnyRecording()
        let presets = HotKeyPreset.allCases
        guard sender.tag >= 0 && sender.tag < presets.count else { return }
        AppPreferences.shared.applyHotKeyPreset(presets[sender.tag])
        onHotKeysChanged?()
        refreshShortcutButtons()
        refreshConflictBadges()
    }

    // MARK: - Tab 3: Capture & Pin

    private func buildCapturePane() -> NSView {
        let root = makePaneStack()
        let prefs = AppPreferences.shared

        let hudCheck = NSButton(
            checkboxWithTitle: "截图或拍照复制到剪贴板后，显示轻量提示浮窗",
            target: self,
            action: #selector(handleToggleShowHUD(_:))
        )
        hudCheck.state = prefs.showHUDOnCopy ? .on : .off

        let soundCheck = NSButton(
            checkboxWithTitle: "截图复制到剪贴板时播放轻提示音",
            target: self,
            action: #selector(handleToggleCopySound(_:))
        )
        soundCheck.state = prefs.playSoundOnCopy ? .on : .off

        root.addArrangedSubview(makeSectionCard(title: "复制反馈", views: [
            hudCheck,
            soundCheck,
        ]))

        let cursorCheck = NSButton(
            checkboxWithTitle: "区域截屏时包含鼠标指针",
            target: self,
            action: #selector(handleToggleIncludeCursor(_:))
        )
        cursorCheck.state = prefs.includeCursorInScreenshot ? .on : .off

        let rememberStyleCheck = NSButton(
            checkboxWithTitle: "记住上次使用的标注颜色、粗细与工具选项",
            target: self,
            action: #selector(handleToggleRememberAnnotation(_:))
        )
        rememberStyleCheck.state = prefs.rememberAnnotationStyle ? .on : .off

        let pinTip = makeSecondaryLabel("贴图操作提示：滚轮缩放 · ⌘+滚轮调节透明度 · 双击贴图复制并关闭 · Esc 关闭。")
        pinTip.maximumNumberOfLines = 2

        root.addArrangedSubview(makeSectionCard(title: "截屏与标注", views: [
            cursorCheck,
            rememberStyleCheck,
            makeSeparator(),
            pinTip,
        ]))

        return root
    }

    @objc private func handleToggleShowHUD(_ sender: NSButton) {
        AppPreferences.shared.showHUDOnCopy = (sender.state == .on)
    }

    @objc private func handleToggleCopySound(_ sender: NSButton) {
        AppPreferences.shared.playSoundOnCopy = (sender.state == .on)
    }

    @objc private func handleToggleIncludeCursor(_ sender: NSButton) {
        AppPreferences.shared.includeCursorInScreenshot = (sender.state == .on)
    }

    @objc private func handleToggleRememberAnnotation(_ sender: NSButton) {
        AppPreferences.shared.rememberAnnotationStyle = (sender.state == .on)
    }

    // MARK: - Tab 4: Camera & Recording (+ Optional FFmpeg)

    private func buildRecordingPane() -> NSView {
        let root = makePaneStack()
        let prefs = AppPreferences.shared

        // Camera & Mic section
        let camLabel = NSTextField(labelWithString: "默认摄像头")
        camLabel.font = NSFont.systemFont(ofSize: 12.5)
        let camPop = NSPopUpButton(frame: .zero, pullsDown: false)
        camPop.target = self
        camPop.action = #selector(handleCameraPopupChanged(_:))
        camPop.translatesAutoresizingMaskIntoConstraints = false
        camPop.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
        cameraPopup = camPop

        let mirrorCheck = NSButton(
            checkboxWithTitle: "相机快拍预览默认水平镜像",
            target: self,
            action: #selector(handleToggleMirrorCamera(_:))
        )
        mirrorCheck.state = prefs.mirrorCameraPreview ? .on : .off
        let mirrorNote = makeSecondaryLabel("默认关闭，拍摄纸质笔记、白板或实物时文字不会左右颠倒。")

        let micLabel = NSTextField(labelWithString: "录屏麦克风")
        micLabel.font = NSFont.systemFont(ofSize: 12.5)
        let micPop = NSPopUpButton(frame: .zero, pullsDown: false)
        micPop.target = self
        micPop.action = #selector(handleMicPopupChanged(_:))
        micPop.translatesAutoresizingMaskIntoConstraints = false
        micPop.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
        micPopup = micPop

        root.addArrangedSubview(makeSectionCard(title: "摄像头与麦克风", views: [
            makeHorizontalRow([camLabel, makeSpacer(), camPop], spacing: 8),
            mirrorCheck,
            mirrorNote,
            makeSeparator(),
            makeHorizontalRow([micLabel, makeSpacer(), micPop], spacing: 8),
        ]))

        // GIF / FFmpeg section
        let statusDot = NSView()
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4.5
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 9),
            statusDot.heightAnchor.constraint(equalToConstant: 9),
        ])
        ffmpegStatusDot = statusDot

        let statusTitle = NSTextField(labelWithString: "")
        statusTitle.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        ffmpegStatusLabel = statusTitle

        let detailLabel = makeSecondaryLabel("")
        detailLabel.maximumNumberOfLines = 3
        ffmpegDetailLabel = detailLabel

        let engineLabel = NSTextField(labelWithString: "GIF 编码策略")
        engineLabel.font = NSFont.systemFont(ofSize: 12.5)
        let enginePop = NSPopUpButton(frame: .zero, pullsDown: false)
        enginePop.addItems(withTitles: [
            "自动（优先 ffmpeg 高画质，无则原生）",
            "仅使用纯 Swift 原生引擎",
        ])
        enginePop.target = self
        enginePop.action = #selector(handleFfmpegEnginePrefChanged(_:))
        ffmpegEnginePopup = enginePop

        let copyBrewBtn = NSButton(
            title: "复制 brew install ffmpeg",
            target: self,
            action: #selector(handleCopyBrewFfmpeg)
        )
        copyBrewBtn.controlSize = .small
        copyBrewButton = copyBrewBtn

        let browseBtn = NSButton(title: "指定路径…", target: self, action: #selector(handleBrowseFfmpeg))
        browseBtn.controlSize = .small

        let recheckBtn = NSButton(title: "重新检测", target: self, action: #selector(handleRecheckFfmpeg))
        recheckBtn.controlSize = .small

        let actionRow = makeHorizontalRow([copyBrewBtn, browseBtn, makeSpacer(), recheckBtn], spacing: 6)

        root.addArrangedSubview(makeSectionCard(title: "GIF 导出引擎（ffmpeg 可选增强）", views: [
            makeHorizontalRow([statusDot, statusTitle, makeSpacer()], spacing: 8),
            detailLabel,
            makeHorizontalRow([engineLabel, makeSpacer(), enginePop], spacing: 8),
            actionRow,
        ]))

        return root
    }

    private func refreshCameraPopup() {
        guard let cameraPopup else { return }
        cameraPopup.removeAllItems()
        cameraDevices = CameraManager.listDevices()

        cameraPopup.addItem(withTitle: "自动（优先外接 USB 摄像头）")
        for device in cameraDevices {
            let suffix = device.isSuspended ? "（休眠）" : ""
            cameraPopup.addItem(withTitle: "\(device.localizedName)\(device.transportKind.menuBadge)\(suffix)")
        }

        if let preferred = AppPreferences.shared.preferredCamera {
            if let idx = cameraDevices.firstIndex(where: { $0.uniqueID == preferred.uniqueID }) {
                cameraPopup.selectItem(at: idx + 1)
            } else if !preferred.modelID.isEmpty,
                      let idx = cameraDevices.firstIndex(where: {
                          $0.modelID == preferred.modelID && $0.localizedName == preferred.localizedName
                      })
            {
                cameraPopup.selectItem(at: idx + 1)
            } else {
                cameraPopup.selectItem(at: 0)
            }
        } else {
            cameraPopup.selectItem(at: 0)
        }
    }

    private func refreshMicPopup() {
        guard let micPopup else { return }
        micPopup.removeAllItems()
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        micDevices = discovery.devices
        micPopup.addItem(withTitle: "跟随系统默认麦克风")
        for mic in micDevices {
            micPopup.addItem(withTitle: mic.localizedName)
        }

        if let savedID = AppPreferences.shared.preferredMicrophoneID,
           let idx = micDevices.firstIndex(where: { $0.uniqueID == savedID })
        {
            micPopup.selectItem(at: idx + 1)
        } else {
            micPopup.selectItem(at: 0)
        }
    }

    private func refreshFfmpegUI() {
        let inspection = FfmpegLocator.inspect(customPath: AppPreferences.shared.customFfmpegPath)
        ffmpegEnginePopup?.selectItem(at: AppPreferences.shared.lastGifEnginePreference == .auto ? 0 : 1)

        if let url = inspection.executableURL {
            ffmpegStatusDot?.layer?.backgroundColor = NSColor.systemGreen.cgColor
            ffmpegStatusLabel?.stringValue = "已就绪：ffmpeg 高画质调色板（\(inspection.sourceLabel)）"
            ffmpegDetailLabel?.stringValue = "路径：\((url.path as NSString).abbreviatingWithTildeInPath)\n导出 GIF 时将自动使用 256 色动态调色板与 Bayer 抖动优化体积与画质。"
        } else {
            ffmpegStatusDot?.layer?.backgroundColor = NSColor.systemOrange.cgColor
            ffmpegStatusLabel?.stringValue = "未检测到 ffmpeg — 当前使用纯 Swift 原生引擎"
            ffmpegDetailLabel?.stringValue = "原生引擎零依赖且开箱即用。如需更高压缩率与更细腻的 GIF 色彩，可通过 Homebrew 安装 ffmpeg 后点击「重新检测」。"
        }
    }

    @objc private func handleCameraPopupChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        if idx <= 0 {
            AppPreferences.shared.preferredCamera = nil
            onCameraPreferenceChanged?(nil)
        } else if idx - 1 < cameraDevices.count {
            let dev = cameraDevices[idx - 1]
            let pref = CameraPreference(
                uniqueID: dev.uniqueID,
                modelID: dev.modelID,
                localizedName: dev.localizedName
            )
            AppPreferences.shared.preferredCamera = pref
            onCameraPreferenceChanged?(pref)
        }
    }

    @objc private func handleToggleMirrorCamera(_ sender: NSButton) {
        AppPreferences.shared.mirrorCameraPreview = (sender.state == .on)
    }

    @objc private func handleMicPopupChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        if idx <= 0 {
            AppPreferences.shared.preferredMicrophoneID = nil
        } else if idx - 1 < micDevices.count {
            AppPreferences.shared.preferredMicrophoneID = micDevices[idx - 1].uniqueID
        }
    }

    @objc private func handleFfmpegEnginePrefChanged(_ sender: NSPopUpButton) {
        AppPreferences.shared.lastGifEnginePreference = (sender.indexOfSelectedItem == 0) ? .auto : .nativeOnly
    }

    @objc private func handleCopyBrewFfmpeg() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString("brew install ffmpeg", forType: .string)
        copyBrewButton?.title = "已复制命令 ✓"
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self?.copyBrewButton?.title = "复制 brew install ffmpeg"
        }
    }

    @objc private func handleBrowseFfmpeg() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.message = "请选择本机的 ffmpeg 可执行文件（例如 /opt/homebrew/bin/ffmpeg）"
        panel.prompt = "选择"

        if panel.runModal() == .OK, let url = panel.url {
            if FileManager.default.isExecutableFile(atPath: url.path) {
                AppPreferences.shared.customFfmpegPath = url.path
                refreshFfmpegUI()
            } else {
                let alert = NSAlert()
                alert.messageText = "无效的 ffmpeg 文件"
                alert.informativeText = "所选文件不可执行，请选择有效的 ffmpeg 二进制文件。"
                alert.alertStyle = .warning
                alert.addButton(withTitle: "好")
                alert.runModal()
            }
        }
    }

    @objc private func handleRecheckFfmpeg() {
        refreshFfmpegUI()
    }

    // MARK: - Layout Helpers

    private func makePaneStack() -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 20, right: 20)
        return stack
    }

    private func makeSectionCard(title: String, views: [NSView]) -> NSView {
        let wrapper = NSStackView()
        wrapper.orientation = .vertical
        wrapper.alignment = .leading
        wrapper.spacing = 6
        wrapper.translatesAutoresizingMaskIntoConstraints = false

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
        box.contentViewMargins = NSSize(width: 14, height: 12)
        box.translatesAutoresizingMaskIntoConstraints = false

        let inner = NSStackView(views: views)
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = 9
        inner.translatesAutoresizingMaskIntoConstraints = false
        box.contentView?.addSubview(inner)

        if let boxContent = box.contentView {
            NSLayoutConstraint.activate([
                inner.leadingAnchor.constraint(equalTo: boxContent.leadingAnchor),
                inner.trailingAnchor.constraint(equalTo: boxContent.trailingAnchor),
                inner.topAnchor.constraint(equalTo: boxContent.topAnchor),
                inner.bottomAnchor.constraint(equalTo: boxContent.bottomAnchor),
            ])
        }

        wrapper.addArrangedSubview(box)
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            wrapper.widthAnchor.constraint(equalToConstant: Self.windowWidth - 40),
        ])
        for v in views {
            if v is NSStackView || v.identifier?.rawValue == "separator" {
                v.widthAnchor.constraint(equalTo: inner.widthAnchor).isActive = true
            }
        }
        return wrapper
    }

    private func makeHorizontalRow(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = spacing
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    private func makeSpacer() -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.setContentHuggingPriority(.defaultLow, for: .horizontal)
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return v
    }

    private func makeSecondaryLabel(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = NSFont.systemFont(ofSize: 11.5)
        label.textColor = .secondaryLabelColor
        label.isEditable = false
        label.isSelectable = false
        label.drawsBackground = false
        label.isBezeled = false
        return label
    }

    private func makeSeparator() -> NSView {
        let line = NSBox()
        line.boxType = .separator
        line.identifier = NSUserInterfaceItemIdentifier("separator")
        line.translatesAutoresizingMaskIntoConstraints = false
        return line
    }
}

// MARK: - Interactive Shortcut Recorder Control

@MainActor
private final class ShortcutRecorderButton: NSView {
    var onBeginRecording: (() -> Void)?
    var onEndRecording: (() -> Void)?
    var onComboCaptured: ((HotKeyCombo?) -> Void)?

    var combo: HotKeyCombo? {
        didSet { refreshDisplay() }
    }

    private var isRecording = false {
        didSet { refreshDisplay() }
    }

    private let label = NSTextField(labelWithString: "")

    init(combo: HotKeyCombo?) {
        self.combo = combo
        super.init(frame: NSRect(x: 0, y: 0, width: 136, height: 26))
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false

        label.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 136),
            heightAnchor.constraint(equalToConstant: 26),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        refreshDisplay()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    func cancelRecording() {
        guard isRecording else { return }
        isRecording = false
        if window?.firstResponder === self {
            window?.makeFirstResponder(nil)
        }
        onEndRecording?()
    }

    override func mouseDown(with event: NSEvent) {
        if isRecording {
            cancelRecording()
            return
        }
        isRecording = true
        window?.makeFirstResponder(self)
        onBeginRecording?()
    }

    override func resignFirstResponder() -> Bool {
        if isRecording {
            isRecording = false
            onEndRecording?()
        }
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            super.keyDown(with: event)
            return
        }

        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // Escape cancels recording
        if event.keyCode == 53 && mods.isEmpty {
            cancelRecording()
            return
        }
        // Backspace / Delete clears shortcut
        if (event.keyCode == 51 || event.keyCode == 117) && mods.isEmpty {
            combo = nil
            isRecording = false
            window?.makeFirstResponder(nil)
            onEndRecording?()
            onComboCaptured?(nil)
            return
        }

        guard let captured = HotKeyCombo.from(event: event) else {
            NSSound.beep()
            return
        }

        combo = captured
        isRecording = false
        window?.makeFirstResponder(nil)
        onEndRecording?()
        onComboCaptured?(captured)
    }

    private func refreshDisplay() {
        if isRecording {
            label.stringValue = "按下快捷键…"
            label.textColor = .controlAccentColor
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
            layer?.borderColor = NSColor.controlAccentColor.cgColor
        } else if let combo {
            label.stringValue = combo.displayString
            label.textColor = .labelColor
            layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
        } else {
            label.stringValue = "点击录制"
            label.textColor = .tertiaryLabelColor
            layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.5).cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.7).cgColor
        }
    }
}
