import AppKit
import AVFoundation
import CoreGraphics
import UniformTypeIdentifiers

@MainActor
final class RecordingPreviewPanel: NSPanel {
    var onClose: (() -> Void)?

    private struct ExportCacheKey: Hashable {
        let format: RecordingExportFormat
        let editPlan: VideoEditPlan
        let gifSettings: GifExportSettings
        let mp4Settings: Mp4ExportSettings
    }

    private let recording: CompletedRecording
    private let player: AVPlayer
    private let playerLayer: AVPlayerLayer
    private var timeObserverToken: Any?

    private var format: RecordingExportFormat = .gif
    private var gifSettings = GifExportSettings()
    private var mp4Settings = Mp4ExportSettings()
    private var editPlan: VideoEditPlan
    private var undoStack: [VideoEditPlan] = []
    private var selectedSegmentID: UUID?
    private var currentPlayheadSeconds: Double = 0
    private var isCropping = false
    private var isPlaying = true
    private var isMuted = false

    private var exportCache: [ExportCacheKey: ExportedArtifact] = [:]
    private var currentArtifact: ExportedArtifact?
    private var activeExportTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var thumbnailTask: Task<Void, Never>?
    private var copiedURLsToPreserve: Set<URL> = []

    // UI Elements
    private let viewportView: EditableVideoViewportView
    private let playOverlayBadge = NSImageView()
    private let muteButton = PreviewMiniIconButton(symbolName: "speaker.wave.2.fill", toolTip: "预览静音切换")
    private let toastContainer = NSView()
    private let toastLabel = NSTextField(labelWithString: "")

    private let metaLabel = NSTextField(labelWithString: "")
    private let formatControl = NSSegmentedControl(labels: ["GIF", "MP4"], trackingMode: .selectOne, target: nil, action: nil)

    // Mini-edit toolbar & filmstrip timeline
    private let editBarStack = NSStackView()
    private let timelineView: FilmstripTimelineView
    private let trimTimeLabel = NSTextField(labelWithString: "")

    private let settingsStack = NSStackView()
    private let draggableChip = DraggableArtifactChip()
    private let saveButton = PreviewActionButton(title: "另存为", symbolName: "square.and.arrow.down", isPrimary: false)
    private let copyButton = PreviewActionButton(title: "复制文件", symbolName: "doc.on.doc", isPrimary: true)

    init(recording: CompletedRecording) {
        self.recording = recording
        let initialPlan = VideoEditPlan.initial(totalDuration: recording.duration)
        self.editPlan = initialPlan
        self.selectedSegmentID = initialPlan.segments.first?.id
        self.player = AVPlayer(url: recording.sourceURL)
        self.playerLayer = AVPlayerLayer(player: player)
        self.viewportView = EditableVideoViewportView(
            playerLayer: playerLayer,
            videoPixelSize: recording.pixelSize
        )
        self.timelineView = FilmstripTimelineView(editPlan: initialPlan)

        let prefs = AppPreferences.shared
        self.format = prefs.lastExportFormat
        self.gifSettings = GifExportSettings(
            fps: prefs.lastGifFPS,
            maxWidth: prefs.lastGifMaxWidth,
            speed: prefs.lastGifSpeed,
            enginePreference: prefs.lastGifEnginePreference
        )
        self.mp4Settings = Mp4ExportSettings(
            speed: prefs.lastMp4Speed,
            includeAudio: true
        )

        if let maxW = self.gifSettings.maxWidth, recording.pixelSize.width <= CGFloat(maxW) {
            self.gifSettings.maxWidth = nil
        }

        let panelSize = Self.computePanelSize(for: recording.pixelSize)
        super.init(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        acceptsMouseMovedEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        setupUI(panelSize: panelSize)
        setupPlayer()
        centerOnActiveScreen()
        rebuildEditBar()
        rebuildSettingsRow()
        updateMetaAndTimeLabels()
        loadFilmstripThumbnails()
        scheduleAutoExport(immediate: true)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func cleanupAndClose() {
        debounceTask?.cancel()
        activeExportTask?.cancel()
        thumbnailTask?.cancel()
        player.pause()
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
        }

        for (_, artifact) in exportCache where !copiedURLsToPreserve.contains(artifact.fileURL) {
            RecordingTempStorage.removeFileIfExists(artifact.fileURL)
        }
        exportCache.removeAll()
        if !copiedURLsToPreserve.contains(recording.sourceURL) {
            RecordingTempStorage.removeFileIfExists(recording.sourceURL)
        }

        orderOut(nil)
        onClose?()
    }

    // MARK: - Layout & UI

    private static func computePanelSize(for pixelSize: CGSize) -> NSSize {
        let aspect = max(pixelSize.width, 1) / max(pixelSize.height, 1)
        let maxVideoW: CGFloat = 700
        let maxVideoH: CGFloat = 430
        let minPanelW: CGFloat = 600

        var videoW: CGFloat
        var videoH: CGFloat
        if maxVideoW / aspect <= maxVideoH {
            videoW = maxVideoW
            videoH = (maxVideoW / aspect).rounded()
        } else {
            videoH = maxVideoH
            videoW = (maxVideoH * aspect).rounded()
        }
        videoH = max(videoH, 210)
        let panelW = max(videoW + 28, minPanelW)
        let chromeH: CGFloat = 44 + 34 + 54 + 36 + 52 + 44
        return NSSize(width: panelW.rounded(), height: (videoH + chromeH).rounded())
    }

    private func setupUI(panelSize: NSSize) {
        let root = NSVisualEffectView(frame: NSRect(origin: .zero, size: panelSize))
        root.material = .hudWindow
        root.blendingMode = .behindWindow
        root.state = .active
        root.wantsLayer = true
        root.layer?.cornerRadius = 13
        root.layer?.masksToBounds = true
        root.layer?.borderWidth = 0.75
        root.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        // 1. Header bar
        formatControl.selectedSegment = (format == .gif) ? 0 : 1
        formatControl.segmentStyle = .rounded
        formatControl.controlSize = .small
        formatControl.target = self
        formatControl.action = #selector(handleFormatChanged)
        formatControl.translatesAutoresizingMaskIntoConstraints = false

        metaLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        metaLabel.textColor = NSColor.white.withAlphaComponent(0.76)
        metaLabel.translatesAutoresizingMaskIntoConstraints = false

        let closeBtn = PreviewMiniIconButton(symbolName: "xmark", toolTip: "关闭预览 (Esc)")
        closeBtn.onClick = { [weak self] in self?.cleanupAndClose() }

        let headerSpacer = NSView()
        headerSpacer.translatesAutoresizingMaskIntoConstraints = false
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let headerStack = NSStackView(views: [formatControl, metaLabel, headerSpacer, closeBtn])
        headerStack.orientation = .horizontal
        headerStack.alignment = .centerY
        headerStack.spacing = 10
        headerStack.translatesAutoresizingMaskIntoConstraints = false

        // 2. Editable video + crop viewport
        viewportView.translatesAutoresizingMaskIntoConstraints = false
        viewportView.onClickTogglePlay = { [weak self] in self?.togglePlayPause() }
        viewportView.onCropDragging = { [weak self] liveCrop in
            guard let self else { return }
            self.editPlan.crop = liveCrop
            self.updateMetaAndTimeLabels()
        }
        viewportView.onCropCommitted = { [weak self] previousCrop, nextCrop in
            guard let self else { return }
            if previousCrop != nextCrop {
                var snapshot = self.editPlan
                snapshot.crop = previousCrop
                self.pushUndo(snapshot)
                self.editPlan.crop = nextCrop
                self.rebuildEditBar()
                self.updateMetaAndTimeLabels()
                self.scheduleAutoExport(immediate: false)
            }
        }

        let playCfg = NSImage.SymbolConfiguration(pointSize: 28, weight: .semibold)
        playOverlayBadge.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "播放")?
            .withSymbolConfiguration(playCfg)
        playOverlayBadge.contentTintColor = NSColor.white.withAlphaComponent(0.9)
        playOverlayBadge.wantsLayer = true
        playOverlayBadge.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        playOverlayBadge.layer?.cornerRadius = 26
        playOverlayBadge.alphaValue = 0
        playOverlayBadge.translatesAutoresizingMaskIntoConstraints = false
        viewportView.addSubview(playOverlayBadge)

        muteButton.isHidden = !recording.hasAudio
        muteButton.onClick = { [weak self] in self?.toggleMute() }
        viewportView.addSubview(muteButton)

        toastContainer.wantsLayer = true
        toastContainer.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
        toastContainer.layer?.cornerRadius = 7
        toastContainer.layer?.borderWidth = 0.5
        toastContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor
        toastContainer.alphaValue = 0
        toastContainer.translatesAutoresizingMaskIntoConstraints = false

        toastLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        toastLabel.textColor = .white
        toastLabel.translatesAutoresizingMaskIntoConstraints = false
        toastContainer.addSubview(toastLabel)
        viewportView.addSubview(toastContainer)

        // 3. Compact mini-edit bar
        editBarStack.orientation = .horizontal
        editBarStack.alignment = .centerY
        editBarStack.spacing = 6
        editBarStack.translatesAutoresizingMaskIntoConstraints = false

        // 4. Filmstrip timeline row
        timelineView.translatesAutoresizingMaskIntoConstraints = false
        timelineView.selectedSegmentID = selectedSegmentID
        timelineView.onBeginTrimDrag = { [weak self] in
            guard let self else { return }
            self.pushUndo(self.editPlan)
        }
        timelineView.onTrimChanged = { [weak self] nextTrim, activeHandleTime in
            guard let self else { return }
            self.editPlan.trim = nextTrim
            self.timelineView.updateEditPlan(self.editPlan, selectedSegmentID: self.selectedSegmentID)
            self.updateMetaAndTimeLabels()
            self.rebuildEditBar()
            if let seekTo = activeHandleTime {
                self.seekPlayhead(to: seekTo)
            }
            self.scheduleAutoExport(immediate: false)
        }
        timelineView.onSelectAndScrub = { [weak self] segID, targetTime in
            guard let self else { return }
            self.selectedSegmentID = segID
            self.timelineView.selectedSegmentID = segID
            self.seekPlayhead(to: targetTime)
            self.rebuildEditBar()
        }
        timelineView.onDoubleClickSegment = { [weak self] segID in
            guard let self else { return }
            self.selectedSegmentID = segID
            self.handleToggleDeleteSelectedSegment()
        }

        trimTimeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        trimTimeLabel.textColor = NSColor.white.withAlphaComponent(0.74)
        trimTimeLabel.alignment = .right
        trimTimeLabel.translatesAutoresizingMaskIntoConstraints = false

        let timelineRow = NSStackView(views: [timelineView, trimTimeLabel])
        timelineRow.orientation = .horizontal
        timelineRow.alignment = .centerY
        timelineRow.spacing = 10
        timelineRow.translatesAutoresizingMaskIntoConstraints = false

        // 5. Format settings row
        settingsStack.orientation = .horizontal
        settingsStack.alignment = .centerY
        settingsStack.spacing = 8
        settingsStack.translatesAutoresizingMaskIntoConstraints = false

        // 6. Bottom export & drag bar
        draggableChip.translatesAutoresizingMaskIntoConstraints = false
        draggableChip.onDragStarted = { [weak self] url in
            self?.copiedURLsToPreserve.insert(url)
        }

        saveButton.onClick = { [weak self] in self?.handleSave() }
        copyButton.onClick = { [weak self] in self?.handleCopy() }

        let bottomSpacer = NSView()
        bottomSpacer.translatesAutoresizingMaskIntoConstraints = false
        bottomSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let actionStack = NSStackView(views: [draggableChip, bottomSpacer, saveButton, copyButton])
        actionStack.orientation = .horizontal
        actionStack.alignment = .centerY
        actionStack.spacing = 8
        actionStack.translatesAutoresizingMaskIntoConstraints = false

        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(headerStack)
        root.addSubview(viewportView)
        root.addSubview(editBarStack)
        root.addSubview(timelineRow)
        root.addSubview(settingsStack)
        root.addSubview(divider)
        root.addSubview(actionStack)

        NSLayoutConstraint.activate([
            headerStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            headerStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            headerStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            headerStack.heightAnchor.constraint(equalToConstant: 28),

            viewportView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            viewportView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            viewportView.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 10),
            viewportView.bottomAnchor.constraint(equalTo: editBarStack.topAnchor, constant: -8),

            playOverlayBadge.centerXAnchor.constraint(equalTo: viewportView.centerXAnchor),
            playOverlayBadge.centerYAnchor.constraint(equalTo: viewportView.centerYAnchor),
            playOverlayBadge.widthAnchor.constraint(equalToConstant: 52),
            playOverlayBadge.heightAnchor.constraint(equalToConstant: 52),

            muteButton.trailingAnchor.constraint(equalTo: viewportView.trailingAnchor, constant: -10),
            muteButton.bottomAnchor.constraint(equalTo: viewportView.bottomAnchor, constant: -10),

            toastLabel.leadingAnchor.constraint(equalTo: toastContainer.leadingAnchor, constant: 10),
            toastLabel.trailingAnchor.constraint(equalTo: toastContainer.trailingAnchor, constant: -10),
            toastLabel.topAnchor.constraint(equalTo: toastContainer.topAnchor, constant: 4),
            toastLabel.bottomAnchor.constraint(equalTo: toastContainer.bottomAnchor, constant: -4),
            toastContainer.centerXAnchor.constraint(equalTo: viewportView.centerXAnchor),
            toastContainer.bottomAnchor.constraint(equalTo: viewportView.bottomAnchor, constant: -12),

            editBarStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            editBarStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            editBarStack.bottomAnchor.constraint(equalTo: timelineRow.topAnchor, constant: -6),
            editBarStack.heightAnchor.constraint(equalToConstant: 26),

            timelineRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            timelineRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            timelineRow.bottomAnchor.constraint(equalTo: settingsStack.topAnchor, constant: -10),
            timelineRow.heightAnchor.constraint(equalToConstant: 44),
            timelineView.heightAnchor.constraint(equalToConstant: 42),
            trimTimeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 106),

            settingsStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            settingsStack.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -14),
            settingsStack.bottomAnchor.constraint(equalTo: divider.topAnchor, constant: -10),
            settingsStack.heightAnchor.constraint(equalToConstant: 28),

            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            divider.bottomAnchor.constraint(equalTo: actionStack.topAnchor, constant: -10),
            divider.heightAnchor.constraint(equalToConstant: 1),

            actionStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            actionStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            actionStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            actionStack.heightAnchor.constraint(equalToConstant: 34),
        ])

        contentView = root
    }

    // MARK: - Playback & Multi-Segment Skip Engine

    private var currentGlobalSpeed: Double {
        format == .gif ? gifSettings.speed : mp4Settings.speed
    }

    private func setupPlayer() {
        player.actionAtItemEnd = .none
        player.isMuted = isMuted
        applyPlaybackRate(for: 0)

        let interval = CMTime(seconds: 0.03, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let sec = CMTimeGetSeconds(time)
                guard sec.isFinite else { return }
                self.currentPlayheadSeconds = sec
                self.timelineView.playheadSeconds = sec

                guard self.isPlaying else { return }
                let slices = self.editPlan.activeSlices(globalSpeed: self.currentGlobalSpeed)
                guard let firstSlice = slices.first else { return }

                if let active = slices.first(where: { sec >= $0.startSeconds - 0.03 && sec < $0.endSeconds - 0.025 }) {
                    let targetRate = Float(active.effectiveSpeed)
                    if abs(self.player.rate - targetRate) > 0.02 {
                        self.player.rate = targetRate
                    }
                } else {
                    // Jump cleanly over deleted gap or loop back to the first active slice
                    let nextSlice = slices.first(where: { $0.startSeconds > sec + 0.01 }) ?? firstSlice
                    self.seekPlayhead(to: nextSlice.startSeconds)
                    self.player.playImmediately(atRate: Float(nextSlice.effectiveSpeed))
                }
            }
        }
    }

    private func seekPlayhead(to seconds: Double) {
        let clamped = min(max(seconds, 0), recording.duration)
        currentPlayheadSeconds = clamped
        timelineView.playheadSeconds = clamped
        player.seek(
            to: CMTime(seconds: clamped, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    private func applyPlaybackRate(for seconds: Double) {
        guard isPlaying else {
            player.pause()
            return
        }
        let slices = editPlan.activeSlices(globalSpeed: currentGlobalSpeed)
        let rate: Double
        if let active = slices.first(where: { seconds >= $0.startSeconds - 0.03 && seconds <= $0.endSeconds + 0.03 }) {
            rate = active.effectiveSpeed
        } else if let first = slices.first {
            seekPlayhead(to: first.startSeconds)
            rate = first.effectiveSpeed
        } else {
            rate = currentGlobalSpeed
        }
        player.playImmediately(atRate: Float(rate))
    }

    private func togglePlayPause() {
        isPlaying.toggle()
        applyPlaybackRate(for: currentPlayheadSeconds)
        playOverlayBadge.alphaValue = isPlaying ? 0 : 1
    }

    private func toggleMute() {
        isMuted.toggle()
        player.isMuted = isMuted
        muteButton.updateSymbol(isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
    }

    // MARK: - Filmstrip Thumbnail Extraction

    private func loadFilmstripThumbnails() {
        let url = recording.sourceURL
        let duration = recording.duration
        let thumbCount = 12

        thumbnailTask = Task.detached(priority: .utility) {
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 140, height: 84)
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.12, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = CMTime(seconds: 0.12, preferredTimescale: 600)

            var images: [CGImage] = []
            images.reserveCapacity(thumbCount)
            for i in 0..<thumbCount {
                if Task.isCancelled { return }
                let ratio = (Double(i) + 0.5) / Double(thumbCount)
                let t = CMTime(seconds: duration * ratio, preferredTimescale: 600)
                if let result = try? await generator.image(at: t) {
                    images.append(result.image)
                }
            }
            guard !Task.isCancelled, !images.isEmpty else { return }
            let captured = images
            await MainActor.run { [weak self] in
                self?.timelineView.thumbnails = captured
            }
        }
    }

    // MARK: - Mini-Edit Actions & Toolbar

    private func pushUndo(_ snapshot: VideoEditPlan) {
        undoStack.append(snapshot)
        if undoStack.count > 30 {
            undoStack.removeFirst()
        }
    }

    private func handleSplitAtPlayhead() {
        let snapshot = editPlan
        guard let newRightID = editPlan.split(at: currentPlayheadSeconds) else {
            showToast("请将播放头拖到片段中间再分割")
            return
        }
        pushUndo(snapshot)
        selectedSegmentID = newRightID
        syncAfterEdit(toast: "已分割为 \(editPlan.segments.count) 段")
    }

    private func handleToggleDeleteSelectedSegment() {
        let targetID = selectedSegmentID
            ?? editPlan.segments.first(where: { currentPlayheadSeconds >= $0.startSeconds && currentPlayheadSeconds <= $0.endSeconds })?.id
        guard let targetID else { return }
        let snapshot = editPlan
        let wasDeleted = editPlan.segments.first(where: { $0.id == targetID })?.isDeleted ?? false
        guard editPlan.toggleDelete(segmentID: targetID) else {
            showToast("至少需要保留一段视频")
            return
        }
        pushUndo(snapshot)
        syncAfterEdit(toast: wasDeleted ? "已恢复该片段" : "已剔除该片段（导出和预览自动跳过）")
    }

    private func handleSetSelectedSegmentSpeed(_ speed: Double) {
        guard let targetID = selectedSegmentID else { return }
        let snapshot = editPlan
        guard editPlan.setSpeed(speed, for: targetID) else { return }
        pushUndo(snapshot)
        applyPlaybackRate(for: currentPlayheadSeconds)
        syncAfterEdit(toast: String(format: "当前片段倍速 %.0fx", speed))
    }

    private func handleToggleCropMode() {
        isCropping.toggle()
        viewportView.setCropping(isCropping, cropRect: editPlan.crop)
        rebuildEditBar()
        if isCropping {
            showToast("拖动白框裁切画面 · 再次点「完成裁剪」或按 Enter 应用")
        }
    }

    private func handleResetCrop() {
        guard !editPlan.crop.isFullFrame else { return }
        pushUndo(editPlan)
        editPlan.crop = .full
        viewportView.setCropping(isCropping, cropRect: .full)
        syncAfterEdit(toast: "已还原画面裁剪")
    }

    private func handleUndo() {
        guard let prev = undoStack.popLast() else { return }
        editPlan = prev
        if let sel = selectedSegmentID, !editPlan.segments.contains(where: { $0.id == sel }) {
            selectedSegmentID = editPlan.segments.first?.id
        }
        viewportView.setCropping(isCropping, cropRect: editPlan.crop)
        syncAfterEdit(toast: "已撤销")
    }

    private func handleResetAllEdits() {
        guard editPlan.hasEdits else { return }
        pushUndo(editPlan)
        editPlan = VideoEditPlan.initial(totalDuration: recording.duration)
        selectedSegmentID = editPlan.segments.first?.id
        isCropping = false
        viewportView.setCropping(false, cropRect: .full)
        syncAfterEdit(toast: "已重置全部剪辑")
    }

    private func syncAfterEdit(toast: String?) {
        timelineView.updateEditPlan(editPlan, selectedSegmentID: selectedSegmentID)
        viewportView.updateCrop(editPlan.crop)
        rebuildEditBar()
        updateMetaAndTimeLabels()
        applyPlaybackRate(for: currentPlayheadSeconds)
        scheduleAutoExport(immediate: false)
        if let toast {
            showToast(toast)
        }
    }

    private func rebuildEditBar() {
        for view in editBarStack.arrangedSubviews {
            editBarStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        let selectedSeg = editPlan.segments.first(where: { $0.id == selectedSegmentID })

        let splitBtn = MiniEditToolButton(
            symbolName: "scissors",
            title: "分割",
            toolTip: "在当前播放头处分割片段 (B)",
            isActive: false,
            isEnabled: true
        ) { [weak self] in
            self?.handleSplitAtPlayhead()
        }
        editBarStack.addArrangedSubview(splitBtn)

        let isSelectedDeleted = selectedSeg?.isDeleted ?? false
        let canToggleDelete: Bool = {
            guard let id = selectedSeg?.id else { return false }
            if isSelectedDeleted { return true }
            var test = editPlan
            return test.toggleDelete(segmentID: id)
        }()

        let deleteBtn = MiniEditToolButton(
            symbolName: isSelectedDeleted ? "arrow.uturn.up" : "trash",
            title: isSelectedDeleted ? "恢复段" : "删段",
            toolTip: isSelectedDeleted ? "恢复选中的已剔除片段 (⌫)" : "剔除选中的片段 (⌫ / 双击片段)",
            isActive: isSelectedDeleted,
            isDestructive: !isSelectedDeleted && canToggleDelete,
            isEnabled: canToggleDelete
        ) { [weak self] in
            self?.handleToggleDeleteSelectedSegment()
        }
        editBarStack.addArrangedSubview(deleteBtn)

        // Per-segment speed control appears once split (keeps UI ultra-clean before splitting!)
        if editPlan.segments.count > 1, let seg = selectedSeg, !seg.isDeleted {
            let speedLabel = makeSettingLabel("段速")
            editBarStack.addArrangedSubview(speedLabel)

            let segSpeeds: [Double] = [1.0, 2.0, 4.0]
            let segIdx = segSpeeds.firstIndex(where: { abs($0 - seg.speed) < 0.05 }) ?? 0
            let segSpeedGroup = makePillGroup(
                items: ["1x", "2x", "4x"],
                selectedIndex: segIdx
            ) { [weak self] idx in
                self?.handleSetSelectedSegmentSpeed(segSpeeds[idx])
            }
            editBarStack.addArrangedSubview(segSpeedGroup)
        }

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        editBarStack.addArrangedSubview(spacer)

        let cropBtn = MiniEditToolButton(
            symbolName: "crop",
            title: isCropping ? "完成裁剪" : (editPlan.crop.isFullFrame ? "裁剪画面" : "已裁剪"),
            toolTip: "裁切视频画面多余边缘 (C)",
            isActive: isCropping || !editPlan.crop.isFullFrame,
            isEnabled: true
        ) { [weak self] in
            self?.handleToggleCropMode()
        }
        editBarStack.addArrangedSubview(cropBtn)

        if !editPlan.crop.isFullFrame && isCropping {
            let resetCropBtn = MiniEditToolButton(
                symbolName: "arrow.counterclockwise",
                title: "还原画面",
                toolTip: "取消画面裁切",
                isActive: false,
                isEnabled: true
            ) { [weak self] in
                self?.handleResetCrop()
            }
            editBarStack.addArrangedSubview(resetCropBtn)
        }

        let undoBtn = MiniEditToolButton(
            symbolName: "arrow.uturn.backward",
            title: nil,
            toolTip: "撤销上一步剪辑 (⌘Z)",
            isActive: false,
            isEnabled: !undoStack.isEmpty
        ) { [weak self] in
            self?.handleUndo()
        }
        editBarStack.addArrangedSubview(undoBtn)

        if editPlan.hasEdits {
            let resetAllBtn = MiniEditToolButton(
                symbolName: nil,
                title: "重置",
                toolTip: "清除所有分割、删段、变速与裁剪",
                isActive: false,
                isEnabled: true
            ) { [weak self] in
                self?.handleResetAllEdits()
            }
            editBarStack.addArrangedSubview(resetAllBtn)
        }
    }

    // MARK: - Settings Row

    private func rebuildSettingsRow() {
        for view in settingsStack.arrangedSubviews {
            settingsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        switch format {
        case .gif:
            settingsStack.addArrangedSubview(makeSettingLabel("帧率"))
            let fpsChoices = [10, 15, 20, 24]
            let fpsGroup = makePillGroup(
                items: fpsChoices.map { "\($0)" },
                selectedIndex: fpsChoices.firstIndex(of: gifSettings.fps) ?? 1
            ) { [weak self] idx in
                guard let self else { return }
                self.gifSettings.fps = fpsChoices[idx]
                AppPreferences.shared.lastGifFPS = fpsChoices[idx]
                self.rebuildSettingsRow()
                self.scheduleAutoExport(immediate: false)
            }
            settingsStack.addArrangedSubview(fpsGroup)

            settingsStack.addArrangedSubview(makeSettingLabel("尺寸"))
            let widthChoices: [(String, Int?)] = [("原始", nil), ("1280", 1280), ("960", 960), ("640", 640)]
            let selectedWidthIdx = widthChoices.firstIndex(where: { $0.1 == gifSettings.maxWidth }) ?? 0
            let widthGroup = makePillGroup(
                items: widthChoices.map(\.0),
                selectedIndex: selectedWidthIdx
            ) { [weak self] idx in
                guard let self else { return }
                self.gifSettings.maxWidth = widthChoices[idx].1
                AppPreferences.shared.lastGifMaxWidth = widthChoices[idx].1
                self.rebuildSettingsRow()
                self.scheduleAutoExport(immediate: false)
            }
            settingsStack.addArrangedSubview(widthGroup)

            settingsStack.addArrangedSubview(makeSettingLabel("全局倍速"))
            let speeds: [Double] = [1.0, 1.5, 2.0]
            let speedLabels = ["1x", "1.5x", "2x"]
            let selectedSpeedIdx = speeds.firstIndex(where: { abs($0 - gifSettings.speed) < 0.05 }) ?? 0
            let speedGroup = makePillGroup(
                items: speedLabels,
                selectedIndex: selectedSpeedIdx
            ) { [weak self] idx in
                guard let self else { return }
                self.gifSettings.speed = speeds[idx]
                AppPreferences.shared.lastGifSpeed = speeds[idx]
                self.applyPlaybackRate(for: self.currentPlayheadSeconds)
                self.updateMetaAndTimeLabels()
                self.rebuildSettingsRow()
                self.scheduleAutoExport(immediate: false)
            }
            settingsStack.addArrangedSubview(speedGroup)

            if FfmpegLocator.isAvailable {
                let engineTitle = gifSettings.enginePreference == .auto ? "ffmpeg" : "原生"
                let engineBtn = makeToggleChip(
                    title: engineTitle,
                    isSelected: gifSettings.enginePreference == .auto,
                    toolTip: "点击切换 GIF 编码引擎（ffmpeg 高画质调色板 / 纯 Swift 原生引擎）"
                ) { [weak self] in
                    guard let self else { return }
                    let next: GifEncoderPreference = (self.gifSettings.enginePreference == .auto) ? .nativeOnly : .auto
                    self.gifSettings.enginePreference = next
                    AppPreferences.shared.lastGifEnginePreference = next
                    self.rebuildSettingsRow()
                    self.scheduleAutoExport(immediate: true)
                }
                settingsStack.addArrangedSubview(engineBtn)
            }

        case .mp4:
            settingsStack.addArrangedSubview(makeSettingLabel("全局倍速"))
            let speeds: [Double] = [1.0, 1.5, 2.0]
            let speedLabels = ["1x", "1.5x", "2x"]
            let selectedSpeedIdx = speeds.firstIndex(where: { abs($0 - mp4Settings.speed) < 0.05 }) ?? 0
            let speedGroup = makePillGroup(
                items: speedLabels,
                selectedIndex: selectedSpeedIdx
            ) { [weak self] idx in
                guard let self else { return }
                self.mp4Settings.speed = speeds[idx]
                AppPreferences.shared.lastMp4Speed = speeds[idx]
                self.applyPlaybackRate(for: self.currentPlayheadSeconds)
                self.updateMetaAndTimeLabels()
                self.rebuildSettingsRow()
                self.scheduleAutoExport(immediate: false)
            }
            settingsStack.addArrangedSubview(speedGroup)

            if recording.hasAudio {
                let audioChip = makeToggleChip(
                    title: mp4Settings.includeAudio ? "保留音频" : "静音导出",
                    isSelected: mp4Settings.includeAudio,
                    toolTip: "切换导出的 MP4 是否包含音频轨道"
                ) { [weak self] in
                    guard let self else { return }
                    self.mp4Settings.includeAudio.toggle()
                    self.rebuildSettingsRow()
                    self.scheduleAutoExport(immediate: true)
                }
                settingsStack.addArrangedSubview(audioChip)
            }
        }
    }

    private func makeSettingLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        label.textColor = NSColor.white.withAlphaComponent(0.62)
        return label
    }

    private func makePillGroup(items: [String], selectedIndex: Int, onSelect: @escaping (Int) -> Void) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        container.layer?.cornerRadius = 6
        container.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        for (idx, title) in items.enumerated() {
            let btn = SmallOptionPill(title: title, isSelected: idx == selectedIndex) {
                onSelect(idx)
            }
            stack.addArrangedSubview(btn)
        }

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    private func makeToggleChip(title: String, isSelected: Bool, toolTip: String, onClick: @escaping () -> Void) -> NSView {
        let pill = SmallOptionPill(title: title, isSelected: isSelected, onClick: onClick)
        pill.toolTip = toolTip
        return pill
    }

    private func updateMetaAndTimeLabels() {
        let croppedPx = editPlan.crop.topLeftPixelRect(for: recording.pixelSize)
        let w = Int(croppedPx.width.rounded())
        let h = Int(croppedPx.height.rounded())
        let outDuration = editPlan.totalOutputDuration(globalSpeed: currentGlobalSpeed)
        let cutCount = editPlan.segments.filter(\.isDeleted).count
        let cutBadge = cutCount > 0 ? " · 已剪 \(cutCount) 段" : ""
        metaLabel.stringValue = "\(w) × \(h) · 输出 \(RecordingTimeFormatter.shortDuration(outDuration))\(cutBadge)"
        trimTimeLabel.stringValue = "\(RecordingTimeFormatter.shortDuration(editPlan.trim.startSeconds)) – \(RecordingTimeFormatter.shortDuration(editPlan.trim.endSeconds))"
    }

    @objc private func handleFormatChanged() {
        let next: RecordingExportFormat = (formatControl.selectedSegment == 0) ? .gif : .mp4
        guard next != format else { return }
        format = next
        AppPreferences.shared.lastExportFormat = next
        applyPlaybackRate(for: currentPlayheadSeconds)
        updateMetaAndTimeLabels()
        rebuildSettingsRow()
        scheduleAutoExport(immediate: true)
    }

    private func centerOnActiveScreen() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame ?? screen?.frame else { return }
        let x = (visible.midX - frame.width / 2).rounded()
        let y = (visible.midY - frame.height / 2).rounded()
        setFrameOrigin(NSPoint(x: x, y: y))
    }

    // MARK: - Auto-Export & Caching

    private func currentCacheKey() -> ExportCacheKey {
        ExportCacheKey(
            format: format,
            editPlan: editPlan,
            gifSettings: gifSettings,
            mp4Settings: mp4Settings
        )
    }

    private func scheduleAutoExport(immediate: Bool) {
        debounceTask?.cancel()
        activeExportTask?.cancel()

        let key = currentCacheKey()
        if let cached = exportCache[key], FileManager.default.fileExists(atPath: cached.fileURL.path) {
            currentArtifact = cached
            draggableChip.setReady(artifact: cached)
            return
        }

        currentArtifact = nil
        draggableChip.setEncoding(format: format)

        let sourceURL = recording.sourceURL
        let plan = editPlan
        let pixelSize = recording.pixelSize
        let fmt = format
        let gifCfg = gifSettings
        let mp4Cfg = mp4Settings

        debounceTask = Task { @MainActor [weak self] in
            if !immediate {
                try? await Task.sleep(nanoseconds: 280_000_000)
            }
            guard !Task.isCancelled, let self else { return }

            self.activeExportTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let artifact: ExportedArtifact
                    switch fmt {
                    case .gif:
                        artifact = try await RecordingExporter.exportGIF(
                            from: sourceURL,
                            editPlan: plan,
                            pixelSize: pixelSize,
                            settings: gifCfg
                        )
                    case .mp4:
                        artifact = try await RecordingExporter.exportMP4(
                            from: sourceURL,
                            editPlan: plan,
                            pixelSize: pixelSize,
                            settings: mp4Cfg
                        )
                    }

                    guard !Task.isCancelled else {
                        RecordingTempStorage.removeFileIfExists(artifact.fileURL)
                        return
                    }
                    self.exportCache[key] = artifact
                    self.currentArtifact = artifact
                    self.draggableChip.setReady(artifact: artifact)
                } catch is CancellationError {
                    // Superseded by newer edit
                } catch {
                    self.draggableChip.setFailed(message: error.localizedDescription)
                }
            }
        }
    }

    private func ensureArtifactReady() async -> ExportedArtifact? {
        if let currentArtifact, FileManager.default.fileExists(atPath: currentArtifact.fileURL.path) {
            return currentArtifact
        }
        if let debounceTask {
            await debounceTask.value
        }
        if let activeExportTask {
            await activeExportTask.value
        }
        if let currentArtifact, FileManager.default.fileExists(atPath: currentArtifact.fileURL.path) {
            return currentArtifact
        }
        return nil
    }

    // MARK: - Output Actions

    private func handleCopy() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let artifact = await self.ensureArtifactReady() else {
                self.showToast("导出尚未完成，请稍候…")
                return
            }

            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.writeObjects([artifact.fileURL as NSURL])
            self.copiedURLsToPreserve.insert(artifact.fileURL)

            let sizeText = RecordingTimeFormatter.byteSizeString(artifact.fileSizeBytes)
            self.showToast("已复制 \(artifact.format.rawValue) (\(sizeText)) · 可直接 ⌘V 粘贴")
        }
    }

    private func handleSave() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let artifact = await self.ensureArtifactReady() else {
                self.showToast("导出尚未完成，请稍候…")
                return
            }

            let panel = NSSavePanel()
            panel.allowedContentTypes = [artifact.format == .gif ? .gif : .mpeg4Movie]
            panel.directoryURL = AppPreferences.shared.resolvedSaveDirectoryURL
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let ext = artifact.format == .gif ? "gif" : "mp4"
            panel.nameFieldStringValue = "Lanblip-Recording-\(formatter.string(from: Date())).\(ext)"

            NSApp.activate(ignoringOtherApps: true)
            if panel.runModal() == .OK, let destURL = panel.url {
                do {
                    if FileManager.default.fileExists(atPath: destURL.path) {
                        try FileManager.default.removeItem(at: destURL)
                    }
                    try FileManager.default.copyItem(at: artifact.fileURL, to: destURL)
                    self.showToast("已保存 \(artifact.format.rawValue)")
                } catch {
                    self.showToast("保存失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func showToast(_ text: String) {
        toastLabel.stringValue = text
        toastContainer.alphaValue = 1
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(fadeOutToast), object: nil)
        perform(#selector(fadeOutToast), with: nil, afterDelay: 1.55)
    }

    @objc private func fadeOutToast() {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            toastContainer.animator().alphaValue = 0
        }
    }

    // MARK: - Keyboard Shortcuts

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased()

        switch event.keyCode {
        case 53: // Esc
            if isCropping {
                handleToggleCropMode()
            } else {
                cleanupAndClose()
            }
            return
        case 49: // Space: Play/Pause
            togglePlayPause()
            return
        case 36, 76: // Return/Enter
            if isCropping {
                handleToggleCropMode()
            } else {
                handleCopy()
            }
            return
        case 51, 117: // Backspace / Forward Delete
            handleToggleDeleteSelectedSegment()
            return
        case 123: // Left arrow: step back
            let step = modifiers.contains(.shift) ? 0.05 : 0.25
            seekPlayhead(to: currentPlayheadSeconds - step)
            return
        case 124: // Right arrow: step forward
            let step = modifiers.contains(.shift) ? 0.05 : 0.25
            seekPlayhead(to: currentPlayheadSeconds + step)
            return
        default:
            break
        }

        if modifiers.contains(.command) {
            switch key {
            case "c":
                handleCopy()
                return
            case "s":
                handleSave()
                return
            case "w":
                cleanupAndClose()
                return
            case "z":
                handleUndo()
                return
            case "b":
                handleSplitAtPlayhead()
                return
            default:
                break
            }
        } else if modifiers.isEmpty {
            switch key {
            case "b":
                handleSplitAtPlayhead()
                return
            case "c":
                handleToggleCropMode()
                return
            default:
                break
            }
        }

        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if isCropping {
            handleToggleCropMode()
        } else {
            cleanupAndClose()
        }
    }
}

