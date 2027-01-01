import AppKit
import CoreGraphics
import Foundation

struct RecordingRegion: Equatable, Sendable {
    let displayID: CGDirectDisplayID
    /// Display frame in AppKit global screen coordinates (0,0 = bottom-left of primary screen).
    let screenFrame: CGRect
    let backingScaleFactor: CGFloat
    /// Selection rect in display-local AppKit coordinates (0,0 = bottom-left of this display).
    let localRect: CGRect

    /// Selection rect in global AppKit screen coordinates.
    var screenRect: CGRect {
        CGRect(
            x: screenFrame.origin.x + localRect.origin.x,
            y: screenFrame.origin.y + localRect.origin.y,
            width: localRect.width,
            height: localRect.height
        )
    }

    /// Selection rect in ScreenCaptureKit display-local point coordinates (0,0 = top-left of this display).
    var scSourceRect: CGRect {
        let topY = screenFrame.height - localRect.maxY
        return CGRect(
            x: max(0, localRect.origin.x.rounded()),
            y: max(0, topY.rounded()),
            width: max(16, localRect.width.rounded()),
            height: max(16, localRect.height.rounded())
        )
    }

    /// Even-aligned output pixel dimensions for H.264 / HEVC video encoders.
    func outputPixelSize(useNativeRetina: Bool) -> (width: Int, height: Int) {
        let scale: CGFloat = useNativeRetina ? max(backingScaleFactor, 1.0) : 1.0
        let rawW = max(Int((localRect.width * scale).rounded()), 16)
        let rawH = max(Int((localRect.height * scale).rounded()), 16)
        let evenW = max(16, rawW & ~1)
        let evenH = max(16, rawH & ~1)
        return (evenW, evenH)
    }

    var nativePixelSize: (width: Int, height: Int) {
        outputPixelSize(useNativeRetina: true)
    }
}

struct RecordingOptions: Equatable, Sendable {
    var fps: Int = 30
    var showsCursor: Bool = true
    var capturesSystemAudio: Bool = false
    var capturesMicrophone: Bool = false
    var enableCameraPiP: Bool = false
    var useNativeRetina: Bool = true

    private static let defaultsKey = "com.lanblip.recording.options.v1"

    static func loadSaved() -> RecordingOptions {
        let ud = UserDefaults.standard
        guard let dict = ud.dictionary(forKey: defaultsKey) else {
            return RecordingOptions()
        }
        var opts = RecordingOptions()
        if let fps = dict["fps"] as? Int, fps == 30 || fps == 60 {
            opts.fps = fps
        }
        if let cursor = dict["showsCursor"] as? Bool {
            opts.showsCursor = cursor
        }
        if let sysAudio = dict["capturesSystemAudio"] as? Bool {
            opts.capturesSystemAudio = sysAudio
        }
        if let mic = dict["capturesMicrophone"] as? Bool {
            opts.capturesMicrophone = mic
        }
        if let pip = dict["enableCameraPiP"] as? Bool {
            opts.enableCameraPiP = pip
        }
        if let retina = dict["useNativeRetina"] as? Bool {
            opts.useNativeRetina = retina
        }
        return opts
    }

    func save() {
        let dict: [String: Any] = [
            "fps": fps,
            "showsCursor": showsCursor,
            "capturesSystemAudio": capturesSystemAudio,
            "capturesMicrophone": capturesMicrophone,
            "enableCameraPiP": enableCameraPiP,
            "useNativeRetina": useNativeRetina,
        ]
        UserDefaults.standard.set(dict, forKey: Self.defaultsKey)
    }
}

enum RecordingRegionStore {
    private static let key = "com.lanblip.recording.lastRegion.v1"

    static func save(_ region: RecordingRegion) {
        let dict: [String: Any] = [
            "displayID": Int(region.displayID),
            "x": Double(region.localRect.origin.x),
            "y": Double(region.localRect.origin.y),
            "w": Double(region.localRect.width),
            "h": Double(region.localRect.height),
        ]
        UserDefaults.standard.set(dict, forKey: key)
    }

