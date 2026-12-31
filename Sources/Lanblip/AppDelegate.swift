import AppKit
import AVFoundation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var hotKeyManager: HotKeyManager?
    private let cameraManager = CameraManager()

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
        hotKeyManager = HotKeyManager { [weak self] in
            self?.toggleCameraPreview()
        }
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "Lanblip")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "Lanblip (F2 呼出相机)"
        }

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let openItem = NSMenuItem(
            title: previewPanel != nil ? "关闭相机预览 (F2)" : "呼出相机预览 (F2)",
            action: #selector(handleMenuToggle),
            keyEquivalent: ""
        )
        openItem.target = self
        menu.addItem(openItem)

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

    @objc private func handleMenuToggle() {
        toggleCameraPreview()
    }

    @objc private func selectCamera(_ sender: NSMenuItem) {
        cameraManager.preferredCamera = sender.representedObject as? CameraPreference
        // Switch seamlessly if preview is already open
        if let panel = previewPanel {
            panel.updateHint(deviceName: "正在切换摄像头…")
            startCameraForActivePanel(recenterOnScreen: false)
        }
    }

    @objc private func quitApp() {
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

                if let pinned = PinnedImagePanel(pngData: pngData, frameInScreen: targetFrame) {
                    pinned.onClose = { [weak self] closed in
                        self?.pinnedPanels.removeAll { $0 === closed }
                    }
                    self.pinnedPanels.append(pinned)
                    pinned.orderFrontRegardless()
                }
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