// MARK: - Editable Video + Interactive Crop Viewport

@MainActor
private final class EditableVideoViewportView: NSView {
    var onClickTogglePlay: (() -> Void)?
    var onCropDragging: ((NormalizedCropRect) -> Void)?
    var onCropCommitted: ((NormalizedCropRect, NormalizedCropRect) -> Void)?

    private let playerLayer: AVPlayerLayer
    private let videoPixelSize: CGSize
    private let clipLayer = CALayer()
    private let cropOverlayView = VideoCropOverlayView()

    private var isCropping = false
    private var cropRect: NormalizedCropRect = .full

    init(playerLayer: AVPlayerLayer, videoPixelSize: CGSize) {
        self.playerLayer = playerLayer
        self.videoPixelSize = CGSize(width: max(videoPixelSize.width, 16), height: max(videoPixelSize.height, 16))
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.88).cgColor
        layer?.cornerRadius = 9
        layer?.masksToBounds = true
        layer?.borderWidth = 0.75
        layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor

        clipLayer.masksToBounds = true
        layer?.addSublayer(clipLayer)

        playerLayer.videoGravity = .resize
        clipLayer.addSublayer(playerLayer)

        cropOverlayView.isHidden = true
        cropOverlayView.videoPixelSize = self.videoPixelSize
        cropOverlayView.onCropDragging = { [weak self] live in
            self?.cropRect = live
            self?.onCropDragging?(live)
        }
        cropOverlayView.onCropCommitted = { [weak self] prev, next in
            self?.cropRect = next
            self?.onCropCommitted?(prev, next)
        }
        addSubview(cropOverlayView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setCropping(_ cropping: Bool, cropRect: NormalizedCropRect) {
        self.isCropping = cropping
        self.cropRect = cropRect
        cropOverlayView.isHidden = !cropping
        cropOverlayView.cropRect = cropRect
        layoutVideoLayers()
    }

    func updateCrop(_ cropRect: NormalizedCropRect) {
        self.cropRect = cropRect
        cropOverlayView.cropRect = cropRect
        layoutVideoLayers()
    }

    override func layout() {
        super.layout()
        layoutVideoLayers()
    }

    private func layoutVideoLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let fullFitted = aspectFitRect(aspect: videoPixelSize.width / videoPixelSize.height, in: bounds)

        if isCropping || cropRect.isFullFrame {
            clipLayer.frame = fullFitted
            clipLayer.cornerRadius = 0
            playerLayer.frame = CGRect(origin: .zero, size: fullFitted.size)
            cropOverlayView.frame = fullFitted
            cropOverlayView.needsDisplay = true
        } else {
            // Zoom and clip cleanly into the selected crop region with zero distortion
            let croppedAspect = (videoPixelSize.width * cropRect.width) / max(videoPixelSize.height * cropRect.height, 1)
            let fittedCrop = aspectFitRect(aspect: croppedAspect, in: bounds)
            clipLayer.frame = fittedCrop
            clipLayer.cornerRadius = 4

            let fullW = fittedCrop.width / max(cropRect.width, 0.05)
            let fullH = fittedCrop.height / max(cropRect.height, 0.05)
            playerLayer.frame = CGRect(
                x: -cropRect.x * fullW,
                y: -cropRect.y * fullH,
                width: fullW,
                height: fullH
            )
            cropOverlayView.frame = fullFitted
        }

        CATransaction.commit()
    }

