import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

final class ScreenRecordingEngine: NSObject, @unchecked Sendable {
    var onUnexpectedError: (@Sendable (Error) -> Void)?

    private let writerQueue = DispatchQueue(label: "com.lanblip.recording.writer", qos: .userInitiated)
    private let stateLock = NSLock()

    private var stream: SCStream?
    private var micSession: AVCaptureSession?
    private var activeRegion: RecordingRegion?
    private var activeOptions = RecordingOptions()
    private var outputURL: URL?
    private var targetPixelSize: CGSize = .zero

    // Accessed exclusively on writerQueue while capturing
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var systemAudioInput: AVAssetWriterInput?
    private var micAudioInput: AVAssetWriterInput?

    private var isCapturing = false
    private var isPaused = false
    private var justResumed = false
    private var sessionStartPTS: CMTime?
    private var totalPausedDuration: CMTime = .zero
    private var lastRawVideoPTS: CMTime?
    private var lastAppendedVideoPTS: CMTime = .invalid
    private var lastAppendedSysAudioPTS: CMTime = .invalid
    private var lastAppendedMicAudioPTS: CMTime = .invalid
    private var micClockOffset: CMTime?
    private var appendedVideoFrameCount = 0
    private var appendedAudioBufferCount = 0

    static func requestMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    static func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    func start(
        region: RecordingRegion,
        options: RecordingOptions,
        excludedWindowIDs: Set<CGWindowID>
    ) async throws {
        if options.capturesMicrophone {
            let micGranted = await Self.requestMicrophonePermission()
            guard micGranted else {
                throw RecordingError.microphonePermissionDenied
            }
        }

        let shareableContent: SCShareableContent
        let startTime = CFAbsoluteTimeGetCurrent()
        do {
            shareableContent = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            if ScreenCaptureEngine.isPermissionError(error) {
                let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                let systemShown = await ScreenCaptureEngine.detectSystemPermissionPrompt(callElapsed: elapsed)
                throw RecordingError.screenPermissionDenied(systemPromptShown: systemShown)
            }
            throw RecordingError.streamFailed(error.localizedDescription)
        }

        guard let scDisplay = shareableContent.displays.first(where: { $0.displayID == region.displayID }) else {
            throw RecordingError.displayNotFound
        }

        let excludedSCWindows = shareableContent.windows.filter { excludedWindowIDs.contains($0.windowID) }
        let filter = SCContentFilter(display: scDisplay, excludingWindows: excludedSCWindows)

        let pixelDims = region.outputPixelSize(useNativeRetina: options.useNativeRetina)
        let config = SCStreamConfiguration()
        config.sourceRect = region.scSourceRect
        config.width = pixelDims.width
        config.height = pixelDims.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(options.fps, 15)))
        config.showsCursor = options.showsCursor
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.scalesToFit = true
        config.queueDepth = 6
        config.capturesAudio = options.capturesSystemAudio
        config.excludesCurrentProcessAudio = true
        if options.capturesSystemAudio {
            config.sampleRate = 48_000
            config.channelCount = 2
        }

        let url = RecordingTempStorage.makeTempFileURL(prefix: "Lanblip-Raw", ext: "mp4")
        RecordingTempStorage.removeFileIfExists(url)

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        } catch {
            throw RecordingError.writerSetupFailed(error.localizedDescription)
        }

        let bitrate = min(max(4_000_000, Int(Double(pixelDims.width * pixelDims.height * options.fps) * 0.15)), 36_000_000)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: pixelDims.width,
            AVVideoHeightKey: pixelDims.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: options.fps,
                AVVideoMaxKeyFrameIntervalKey: options.fps * 2,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ]
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(vInput) else {
            throw RecordingError.writerSetupFailed("无法添加视频轨道")
        }
        writer.add(vInput)

        var sysAudioInput: AVAssetWriterInput?
        if options.capturesSystemAudio {
            let aacSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 160_000,
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                sysAudioInput = input
            }
        }

        var micInput: AVAssetWriterInput?
        var createdMicSession: AVCaptureSession?
        if options.capturesMicrophone {
            let preferredMicID = UserDefaults.standard.string(forKey: "com.lanblip.recording.preferredMicID.v1")
            let selectedMic: AVCaptureDevice?
            if let preferredMicID, !preferredMicID.isEmpty,
               let matched = AVCaptureDevice(uniqueID: preferredMicID)
            {
                selectedMic = matched
            } else {
                selectedMic = AVCaptureDevice.default(for: .audio)
            }
            if let micDevice = selectedMic {
                let session = AVCaptureSession()
                session.beginConfiguration()
                if let deviceInput = try? AVCaptureDeviceInput(device: micDevice),
                   session.canAddInput(deviceInput)
                {
                    session.addInput(deviceInput)
                    let audioOutput = AVCaptureAudioDataOutput()
                    audioOutput.audioSettings = [
                        AVFormatIDKey: kAudioFormatLinearPCM,
                        AVSampleRateKey: 48_000,
                        AVNumberOfChannelsKey: 2,
                        AVLinearPCMBitDepthKey: 16,
                        AVLinearPCMIsFloatKey: false,
                        AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsNonInterleaved: false,
                    ]
                    audioOutput.setSampleBufferDelegate(self, queue: writerQueue)
                    if session.canAddOutput(audioOutput) {
                        session.addOutput(audioOutput)
                        session.commitConfiguration()

                        let aacSettings: [String: Any] = [
                            AVFormatIDKey: kAudioFormatMPEG4AAC,
                            AVSampleRateKey: 48_000,
                            AVNumberOfChannelsKey: 2,
                            AVEncoderBitRateKey: 128_000,
                        ]
                        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
                        input.expectsMediaDataInRealTime = true
                        if writer.canAdd(input) {
                            writer.add(input)
                            micInput = input
                            createdMicSession = session
                        }
                    } else {
                        session.commitConfiguration()
                    }
                } else {
                    session.commitConfiguration()
                }
            }
        }

        guard writer.startWriting() else {
            throw RecordingError.writerSetupFailed(writer.error?.localizedDescription ?? "AVAssetWriter 启动失败")
        }

        writerQueue.sync {
            self.assetWriter = writer
            self.videoInput = vInput
            self.systemAudioInput = sysAudioInput
            self.micAudioInput = micInput
            self.isCapturing = true
            self.isPaused = false
            self.justResumed = false
            self.sessionStartPTS = nil
            self.totalPausedDuration = .zero
            self.lastRawVideoPTS = nil
            self.lastAppendedVideoPTS = .invalid
            self.lastAppendedSysAudioPTS = .invalid
            self.lastAppendedMicAudioPTS = .invalid
            self.micClockOffset = nil
            self.appendedVideoFrameCount = 0
            self.appendedAudioBufferCount = 0
        }

        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: writerQueue)
            if sysAudioInput != nil {
                try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: writerQueue)
            }
            try await scStream.startCapture()
        } catch {
            writerQueue.sync {
                self.isCapturing = false
                self.assetWriter?.cancelWriting()
                self.clearWriterStateLocked()
            }
            RecordingTempStorage.removeFileIfExists(url)
            throw RecordingError.streamFailed(error.localizedDescription)
        }

        if let createdMicSession {
            createdMicSession.startRunning()
        }

        withStateLock {
            self.stream = scStream
            self.micSession = createdMicSession
            self.activeRegion = region
            self.activeOptions = options
            self.outputURL = url
            self.targetPixelSize = CGSize(width: pixelDims.width, height: pixelDims.height)
        }
    }

    func updateExcludedWindows(_ excludedWindowIDs: Set<CGWindowID>) async {
        let (activeStream, region): (SCStream?, RecordingRegion?) = withStateLock {
            (self.stream, self.activeRegion)
        }
        guard let activeStream, let region else { return }
        guard let shareable = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
              let scDisplay = shareable.displays.first(where: { $0.displayID == region.displayID })
        else {
            return
        }
        let excludedSCWindows = shareable.windows.filter { excludedWindowIDs.contains($0.windowID) }
        let filter = SCContentFilter(display: scDisplay, excludingWindows: excludedSCWindows)
        try? await activeStream.updateContentFilter(filter)
    }

    func setPaused(_ paused: Bool) {
        writerQueue.async { [weak self] in
            guard let self, self.isCapturing else { return }
            if paused {
                self.isPaused = true
                self.justResumed = false
            } else if self.isPaused {
                self.isPaused = false
                self.justResumed = true
            }
        }
    }

    func stop(expectedActiveDuration: TimeInterval = 0) async throws -> CompletedRecording {
        let (activeStream, activeMic, url, region, pixelSize): (
            SCStream?, AVCaptureSession?, URL?, RecordingRegion?, CGSize
        ) = withStateLock {
            let result = (self.stream, self.micSession, self.outputURL, self.activeRegion, self.targetPixelSize)
            self.stream = nil
            self.micSession = nil
            self.outputURL = nil
            self.activeRegion = nil
            return result
        }

        if let activeMic, activeMic.isRunning {
            activeMic.stopRunning()
        }
        if let activeStream {
            try? await activeStream.stopCapture()
        }

        let (writer, frameCount, audioCount): (AVAssetWriter?, Int, Int) = await withCheckedContinuation { continuation in
            writerQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: (nil, 0, 0))
                    return
                }
                self.isCapturing = false
                let w = self.assetWriter
                let frames = self.appendedVideoFrameCount
                let audios = self.appendedAudioBufferCount

                if frames > 0 {
                    if let startPTS = self.sessionStartPTS, expectedActiveDuration > 0.1 {
                        let minEnd = CMTimeAdd(
                            startPTS,
                            CMTime(seconds: expectedActiveDuration, preferredTimescale: 600)
                        )
                        var finalEnd = self.lastAppendedVideoPTS
                        if self.lastAppendedSysAudioPTS.isValid && CMTimeCompare(self.lastAppendedSysAudioPTS, finalEnd) > 0 {
                            finalEnd = self.lastAppendedSysAudioPTS
                        }
                        if self.lastAppendedMicAudioPTS.isValid && CMTimeCompare(self.lastAppendedMicAudioPTS, finalEnd) > 0 {
                            finalEnd = self.lastAppendedMicAudioPTS
                        }
                        if !finalEnd.isValid || CMTimeCompare(minEnd, finalEnd) > 0 {
                            finalEnd = minEnd
                        }
                        w?.endSession(atSourceTime: finalEnd)
                    }
                    self.videoInput?.markAsFinished()
                    self.systemAudioInput?.markAsFinished()
                    self.micAudioInput?.markAsFinished()
                } else {
                    w?.cancelWriting()
                }
                self.clearWriterStateLocked()
                continuation.resume(returning: (w, frames, audios))
            }
        }

        guard let url, let region, let writer, frameCount > 0 else {
            RecordingTempStorage.removeFileIfExists(url)
            throw RecordingError.emptyRecording
        }

        await writer.finishWriting()

        guard writer.status == .completed else {
            let message = writer.error?.localizedDescription ?? "写入视频文件失败"
            RecordingTempStorage.removeFileIfExists(url)
            throw RecordingError.writerSetupFailed(message)
        }

        let asset = AVURLAsset(url: url)
        let loadedDuration = (try? await asset.load(.duration)) ?? .zero
        let seconds = CMTimeGetSeconds(loadedDuration)
        guard seconds.isFinite, seconds > 0.05 else {
            RecordingTempStorage.removeFileIfExists(url)
            throw RecordingError.emptyRecording
        }

        var actualSize = pixelSize
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let nat = try? await track.load(.naturalSize),
           nat.width > 0, nat.height > 0
        {
            actualSize = nat
        }

        return CompletedRecording(
            sourceURL: url,
            duration: seconds,
            pixelSize: actualSize,
            hasAudio: audioCount > 0,
            region: region
        )
    }

    func cancel() async {
        let (activeStream, activeMic, url): (SCStream?, AVCaptureSession?, URL?) = withStateLock {
            let result = (self.stream, self.micSession, self.outputURL)
            self.stream = nil
            self.micSession = nil
            self.outputURL = nil
            self.activeRegion = nil
            return result
        }

        if let activeMic, activeMic.isRunning {
            activeMic.stopRunning()
        }
        if let activeStream {
            try? await activeStream.stopCapture()
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writerQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                self.isCapturing = false
                self.assetWriter?.cancelWriting()
                self.clearWriterStateLocked()
                continuation.resume()
            }
        }

        RecordingTempStorage.removeFileIfExists(url)
    }

    private func clearWriterStateLocked() {
        assetWriter = nil
        videoInput = nil
        systemAudioInput = nil
        micAudioInput = nil
        isPaused = false
        justResumed = false
        sessionStartPTS = nil
        totalPausedDuration = .zero
        lastRawVideoPTS = nil
        lastAppendedVideoPTS = .invalid
        lastAppendedSysAudioPTS = .invalid
        lastAppendedMicAudioPTS = .invalid
        micClockOffset = nil
        appendedVideoFrameCount = 0
        appendedAudioBufferCount = 0
    }

    private func withStateLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    // MARK: - Sample Buffer Handling (always runs on writerQueue)

    private func handleVideoSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard isCapturing, !isPaused,
              let writer = assetWriter,
              writer.status == .writing,
              let vInput = videoInput,
              CMSampleBufferDataIsReady(sampleBuffer),
              CMSampleBufferGetImageBuffer(sampleBuffer) != nil
        else {
            return
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete
        {
            return
        }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard rawPTS.isValid, !rawPTS.isIndefinite else { return }

        if justResumed {
            if let prevRaw = lastRawVideoPTS {
                let nominalFrame = CMTime(value: 1, timescale: CMTimeScale(max(activeOptions.fps, 30)))
                let gap = CMTimeSubtract(CMTimeSubtract(rawPTS, prevRaw), nominalFrame)
                if CMTimeCompare(gap, .zero) > 0 {
                    totalPausedDuration = CMTimeAdd(totalPausedDuration, gap)
                }
            }
            justResumed = false
        }
        lastRawVideoPTS = rawPTS

        let adjustedPTS = CMTimeSubtract(rawPTS, totalPausedDuration)

        if sessionStartPTS == nil {
            sessionStartPTS = adjustedPTS
            writer.startSession(atSourceTime: adjustedPTS)
        }

        if lastAppendedVideoPTS.isValid && CMTimeCompare(adjustedPTS, lastAppendedVideoPTS) <= 0 {
            return
        }

        guard vInput.isReadyForMoreMediaData else { return }

        let bufferToAppend: CMSampleBuffer
        if CMTimeCompare(totalPausedDuration, .zero) == 0 {
            bufferToAppend = sampleBuffer
        } else if let retimed = retimeSampleBuffer(sampleBuffer, newPTS: adjustedPTS) {
            bufferToAppend = retimed
        } else {
            return
        }

        if vInput.append(bufferToAppend) {
            lastAppendedVideoPTS = adjustedPTS
            appendedVideoFrameCount += 1
        }
    }

    private func handleSystemAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard isCapturing, !isPaused, !justResumed,
              let startPTS = sessionStartPTS,
              let writer = assetWriter,
              writer.status == .writing,
              let aInput = systemAudioInput,
              aInput.isReadyForMoreMediaData,
              CMSampleBufferDataIsReady(sampleBuffer)
        else {
            return
        }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard rawPTS.isValid, !rawPTS.isIndefinite else { return }

        let adjustedPTS = CMTimeSubtract(rawPTS, totalPausedDuration)
        guard CMTimeCompare(adjustedPTS, startPTS) >= 0 else { return }
        if lastAppendedSysAudioPTS.isValid && CMTimeCompare(adjustedPTS, lastAppendedSysAudioPTS) <= 0 {
            return
        }

        let bufferToAppend: CMSampleBuffer
        if CMTimeCompare(totalPausedDuration, .zero) == 0 {
            bufferToAppend = sampleBuffer
        } else if let retimed = retimeSampleBuffer(sampleBuffer, newPTS: adjustedPTS) {
            bufferToAppend = retimed
        } else {
            return
        }

        if aInput.append(bufferToAppend) {
            lastAppendedSysAudioPTS = adjustedPTS
            appendedAudioBufferCount += 1
        }
    }

    private func handleMicrophoneSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard isCapturing, !isPaused, !justResumed,
              let startPTS = sessionStartPTS,
              let lastVideoRaw = lastRawVideoPTS,
              let writer = assetWriter,
              writer.status == .writing,
              let mInput = micAudioInput,
              mInput.isReadyForMoreMediaData,
              CMSampleBufferDataIsReady(sampleBuffer)
        else {
            return
        }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard rawPTS.isValid, !rawPTS.isIndefinite else { return }

        if micClockOffset == nil {
            let diffSeconds = abs(CMTimeGetSeconds(CMTimeSubtract(rawPTS, lastVideoRaw)))
            if diffSeconds > 0.5 {
                micClockOffset = CMTimeSubtract(lastVideoRaw, rawPTS)
            } else {
                micClockOffset = .zero
            }
        }

        let alignedRawPTS = CMTimeAdd(rawPTS, micClockOffset ?? .zero)
        let adjustedPTS = CMTimeSubtract(alignedRawPTS, totalPausedDuration)
        guard CMTimeCompare(adjustedPTS, startPTS) >= 0 else { return }
        if lastAppendedMicAudioPTS.isValid && CMTimeCompare(adjustedPTS, lastAppendedMicAudioPTS) <= 0 {
            return
        }

        let needsRetime = CMTimeCompare(totalPausedDuration, .zero) != 0
            || CMTimeCompare(micClockOffset ?? .zero, .zero) != 0
        let bufferToAppend: CMSampleBuffer
        if !needsRetime {
            bufferToAppend = sampleBuffer
        } else if let retimed = retimeSampleBuffer(sampleBuffer, newPTS: adjustedPTS) {
            bufferToAppend = retimed
        } else {
            return
        }

        if mInput.append(bufferToAppend) {
            lastAppendedMicAudioPTS = adjustedPTS
            appendedAudioBufferCount += 1
        }
    }

    private func retimeSampleBuffer(_ sampleBuffer: CMSampleBuffer, newPTS: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count) == noErr,
              count > 0
        else {
            return nil
        }

        var timingInfo = Array(
            repeating: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid),
            count: count
        )
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: count, arrayToFill: &timingInfo, entriesNeededOut: &count) == noErr else {
            return nil
        }

        let originalPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let delta = CMTimeSubtract(newPTS, originalPTS)
        for i in 0..<count {
            timingInfo[i].presentationTimeStamp = CMTimeAdd(timingInfo[i].presentationTimeStamp, delta)
            if timingInfo[i].decodeTimeStamp.isValid {
                timingInfo[i].decodeTimeStamp = CMTimeAdd(timingInfo[i].decodeTimeStamp, delta)
            }
        }

        var retimed: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: count,
            sampleTimingArray: &timingInfo,
            sampleBufferOut: &retimed
        )
        return status == noErr ? retimed : nil
    }
}

extension ScreenRecordingEngine: SCStreamOutput {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen:
            handleVideoSampleBuffer(sampleBuffer)
        case .audio:
            handleSystemAudioSampleBuffer(sampleBuffer)
        default:
            break
        }
    }
}

extension ScreenRecordingEngine: SCStreamDelegate {
    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let handler = withStateLock { self.onUnexpectedError }
        handler?(error)
    }
}

extension ScreenRecordingEngine: AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        handleMicrophoneSampleBuffer(sampleBuffer)
    }
}
