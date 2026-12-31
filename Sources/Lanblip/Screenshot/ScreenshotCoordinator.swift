import AppKit
import UniformTypeIdentifiers

@MainActor
final class ScreenshotCoordinator {
    var onPinImage: ((Data, NSRect) -> Void)?
    var onRecordRegion: ((RecordingRegion) -> Void)?
    var onSessionEnded: (() -> Void)?

    private var overlayWindows: [ScreenshotOverlayWindow] = []
    private var previousApp: NSRunningApplication?
    private var isLaunching = false

    var isActive: Bool {
        isLaunching || !overlayWindows.isEmpty
    }

    func toggle() {
        if isActive {
            cancel()
        } else {
            start()
        }
    }

    func start() {
        guard !isActive else { return }
        isLaunching = true

        let front = NSWorkspace.shared.frontmostApplication
        if front?.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousApp = front
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let showsCursor = AppPreferences.shared.includeCursorInScreenshot
                let capturedDisplays = try await ScreenCaptureEngine.captureAllDisplays(showsCursor: showsCursor)
                guard self.isLaunching else { return }
                self.isLaunching = false
                self.presentOverlays(for: capturedDisplays)
            } catch let error as ScreenCaptureError {
                self.isLaunching = false
                self.presentPermissionOrErrorAlert(error)
                self.restorePreviousApp()
                self.onSessionEnded?()
            } catch {
                self.isLaunching = false
                self.presentGenericErrorAlert(error.localizedDescription)
                self.restorePreviousApp()
                self.onSessionEnded?()
            }
        }
    }

    func cancel() {
        isLaunching = false
        tearDownOverlays()
        restorePreviousApp()
        onSessionEnded?()
    }

    private func presentOverlays(for displays: [CapturedDisplay]) {
        let mouseLocation = NSEvent.mouseLocation
        var activeWindow: ScreenshotOverlayWindow?

        for display in displays {
            let window = ScreenshotOverlayWindow(display: display)
            let canvas = window.canvasView

            canvas.onDidBecomeActiveDisplay = { [weak self, weak window] in
                guard let self, let window else { return }
                for other in self.overlayWindows where other !== window {
                    other.canvasView.clearToIdle()
                }
            }

            canvas.onCopySelection = { [weak self] display, rect, annotations, mosaicCache in
                self?.handleCopy(display: display, rect: rect, annotations: annotations, mosaicCache: mosaicCache)
            }

            canvas.onRecordSelection = { [weak self] display, rect in
                self?.handleRecord(display: display, rect: rect)
            }

            canvas.onPinSelection = { [weak self] display, rect, annotations, mosaicCache in
                self?.handlePin(display: display, rect: rect, annotations: annotations, mosaicCache: mosaicCache)
            }

            canvas.onSaveSelection = { [weak self] display, rect, annotations, mosaicCache in
                self?.handleSave(display: display, rect: rect, annotations: annotations, mosaicCache: mosaicCache)
            }

            canvas.onCopyColor = { [weak self] colorString in
                self?.handleCopyColor(colorString)
            }

            canvas.onCancel = { [weak self] in
                self?.cancel()
            }

            overlayWindows.append(window)
            if display.screenFrame.contains(mouseLocation) {
                activeWindow = window
            }
        }

        NSApp.activate(ignoringOtherApps: true)
        for window in overlayWindows {
            window.orderFrontRegardless()
        }

        let targetWindow = activeWindow ?? overlayWindows.first
        if let targetWindow {
            targetWindow.makeKeyAndOrderFront(nil)
            targetWindow.makeFirstResponder(targetWindow.canvasView)
            targetWindow.canvasView.updateInitialHover(mouseInScreen: mouseLocation)
        }
        NSCursor.crosshair.set()
    }

    private func handleCopy(
        display: CapturedDisplay,
        rect: CGRect,
        annotations: [ScreenshotAnnotation],
        mosaicCache: MosaicImageCache
    ) {
        guard let pngData = AnnotationRenderer.renderFinalPNG(
            display: display,
            selectionRect: rect,
            annotations: annotations,
            mosaicCache: mosaicCache
        ) else {
            cancel()
            return
        }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setData(pngData, forType: .png)

        tearDownOverlays()
        restorePreviousApp()
        if AppPreferences.shared.playSoundOnCopy {
            NSSound(named: NSSound.Name("Tink"))?.play()
        }
        if AppPreferences.shared.showHUDOnCopy {
            CopyFeedbackHUD.shared.show(message: "截图已复制到剪贴板")
        }
        onSessionEnded?()
    }

    private func handleRecord(display: CapturedDisplay, rect: CGRect) {
        let region = RecordingRegion(
            displayID: display.displayID,
            screenFrame: display.screenFrame,
            backingScaleFactor: display.backingScaleFactor,
            localRect: rect
        )
        tearDownOverlays()
        previousApp = nil
        onSessionEnded?()
        onRecordRegion?(region)
    }

    private func handlePin(
        display: CapturedDisplay,
        rect: CGRect,
        annotations: [ScreenshotAnnotation],
        mosaicCache: MosaicImageCache
    ) {
        guard let pngData = AnnotationRenderer.renderFinalPNG(
            display: display,
            selectionRect: rect,
            annotations: annotations,
            mosaicCache: mosaicCache
        ) else {
            cancel()
            return
        }

        let exactScreenRect = CGRect(
            x: display.screenFrame.origin.x + rect.origin.x,
            y: display.screenFrame.origin.y + rect.origin.y,
            width: rect.width,
            height: rect.height
        )

        tearDownOverlays()
        onPinImage?(pngData, exactScreenRect)
        restorePreviousApp()
        onSessionEnded?()
    }

    private func handleSave(
        display: CapturedDisplay,
        rect: CGRect,
        annotations: [ScreenshotAnnotation],
        mosaicCache: MosaicImageCache
    ) {
        guard let pngData = AnnotationRenderer.renderFinalPNG(
            display: display,
            selectionRect: rect,
            annotations: annotations,
            mosaicCache: mosaicCache
        ) else {
            cancel()
            return
        }

        tearDownOverlays()

        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = [.png]
        savePanel.directoryURL = AppPreferences.shared.resolvedSaveDirectoryURL
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        savePanel.nameFieldStringValue = "Lanblip-Screenshot-\(formatter.string(from: Date())).png"

        NSApp.activate(ignoringOtherApps: true)
        if savePanel.runModal() == .OK, let url = savePanel.url {
            try? pngData.write(to: url, options: .atomic)
        }

        restorePreviousApp()
        onSessionEnded?()
    }

    private func handleCopyColor(_ colorString: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(colorString, forType: .string)

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 320_000_000)
            guard let self, !self.overlayWindows.isEmpty else { return }
            self.tearDownOverlays()
            self.restorePreviousApp()
            self.onSessionEnded?()
        }
    }

    private func tearDownOverlays() {
        let windows = overlayWindows
        overlayWindows.removeAll()
        for window in windows {
            window.orderOut(nil)
        }
        NSCursor.arrow.set()
    }

    private func restorePreviousApp() {
        if let prev = previousApp, !prev.isTerminated {
            prev.activate()
        }
        previousApp = nil
    }

    private func presentPermissionOrErrorAlert(_ error: ScreenCaptureError) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Lanblip 截屏"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning

        if case .permissionDenied = error {
            alert.addButton(withTitle: "打开系统设置")
            alert.addButton(withTitle: "好")
            if alert.runModal() == .alertFirstButtonReturn {
                ScreenCaptureEngine.openScreenRecordingSettings()
            }
        } else {
            alert.addButton(withTitle: "好")
            alert.runModal()
        }
    }

    private func presentGenericErrorAlert(_ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Lanblip 截屏"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}