    private func aspectFitRect(aspect: CGFloat, in container: CGRect) -> CGRect {
        guard container.width > 0, container.height > 0, aspect > 0 else { return container }
        let containerAspect = container.width / container.height
        let w: CGFloat
        let h: CGFloat
        if containerAspect > aspect {
            h = container.height
            w = (h * aspect).rounded()
        } else {
            w = container.width
            h = (w / aspect).rounded()
        }
        return CGRect(
            x: ((container.width - w) / 2).rounded(),
            y: ((container.height - h) / 2).rounded(),
            width: w,
            height: h
        )
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard !isCropping else { return }
        onClickTogglePlay?()
    }
}

@MainActor
private final class VideoCropOverlayView: NSView {
    var videoPixelSize: CGSize = CGSize(width: 1280, height: 720)
    var onCropDragging: ((NormalizedCropRect) -> Void)?
    var onCropCommitted: ((NormalizedCropRect, NormalizedCropRect) -> Void)?

    var cropRect: NormalizedCropRect = .full {
        didSet { needsDisplay = true }
    }

    private enum Handle: CaseIterable {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    }

    private enum DragMode {
        case none
        case move(startPoint: CGPoint, initialCrop: NormalizedCropRect)
        case resize(handle: Handle, initialCrop: NormalizedCropRect)
    }

