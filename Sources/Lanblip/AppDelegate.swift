import AppKit
import AVFoundation
import Carbon
import ImageIO
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var hotKeyManager: HotKeyManager?
    private let cameraManager = CameraManager()
    private let screenshotCoordinator = ScreenshotCoordinator()
    private lazy var recordingCoordinator = RecordingCoordinator(cameraManager: cameraManager)

    private var previewPanel: PreviewPanel?
    private var pinnedPanels: [PinnedImagePanel] = []
    private var previousApp: NSRunningApplication?
    private var isCapturing = false
    private var previewGeneration: UInt64 = 0
    private var activeDeviceName: String = ""

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()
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
        hotKeyManager = HotKeyManager(bindings: [
            HotKeyManager.Binding(id: 1, keyCode: UInt32(kVK_F1), modifiers: 0) { [weak self] in
                self?.toggleScreenshot()
            },
            HotKeyManager.Binding(id: 2, keyCode: UInt32(kVK_F2), modifiers: 0) { [weak self] in
                self?.toggleCameraPreview()
            },
            HotKeyManager.Binding(id: 3, keyCode: UInt32(kVK_F3), modifiers: 0) { [weak self] in
                self?.pinImageFromPasteboard()
            },
            HotKeyManager.Binding(id: 4, keyCode: UInt32(kVK_F4), modifiers: 0) { [weak self] in
                self?.toggleScreenRecording()
            },
        ])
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
        switch phase {
        case .recording(let elapsed):
            let cfg = NSImage.SymbolConfiguration(paletteColors: [.systemRed])
            let img = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "正在录屏")?
                .withSymbolConfiguration(cfg)
            img?.isTemplate = false
            button.image = img
            button.imagePosition = .imageLeading
            button.title = " \(RecordingTimeFormatter.clockString(elapsed))"
            button.toolTip = "Lanblip 正在录屏 (F4 停止)"
        case .paused(let elapsed):
            let cfg = NSImage.SymbolConfiguration(paletteColors: [.systemOrange])
            let img = NSImage(systemSymbolName: "pause.circle.fill", accessibilityDescription: "录屏已暂停")?
                .withSymbolConfiguration(cfg)
            img?.isTemplate = false
            button.image = img
            button.imagePosition = .imageLeading
            button.title = " \(RecordingTimeFormatter.clockString(elapsed))"
            button.toolTip = "Lanblip 录屏已暂停 (F4 停止)"
        default:
            let img = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "Lanblip")
            img?.isTemplate = true
            button.image = img
            button.imagePosition = .imageOnly
            button.title = ""
            button.toolTip = "Lanblip (F1 截屏 · F2 相机 · F3 贴图 · F4 录屏)"
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let screenshotItem = NSMenuItem(
            title: screenshotCoordinator.isActive ? "退出截屏 (F1)" : "截屏 (F1)",
            action: #selector(handleMenuScreenshot),
            keyEquivalent: ""
        )
        screenshotItem.target = self
        menu.addItem(screenshotItem)

        switch recordingCoordinator.phase {
        case .recording(let elapsed):
            let stopItem = NSMenuItem(
                title: "停止录屏 (\(RecordingTimeFormatter.clockString(elapsed))) (F4)",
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
                title: "停止录屏 (\(RecordingTimeFormatter.clockString(elapsed))) (F4)",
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
                title: "退出录屏选区 (F4)",
                action: #selector(handleMenuRecordingToggle),
                keyEquivalent: ""
            )
            recItem.target = self
            menu.addItem(recItem)
        default:
            let recItem = NSMenuItem(
                title: "录屏 / GIF (F4)",
                action: #selector(handleMenuRecordingToggle),
                keyEquivalent: ""
            )
            recItem.target = self
            menu.addItem(recItem)
        }

        let openItem = NSMenuItem(
            title: previewPanel != nil ? "关闭相机预览 (F2)" : "呼出相机预览 (F2)",
            action: #selector(handleMenuToggle),
            keyEquivalent: ""
        )
        openItem.target = self
        menu.addItem(openItem)

        let pinClipboardItem = NSMenuItem(
            title: "从剪贴板贴图 (F3)",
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

        let quitItem = NSMenuItem(title: "退出 Lanblip", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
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
        cameraManager.preferredCamera = sender.representedObject as? CameraPreference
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
