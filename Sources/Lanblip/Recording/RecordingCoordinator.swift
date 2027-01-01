import AppKit
import CoreGraphics
import Foundation

@MainActor
final class RecordingCoordinator {
    var onPhaseChanged: ((RecordingSessionPhase) -> Void)?
    var onWillUseCameraForPiP: (() -> Void)?

    private let cameraManager: CameraManager
    private let engine = ScreenRecordingEngine()

    private(set) var phase: RecordingSessionPhase = .idle {
        didSet {
            if phase != oldValue {
                onPhaseChanged?(phase)
            }
        }
    }

    private var options: RecordingOptions = RecordingOptions.loadSaved()
    private var selectionWindows: [RecordingSelectionWindow] = []
    private var borderWindow: RecordingBorderWindow?
    private var controlBar: RecordingControlBarPanel?
    private var pipPanel: CameraPiPPanel?
    private var previewPanel: RecordingPreviewPanel?
    private var activeRegion: RecordingRegion?
    private var previousApp: NSRunningApplication?

    private var elapsedTimer: Timer?
    private var accumulatedElapsed: TimeInterval = 0
    private var activeSegmentStartDate: Date?
    private var isPaused = false
    private var pipGeneration: UInt64 = 0

    var isUsingCameraForPiP: Bool {
        pipPanel != nil
    }

    init(cameraManager: CameraManager) {
        self.cameraManager = cameraManager
        self.engine.onUnexpectedError = { [weak self] error in
            Task { @MainActor [weak self] in
                self?.handleUnexpectedStreamError(error)
            }
        }
    }

    func toggle() {
        switch phase {
        case .idle:
            startSelection()
        case .selecting:
            cancel()
        case .recording, .paused:
            stopRecording()
        case .finalizing:
            break
        case .previewing:
            if let previewPanel {
                NSApp.activate(ignoringOtherApps: true)
                previewPanel.makeKeyAndOrderFront(nil)
            } else {
                phase = .idle
                startSelection()
            }
        }
    }

    private var isProbingPermission = false

    func startSelection(preselectedRegion: RecordingRegion? = nil) {
        guard !isProbingPermission, phase == .idle || phase == .previewing else { return }

        if let previewPanel {
            previewPanel.cleanupAndClose()
            self.previewPanel = nil
        }

        RecordingTempStorage.cleanOldFiles()
        isProbingPermission = true

        Task { @MainActor [weak self] in
            guard let self else { return }
            let probe = await ScreenCaptureEngine.probeLivePermission()
            self.isProbingPermission = false
            switch probe {
            case .granted:
                self.presentSelectionOverlays(preselectedRegion: preselectedRegion)
            case .denied(let systemPromptShown):
                if !systemPromptShown {
                    self.presentRecordingError(.screenPermissionDenied(systemPromptShown: false))
                }
            }
        }
    }

    private func presentSelectionOverlays(preselectedRegion: RecordingRegion?) {
        guard phase == .idle || phase == .previewing else { return }

        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            presentRecordingError(.displayNotFound)
            return
        }