    private var dragMode: DragMode = .none
    private var dragInitialCrop: NormalizedCropRect = .full
    private var trackingAreaRef: NSTrackingArea?

    override var mouseDownCanMoveWindow: Bool { false }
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
        let local = convert(event.locationInWindow, from: nil)
        updateCropCursor(at: local)
    }

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        updateCropCursor(at: local)
    }

    private func updateCropCursor(at local: CGPoint) {
        if let h = hitTestHandle(at: local) {
            switch h {
            case .left, .right: ResizeCursor.horizontal.set()
            case .top, .bottom: ResizeCursor.vertical.set()
            case .topLeft, .bottomRight: ResizeCursor.diagonalNWSE.set()
            case .topRight, .bottomLeft: ResizeCursor.diagonalNESW.set()
            }
        } else if pixelRectInBounds(for: cropRect).contains(local) {
            NSCursor.openHand.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    private func pixelRectInBounds(for crop: NormalizedCropRect) -> CGRect {
        CGRect(
            x: crop.x * bounds.width,
            y: crop.y * bounds.height,
            width: crop.width * bounds.width,
            height: crop.height * bounds.height
        )
    }

    private func handlePoint(_ handle: Handle, in rect: CGRect) -> CGPoint {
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

    private func hitTestHandle(at pt: CGPoint) -> Handle? {
        let rect = pixelRectInBounds(for: cropRect)
        let cornerRadius = min(11.0, max(min(rect.width, rect.height) * 0.35, 5.0))
        let corners: [Handle] = [.topLeft, .topRight, .bottomRight, .bottomLeft]
        var bestCorner: (handle: Handle, dist: CGFloat)?
        for corner in corners {
            let hp = handlePoint(corner, in: rect)
            let dist = hypot(pt.x - hp.x, pt.y - hp.y)
            if dist <= cornerRadius, bestCorner == nil || dist < bestCorner!.dist {
                bestCorner = (corner, dist)
            }
        }
        if let bestCorner {
            return bestCorner.handle
        }

        let edgeTolerance: CGFloat = 6.0
        let inHorizontalSpan = pt.x >= rect.minX - edgeTolerance && pt.x <= rect.maxX + edgeTolerance
        let inVerticalSpan = pt.y >= rect.minY - edgeTolerance && pt.y <= rect.maxY + edgeTolerance

        var bestEdge: (handle: Handle, dist: CGFloat)?
        if inHorizontalSpan {
            let dTop = abs(pt.y - rect.maxY)
            if dTop <= edgeTolerance, bestEdge == nil || dTop < bestEdge!.dist {
                bestEdge = (.top, dTop)
            }
            let dBottom = abs(pt.y - rect.minY)
            if dBottom <= edgeTolerance, bestEdge == nil || dBottom < bestEdge!.dist {
                bestEdge = (.bottom, dBottom)
            }
        }
        if inVerticalSpan {
            let dLeft = abs(pt.x - rect.minX)
            if dLeft <= edgeTolerance, bestEdge == nil || dLeft < bestEdge!.dist {
                bestEdge = (.left, dLeft)
            }
            let dRight = abs(pt.x - rect.maxX)
            if dRight <= edgeTolerance, bestEdge == nil || dRight < bestEdge!.dist {
                bestEdge = (.right, dRight)
            }
        }
        return bestEdge?.handle
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 0, bounds.height > 0 else { return }
        let r = pixelRectInBounds(for: cropRect)

        // Dimmed outside scrim
        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.56).cgColor)
        let scrim = CGMutablePath()
        scrim.addRect(bounds)
        scrim.addRect(r)
        ctx.addPath(scrim)
        ctx.fillPath(using: .evenOdd)

        // Rule-of-thirds grid
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.24).cgColor)
        ctx.setLineWidth(0.75)
        for step in [1.0 / 3.0, 2.0 / 3.0] {
            let x = r.minX + r.width * step
            let y = r.minY + r.height * step
            ctx.move(to: CGPoint(x: x, y: r.minY))
            ctx.addLine(to: CGPoint(x: x, y: r.maxY))
            ctx.move(to: CGPoint(x: r.minX, y: y))
            ctx.addLine(to: CGPoint(x: r.maxX, y: y))
        }
        ctx.strokePath()

        // Crisp crop border
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(1.75)
        ctx.stroke(r.insetBy(dx: 0.75, dy: 0.75))

        // 8 Handles
        let accent = NSColor(srgbRed: 0.25, green: 0.74, blue: 1.0, alpha: 1.0).cgColor
        for h in Handle.allCases {
            let hp = handlePoint(h, in: r)
            let dot = CGRect(x: hp.x - 4.5, y: hp.y - 4.5, width: 9, height: 9)
            ctx.setFillColor(accent)
            ctx.fillEllipse(in: dot)
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: dot)
        }

        // Live cropped dimension badge
        let px = cropRect.topLeftPixelRect(for: videoPixelSize)
        let label = "\(Int(px.width)) × \(Int(px.height))"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let attrStr = NSAttributedString(string: label, attributes: attrs)
        let sz = attrStr.size()
        let padX: CGFloat = 7
        let padY: CGFloat = 3
        let pillW = (sz.width + padX * 2).rounded()
        let pillH = (sz.height + padY * 2).rounded()
        let pillX = min(max(r.minX + 6, bounds.minX + 6), bounds.maxX - pillW - 6)
        let pillY = min(max(r.maxY - pillH - 6, bounds.minY + 6), bounds.maxY - pillH - 6)
        let pill = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.75).cgColor)
        ctx.addPath(CGPath(roundedRect: pill, cornerWidth: 5, cornerHeight: 5, transform: nil))
        ctx.fillPath()
        attrStr.draw(at: NSPoint(x: pill.minX + padX, y: pill.minY + padY))

        ctx.restoreGState()
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        dragInitialCrop = cropRect
        if let h = hitTestHandle(at: local) {
            dragMode = .resize(handle: h, initialCrop: cropRect)
        } else if pixelRectInBounds(for: cropRect).contains(local) {
            dragMode = .move(startPoint: local, initialCrop: cropRect)
        } else {
            dragMode = .none
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard bounds.width > 1, bounds.height > 1 else { return }
        let local = convert(event.locationInWindow, from: nil)
        let nx = min(max(Double(local.x / bounds.width), 0), 1)
        let ny = min(max(Double(local.y / bounds.height), 0), 1)
        let minFrac = 0.12

        switch dragMode {
        case .move(let startPt, let initial):
            let dx = Double((local.x - startPt.x) / bounds.width)
            let dy = Double((local.y - startPt.y) / bounds.height)
            let clampedX = min(max(initial.x + dx, 0), 1 - initial.width)
            let clampedY = min(max(initial.y + dy, 0), 1 - initial.height)
            cropRect = NormalizedCropRect(x: clampedX, y: clampedY, width: initial.width, height: initial.height)
            onCropDragging?(cropRect)

        case .resize(let handle, let initial):
            var minX = initial.x
            var maxX = initial.x + initial.width
            var minY = initial.y
            var maxY = initial.y + initial.height

            switch handle {
            case .topLeft:
                minX = min(nx, maxX - minFrac)
                maxY = max(ny, minY + minFrac)
            case .top:
                maxY = max(ny, minY + minFrac)
            case .topRight:
                maxX = max(nx, minX + minFrac)
                maxY = max(ny, minY + minFrac)
            case .right:
                maxX = max(nx, minX + minFrac)
            case .bottomRight:
                maxX = max(nx, minX + minFrac)
                minY = min(ny, maxY - minFrac)
            case .bottom:
                minY = min(ny, maxY - minFrac)
            case .bottomLeft:
                minX = min(nx, maxX - minFrac)
                minY = min(ny, maxY - minFrac)
            case .left:
                minX = min(nx, maxX - minFrac)
            }

            cropRect = NormalizedCropRect(
                x: max(0, minX),
                y: max(0, minY),
                width: max(minFrac, min(1, maxX) - max(0, minX)),
                height: max(minFrac, min(1, maxY) - max(0, minY))
            )
            onCropDragging?(cropRect)

        case .none:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        if case .none = dragMode { return }
        dragMode = .none
        onCropCommitted?(dragInitialCrop, cropRect)
    }
}

