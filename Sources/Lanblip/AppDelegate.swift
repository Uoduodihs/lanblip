import AppKit
import AVFoundation
import Carbon
import ImageIO
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let reopenNotificationName = Notification.Name("com.lanblip.app.reopen")

    private var statusItem: NSStatusItem!
    private var hotKeyManager: HotKeyManager?
    private let cameraManager = CameraManager()
    private let screenshotCoordinator = ScreenshotCoordinator()
    private lazy var recordingCoordinator = RecordingCoordinator(cameraManager: cameraManager)
    private lazy var settingsWindowController: SettingsWindowController = {
        let controller = SettingsWindowController()
        controller.failedHotKeyIDsProvider = { [weak self] in
            self?.hotKeyManager?.failedBindingIDs ?? []
        }
        controller.onSuspendHotKeys = { [weak self] suspended in
            self?.hotKeyManager?.setSuspended(suspended, reason: "settings")
        }
        controller.onHotKeysChanged = { [weak self] in
            self?.reloadHotKeys()
        }
        controller.onCameraPreferenceChanged = { [weak self] pref in
            self?.applyCameraPreference(pref)
        }
        controller.onOpenOnboarding = { [weak self] in
            self?.showOnboarding()
        }
        return controller
    }()
    private var onboardingWindowController: OnboardingWindowController?

    private var previewPanel: PreviewPanel?
    private var pinnedPanels: [PinnedImagePanel] = []
    private var previousApp: NSRunningApplication?
    private var isCapturing = false
    private var previewGeneration: UInt64 = 0
    private var activeDeviceName: String = ""
    private var distributedReopenObserver: NSObjectProtocol?
    private var menuKeyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if terminateIfAlreadyRunning() {
            return
        }

        // Restore persisted camera preference
        cameraManager.preferredCamera = AppPreferences.shared.preferredCamera

        setupStatusItem()
        installReopenObserver()

        cameraManager.onRuntimeEvent = { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleCameraRuntimeEvent(event)
            }
        }
        screenshotCoordinator.onPinImage = { [weak self] pngData, screenRect in
            self?.presentPinnedImage(pngData: pngData, frameInScreen: screenRect, preserveExactFrame: true)
        }
        screenshotCoordinator.onRecordRegion = { [weak self] region in
            self?.startRecordingWithRegion(region)
        }
        recordingCoordinator.onWillUseCameraForPiP = { [weak self] in
            if self?.previewPanel != nil {
                self?.closePreview(restoreFocus: false)
            }
        }
        recordingCoordinator.onPhaseChanged = { [weak self] phase in
            self?.updateStatusItemAppearance(for: phase)
        }

        hotKeyManager = HotKeyManager(bindings: buildHotKeyBindings())
        updateStatusItemAppearance(for: .idle)

        if !AppPreferences.shared.hasCompletedOnboarding {
            showOnboarding()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        removeMenuKeyMonitor()
        if let observer = distributedReopenObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            distributedReopenObserver = nil
        }
    }

    private func terminateIfAlreadyRunning() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != currentPID }
        guard !others.isEmpty else { return false }

        DistributedNotificationCenter.default().postNotificationName(
            Self.reopenNotificationName,
            object: bundleID,
            userInfo: nil,
            deliverImmediately: true
        )
        NSApp.terminate(nil)
        return true
    }

    private func installReopenObserver() {
        let bundleID = Bundle.main.bundleIdentifier
        distributedReopenObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.reopenNotificationName,
            object: bundleID,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                CopyFeedbackHUD.shared.show(message: "Lanblip 已在顶部菜单栏运行", symbolName: "menubar.rectangle")
                self?.openSettings(tab: .general)
            }
        }
    }

    private func buildHotKeyBindings() -> [HotKeyManager.Binding] {
        let prefs = AppPreferences.shared
        var bindings: [HotKeyManager.Binding] = []

        if let combo = prefs.hotKey(for: .screenshot) {
            bindings.append(HotKeyManager.Binding(id: HotKeyAction.screenshot.id, keyCode: combo.keyCode, modifiers: combo.modifiers) { [weak self] in
                self?.toggleScreenshot()
            })
        }
        if let combo = prefs.hotKey(for: .cameraPreview) {
            bindings.append(HotKeyManager.Binding(id: HotKeyAction.cameraPreview.id, keyCode: combo.keyCode, modifiers: combo.modifiers) { [weak self] in
                self?.toggleCameraPreview()
            })
        }
        if let combo = prefs.hotKey(for: .pinClipboard) {
            bindings.append(HotKeyManager.Binding(id: HotKeyAction.pinClipboard.id, keyCode: combo.keyCode, modifiers: combo.modifiers) { [weak self] in
                self?.pinImageFromPasteboard()
            })
        }
        if let combo = prefs.hotKey(for: .screenRecording) {
            bindings.append(HotKeyManager.Binding(id: HotKeyAction.screenRecording.id, keyCode: combo.keyCode, modifiers: combo.modifiers) { [weak self] in
                self?.toggleScreenRecording()
            })
        }
        return bindings
    }

    private func reloadHotKeys() {
        hotKeyManager?.reload(bindings: buildHotKeyBindings())
        updateStatusItemAppearance(for: recordingCoordinator.phase)
        settingsWindowController.refreshConflictBadges()
        onboardingWindowController?.refreshState()
    }

    private func openSettings(tab: SettingsTab? = nil) {
        settingsWindowController.show(tab: tab)
    }

    private func showOnboarding() {
        let controller = onboardingWindowController ?? {
            let c = OnboardingWindowController()
            c.onApplyOptionPreset = { [weak self] in
                AppPreferences.shared.applyHotKeyPreset(.optionNumbers)
                self?.reloadHotKeys()
            }
            c.onOpenShortcutsSettings = { [weak self] in
                self?.openSettings(tab: .shortcuts)
            }
            self.onboardingWindowController = c
            return c
        }()
        controller.show()
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusItemAppearance(for: .idle)

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    private func updateStatusItemAppearance(for phase: RecordingSessionPhase) {
        guard let button = statusItem?.button else { return }
        let prefs = AppPreferences.shared
        let recKey = prefs.displayShortcut(for: .screenRecording)
        switch phase {
        case .recording(let elapsed):
            let cfg = NSImage.SymbolConfiguration(paletteColors: [.systemRed])
            let img = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "正在录屏")?
                .withSymbolConfiguration(cfg)
            img?.isTemplate = false
            button.image = img
            button.imagePosition = .imageLeading
            button.title = " \(RecordingTimeFormatter.clockString(elapsed))"
            button.toolTip = "Lanblip 正在录屏 (\(recKey) 停止)"
        case .paused(let elapsed):
            let cfg = NSImage.SymbolConfiguration(paletteColors: [.systemOrange])
            let img = NSImage(systemSymbolName: "pause.circle.fill", accessibilityDescription: "录屏已暂停")?
                .withSymbolConfiguration(cfg)
            img?.isTemplate = false
            button.image = img
            button.imagePosition = .imageLeading
            button.title = " \(RecordingTimeFormatter.clockString(elapsed))"
            button.toolTip = "Lanblip 录屏已暂停 (\(recKey) 停止)"
        default:
            let img = StatusBarIcon.makeIdleIcon()
            button.image = img
            button.imagePosition = .imageOnly
            button.title = ""
            let sKey = prefs.displayShortcut(for: .screenshot)
            let cKey = prefs.displayShortcut(for: .cameraPreview)
            let pKey = prefs.displayShortcut(for: .pinClipboard)
            button.toolTip = "Lanblip (\(sKey) 截屏 · \(cKey) 相机 · \(pKey) 贴图 · \(recKey) 录屏)"
        }
    }

    private func shortcutSuffix(for action: HotKeyAction) -> String {
        guard let combo = AppPreferences.shared.hotKey(for: action) else { return "" }
        return " (\(combo.displayString))"
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusItem?.menu else { return }
        hotKeyManager?.setSuspended(true, reason: "statusMenu")
        removeMenuKeyMonitor()
        menuKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak menu] event in
            guard let self, let menu else { return event }
            return self.handleKeyEventWhileMenuOpen(event, menu: menu)
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === statusItem?.menu else { return }
        removeMenuKeyMonitor()
        hotKeyManager?.setSuspended(false, reason: "statusMenu")
    }

    private func removeMenuKeyMonitor() {
        if let monitor = menuKeyMonitor {
            NSEvent.removeMonitor(monitor)
            menuKeyMonitor = nil
        }
    }

    private func handleKeyEventWhileMenuOpen(_ event: NSEvent, menu: NSMenu) -> NSEvent? {
        guard !event.isARepeat, let combo = HotKeyCombo.from(event: event) else {
            return event
        }
        let prefs = AppPreferences.shared
        guard let matchedAction = HotKeyAction.allCases.first(where: { prefs.hotKey(for: $0) == combo }) else {
            return event
        }

        switch matchedAction {
        case .screenshot:
            if screenshotCoordinator.isLaunching {
                return nil
            }
            if screenshotCoordinator.isActive {
                menu.cancelTrackingWithoutAnimation()
                Task { @MainActor [weak self] in
                    self?.screenshotCoordinator.cancel()
                }
            } else {
                // Capture screen FIRST while the status bar menu and any hovered submenu remain visible.
                if recordingCoordinator.phase == .selecting {
                    recordingCoordinator.cancel()
                }
                if previewPanel != nil {
                    closePreview(restoreFocus: false)
                }
                screenshotCoordinator.start(capturingOpenMenu: menu)
            }
            return nil

        case .cameraPreview:
            menu.cancelTrackingWithoutAnimation()
            Task { @MainActor [weak self] in
                self?.toggleCameraPreview()
            }
            return nil

        case .pinClipboard:
            menu.cancelTrackingWithoutAnimation()
            Task { @MainActor [weak self] in
                self?.pinImageFromPasteboard()
            }
            return nil

        case .screenRecording:
            menu.cancelTrackingWithoutAnimation()
            Task { @MainActor [weak self] in
                self?.toggleScreenRecording()
            }
            return nil
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let screenshotSuffix = shortcutSuffix(for: .screenshot)
        let screenshotItem = NSMenuItem(
            title: screenshotCoordinator.isActive ? "退出截屏\(screenshotSuffix)" : "截屏\(screenshotSuffix)",
            action: #selector(handleMenuScreenshot),
            keyEquivalent: ""
        )
        screenshotItem.target = self
        menu.addItem(screenshotItem)

        let recSuffix = shortcutSuffix(for: .screenRecording)
        switch recordingCoordinator.phase {
        case .recording(let elapsed):
            let stopItem = NSMenuItem(
                title: "停止录屏 (\(RecordingTimeFormatter.clockString(elapsed)))\(recSuffix)",
                action: #selector(handleMenuRecordingToggle),
                keyEquivalent: ""
            )
            stopItem.target = self
            menu.addItem(stopItem)

            let pauseItem = NSMenuItem(
                title: "暂停录屏",
                action: #selector(handleMenuRecordingPauseToggle),
                keyEquivalent: ""
            )
            pauseItem.target = self
            menu.addItem(pauseItem)

            let cancelRecItem = NSMenuItem(
                title: "放弃本次录屏",
                action: #selector(handleMenuRecordingCancel),
                keyEquivalent: ""
            )
            cancelRecItem.target = self
            menu.addItem(cancelRecItem)
        case .paused(let elapsed):
            let stopItem = NSMenuItem(
                title: "停止录屏 (\(RecordingTimeFormatter.clockString(elapsed)))\(recSuffix)",
                action: #selector(handleMenuRecordingToggle),
                keyEquivalent: ""
            )
            stopItem.target = self
            menu.addItem(stopItem)

            let resumeItem = NSMenuItem(
                title: "继续录屏",
                action: #selector(handleMenuRecordingPauseToggle),
                keyEquivalent: ""
            )
            resumeItem.target = self
            menu.addItem(resumeItem)

            let cancelRecItem = NSMenuItem(
                title: "放弃本次录屏",
                action: #selector(handleMenuRecordingCancel),
                keyEquivalent: ""
            )
            cancelRecItem.target = self
            menu.addItem(cancelRecItem)
        case .selecting:
            let recItem = NSMenuItem(
                title: "退出录屏选区\(recSuffix)",
                action: #selector(handleMenuRecordingToggle),
                keyEquivalent: ""
            )
            recItem.target = self
            menu.addItem(recItem)
        default:
            let recItem = NSMenuItem(
                title: "录屏 / GIF\(recSuffix)",
                action: #selector(handleMenuRecordingToggle),
                keyEquivalent: ""
            )
            recItem.target = self
            menu.addItem(recItem)
        }

        let camSuffix = shortcutSuffix(for: .cameraPreview)
        let openItem = NSMenuItem(
            title: previewPanel != nil ? "关闭相机预览\(camSuffix)" : "呼出相机预览\(camSuffix)",
            action: #selector(handleMenuToggle),
            keyEquivalent: ""
        )
        openItem.target = self
        menu.addItem(openItem)

        let pinSuffix = shortcutSuffix(for: .pinClipboard)
        let pinClipboardItem = NSMenuItem(
            title: "从剪贴板贴图\(pinSuffix)",
            action: #selector(handleMenuPinClipboard),
            keyEquivalent: ""
        )
        pinClipboardItem.target = self
        menu.addItem(pinClipboardItem)

        menu.addItem(.separator())

        let cameraSubmenu = NSMenu()
        let preferred = cameraManager.preferredCamera
        let autoItem = NSMenuItem(
            title: "自动（优先外接 USB）",
            action: #selector(selectCamera(_:)),
            keyEquivalent: ""
        )
        autoItem.target = self
        autoItem.representedObject = nil
        autoItem.state = preferred == nil ? .on : .off
        cameraSubmenu.addItem(autoItem)

        let devices = CameraManager.listDevices()
        if !devices.isEmpty {
            cameraSubmenu.addItem(.separator())
            for device in devices {
                let suspendedSuffix = device.isSuspended ? "（休眠）" : ""
                let item = NSMenuItem(
                    title: "\(device.localizedName)\(device.transportKind.menuBadge)\(suspendedSuffix)",
                    action: #selector(selectCamera(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = CameraPreference(
                    uniqueID: device.uniqueID,
                    modelID: device.modelID,
                    localizedName: device.localizedName
                )
                let isSelected: Bool
                if let preferred {
                    isSelected = preferred.uniqueID == device.uniqueID
                        || (!preferred.modelID.isEmpty
                            && preferred.modelID == device.modelID
                            && preferred.localizedName == device.localizedName
                            && !devices.contains(where: { $0.uniqueID == preferred.uniqueID }))
                } else {
                    isSelected = false
                }
                item.state = isSelected ? .on : .off
                cameraSubmenu.addItem(item)
            }
        }

        let cameraMenuItem = NSMenuItem(title: "摄像头", action: nil, keyEquivalent: "")
        cameraMenuItem.submenu = cameraSubmenu
        menu.addItem(cameraMenuItem)

        if !pinnedPanels.isEmpty {
            menu.addItem(.separator())
            let closePinsItem = NSMenuItem(
                title: "关闭全部贴图 (\(pinnedPanels.count))",
                action: #selector(closeAllPins),
                keyEquivalent: ""
            )
            closePinsItem.target = self
            menu.addItem(closePinsItem)
        }

        menu.addItem(.separator())

        let failedCount = hotKeyManager?.failedBindingIDs.count ?? 0
        let settingsTitle = failedCount > 0 ? "设置…（有快捷键冲突）" : "设置…"
        let settingsItem = NSMenuItem(title: settingsTitle, action: #selector(handleMenuSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let aboutItem = NSMenuItem(title: "关于 Lanblip (\(AppPreferences.shortVersionString))", action: #selector(handleMenuAbout), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 Lanblip", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func handleMenuSettings() {
        let failedCount = hotKeyManager?.failedBindingIDs.count ?? 0
        openSettings(tab: failedCount > 0 ? .shortcuts : nil)
    }

    @objc private func handleMenuAbout() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Lanblip"
        alert.informativeText = """
        版本 \(AppPreferences.appVersionString)
        原生轻量 macOS 截屏、贴图、相机快拍与录屏工具。

        GIF 引擎：\(FfmpegLocator.inspect().isAvailable ? "已启用 ffmpeg 高画质调色板" : "纯 Swift 原生引擎")
        """
        alert.alertStyle = .informational
        alert.icon = NSApp.applicationIconImage
        alert.addButton(withTitle: "好")
        alert.addButton(withTitle: "打开设置")
        if alert.runModal() == .alertSecondButtonReturn {
            openSettings(tab: .general)
        }
    }

    @objc private func handleMenuScreenshot() {
        if screenshotCoordinator.isActive {
            screenshotCoordinator.cancel()
            return
        }
        if previewPanel != nil {
            closePreview(restoreFocus: false)
        }
        // Let the status bar menu finish closing before freezing the screen
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            self?.screenshotCoordinator.start()
        }
    }

    @objc private func handleMenuToggle() {
        toggleCameraPreview()
    }

    @objc private func handleMenuRecordingToggle() {
        if recordingCoordinator.phase == .idle {
            if screenshotCoordinator.isActive {
                screenshotCoordinator.cancel()
            }
            if previewPanel != nil {
                closePreview(restoreFocus: false)
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 140_000_000)
                self?.recordingCoordinator.startSelection()
            }
        } else {
            recordingCoordinator.toggle()
        }
    }

    @objc private func handleMenuRecordingPauseToggle() {
        recordingCoordinator.togglePause()
    }

    @objc private func handleMenuRecordingCancel() {
        recordingCoordinator.cancel()
    }

    @objc private func handleMenuPinClipboard() {
        pinImageFromPasteboard()
    }

    private func toggleScreenshot() {
        if recordingCoordinator.phase == .selecting {
            recordingCoordinator.cancel()
        }
        if previewPanel != nil {
            closePreview(restoreFocus: false)
        }
        screenshotCoordinator.toggle()
    }

    private func toggleScreenRecording() {
        if screenshotCoordinator.isActive {
            screenshotCoordinator.cancel()
        }
        if previewPanel != nil {
            closePreview(restoreFocus: false)
        }
        recordingCoordinator.toggle()
    }

    private func startRecordingWithRegion(_ region: RecordingRegion) {
        if previewPanel != nil {
            closePreview(restoreFocus: false)
        }
        recordingCoordinator.startSelection(preselectedRegion: region)
    }

    private func pinImageFromPasteboard() {
        let pasteboard = NSPasteboard.general
        let pngData: Data?
        if let rawPNG = pasteboard.data(forType: .png) {
            pngData = rawPNG
        } else if let tiff = pasteboard.data(forType: .tiff),
                  let rep = NSBitmapImageRep(data: tiff) {
            pngData = rep.representation(using: .png, properties: [:])
        } else if let image = NSImage(pasteboard: pasteboard),
                  let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let rep = NSBitmapImageRep(cgImage: cgImage)
            pngData = rep.representation(using: .png, properties: [:])
        } else {
            pngData = nil
        }

        guard
            let pngData,
            let source = CGImageSourceCreateWithData(pngData as CFData, nil),
            let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil),
            cgImage.width > 0,
            cgImage.height > 0
        else {
            NSSound.beep()
            return
        }

        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) } ?? NSScreen.main
        let scale = screen?.backingScaleFactor ?? 2.0
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)

        var width = CGFloat(cgImage.width) / scale
        var height = CGFloat(cgImage.height) / scale
        let maxW = visible.width * 0.85
        let maxH = visible.height * 0.85
        if width > maxW || height > maxH {
            let ratio = min(maxW / width, maxH / height)
            width = (width * ratio).rounded()
            height = (height * ratio).rounded()
        }

        let originX = min(max(mouseLocation.x - width / 2, visible.minX + 12), max(visible.minX + 12, visible.maxX - width - 12))
        let originY = min(max(mouseLocation.y - height / 2, visible.minY + 12), max(visible.minY + 12, visible.maxY - height - 12))
        let targetRect = NSRect(x: originX.rounded(), y: originY.rounded(), width: width.rounded(), height: height.rounded())

        presentPinnedImage(pngData: pngData, frameInScreen: targetRect, preserveExactFrame: true)
    }

    private func presentPinnedImage(pngData: Data, frameInScreen: NSRect, preserveExactFrame: Bool) {
        if let pinned = PinnedImagePanel(
            pngData: pngData,
            frameInScreen: frameInScreen,
            preserveExactFrame: preserveExactFrame
        ) {
            pinned.onClose = { [weak self] closed in
                self?.pinnedPanels.removeAll { $0 === closed }
            }
            pinnedPanels.append(pinned)
            pinned.orderFrontRegardless()
        }
    }

    @objc private func selectCamera(_ sender: NSMenuItem) {
        let pref = sender.representedObject as? CameraPreference
        AppPreferences.shared.preferredCamera = pref
        applyCameraPreference(pref)
    }

    private func applyCameraPreference(_ pref: CameraPreference?) {
        cameraManager.preferredCamera = pref
        // Switch seamlessly if preview or recording PiP is already open
        if let panel = previewPanel {
            panel.updateHint(deviceName: "正在切换摄像头…")
            startCameraForActivePanel(recenterOnScreen: false)
        } else if recordingCoordinator.isUsingCameraForPiP {
            recordingCoordinator.refreshCameraIfPiPActive()
        }
    }

    @objc private func quitApp() {
        screenshotCoordinator.cancel()
        recordingCoordinator.cancel()
        closePreview(restoreFocus: false)
        closeAllPins()
        NSApp.terminate(nil)
    }

    @objc private func closeAllPins() {
        let panels = pinnedPanels
        pinnedPanels.removeAll()
        for panel in panels {
            panel.orderOut(nil)
        }
    }

    private func toggleCameraPreview() {
        if screenshotCoordinator.isActive {
            screenshotCoordinator.cancel()
        }
        if recordingCoordinator.isUsingCameraForPiP {
            recordingCoordinator.closeCameraPiPIfNeeded()
        }
        if previewPanel != nil {
            closePreview(restoreFocus: true)
            return
        }

        previewGeneration &+= 1
        let generation = previewGeneration

        // Remember current frontmost app so focus returns smoothly after capture/cancel
        let front = NSWorkspace.shared.frontmostApplication
        if front?.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousApp = front
        }

        Task { @MainActor in
            let granted = await CameraManager.requestPermission()
            guard self.previewGeneration == generation else { return }
            guard granted else {
                self.showAlert(message: CameraError.permissionDenied.localizedDescription)
                return
            }

            let panel = PreviewPanel(session: self.cameraManager.session, size: NSSize(width: 640, height: 360))
            panel.updateHint(deviceName: "正在打开摄像头…")
            panel.centerOnActiveScreen()
            panel.onCapture = { [weak self] in
                self?.captureAndCopy()
            }
            panel.onPin = { [weak self] in
                self?.captureAndPin()
            }
            panel.onCancel = { [weak self] in
                self?.closePreview(restoreFocus: true)
            }

            self.previewPanel = panel
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)

            self.startCameraForActivePanel(recenterOnScreen: true)
        }
    }

    private func startCameraForActivePanel(recenterOnScreen: Bool) {
        previewGeneration &+= 1
        let generation = previewGeneration

        cameraManager.start { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.previewGeneration == generation, let activePanel = self.previewPanel else {
                    return
                }
                switch result {
                case .success(let info):
                    self.activeDeviceName = info.deviceName
                    activePanel.updateSize(forAspectRatio: info.aspectRatio, recenterOnScreen: recenterOnScreen)
                    activePanel.updateHint(deviceName: info.deviceName)
                    activePanel.makeKeyAndOrderFront(nil)
                case .failure(let error):
                    self.closePreview(restoreFocus: true)
                    self.showAlert(message: error.localizedDescription)
                }
            }
        }
    }

    private func handleCameraRuntimeEvent(_ event: CameraRuntimeEvent) {
        guard let panel = previewPanel else { return }

        switch event {
        case .firstFrameReady(let aspectRatio):
            panel.disableMirroringIfPossible()
            panel.updateSize(forAspectRatio: aspectRatio, recenterOnScreen: false)
            if !activeDeviceName.isEmpty {
                panel.updateHint(deviceName: activeDeviceName)
            }
        case .dimensionsChanged(let aspectRatio):
            panel.disableMirroringIfPossible()
            panel.updateSize(forAspectRatio: aspectRatio, recenterOnScreen: false)
        case .deviceDisconnected(let deviceName):
            panel.updateHint(deviceName: "\(deviceName) 已断开，正在重连…")
            let generation = previewGeneration
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, self.previewGeneration == generation, let currentPanel = self.previewPanel else {
                    return
                }
                if CameraManager.selectDevice(preferred: self.cameraManager.preferredCamera) != nil {
                    self.startCameraForActivePanel(recenterOnScreen: false)
                } else {
                    self.cameraManager.stop()
                    currentPanel.updateHint(deviceName: "\(deviceName) 已断开（无可用摄像头）")
                }
            }
        case .runtimeError(let detail):
            panel.updateHint(deviceName: "采集异常：\(detail)")
        case .interrupted(let reason):
            panel.updateHint(deviceName: reason)
        case .interruptionEnded:
            if !activeDeviceName.isEmpty {
                panel.updateHint(deviceName: activeDeviceName)
            }
        }
    }

    private func captureAndCopy() {
        guard !isCapturing, let panel = previewPanel else { return }
        isCapturing = true

        switch cameraManager.captureCurrentFramePNG() {
        case .success(let pngData):
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setData(pngData, forType: .png)

            panel.playShutterFlash { [weak self] in
                self?.isCapturing = false
                self?.closePreview(restoreFocus: true)
                if AppPreferences.shared.showHUDOnCopy {
                    CopyFeedbackHUD.shared.show(message: "照片已复制到剪贴板")
                }
            }
        case .failure(let error):
            isCapturing = false
            panel.updateHint(deviceName: error.localizedDescription)
        }
    }

    private func captureAndPin() {
        guard !isCapturing, let panel = previewPanel else { return }
        isCapturing = true

        let targetFrame = panel.videoFrameInScreen
        switch cameraManager.captureCurrentFramePNG() {
        case .success(let pngData):
            panel.playShutterFlash { [weak self] in
                guard let self else { return }
                self.isCapturing = false
                self.closePreview(restoreFocus: true)
                self.presentPinnedImage(pngData: pngData, frameInScreen: targetFrame, preserveExactFrame: false)
            }
        case .failure(let error):
            isCapturing = false
            panel.updateHint(deviceName: error.localizedDescription)
        }
    }

    private func closePreview(restoreFocus: Bool) {
        previewGeneration &+= 1
        isCapturing = false
        activeDeviceName = ""

        cameraManager.stop()

        if let panel = previewPanel {
            panel.orderOut(nil)
            previewPanel = nil
        }

        if restoreFocus, let prev = previousApp, !prev.isTerminated {
            prev.activate()
        }
        previousApp = nil
    }

    private func showAlert(message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Lanblip"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}