    static func loadLocalRect(for displayID: CGDirectDisplayID, displaySize: CGSize) -> CGRect? {
        guard let dict = UserDefaults.standard.dictionary(forKey: key),
              let savedDisplayID = dict["displayID"] as? Int,
              CGDirectDisplayID(savedDisplayID) == displayID,
              let x = dict["x"] as? Double,
              let y = dict["y"] as? Double,
              let w = dict["w"] as? Double,
              let h = dict["h"] as? Double
        else {
            return nil
        }

        let bounds = CGRect(origin: .zero, size: displaySize)
        let clipped = CGRect(x: x, y: y, width: w, height: h).intersection(bounds)
        guard !clipped.isNull, clipped.width >= 32, clipped.height >= 32 else {
            return nil
        }
        return clipped
    }
}

enum RecordingSessionPhase: Equatable, Sendable {
    case idle
    case selecting
    case recording(elapsed: TimeInterval)
    case paused(elapsed: TimeInterval)
    case finalizing
    case previewing

    var isBusy: Bool {
        self != .idle
    }

    var isActivelyCapturing: Bool {
        switch self {
        case .recording, .paused:
            return true
        default:
            return false
        }
    }
}

enum RecordingExportFormat: String, CaseIterable, Equatable, Sendable {
    case gif = "GIF"
    case mp4 = "MP4"
}

enum GifEncoderPreference: String, Equatable, Sendable {
    case auto
    case nativeOnly
}

enum GifEncoderUsed: Equatable, Sendable {
    case ffmpeg
    case native

    var badgeText: String {
        switch self {
        case .ffmpeg: return "ffmpeg 高画质"
        case .native: return "原生引擎"
        }
    }
}

struct GifExportSettings: Equatable, Hashable, Sendable {
    var fps: Int = 15
    /// Nil keeps original video width; otherwise downscales to fit maxWidth while keeping aspect ratio.
    var maxWidth: Int? = 960
    var speed: Double = 1.0
    var enginePreference: GifEncoderPreference = .auto
}

struct Mp4ExportSettings: Equatable, Hashable, Sendable {
    var speed: Double = 1.0
    var includeAudio: Bool = true
}

struct TrimRange: Equatable, Hashable, Sendable {
    var startSeconds: Double
    var endSeconds: Double

    var duration: Double {
        max(0, endSeconds - startSeconds)
    }

    func clamped(totalDuration: Double, minSpan: Double = 0.2) -> TrimRange {
        let safeTotal = max(totalDuration, 0.05)
        let span = min(minSpan, safeTotal)
        let clampedStart = min(max(startSeconds, 0), max(0, safeTotal - span))
        let clampedEnd = min(max(endSeconds, clampedStart + span), safeTotal)
        return TrimRange(startSeconds: clampedStart, endSeconds: clampedEnd)
    }
}

struct TimelineSegment: Equatable, Hashable, Sendable {
    var id: UUID = UUID()
    var startSeconds: Double
    var endSeconds: Double
    var isDeleted: Bool = false
    var speed: Double = 1.0

    var sourceDuration: Double {
        max(0, endSeconds - startSeconds)
    }
}

struct ActiveTimelineSlice: Equatable, Hashable, Sendable {
    let segmentID: UUID
    let startSeconds: Double
    let endSeconds: Double
    let effectiveSpeed: Double

    var sourceDuration: Double { max(0, endSeconds - startSeconds) }
    var outputDuration: Double { sourceDuration / max(effectiveSpeed, 0.25) }
}

/// Normalized crop rectangle in AppKit visual coordinates (0...1, origin = bottom-left).
struct NormalizedCropRect: Equatable, Hashable, Sendable {
    var x: Double = 0
    var y: Double = 0
    var width: Double = 1
    var height: Double = 1