// MARK: - Filmstrip Multi-Segment Timeline View

@MainActor
private final class FilmstripTimelineView: NSView {
    var onBeginTrimDrag: (() -> Void)?
    var onTrimChanged: ((TrimRange, Double?) -> Void)?
    var onSelectAndScrub: ((UUID?, Double) -> Void)?
    var onDoubleClickSegment: ((UUID) -> Void)?

    private var editPlan: VideoEditPlan
    var selectedSegmentID: UUID? {
        didSet { needsDisplay = true }
    }
    var thumbnails: [CGImage] = [] {
        didSet { needsDisplay = true }
    }
    var playheadSeconds: Double = 0 {
        didSet { needsDisplay = true }
    }

    private enum DragMode {
        case none
        case leftHandle
        case rightHandle
        case scrub
    }

    private var dragMode: DragMode = .none
    private var trackingAreaRef: NSTrackingArea?
    private static let handleWidth: CGFloat = 14
    private static let handleHitRadius: CGFloat = 16
    private static let trackInsetX: CGFloat = 12

    init(editPlan: VideoEditPlan) {
        self.editPlan = editPlan
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let startX = xForTime(editPlan.trim.startSeconds)
        let endX = xForTime(editPlan.trim.endSeconds)
        if abs(local.x - startX) <= Self.handleHitRadius || abs(local.x - endX) <= Self.handleHitRadius {
            NSCursor.resizeLeftRight.set()
        } else if trackRect.contains(local) {
            NSCursor.pointingHand.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    func updateEditPlan(_ plan: VideoEditPlan, selectedSegmentID: UUID?) {
        self.editPlan = plan
        self.selectedSegmentID = selectedSegmentID
        needsDisplay = true
    }

    private var trackRect: CGRect {
        CGRect(
            x: Self.trackInsetX,
            y: 4,
            width: max(bounds.width - Self.trackInsetX * 2, 10),
            height: max(bounds.height - 8, 16)
        )
    }

    private func xForTime(_ seconds: Double) -> CGFloat {
        let ratio = min(max(seconds / max(editPlan.totalDuration, 0.1), 0), 1)
        return trackRect.minX + CGFloat(ratio) * trackRect.width
    }

    private func timeForX(_ x: CGFloat) -> Double {
        let ratio = min(max((x - trackRect.minX) / max(trackRect.width, 1), 0), 1)
        return Double(ratio) * editPlan.totalDuration
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let track = trackRect

        ctx.saveGState()

        // 1. Rounded clip for filmstrip background
        let trackPath = CGPath(roundedRect: track, cornerWidth: 6, cornerHeight: 6, transform: nil)
        ctx.saveGState()
        ctx.addPath(trackPath)
        ctx.clip()

        ctx.setFillColor(NSColor.white.withAlphaComponent(0.10).cgColor)
        ctx.fill(track)

        // Draw filmstrip thumbnails
        if !thumbnails.isEmpty {
            let tileW = track.width / CGFloat(thumbnails.count)
            ctx.interpolationQuality = .medium
            for (idx, cgImg) in thumbnails.enumerated() {
                let tileRect = CGRect(
                    x: track.minX + CGFloat(idx) * tileW,
                    y: track.minY,
                    width: ceil(tileW) + 0.5,
                    height: track.height
                )
                ctx.draw(cgImg, in: tileRect)
            }
            // Subtle readability wash over thumbnails
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.20).cgColor)
            ctx.fill(track)
        }

        // 2. Render per-segment state (deleted hatch, speed badge, selection highlight, split dividers)
        for (idx, seg) in editPlan.segments.enumerated() {
            let sx0 = xForTime(seg.startSeconds)
            let sx1 = xForTime(seg.endSeconds)
            let segRect = CGRect(x: sx0, y: track.minY, width: max(sx1 - sx0, 1), height: track.height)

            if seg.isDeleted {
                ctx.saveGState()
                ctx.clip(to: segRect)
                ctx.setFillColor(NSColor.black.withAlphaComponent(0.68).cgColor)
                ctx.fill(segRect)

                // Diagonal hatch lines
                ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.22).cgColor)
                ctx.setLineWidth(1.2)
                var x = segRect.minX - segRect.height
                while x < segRect.maxX {
                    ctx.move(to: CGPoint(x: x, y: segRect.minY))
                    ctx.addLine(to: CGPoint(x: x + segRect.height, y: segRect.maxY))
                    x += 8
                }
                ctx.strokePath()
                ctx.restoreGState()
            } else if abs(seg.speed - 1.0) > 0.05 {
                // Subtle amber tint + speed badge for sped-up segment
                ctx.setFillColor(NSColor.systemOrange.withAlphaComponent(0.18).cgColor)
                ctx.fill(segRect)

                if segRect.width >= 26 {
                    let badge = String(format: "%.0fx", seg.speed)
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .bold),
                        .foregroundColor: NSColor.white,
                    ]
                    let attrStr = NSAttributedString(string: badge, attributes: attrs)
                    let sz = attrStr.size()
                    let pill = CGRect(x: segRect.minX + 4, y: segRect.maxY - sz.height - 5, width: sz.width + 6, height: sz.height + 2)
                    ctx.setFillColor(NSColor.systemOrange.withAlphaComponent(0.88).cgColor)
                    ctx.addPath(CGPath(roundedRect: pill, cornerWidth: 3, cornerHeight: 3, transform: nil))
                    ctx.fillPath()
                    attrStr.draw(at: NSPoint(x: pill.minX + 3, y: pill.minY + 1))
                }
            }

            // Selection highlight when multiple segments exist
            if editPlan.segments.count > 1 && seg.id == selectedSegmentID {
                ctx.setStrokeColor(NSColor(srgbRed: 0.30, green: 0.78, blue: 1.0, alpha: 0.95).cgColor)
                ctx.setLineWidth(2.0)
                ctx.stroke(segRect.insetBy(dx: 1, dy: 2))
            }

            // Crisp split divider line between segments
            if idx > 0 {
                ctx.setFillColor(NSColor.white.withAlphaComponent(0.9).cgColor)
                ctx.fill(CGRect(x: sx0 - 1, y: track.minY, width: 2, height: track.height))
            }
        }

        // 3. Dim regions outside outer trim handles
        let startX = xForTime(editPlan.trim.startSeconds)
        let endX = xForTime(editPlan.trim.endSeconds)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.62).cgColor)
        if startX > track.minX {
            ctx.fill(CGRect(x: track.minX, y: track.minY, width: startX - track.minX, height: track.height))
        }
        if endX < track.maxX {
            ctx.fill(CGRect(x: endX, y: track.minY, width: track.maxX - endX, height: track.height))
        }
        ctx.restoreGState()

        // 4. Outer trim rails & draggable red handles
        let railColor = NSColor(srgbRed: 1.0, green: 0.34, blue: 0.36, alpha: 0.96).cgColor
        ctx.setFillColor(railColor)
        ctx.fill(CGRect(x: startX, y: track.maxY - 2, width: max(endX - startX, 4), height: 2))
        ctx.fill(CGRect(x: startX, y: track.minY, width: max(endX - startX, 4), height: 2))

        let leftHandle = CGRect(x: startX - Self.handleWidth / 2, y: track.minY - 1, width: Self.handleWidth, height: track.height + 2)
        let rightHandle = CGRect(x: endX - Self.handleWidth / 2, y: track.minY - 1, width: Self.handleWidth, height: track.height + 2)

        for handle in [leftHandle, rightHandle] {
            ctx.setFillColor(railColor)
            ctx.addPath(CGPath(roundedRect: handle, cornerWidth: 3.5, cornerHeight: 3.5, transform: nil))
            ctx.fillPath()

            ctx.setFillColor(NSColor.white.withAlphaComponent(0.92).cgColor)
            let grip = CGRect(x: handle.midX - 1, y: handle.midY - 6, width: 2, height: 12)
            ctx.addPath(CGPath(roundedRect: grip, cornerWidth: 1, cornerHeight: 1, transform: nil))
            ctx.fillPath()
        }

        // 5. Playhead bar + top pointer
        let playX = xForTime(playheadSeconds)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: playX - 1, y: track.minY - 2, width: 2, height: track.height + 4))

        let tri = CGMutablePath()
        tri.move(to: CGPoint(x: playX - 4.5, y: track.maxY + 4))
        tri.addLine(to: CGPoint(x: playX + 4.5, y: track.maxY + 4))
        tri.addLine(to: CGPoint(x: playX, y: track.maxY - 1))
        tri.closeSubpath()
        ctx.addPath(tri)
        ctx.fillPath()

        ctx.restoreGState()
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let startX = xForTime(editPlan.trim.startSeconds)
        let endX = xForTime(editPlan.trim.endSeconds)

        if abs(local.x - startX) <= Self.handleHitRadius {
            dragMode = .leftHandle
            NSCursor.resizeLeftRight.set()
            onBeginTrimDrag?()
            return
        }
        if abs(local.x - endX) <= Self.handleHitRadius {
            dragMode = .rightHandle
            NSCursor.resizeLeftRight.set()
            onBeginTrimDrag?()
            return
        }

        let t = timeForX(local.x)
        let hitSeg = editPlan.segments.first(where: { t >= $0.startSeconds && t <= $0.endSeconds })
        if event.clickCount == 2, let hitSeg {
            dragMode = .none
            onDoubleClickSegment?(hitSeg.id)
            return
        }

        dragMode = .scrub
        playheadSeconds = t
        selectedSegmentID = hitSeg?.id
        onSelectAndScrub?(hitSeg?.id, t)
    }

    override func mouseDragged(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let t = timeForX(local.x)
        let minSpan = min(0.25, editPlan.totalDuration)

        switch dragMode {
        case .leftHandle:
            let nextStart = min(max(t, 0), editPlan.trim.endSeconds - minSpan)
            let nextTrim = TrimRange(startSeconds: nextStart, endSeconds: editPlan.trim.endSeconds)
            editPlan.trim = nextTrim
            playheadSeconds = nextStart
            needsDisplay = true
            onTrimChanged?(nextTrim, nextStart)

        case .rightHandle:
            let nextEnd = max(min(t, editPlan.totalDuration), editPlan.trim.startSeconds + minSpan)
            let nextTrim = TrimRange(startSeconds: editPlan.trim.startSeconds, endSeconds: nextEnd)
            editPlan.trim = nextTrim
            playheadSeconds = nextEnd
            needsDisplay = true
            onTrimChanged?(nextTrim, nextEnd)

        case .scrub:
            let clamped = min(max(t, 0), editPlan.totalDuration)
            let hitSeg = editPlan.segments.first(where: { clamped >= $0.startSeconds && clamped <= $0.endSeconds })
            playheadSeconds = clamped
            selectedSegmentID = hitSeg?.id
            needsDisplay = true
            onSelectAndScrub?(hitSeg?.id, clamped)

        case .none:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        dragMode = .none
    }
}