        let front = NSWorkspace.shared.frontmostApplication
        if front?.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousApp = front
        }

        let windowsByDisplay = ScreenCaptureEngine.detectLocalWindows(for: screens)
        let mouseLocation = NSEvent.mouseLocation
        var activeWindow: RecordingSelectionWindow?

        options = RecordingOptions.loadSaved()
        phase = .selecting

        for screen in screens {
            guard let idNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let displayID = CGDirectDisplayID(idNumber.uint32Value)
            let safeLocalFrame = ScreenSafeArea.localSafeRect(
                screenFrame: screen.frame,
                visibleFrame: screen.visibleFrame
            )
            let descriptor = RecordingDisplayDescriptor(
                displayID: displayID,
                screenFrame: screen.frame,
                safeLocalFrame: safeLocalFrame,
                backingScaleFactor: screen.backingScaleFactor,
                localWindows: windowsByDisplay[displayID] ?? []
            )
            let window = RecordingSelectionWindow(descriptor: descriptor, options: options)
            let canvas = window.canvasView

            canvas.onDidBecomeActiveDisplay = { [weak self, weak window] in
                guard let self, let window else { return }
                for other in self.selectionWindows where other !== window {
                    other.canvasView.clearToIdle()
                }
            }

            canvas.onOptionsChanged = { [weak self] nextOptions in
                guard let self else { return }
                let pipChanged = nextOptions.enableCameraPiP != self.options.enableCameraPiP
                self.options = nextOptions
                for w in self.selectionWindows {
                    w.canvasView.updateOptions(nextOptions)
                }
                if pipChanged {
                    self.setCameraPiPEnabled(nextOptions.enableCameraPiP, anchorRegion: self.activeRegion?.screenRect)
                }
            }

            canvas.onSelectionChanged = { [weak self] region in
                guard let self else { return }
                self.activeRegion = region
                if let region, self.options.enableCameraPiP {
                    if self.pipPanel == nil {
                        self.setCameraPiPEnabled(true, anchorRegion: region.screenRect)
                    } else {
                        self.pipPanel?.reposition(inside: region.screenRect)
                    }
                } else if region == nil, self.pipPanel != nil {
                    self.tearDownCameraPiP()
                }
            }

            canvas.onStartRecording = { [weak self] region, opts in
                self?.beginRecording(region: region, options: opts)
            }

            canvas.onCancel = { [weak self] in
                self?.cancel()
            }

            selectionWindows.append(window)

            if let preselectedRegion, preselectedRegion.displayID == displayID {
                activeWindow = window
            } else if activeWindow == nil, screen.frame.contains(mouseLocation) {
                activeWindow = window
            }
        }

        let targetWindow = activeWindow ?? selectionWindows.first
        if let targetWindow {
            if let preselectedRegion, preselectedRegion.displayID == targetWindow.descriptor.displayID {
                activeRegion = preselectedRegion
                targetWindow.canvasView.preselect(localRect: preselectedRegion.localRect)
                if options.enableCameraPiP {
                    setCameraPiPEnabled(true, anchorRegion: preselectedRegion.screenRect)
                }
            } else {
                targetWindow.canvasView.updateInitialHover(mouseInScreen: mouseLocation)
            }
        }

        for window in selectionWindows {
            window.displayIfNeeded()
        }

        NSApp.activate(ignoringOtherApps: true)
        for window in selectionWindows {
            window.orderFrontRegardless()
        }

        if let targetWindow {
            targetWindow.makeKeyAndOrderFront(nil)
            targetWindow.makeFirstResponder(targetWindow.canvasView)
            targetWindow.invalidateCursorRects(for: targetWindow.canvasView)
            targetWindow.canvasView.refreshCursor()
        } else {
            NSCursor.crosshair.set()
        }
    }

    func togglePause() {
        guard phase.isActivelyCapturing else { return }
        if isPaused {
            isPaused = false
            activeSegmentStartDate = Date()
            engine.setPaused(false)
            borderWindow?.setPaused(false)
            let elapsed = currentElapsedSeconds()
            controlBar?.updateElapsed(elapsed, paused: false)
            phase = .recording(elapsed: elapsed)
        } else {
            accumulatedElapsed = currentElapsedSeconds()
            activeSegmentStartDate = nil
            isPaused = true
            engine.setPaused(true)
            borderWindow?.setPaused(true)
            controlBar?.updateElapsed(accumulatedElapsed, paused: true)
            phase = .paused(elapsed: accumulatedElapsed)
        }
    }

    func stopRecording() {
        guard phase.isActivelyCapturing else { return }
        let finalElapsed = currentElapsedSeconds()
        RecordingSoundEffects.shared.playStop()
        phase = .finalizing
        stopElapsedTimer()
        tearDownRecordingHUD()
        tearDownCameraPiP()

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let completed = try await self.engine.stop(expectedActiveDuration: finalElapsed)
                self.presentPreview(for: completed)
            } catch let error as RecordingError {
                self.phase = .idle
                self.presentRecordingError(error)
                self.restorePreviousApp()
            } catch {
                self.phase = .idle
                self.presentGenericAlert(error.localizedDescription)
                self.restorePreviousApp()
            }
        }
    }

    func cancel() {
        stopElapsedTimer()
        tearDownSelectionWindows()
        tearDownRecordingHUD()
        tearDownCameraPiP()

        if let previewPanel {
            previewPanel.cleanupAndClose()
            self.previewPanel = nil
        }

        let wasCapturing = phase.isActivelyCapturing || phase == .finalizing
        phase = .idle
        activeRegion = nil

        if wasCapturing {
            Task { [engine] in
                await engine.cancel()
            }
        }

        restorePreviousApp()
    }

    // MARK: - Recording Start

    private func beginRecording(region: RecordingRegion, options: RecordingOptions) {
        self.options = options
        self.options.save()
        self.activeRegion = region

        RecordingSoundEffects.shared.playStart()
        tearDownSelectionWindows()

        // Create HUD border (skipped for full-screen recordings to keep the screen clean)
        // + control bar BEFORE starting SCStream so we can exclude their windowNumbers
        let isFullScreen = abs(region.localRect.width - region.screenFrame.width) <= 2
            && abs(region.localRect.height - region.screenFrame.height) <= 2
        let border: RecordingBorderWindow? = isFullScreen ? nil : RecordingBorderWindow(regionInScreen: region.screenRect)
        let visibleFrame = ScreenSafeArea.visibleFrame(
            forDisplayID: region.displayID,
            fallbackScreenFrame: region.screenFrame
        )
        let bar = RecordingControlBarPanel(
            regionInScreen: region.screenRect,
            displayFrame: region.screenFrame,
            visibleFrame: visibleFrame,
            pipEnabled: options.enableCameraPiP
        )
        bar.onTogglePause = { [weak self] in self?.togglePause() }
        bar.onTogglePiP = { [weak self] in
            guard let self else { return }
            let next = !self.options.enableCameraPiP
            self.options.enableCameraPiP = next
            self.options.save()
            self.setCameraPiPEnabled(next, anchorRegion: self.activeRegion?.screenRect)
            self.controlBar?.updatePiPState(next)
        }
        bar.onStop = { [weak self] in self?.stopRecording() }
        bar.onCancel = { [weak self] in self?.cancel() }

        self.borderWindow = border
        self.controlBar = bar
        border?.orderFrontRegardless()
        bar.orderFrontRegardless()

        if options.enableCameraPiP {
            if let pipPanel {
                pipPanel.orderFrontRegardless()
            } else {
                setCameraPiPEnabled(true, anchorRegion: region.screenRect)
            }
        } else {
            tearDownCameraPiP()
        }

        var excludedIDs = Set<CGWindowID>()
        if let border, border.windowNumber > 0 {
            excludedIDs.insert(CGWindowID(border.windowNumber))
        }
        if bar.windowNumber > 0 {
            excludedIDs.insert(CGWindowID(bar.windowNumber))
        }

        accumulatedElapsed = 0
        activeSegmentStartDate = Date()
        isPaused = false
        phase = .recording(elapsed: 0)

        // Return focus to the user's app so they can interact immediately while recording
        restorePreviousApp()

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.engine.start(
                    region: region,
                    options: options,
                    excludedWindowIDs: excludedIDs
                )
                guard self.phase.isActivelyCapturing else {
                    await self.engine.cancel()
                    return
                }
                self.startElapsedTimer()
            } catch let error as RecordingError {
                self.stopElapsedTimer()
                self.tearDownRecordingHUD()
                self.tearDownCameraPiP()
                self.phase = .idle
                self.presentRecordingError(error)
            } catch {
                self.stopElapsedTimer()
                self.tearDownRecordingHUD()
                self.tearDownCameraPiP()
                self.phase = .idle
                self.presentGenericAlert(error.localizedDescription)
            }
        }
    }

    // MARK: - Camera PiP

    func refreshCameraIfPiPActive() {
        guard let activePiP = pipPanel else { return }
        activePiP.updateStatusText("正在切换摄像头…")
        pipGeneration &+= 1
        let gen = pipGeneration
        cameraManager.start { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.pipGeneration == gen, let pip = self.pipPanel else { return }
                switch result {
                case .success:
                    pip.updateStatusText(nil)
                    pip.applyMirroring()
                case .failure(let error):
                    self.closeCameraPiPIfNeeded()
                    self.presentGenericAlert(error.localizedDescription)
                }
            }
        }
    }

    func closeCameraPiPIfNeeded() {
        guard pipPanel != nil else { return }
        options.enableCameraPiP = false
        options.save()
        tearDownCameraPiP()
        controlBar?.updatePiPState(false)
        for w in selectionWindows {
            w.canvasView.updateOptions(options)
        }
    }

    private func setCameraPiPEnabled(_ enabled: Bool, anchorRegion: CGRect?) {
        if !enabled {
            tearDownCameraPiP()
            return
        }

        onWillUseCameraForPiP?()
        pipGeneration &+= 1
        let gen = pipGeneration

        Task { @MainActor [weak self] in
            guard let self else { return }
            let granted = await CameraManager.requestPermission()
            guard self.pipGeneration == gen else { return }
            guard granted else {
                self.options.enableCameraPiP = false
                self.options.save()
                self.controlBar?.updatePiPState(false)
                for w in self.selectionWindows {
                    w.canvasView.updateOptions(self.options)
                }
                self.presentGenericAlert(CameraError.permissionDenied.localizedDescription)
                return
            }

            let panel = CameraPiPPanel(session: self.cameraManager.session, anchorRegion: anchorRegion)
            panel.updateStatusText("正在打开摄像头…")
            panel.onClose = { [weak self] in
                self?.closeCameraPiPIfNeeded()
            }
            self.pipPanel = panel
            // Keep PiP strictly above selection overlay while framing, and above normal apps while recording
            panel.level = self.selectionWindows.isEmpty
                ? .floating
                : NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
            panel.orderFrontRegardless()

            self.cameraManager.start { [weak self] result in
                Task { @MainActor [weak self] in
                    guard let self, self.pipGeneration == gen, let activePiP = self.pipPanel else { return }
                    switch result {
                    case .success:
                        activePiP.updateStatusText(nil)
                        activePiP.applyMirroring()
                    case .failure(let error):
                        self.closeCameraPiPIfNeeded()
                        self.presentGenericAlert(error.localizedDescription)
                    }
                }
            }
        }
    }

    private func tearDownCameraPiP() {
        pipGeneration &+= 1
        if let pipPanel {
            pipPanel.orderOut(nil)
            self.pipPanel = nil
            cameraManager.stop()
        }
    }

    // MARK: - Preview & Cleanup

    private func presentPreview(for completed: CompletedRecording) {
        let panel = RecordingPreviewPanel(recording: completed)
        panel.onClose = { [weak self] in
            guard let self else { return }
            self.previewPanel = nil
            self.phase = .idle
            self.activeRegion = nil
            self.restorePreviousApp()
        }
        self.previewPanel = panel
        phase = .previewing
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    private func handleUnexpectedStreamError(_ error: Error) {
        guard phase.isActivelyCapturing else { return }
        stopElapsedTimer()
        tearDownRecordingHUD()
        tearDownCameraPiP()
        phase = .idle
        Task { [engine] in
            await engine.cancel()
        }
        presentGenericAlert("录屏流意外中断：\(error.localizedDescription)")
    }

    private func currentElapsedSeconds() -> TimeInterval {
        if isPaused {
            return accumulatedElapsed
        }
        guard let start = activeSegmentStartDate else {
            return accumulatedElapsed
        }
        return accumulatedElapsed + Date().timeIntervalSince(start)
    }

    private func startElapsedTimer() {
        stopElapsedTimer()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.phase.isActivelyCapturing else { return }
                let elapsed = self.currentElapsedSeconds()
                self.controlBar?.updateElapsed(elapsed, paused: self.isPaused)
                self.phase = self.isPaused ? .paused(elapsed: elapsed) : .recording(elapsed: elapsed)
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    private func tearDownSelectionWindows() {
        let windows = selectionWindows
        selectionWindows.removeAll()
        for w in windows {
            w.orderOut(nil)
        }
        if let pipPanel {
            pipPanel.level = .floating
        }
        NSCursor.arrow.set()
    }

    private func tearDownRecordingHUD() {
        controlBar?.stopTimers()
        controlBar?.orderOut(nil)
        controlBar = nil
        borderWindow?.orderOut(nil)
        borderWindow = nil
    }

    private func restorePreviousApp() {
        if let prev = previousApp, !prev.isTerminated {
            prev.activate()
        }
        previousApp = nil
    }

    private func presentRecordingError(_ error: RecordingError) {
        if case .screenPermissionDenied(let systemPromptShown) = error, systemPromptShown {
            // macOS already presented its native consent dialog; stay silent to avoid double alerts.
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Lanblip 录屏"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning

        switch error {
        case .screenPermissionDenied:
            alert.addButton(withTitle: "打开系统设置")
            alert.addButton(withTitle: "好")
            if alert.runModal() == .alertFirstButtonReturn {
                ScreenCaptureEngine.openScreenRecordingSettings()
            }
        case .microphonePermissionDenied:
            alert.addButton(withTitle: "打开系统设置")
            alert.addButton(withTitle: "好")
            if alert.runModal() == .alertFirstButtonReturn {
                ScreenRecordingEngine.openMicrophoneSettings()
            }
        default:
            alert.addButton(withTitle: "好")
            alert.runModal()
        }
    }

    private func presentGenericAlert(_ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Lanblip 录屏"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}
