import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

enum ScreenCaptureError: Error, LocalizedError {
    case permissionDenied
    case noDisplaysAvailable
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "未获得屏幕录制权限，请在「系统设置 → 隐私与安全性 → 录屏与系统录音」中允许 Lanblip。\n\n提示：若列表中已勾选 Lanblip 仍无法截取，请先取消再重新勾选，然后重启 Lanblip。"
        case .noDisplaysAvailable:
            return "未检测到可截取的显示器。"
        case .captureFailed(let detail):
            return "截屏失败：\(detail)"
        }
    }
}

struct DetectedWindow: Sendable {
    let windowID: CGWindowID
    let frameInScreen: CGRect
    let ownerName: String
    let title: String
    let layer: Int
}

struct PixelColor: Equatable, Sendable {
    let r: UInt8
    let g: UInt8
    let b: UInt8

    var hexString: String {
        String(format: "#%02X%02X%02X", r, g, b)
    }

    var rgbString: String {
        "\(r), \(g), \(b)"
    }

    var nsColor: NSColor {
        NSColor(
            srgbRed: CGFloat(r) / 255.0,
            green: CGFloat(g) / 255.0,
            blue: CGFloat(b) / 255.0,
            alpha: 1.0
        )
    }
}

/// Fast pixel reader backed by a CGImage's raw data buffer (zero allocation per sample).
final class ImagePixelSampler: @unchecked Sendable {
    let width: Int
    let height: Int
    private let bytesPerRow: Int
    private let bytesPerPixel: Int
    private let isBGRA: Bool
    private let data: CFData?
    private let pointer: UnsafePointer<UInt8>?

    init(cgImage: CGImage) {
        self.width = cgImage.width
        self.height = cgImage.height
        self.bytesPerRow = cgImage.bytesPerRow
        self.bytesPerPixel = max(cgImage.bitsPerPixel / 8, 4)

        let byteOrder = cgImage.bitmapInfo.intersection(.byteOrderMask)
        let alphaInfo = cgImage.alphaInfo
        // Standard ScreenCaptureKit BGRA32 images use byteOrder32Little + premultipliedFirst/noneSkipFirst
        self.isBGRA = (byteOrder == .byteOrder32Little)
            && (alphaInfo == .premultipliedFirst || alphaInfo == .first || alphaInfo == .noneSkipFirst)

        if let rawData = cgImage.dataProvider?.data {
            self.data = rawData
            self.pointer = CFDataGetBytePtr(rawData)
        } else {
            self.data = nil
            self.pointer = nil
        }
    }

    /// Sample a pixel at CoreGraphics image coordinates (0,0 = top-left of image).
    func pixelColor(atPixelX x: Int, pixelY y: Int) -> PixelColor {
        guard let pointer, width > 0, height > 0 else {
            return PixelColor(r: 0, g: 0, b: 0)
        }
        let clampedX = min(max(x, 0), width - 1)
        let clampedY = min(max(y, 0), height - 1)
        let offset = clampedY * bytesPerRow + clampedX * bytesPerPixel

        if isBGRA {
            let b = pointer[offset]
            let g = pointer[offset + 1]
            let r = pointer[offset + 2]
            return PixelColor(r: r, g: g, b: b)
        } else {
            let r = pointer[offset]
            let g = pointer[offset + 1]
            let b = pointer[offset + 2]
            return PixelColor(r: r, g: g, b: b)
        }
    }
}

struct CapturedDisplay: @unchecked Sendable {
    let displayID: CGDirectDisplayID
    let screenFrame: CGRect
    let backingScaleFactor: CGFloat
    let cgImage: CGImage
    let pixelSampler: ImagePixelSampler
    /// Front-to-back windows intersecting this display, in display-local AppKit point coordinates (0,0 = bottom-left).
    let localWindows: [CGRect]