// MARK: - Supporting Buttons & Drag Chip

@MainActor
private final class MiniEditToolButton: NSView {
    private let onClick: () -> Void
    private let isActive: Bool
    private let isDestructive: Bool
    private let isEnabled: Bool
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?
    private var iconView: NSImageView?
    private var labelView: NSTextField?

    init(
        symbolName: String?,
        title: String?,
        toolTip: String,
        isActive: Bool,
        isDestructive: Bool = false,
        isEnabled: Bool,
        onClick: @escaping () -> Void
    ) {
        self.isActive = isActive
        self.isDestructive = isDestructive
        self.isEnabled = isEnabled
        self.onClick = onClick
        super.init(frame: .zero)
        self.toolTip = toolTip

        wantsLayer = true
        layer?.cornerRadius = 6
        translatesAutoresizingMaskIntoConstraints = false

        var views: [NSView] = []
        if let symbolName {
            let iv = NSImageView()
            let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            iv.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: toolTip)?
                .withSymbolConfiguration(cfg)
            iv.translatesAutoresizingMaskIntoConstraints = false
            iconView = iv
            views.append(iv)
        }
        if let title {
            let lbl = NSTextField(labelWithString: title)
            lbl.font = NSFont.systemFont(ofSize: 11, weight: .medium)
            lbl.translatesAutoresizingMaskIntoConstraints = false
            labelView = lbl
            views.append(lbl)
        }

        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 7, bottom: 0, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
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
        if !isEnabled {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
            let muted = NSColor.white.withAlphaComponent(0.28)
            iconView?.contentTintColor = muted
            labelView?.textColor = muted
            return
        }
        if isActive {
            let accent = NSColor(srgbRed: 0.25, green: 0.74, blue: 1.0, alpha: 1.0)
            layer?.backgroundColor = accent.withAlphaComponent(0.22).cgColor
            iconView?.contentTintColor = accent
            labelView?.textColor = accent
        } else if isHovered {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
            let fg: NSColor = isDestructive ? NSColor(srgbRed: 1.0, green: 0.44, blue: 0.46, alpha: 1.0) : .white
            iconView?.contentTintColor = fg
            labelView?.textColor = fg
        } else {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
            let fg = NSColor.white.withAlphaComponent(0.88)
            iconView?.contentTintColor = fg
            labelView?.textColor = fg
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.24).cgColor
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        let pt = convert(event.locationInWindow, from: nil)
        refreshAppearance()
        if bounds.contains(pt) {
            onClick()
        }
    }
}

