import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

struct FfmpegInspection: Equatable, Sendable {
    let executableURL: URL?
    let sourceLabel: String

    var isAvailable: Bool {
        executableURL != nil
    }
}

enum FfmpegLocator {
    private static let customPathDefaultsKey = "com.lanblip.export.customFfmpegPath.v1"

    static var appSupportBinURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("Lanblip", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("ffmpeg", isDirectory: false)
    }

    static var executableURL: URL? {
        inspect().executableURL
    }

    static var isAvailable: Bool {
        executableURL != nil
    }

    static func inspect(customPath: String? = nil) -> FfmpegInspection {
        let fm = FileManager.default
        let resolvedCustom = (customPath ?? UserDefaults.standard.string(forKey: customPathDefaultsKey))?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if let resolvedCustom, !resolvedCustom.isEmpty {
            let expanded = (resolvedCustom as NSString).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded) {
                return FfmpegInspection(executableURL: URL(fileURLWithPath: expanded), sourceLabel: "自定义路径")
            }
        }

        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("bin/ffmpeg"),
           fm.isExecutableFile(atPath: bundled.path)
        {
            return FfmpegInspection(executableURL: bundled, sourceLabel: "应用内置")
        }

        let appSupport = appSupportBinURL
        if fm.isExecutableFile(atPath: appSupport.path) {
            return FfmpegInspection(executableURL: appSupport, sourceLabel: "Lanblip 组件目录")
        }

        var candidates: [String] = [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg",
            "/opt/local/bin/ffmpeg",
        ]

        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = "\(dir)/ffmpeg"
                if !candidates.contains(candidate) {
                    candidates.append(candidate)
                }
            }
        }

        for path in candidates {
            if fm.isExecutableFile(atPath: path) {
                let label = path.contains("homebrew") || path.hasPrefix("/usr/local/bin")
                    ? "系统 / Homebrew"
                    : "系统 PATH"
                return FfmpegInspection(executableURL: URL(fileURLWithPath: path), sourceLabel: label)
            }
        }

        return FfmpegInspection(executableURL: nil, sourceLabel: "未检测到")
    }
}

enum RecordingExporter {
    static func exportGIF(
        from sourceURL: URL,
        editPlan: VideoEditPlan,
        pixelSize: CGSize,
        settings: GifExportSettings
    ) async throws -> ExportedArtifact {
        try Task.checkCancellation()

        let slices = editPlan.activeSlices(globalSpeed: settings.speed)
        guard !slices.isEmpty else {
            throw RecordingError.exportFailed("没有可导出的有效视频片段")
        }

        if settings.enginePreference == .auto, let ffmpegURL = FfmpegLocator.executableURL {
            do {
                return try await exportGIFWithFFmpeg(
                    ffmpegURL: ffmpegURL,
                    sourceURL: sourceURL,
                    slices: slices,
                    crop: editPlan.crop,
                    pixelSize: pixelSize,
                    settings: settings
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Fall back seamlessly to pure-Swift native engine
            }
        }

        return try await exportGIFNative(
            sourceURL: sourceURL,
            slices: slices,
            crop: editPlan.crop,
            pixelSize: pixelSize,
            settings: settings
        )
    }

    static func exportMP4(
        from sourceURL: URL,
        editPlan: VideoEditPlan,
        pixelSize: CGSize,
        settings: Mp4ExportSettings
    ) async throws -> ExportedArtifact {
        try Task.checkCancellation()

        let slices = editPlan.activeSlices(globalSpeed: settings.speed)
        guard !slices.isEmpty else {
            throw RecordingError.exportFailed("没有可导出的有效视频片段")
        }

        let built = try await buildEditedComposition(
            sourceURL: sourceURL,
            slices: slices,
            includeAudio: settings.includeAudio
        )

        let outputURL = RecordingTempStorage.makeTempFileURL(prefix: "Lanblip-Export", ext: "mp4")
        RecordingTempStorage.removeFileIfExists(outputURL)

        let needsCrop = !editPlan.crop.isFullFrame
        let isSingleUnmodifiedSpeed = slices.count == 1 && abs(slices[0].effectiveSpeed - 1.0) <= 0.01
        let canPassthrough = !needsCrop
            && isSingleUnmodifiedSpeed
            && (settings.includeAudio || !built.sourceHadAudio)

        let preferredPreset = canPassthrough
            ? AVAssetExportPresetPassthrough
            : AVAssetExportPresetHighestQuality

        let exportSession = AVAssetExportSession(asset: built.composition, presetName: preferredPreset)
            ?? AVAssetExportSession(asset: built.composition, presetName: AVAssetExportPresetHighestQuality)

        guard let session = exportSession else {
            throw RecordingError.exportFailed("无法创建 MP4 导出会话")
        }

        if needsCrop {
            let cropRect = editPlan.crop.topLeftPixelRect(for: built.naturalSize)
            let videoComposition = AVMutableVideoComposition()
            videoComposition.renderSize = cropRect.size
            videoComposition.frameDuration = CMTime(value: 1, timescale: 60)

            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: .zero, duration: built.composition.duration)

            let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: built.videoTrack)
            let translate = CGAffineTransform(
                translationX: -cropRect.origin.x,
                y: -cropRect.origin.y
            )
            layerInstruction.setTransform(built.preferredTransform.concatenating(translate), at: .zero)
            instruction.layerInstructions = [layerInstruction]
            videoComposition.instructions = [instruction]
            session.videoComposition = videoComposition
        }