    /// Convert a display-local AppKit point (0,0 = bottom-left) to CGImage pixel coordinates (0,0 = top-left).
    func pixelPoint(fromLocalPoint point: CGPoint) -> (x: Int, y: Int) {
        let normX = point.x / max(screenFrame.width, 1)
        let normY = 1.0 - (point.y / max(screenFrame.height, 1))
        let px = Int((normX * CGFloat(cgImage.width)).rounded(.down))
        let py = Int((normY * CGFloat(cgImage.height)).rounded(.down))
        return (
            x: min(max(px, 0), max(cgImage.width - 1, 0)),
            y: min(max(py, 0), max(cgImage.height - 1, 0))
        )
    }

    func sampleColor(atLocalPoint point: CGPoint) -> PixelColor {
        let (px, py) = pixelPoint(fromLocalPoint: point)
        return pixelSampler.pixelColor(atPixelX: px, pixelY: py)
    }

    /// Find the topmost auto-detected window containing a display-local point.
    func detectedWindowRect(atLocalPoint point: CGPoint) -> CGRect? {
        for rect in localWindows {
            if rect.contains(point) {
                return rect
            }
        }
        return nil
    }
}

private struct ScreenDescriptor: Sendable {
    let displayID: CGDirectDisplayID
    let frame: CGRect
    let backingScaleFactor: CGFloat
}