@MainActor
private final class DraggableArtifactChip: NSView, NSDraggingSource {
    var onDragStarted: ((URL) -> Void)?

    private let spinner = NSProgressIndicator()
    private let iconView = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "准备导出…")
    private var readyArtifact: ExportedArtifact?
    private var dragStartLocation: NSPoint?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        layer?.borderWidth = 0.75
        layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: "arrow.up.forward.square", accessibilityDescription: "拖拽导出")?
            .withSymbolConfiguration(cfg)
        iconView.contentTintColor = NSColor(srgbRed: 0.30, green: 0.78, blue: 1.0, alpha: 1.0)
        iconView.isHidden = true
        iconView.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [spinner, iconView, statusLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setEncoding(format: RecordingExportFormat) {
        readyArtifact = nil
        iconView.isHidden = true
        spinner.isHidden = false
        spinner.startAnimation(nil)
        statusLabel.stringValue = "正在生成 \(format.rawValue)…"
        layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        toolTip = "正在编码，请稍候"
    }

    func setReady(artifact: ExportedArtifact) {
        readyArtifact = artifact
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        iconView.isHidden = false

        let sizeStr = RecordingTimeFormatter.byteSizeString(artifact.fileSizeBytes)
        let engineSuffix = artifact.gifEngine.map { " · \($0.badgeText)" } ?? ""
        statusLabel.stringValue = "拖出 \(artifact.format.rawValue) · \(sizeStr)\(engineSuffix)"
        layer?.borderColor = NSColor(srgbRed: 0.30, green: 0.78, blue: 1.0, alpha: 0.45).cgColor
        toolTip = "按住并直接拖拽到微信、Slack、GitHub 或访达中"
    }

    func setFailed(message: String) {
        readyArtifact = nil
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        iconView.isHidden = true
        statusLabel.stringValue = "导出失败：\(message)"
        layer?.borderColor = NSColor.systemRed.withAlphaComponent(0.55).cgColor
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        dragStartLocation = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let artifact = readyArtifact,
              let start = dragStartLocation
        else {
            return
        }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - start.x, current.y - start.y) >= 4 else { return }

        dragStartLocation = nil
        onDragStarted?(artifact.fileURL)

        let item = NSDraggingItem(pasteboardWriter: artifact.fileURL as NSURL)
        let icon = NSWorkspace.shared.icon(forFile: artifact.fileURL.path)
        icon.size = NSSize(width: 44, height: 44)
        let dragRect = NSRect(x: current.x - 22, y: current.y - 22, width: 44, height: 44)
        item.setDraggingFrame(dragRect, contents: icon)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        dragStartLocation = nil
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        context == .outsideApplication ? .copy : .generic
    }
}

@MainActor
private final class SmallOptionPill: NSView {
    private let onClick: () -> Void
    private let isSelected: Bool
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?
    private let label = NSTextField(labelWithString: "")

    init(title: String, isSelected: Bool, onClick: @escaping () -> Void) {
        self.isSelected = isSelected
        self.onClick = onClick
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        translatesAutoresizingMaskIntoConstraints = false

        label.stringValue = title
        label.font = NSFont.systemFont(ofSize: 11, weight: isSelected ? .semibold : .medium)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 22),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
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
        if isSelected {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.22).cgColor
            label.textColor = .white
        } else if isHovered {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.11).cgColor
            label.textColor = NSColor.white.withAlphaComponent(0.95)
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            label.textColor = NSColor.white.withAlphaComponent(0.72)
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

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onClick()
        }
    }
}

@MainActor
private final class PreviewActionButton: NSView {
    var onClick: (() -> Void)?
    private let isPrimary: Bool
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?

    init(title: String, symbolName: String, isPrimary: Bool) {
        self.isPrimary = isPrimary
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7
        translatesAutoresizingMaskIntoConstraints = false

        let iv = NSImageView()
        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        iv.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: title)?
            .withSymbolConfiguration(cfg)
        iv.contentTintColor = .white
        iv.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: title)
        label.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [iv, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 11)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),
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
        if isPrimary {
            let base = NSColor(srgbRed: 0.16, green: 0.56, blue: 0.98, alpha: 1.0)
            layer?.backgroundColor = (isHovered ? (base.blended(withFraction: 0.14, of: .white) ?? base) : base).cgColor
        } else {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(isHovered ? 0.18 : 0.11).cgColor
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
            onClick?()
        }
    }
}

@MainActor
private final class PreviewMiniIconButton: NSView {
    var onClick: (() -> Void)?
    private let iconView = NSImageView()
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?

    init(symbolName: String, toolTip: String) {
        super.init(frame: .zero)
        self.toolTip = toolTip
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        translatesAutoresizingMaskIntoConstraints = false

        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: toolTip)?
            .withSymbolConfiguration(cfg)
        iconView.contentTintColor = NSColor.white.withAlphaComponent(0.88)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 26),
            heightAnchor.constraint(equalToConstant: 26),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateSymbol(_ symbolName: String) {
        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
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

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.20).cgColor
        iconView.contentTintColor = .white
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        iconView.contentTintColor = NSColor.white.withAlphaComponent(0.88)
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onClick?()
        }
    }
}