    static let full = NormalizedCropRect(x: 0, y: 0, width: 1, height: 1)

    var isFullFrame: Bool {
        x <= 0.002 && y <= 0.002 && width >= 0.996 && height >= 0.996
    }

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    /// Even-aligned pixel crop rectangle in top-left video/CGImage coordinate space.
    func topLeftPixelRect(for pixelSize: CGSize) -> CGRect {
        let totalW = max(Int(pixelSize.width.rounded()) & ~1, 16)
        let totalH = max(Int(pixelSize.height.rounded()) & ~1, 16)
        if isFullFrame {
            return CGRect(x: 0, y: 0, width: totalW, height: totalH)
        }
        let rawX = Int((x * Double(totalW)).rounded())
        let rawTopY = Int(((1.0 - (y + height)) * Double(totalH)).rounded())
        let rawW = max(16, Int((width * Double(totalW)).rounded()))
        let rawH = max(16, Int((height * Double(totalH)).rounded()))

        let evenW = max(16, min(rawW & ~1, totalW))
        let evenH = max(16, min(rawH & ~1, totalH))
        let clampedX = min(max(rawX, 0), max(0, totalW - evenW))
        let clampedY = min(max(rawTopY, 0), max(0, totalH - evenH))
        return CGRect(x: clampedX, y: clampedY, width: evenW, height: evenH)
    }
}

struct VideoEditPlan: Equatable, Hashable, Sendable {
    var totalDuration: Double
    var trim: TrimRange
    var segments: [TimelineSegment]
    var crop: NormalizedCropRect = .full

    static func initial(totalDuration: Double) -> VideoEditPlan {
        let dur = max(totalDuration, 0.1)
        return VideoEditPlan(
            totalDuration: dur,
            trim: TrimRange(startSeconds: 0, endSeconds: dur),
            segments: [TimelineSegment(startSeconds: 0, endSeconds: dur)],
            crop: .full
        )
    }

    var hasEdits: Bool {
        !crop.isFullFrame
            || segments.count > 1
            || segments.contains(where: { $0.isDeleted || abs($0.speed - 1.0) > 0.01 })
            || trim.startSeconds > 0.02
            || trim.endSeconds < totalDuration - 0.02
    }

    func activeSlices(globalSpeed: Double) -> [ActiveTimelineSlice] {
        let gSpeed = max(globalSpeed, 0.25)
        var result: [ActiveTimelineSlice] = []
        for seg in segments where !seg.isDeleted {
            let s = max(seg.startSeconds, trim.startSeconds)
            let e = min(seg.endSeconds, trim.endSeconds)
            if e - s >= 0.04 {
                result.append(ActiveTimelineSlice(
                    segmentID: seg.id,
                    startSeconds: s,
                    endSeconds: e,
                    effectiveSpeed: max(seg.speed * gSpeed, 0.25)
                ))
            }
        }
        return result
    }

    func totalOutputDuration(globalSpeed: Double) -> Double {
        activeSlices(globalSpeed: globalSpeed).reduce(0) { $0 + $1.outputDuration }
    }

    mutating func split(at timeSeconds: Double, minSegmentDuration: Double = 0.2) -> UUID? {
        guard timeSeconds > trim.startSeconds + minSegmentDuration,
              timeSeconds < trim.endSeconds - minSegmentDuration
        else {
            return nil
        }
        guard let idx = segments.firstIndex(where: {
            timeSeconds >= $0.startSeconds + minSegmentDuration
                && timeSeconds <= $0.endSeconds - minSegmentDuration
        }) else {
            return nil
        }
        let orig = segments[idx]
        let left = TimelineSegment(
            id: orig.id,
            startSeconds: orig.startSeconds,
            endSeconds: timeSeconds,
            isDeleted: orig.isDeleted,
            speed: orig.speed
        )
        let right = TimelineSegment(
            id: UUID(),
            startSeconds: timeSeconds,
            endSeconds: orig.endSeconds,
            isDeleted: orig.isDeleted,
            speed: orig.speed
        )
        segments.replaceSubrange(idx...idx, with: [left, right])
        return right.id
    }