        session.shouldOptimizeForNetworkUse = true
        try await runExportSession(session, outputURL: outputURL)

        guard let size = fileSize(at: outputURL), size > 0 else {
            RecordingTempStorage.removeFileIfExists(outputURL)
            throw RecordingError.exportFailed("导出的 MP4 文件为空")
        }

        return ExportedArtifact(
            fileURL: outputURL,
            format: .mp4,
            fileSizeBytes: size,
            gifEngine: nil
        )
    }

    // MARK: - Composition Builder (shared by MP4 & Native GIF)

    private struct BuiltComposition {
        let composition: AVMutableComposition
        let videoTrack: AVMutableCompositionTrack
        let naturalSize: CGSize
        let preferredTransform: CGAffineTransform
        let sourceHadAudio: Bool
    }

    private static func buildEditedComposition(
        sourceURL: URL,
        slices: [ActiveTimelineSlice],
        includeAudio: Bool
    ) async throws -> BuiltComposition {
        let asset = AVURLAsset(url: sourceURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let srcVideo = videoTracks.first else {
            throw RecordingError.exportFailed("源视频缺少视频轨道")
        }

        let naturalSize = (try? await srcVideo.load(.naturalSize)) ?? CGSize(width: 1280, height: 720)
        let preferredTransform = (try? await srcVideo.load(.preferredTransform)) ?? .identity
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []

        let composition = AVMutableComposition()
        guard let dstVideo = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw RecordingError.exportFailed("无法创建合成视频轨道")
        }
        dstVideo.preferredTransform = preferredTransform

        var dstAudios: [(src: AVAssetTrack, dst: AVMutableCompositionTrack)] = []
        if includeAudio {
            for srcAudio in audioTracks {
                if let dstAudio = composition.addMutableTrack(
                    withMediaType: .audio,
                    preferredTrackID: kCMPersistentTrackID_Invalid
                ) {
                    dstAudios.append((srcAudio, dstAudio))
                }
            }
        }

        var cursor = CMTime.zero
        for slice in slices {
            let startCM = CMTime(seconds: slice.startSeconds, preferredTimescale: 600)
            let durCM = CMTime(seconds: max(slice.sourceDuration, 0.04), preferredTimescale: 600)
            let srcRange = CMTimeRange(start: startCM, duration: durCM)

            try dstVideo.insertTimeRange(srcRange, of: srcVideo, at: cursor)
            for pair in dstAudios {
                try? pair.dst.insertTimeRange(srcRange, of: pair.src, at: cursor)
            }

            if abs(slice.effectiveSpeed - 1.0) > 0.01 {
                let insertedRange = CMTimeRange(start: cursor, duration: durCM)
                let scaledDuration = CMTime(
                    seconds: max(slice.outputDuration, 0.04),
                    preferredTimescale: 600
                )
                composition.scaleTimeRange(insertedRange, toDuration: scaledDuration)
                cursor = CMTimeAdd(cursor, scaledDuration)
            } else {
                cursor = CMTimeAdd(cursor, durCM)
            }
        }

        return BuiltComposition(
            composition: composition,
            videoTrack: dstVideo,
            naturalSize: naturalSize,
            preferredTransform: preferredTransform,
            sourceHadAudio: !audioTracks.isEmpty
        )
    }

    // MARK: - FFmpeg High-Quality Palette GIF Engine (Multi-segment + Crop)

    private static func exportGIFWithFFmpeg(
        ffmpegURL: URL,
        sourceURL: URL,
        slices: [ActiveTimelineSlice],
        crop: NormalizedCropRect,
        pixelSize: CGSize,
        settings: GifExportSettings
    ) async throws -> ExportedArtifact {
        let outputURL = RecordingTempStorage.makeTempFileURL(prefix: "Lanblip-Export", ext: "gif")
        RecordingTempStorage.removeFileIfExists(outputURL)

        var graphParts: [String] = []
        var concatInputs: [String] = []

        for (idx, slice) in slices.enumerated() {
            let label = "v\(idx)"
            let trimFilter = String(
                format: "[0:v]trim=start=%.3f:end=%.3f,setpts=(PTS-STARTPTS)/%.4f[%@]",
                max(0, slice.startSeconds),
                max(slice.startSeconds + 0.04, slice.endSeconds),
                max(slice.effectiveSpeed, 0.25),
                label
            )
            graphParts.append(trimFilter)
            concatInputs.append("[\(label)]")
        }

        let joinedLabel: String
        if slices.count > 1 {
            graphParts.append("\(concatInputs.joined())concat=n=\(slices.count):v=1:a=0[vcat]")
            joinedLabel = "vcat"
        } else {
            joinedLabel = "v0"
        }

        var postFilters: [String] = []
        if !crop.isFullFrame {
            let rect = crop.topLeftPixelRect(for: pixelSize)
            postFilters.append("crop=\(Int(rect.width)):\(Int(rect.height)):\(Int(rect.origin.x)):\(Int(rect.origin.y))")
        }
        postFilters.append("fps=\(max(settings.fps, 1))")
        if let maxWidth = settings.maxWidth {
            postFilters.append("scale='min(\(maxWidth),iw)':-2:flags=lanczos")
        }

        graphParts.append("[\(joinedLabel)]\(postFilters.joined(separator: ",")),split[s0][s1]")
        graphParts.append("[s0]palettegen=max_colors=256:stats_mode=diff[p]")
        graphParts.append("[s1][p]paletteuse=dither=bayer:bayer_scale=3:diff_mode=rectangle[out]")

        let filterComplex = graphParts.joined(separator: ";")

        let args: [String] = [
            "-nostdin",
            "-y",
            "-hide_banner",
            "-loglevel", "error",
            "-i", sourceURL.path,
            "-an",
            "-filter_complex", filterComplex,
            "-map", "[out]",
            "-loop", "0",
            outputURL.path,
        ]

        let process = Process()
        process.executableURL = ffmpegURL
        process.arguments = args
        let errPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errPipe

        final class ErrorCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var buffer = Data()
            func append(_ data: Data) {
                lock.lock()
                buffer.append(data)
                lock.unlock()
            }
            func string() -> String {
                lock.lock()
                let copy = buffer
                lock.unlock()
                return String(data: copy, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
        }
        let errCollector = ErrorCollector()
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty {
                errCollector.append(chunk)
            }
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                process.terminationHandler = { proc in
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    let remaining = errPipe.fileHandleForReading.readDataToEndOfFile()
                    if !remaining.isEmpty {
                        errCollector.append(remaining)
                    }
                    if proc.terminationStatus == 0 {
                        continuation.resume()
                    } else {
                        let errMsg = errCollector.string()
                        continuation.resume(throwing: RecordingError.exportFailed(
                            errMsg.isEmpty ? "ffmpeg 退出码 \(proc.terminationStatus)" : errMsg
                        ))
                    }
                }
                do {
                    try process.run()
                } catch {
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            if process.isRunning {
                process.terminate()
            }
        }

        if Task.isCancelled {
            RecordingTempStorage.removeFileIfExists(outputURL)
            throw CancellationError()
        }

        guard let size = fileSize(at: outputURL), size > 0 else {
            RecordingTempStorage.removeFileIfExists(outputURL)
            throw RecordingError.exportFailed("ffmpeg 输出 GIF 为空")
        }

        return ExportedArtifact(
            fileURL: outputURL,
            format: .gif,
            fileSizeBytes: size,
            gifEngine: .ffmpeg
        )
    }

    // MARK: - Pure-Swift Native GIF Engine (Multi-segment + Crop + Static Frame Merge)

    private static func exportGIFNative(
        sourceURL: URL,
        slices: [ActiveTimelineSlice],
        crop: NormalizedCropRect,
        pixelSize: CGSize,
        settings: GifExportSettings
    ) async throws -> ExportedArtifact {
        let built = try await buildEditedComposition(
            sourceURL: sourceURL,
            slices: slices,
            includeAudio: false
        )
        let cropPixelRect = crop.isFullFrame ? nil : crop.topLeftPixelRect(for: built.naturalSize)

        return try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()

            let reader = try AVAssetReader(asset: built.composition)
            let outputSettings: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
            let trackOutput = AVAssetReaderTrackOutput(track: built.videoTrack, outputSettings: outputSettings)
            trackOutput.alwaysCopiesSampleData = false

            guard reader.canAdd(trackOutput) else {
                throw RecordingError.exportFailed("无法读取源视频帧")
            }
            reader.add(trackOutput)
            guard reader.startReading() else {
                throw RecordingError.exportFailed(reader.error?.localizedDescription ?? "AVAssetReader 启动失败")
            }

            let targetFPS = Double(max(settings.fps, 1))
            let outputFrameDelay = 1.0 / targetFPS

            struct EncodedFrame {
                let image: CGImage
                var delay: Double
            }

            var frames: [EncodedFrame] = []
            var previousSignature: [UInt8]?
            var nextTargetTime = 0.0

            while reader.status == .reading {
                if Task.isCancelled {
                    reader.cancelReading()
                    throw CancellationError()
                }
                guard let sampleBuffer = trackOutput.copyNextSampleBuffer() else {
                    break
                }

                let ptsSeconds = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
                guard ptsSeconds.isFinite else { continue }
                if ptsSeconds + 0.001 < nextTargetTime {
                    continue
                }

                var emittedDelay = outputFrameDelay
                while nextTargetTime + outputFrameDelay <= ptsSeconds + 0.001 {
                    nextTargetTime += outputFrameDelay
                    emittedDelay += outputFrameDelay
                }
                nextTargetTime += outputFrameDelay

                guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                    continue
                }

                var rawCG: CGImage?
                guard VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &rawCG) == noErr,
                      let baseImage = rawCG
                else {
                    continue
                }

                let croppedImage: CGImage
                if let cropRect = cropPixelRect, let sub = baseImage.cropping(to: cropRect) {
                    croppedImage = sub
                } else {
                    croppedImage = baseImage
                }

                let finalImage = scaleIfNeeded(croppedImage, maxWidth: settings.maxWidth)
                let signature = computeFrameSignature(finalImage)

                // Merge visually identical static frames into previous frame's delay
                if let prevSig = previousSignature,
                   !frames.isEmpty,
                   frames[frames.count - 1].delay + emittedDelay <= 2.4,
                   areSignaturesNearlyIdentical(prevSig, signature)
                {
                    frames[frames.count - 1].delay += emittedDelay
                } else {
                    frames.append(EncodedFrame(image: finalImage, delay: emittedDelay))
                    previousSignature = signature
                }
            }

            try Task.checkCancellation()
            guard !frames.isEmpty else {
                throw RecordingError.exportFailed("未提取到可用于生成 GIF 的视频帧")
            }

            let outputURL = RecordingTempStorage.makeTempFileURL(prefix: "Lanblip-Export", ext: "gif")
            RecordingTempStorage.removeFileIfExists(outputURL)

            guard let destination = CGImageDestinationCreateWithURL(
                outputURL as CFURL,
                UTType.gif.identifier as CFString,
                frames.count,
                nil
            ) else {
                throw RecordingError.exportFailed("无法创建 GIF 目标文件")
            }

            let fileProps: [CFString: Any] = [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFLoopCount: 0
                ]
            ]
            CGImageDestinationSetProperties(destination, fileProps as CFDictionary)

            for frame in frames {
                try Task.checkCancellation()
                let clampedDelay = max(frame.delay, 0.02)
                let frameProps: [CFString: Any] = [
                    kCGImagePropertyGIFDictionary: [
                        kCGImagePropertyGIFUnclampedDelayTime: clampedDelay,
                        kCGImagePropertyGIFDelayTime: clampedDelay,
                    ]
                ]
                CGImageDestinationAddImage(destination, frame.image, frameProps as CFDictionary)
            }

            guard CGImageDestinationFinalize(destination) else {
                RecordingTempStorage.removeFileIfExists(outputURL)
                throw RecordingError.exportFailed("GIF 写入封装失败")
            }

            guard let size = fileSize(at: outputURL), size > 0 else {
                RecordingTempStorage.removeFileIfExists(outputURL)
                throw RecordingError.exportFailed("生成的 GIF 文件为空")
            }

            return ExportedArtifact(
                fileURL: outputURL,
                format: .gif,
                fileSizeBytes: size,
                gifEngine: .native
            )
        }.value
    }

    private static func scaleIfNeeded(_ image: CGImage, maxWidth: Int?) -> CGImage {
        guard let maxWidth, maxWidth > 0, image.width > maxWidth else {
            return image
        }
        let ratio = Double(maxWidth) / Double(image.width)
        let targetW = max(16, maxWidth)
        let targetH = max(16, Int((Double(image.height) * ratio).rounded()))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: targetW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage() ?? image
    }

    /// Downsample to a tiny 48×27 RGB buffer to detect visually static frames cheaply.
    private static func computeFrameSignature(_ image: CGImage) -> [UInt8] {
        let sw = 48
        let sh = 27
        var bytes = [UInt8](repeating: 0, count: sw * sh * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        bytes.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress,
               let ctx = CGContext(
                   data: base,
                   width: sw,
                   height: sh,
                   bitsPerComponent: 8,
                   bytesPerRow: sw * 4,
                   space: colorSpace,
                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
               )
            {
                ctx.interpolationQuality = .low
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: sw, height: sh))
            }
        }
        return bytes
    }

    private static func areSignaturesNearlyIdentical(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return false }
        var totalDiff = 0
        var maxDiff = 0
        let count = a.count
        var i = 0
        while i < count {
            let dr = abs(Int(a[i]) - Int(b[i]))
            let dg = abs(Int(a[i + 1]) - Int(b[i + 1]))
            let db = abs(Int(a[i + 2]) - Int(b[i + 2]))
            let d = max(dr, max(dg, db))
            if d > maxDiff { maxDiff = d }
            totalDiff += dr + dg + db
            i += 4
        }
        let channels = (count / 4) * 3
        let meanDiff = Double(totalDiff) / Double(max(channels, 1))
        return meanDiff < 0.75 && maxDiff < 10
    }

    private static func runExportSession(_ session: AVAssetExportSession, outputURL: URL) async throws {
        if #available(macOS 15.0, *) {
            try await session.export(to: outputURL, as: .mp4)
            return
        }

        session.outputURL = outputURL
        session.outputFileType = .mp4

        final class SessionBox: @unchecked Sendable {
            let session: AVAssetExportSession
            init(_ session: AVAssetExportSession) { self.session = session }
        }
        let box = SessionBox(session)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                box.session.exportAsynchronously {
                    switch box.session.status {
                    case .completed:
                        continuation.resume()
                    case .cancelled:
                        continuation.resume(throwing: CancellationError())
                    default:
                        let detail = box.session.error?.localizedDescription ?? "导出会话异常结束"
                        continuation.resume(throwing: RecordingError.exportFailed(detail))
                    }
                }
            }
        } onCancel: {
            box.session.cancelExport()
        }
    }

    private static func fileSize(at url: URL) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber
        else {
            return nil
        }
        return size.int64Value
    }
}