enum ScreenCaptureEngine {
    static func hasPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    static func requestPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    static func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    static func isPermissionError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain && nsError.code == SCStreamError.userDeclined.rawValue {
            return true
        }
        return !hasPermission()
    }

    /// Probes ScreenCaptureKit directly rather than relying solely on CGPreflightScreenCaptureAccess(),
    /// which can stay cached as false in-process right after toggling permission.
    static func probeLivePermission() async -> Bool {
        do {
            _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            return true
        } catch {
            if !hasPermission() {
                _ = requestPermission()
            }
            return false
        }
    }

    /// Lightweight front-to-back window detection per display (in display-local AppKit coordinates)
    /// without freezing or capturing display images. Reused by recording region selection.
    @MainActor
    static func detectLocalWindows(
        for screens: [NSScreen],
        excludingWindowIDs: Set<CGWindowID> = []
    ) -> [CGDirectDisplayID: [CGRect]] {
        guard !screens.isEmpty else { return [:] }
        let primaryScreen = screens.first(where: { $0.frame.origin == .zero }) ?? screens[0]
        let detectedWindows = snapshotOnScreenWindows(primaryScreenHeight: primaryScreen.frame.height)
            .filter { !excludingWindowIDs.contains($0.windowID) }

        var result: [CGDirectDisplayID: [CGRect]] = [:]
        for screen in screens {
            guard let idNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let displayID = CGDirectDisplayID(idNumber.uint32Value)
            let localBounds = CGRect(origin: .zero, size: screen.frame.size)
            let localWindows: [CGRect] = detectedWindows.compactMap { win in
                let clipped = win.frameInScreen.intersection(screen.frame)
                guard !clipped.isNull, clipped.width >= 16, clipped.height >= 16 else {
                    return nil
                }
                let local = CGRect(
                    x: (clipped.origin.x - screen.frame.origin.x).rounded(),
                    y: (clipped.origin.y - screen.frame.origin.y).rounded(),
                    width: clipped.width.rounded(),
                    height: clipped.height.rounded()
                ).intersection(localBounds)
                guard !local.isNull, local.width >= 16, local.height >= 16 else { return nil }
                return local
            }
            result[displayID] = localWindows
        }
        return result
    }

    /// Capture all active displays simultaneously using ScreenCaptureKit along with on-screen window geometry.
    @MainActor
    static func captureAllDisplays(showsCursor: Bool = false) async throws -> [CapturedDisplay] {
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            throw ScreenCaptureError.noDisplaysAvailable
        }

        let descriptors: [ScreenDescriptor] = screens.compactMap { screen in
            guard let idNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            return ScreenDescriptor(
                displayID: CGDirectDisplayID(idNumber.uint32Value),
                frame: screen.frame,
                backingScaleFactor: screen.backingScaleFactor
            )
        }

        guard !descriptors.isEmpty else {
            throw ScreenCaptureError.noDisplaysAvailable
        }

        let primaryScreen = screens.first(where: { $0.frame.origin == .zero }) ?? screens[0]
        let primaryHeight = primaryScreen.frame.height
        let detectedWindows = snapshotOnScreenWindows(primaryScreenHeight: primaryHeight)

        let shareableContent: SCShareableContent
        do {
            shareableContent = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            if isPermissionError(error) {
                _ = requestPermission()
                throw ScreenCaptureError.permissionDenied
            }
            throw ScreenCaptureError.captureFailed(error.localizedDescription)
        }

        let displaysByID: [CGDirectDisplayID: SCDisplay] = Dictionary(
            uniqueKeysWithValues: shareableContent.displays.map { ($0.displayID, $0) }
        )

        var results: [CapturedDisplay] = []
        results.reserveCapacity(descriptors.count)

        for desc in descriptors {
            guard let scDisplay = displaysByID[desc.displayID] else { continue }

            let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.width = max(Int((desc.frame.width * desc.backingScaleFactor).rounded()), 1)
            config.height = max(Int((desc.frame.height * desc.backingScaleFactor).rounded()), 1)
            config.showsCursor = showsCursor
            config.capturesAudio = false
            config.scalesToFit = false
            config.pixelFormat = kCVPixelFormatType_32BGRA

            let cgImage: CGImage
            do {
                cgImage = try await SCScreenshotManager.captureImage(
                    contentFilter: filter,
                    configuration: config
                )
            } catch {
                throw ScreenCaptureError.captureFailed(error.localizedDescription)
            }

            let localBounds = CGRect(origin: .zero, size: desc.frame.size)
            let localWindows: [CGRect] = detectedWindows.compactMap { win in
                let clipped = win.frameInScreen.intersection(desc.frame)
                guard !clipped.isNull, clipped.width >= 16, clipped.height >= 16 else {
                    return nil
                }
                let local = CGRect(
                    x: (clipped.origin.x - desc.frame.origin.x).rounded(),
                    y: (clipped.origin.y - desc.frame.origin.y).rounded(),
                    width: clipped.width.rounded(),
                    height: clipped.height.rounded()
                ).intersection(localBounds)
                guard !local.isNull, local.width >= 16, local.height >= 16 else { return nil }
                return local
            }

            results.append(
                CapturedDisplay(
                    displayID: desc.displayID,
                    screenFrame: desc.frame,
                    backingScaleFactor: desc.backingScaleFactor,
                    cgImage: cgImage,
                    pixelSampler: ImagePixelSampler(cgImage: cgImage),
                    localWindows: localWindows
                )
            )
        }

        guard !results.isEmpty else {
            throw ScreenCaptureError.noDisplaysAvailable
        }
        return results
    }

    private static func snapshotOnScreenWindows(primaryScreenHeight: CGFloat) -> [DetectedWindow] {
        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        let maxLayer = Int(CGWindowLevelForKey(.floatingWindow))
        var windows: [DetectedWindow] = []
        windows.reserveCapacity(infoList.count)

        for info in infoList {
            guard
                let windowID = info[kCGWindowNumber as String] as? CGWindowID,
                let layer = info[kCGWindowLayer as String] as? Int,
                layer >= 0,
                layer <= maxLayer,
                let alpha = info[kCGWindowAlpha as String] as? Double,
                alpha > 0.01,
                let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                let cgRect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                cgRect.width >= 16,
                cgRect.height >= 16
            else {
                continue
            }

            let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? ""
            let title = (info[kCGWindowName as String] as? String) ?? ""

            // Skip invisible system helper overlays
            if ownerName == "Window Server" || ownerName == "Wallpaper" {
                continue
            }
            if ownerName == "Dock" && title.isEmpty && cgRect.width > 300 && cgRect.height > 300 {
                continue
            }

            let appKitRect = CGRect(
                x: cgRect.origin.x,
                y: primaryScreenHeight - cgRect.origin.y - cgRect.height,
                width: cgRect.width,
                height: cgRect.height
            )

            windows.append(
                DetectedWindow(
                    windowID: windowID,
                    frameInScreen: appKitRect,
                    ownerName: ownerName,
                    title: title,
                    layer: layer
                )
            )
        }

        return windows
    }
}