    mutating func toggleDelete(segmentID: UUID) -> Bool {
        guard let idx = segments.firstIndex(where: { $0.id == segmentID }) else { return false }
        let currentlyDeleted = segments[idx].isDeleted
        if !currentlyDeleted {
            // Ensure at least one active slice remains within the trimmed range
            var candidate = self
            candidate.segments[idx].isDeleted = true
            guard !candidate.activeSlices(globalSpeed: 1.0).isEmpty else {
                return false
            }
        }
        segments[idx].isDeleted.toggle()
        return true
    }

    mutating func setSpeed(_ speed: Double, for segmentID: UUID) -> Bool {
        guard let idx = segments.firstIndex(where: { $0.id == segmentID }) else { return false }
        guard abs(segments[idx].speed - speed) > 0.01 else { return false }
        segments[idx].speed = speed
        return true
    }
}

struct CompletedRecording: Sendable {
    let sourceURL: URL
    let duration: Double
    let pixelSize: CGSize
    let hasAudio: Bool
    let region: RecordingRegion
}

struct ExportedArtifact: Sendable {
    let fileURL: URL
    let format: RecordingExportFormat
    let fileSizeBytes: Int64
    let gifEngine: GifEncoderUsed?
}

enum RecordingError: Error, LocalizedError {
    case screenPermissionDenied(systemPromptShown: Bool)
    case microphonePermissionDenied
    case displayNotFound
    case writerSetupFailed(String)
    case streamFailed(String)
    case emptyRecording
    case exportFailed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .screenPermissionDenied:
            return "未获得屏幕录制权限，请在「系统设置 → 隐私与安全性 → 录屏与系统录音」中允许 Lanblip。\n\n提示：若列表中已勾选 Lanblip 仍无法录制，请先取消再重新勾选，然后重启 Lanblip。"
        case .microphonePermissionDenied:
            return "未获得麦克风权限，请在「系统设置 → 隐私与安全性 → 麦克风」中允许 Lanblip。"
        case .displayNotFound:
            return "未找到要录制的显示器。"
        case .writerSetupFailed(let detail):
            return "无法初始化录屏编码器：\(detail)"
        case .streamFailed(let detail):
            return "录屏流异常中断：\(detail)"
        case .emptyRecording:
            return "录屏时间过短，未采集到有效视频帧。"
        case .exportFailed(let detail):
            return "导出失败：\(detail)"
        case .cancelled:
            return "已取消操作。"
        }
    }
}

enum RecordingTimeFormatter {
    static func clockString(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    static func shortDuration(_ seconds: TimeInterval) -> String {
        if seconds < 60 {
            return String(format: "%.1fs", max(0, seconds))
        }
        return clockString(seconds)
    }

    static func byteSizeString(_ bytes: Int64) -> String {
        let kb = Double(bytes) / 1024.0
        if kb < 1024.0 {
            return String(format: "%.0f KB", max(kb, 1))
        }
        return String(format: "%.2f MB", kb / 1024.0)
    }
}

enum RecordingTempStorage {
    static let rootDirectory: URL = {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("LanblipRecordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static func makeTempFileURL(prefix: String, ext: String) -> URL {
        try? FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let unique = UUID().uuidString.prefix(6)
        return rootDirectory.appendingPathComponent("\(prefix)-\(formatter.string(from: Date()))-\(unique).\(ext)")
    }

    static func removeFileIfExists(_ url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }

    static func cleanOldFiles(olderThan age: TimeInterval = 60 * 60 * 6) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let cutoff = Date().addingTimeInterval(-age)
        for url in items {
            if let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
               let modDate = values.contentModificationDate,
               modDate < cutoff
            {
                try? fm.removeItem(at: url)
            }
        }
    }
}
