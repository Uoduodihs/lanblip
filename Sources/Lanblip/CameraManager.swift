import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

enum CameraTransportKind: Equatable, Sendable {
    case usb
    case builtIn
    case continuity
    case otherExternal

    var menuBadge: String {
        switch self {
        case .usb: return " [USB]"
        case .builtIn: return ""
        case .continuity: return " [连续互通]"
        case .otherExternal: return " [外接/虚拟]"
        }
    }
}

struct CameraDeviceInfo: Equatable, Sendable {
    let uniqueID: String
    let modelID: String
    let localizedName: String
    let transportKind: CameraTransportKind
    let isSuspended: Bool

    var isExternal: Bool {
        transportKind == .usb || transportKind == .otherExternal
    }
}

struct CameraPreference: Equatable, Sendable {
    let uniqueID: String
    let modelID: String
    let localizedName: String
}

enum CameraRuntimeEvent: Sendable {
    case firstFrameReady(aspectRatio: CGFloat)
    case dimensionsChanged(aspectRatio: CGFloat)
    case deviceDisconnected(deviceName: String)
    case runtimeError(String)
    case interrupted(String)
    case interruptionEnded
}

enum CameraError: Error, LocalizedError {
    case permissionDenied
    case noCameraAvailable
    case cannotCreateInput(String)
    case cannotCreateOutput(String)
    case noFrameAvailable
    case imageEncodingFailed

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "未获得摄像头权限，请在「系统设置 → 隐私与安全性 → 摄像头」中允许 Lanblip。"
        case .noCameraAvailable:
            return "未检测到可用摄像头，请检查 USB 摄像头连接。"
        case .cannotCreateInput(let detail):
            return "无法打开摄像头：\(detail)"
        case .cannotCreateOutput(let detail):
            return "无法创建视频输出：\(detail)"
        case .noFrameAvailable:
            return "摄像头尚未输出画面，请稍后再试。"
        case .imageEncodingFailed:
            return "图像编码失败。"
        }
    }
}

final class CameraManager: NSObject, @unchecked Sendable {
    let session = AVCaptureSession()

    private static let usbTransportType: Int32 = 0x75736220        // 'usb '
    private static let builtInTransportType: Int32 = 0x626c746e    // 'bltn'
    private static let thunderboltTransportType: Int32 = 0x74627420 // 'tbt '
    private static let pciTransportType: Int32 = 0x70636920        // 'pci '
    private static let fireWireTransportType: Int32 = 0x66772020   // 'fw  '
    private static let virtualTransportType: Int32 = 0x76697274    // 'virt'

    private let sessionQueue = DispatchQueue(label: "com.lanblip.camera.session", qos: .userInitiated)
    private let videoOutputQueue = DispatchQueue(label: "com.lanblip.camera.output", qos: .userInitiated)
    private let stateLock = NSLock()

    private var latestPixelBuffer: CVPixelBuffer?
    private var lastFrameSize: (width: Int, height: Int)?
    private var hasDeliveredFirstFrame = false
    private var activeToken: UInt64 = 0
    private var currentDeviceID: String?
    private var currentDeviceName: String?
    private var _preferredCamera: CameraPreference?
    private var _onRuntimeEvent: (@Sendable (CameraRuntimeEvent) -> Void)?
    private var notificationObservers: [NSObjectProtocol] = []

    var preferredCamera: CameraPreference? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _preferredCamera
        }
        set {
            stateLock.lock()
            _preferredCamera = newValue
            stateLock.unlock()
        }
    }

    var onRuntimeEvent: (@Sendable (CameraRuntimeEvent) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onRuntimeEvent
        }
        set {
            stateLock.lock()
            _onRuntimeEvent = newValue
            stateLock.unlock()
        }
    }

    override init() {
        super.init()
        installObservers()
    }

    deinit {
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func installObservers() {
        let nc = NotificationCenter.default

        let runtimeErrObs = nc.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: session,
            queue: nil
        ) { [weak self] notification in
            guard let self else { return }
            let err = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError
            let message = err?.localizedDescription ?? "摄像头采集发生异常"
            self.sessionQueue.async { [weak self] in
                guard let self else { return }
                let isActive = self.withStateLock { self.currentDeviceID != nil }
                guard isActive else { return }
                if !self.session.isRunning {
                    self.session.startRunning()
                }
                self.emitRuntimeEvent(.runtimeError(message))
            }
        }

        let interruptedObs = nc.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: session,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            let isActive = self.withStateLock { self.currentDeviceID != nil }
            guard isActive else { return }
            self.emitRuntimeEvent(.interrupted("摄像头被其他应用或系统中断"))
        }

        let interruptionEndedObs = nc.addObserver(
            forName: AVCaptureSession.interruptionEndedNotification,
            object: session,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            let isActive = self.withStateLock { self.currentDeviceID != nil }
            guard isActive else { return }
            self.emitRuntimeEvent(.interruptionEnded)
        }

        let disconnectedObs = nc.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard
                let self,
                let device = notification.object as? AVCaptureDevice
            else {
                return
            }
            let matchedName: String? = self.withStateLock {
                guard self.currentDeviceID == device.uniqueID else { return nil }
                return self.currentDeviceName ?? device.localizedName
            }
            if let name = matchedName {
                self.emitRuntimeEvent(.deviceDisconnected(deviceName: name))
            }
        }

        notificationObservers = [runtimeErrObs, interruptedObs, interruptionEndedObs, disconnectedObs]
    }

    private func withStateLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    private func emitRuntimeEvent(_ event: CameraRuntimeEvent) {
        let handler = withStateLock { _onRuntimeEvent }
        handler?(event)
    }

    private static func classifyTransport(for device: AVCaptureDevice) -> CameraTransportKind {
        if device.deviceType == .continuityCamera
            || device.modelID.hasPrefix("iPhone")
            || device.modelID.hasPrefix("iPad")
        {
            return .continuity
        }
        if device.transportType == usbTransportType {
            return .usb
        }
        if device.deviceType == .builtInWideAngleCamera
            || device.transportType == builtInTransportType
        {
            return .builtIn
        }
        return .otherExternal
    }

    private static func isWiredExternal(_ device: AVCaptureDevice) -> Bool {
        let kind = classifyTransport(for: device)
        if kind == .usb { return true }
        guard kind == .otherExternal else { return false }
        let t = device.transportType
        return t == thunderboltTransportType
            || t == pciTransportType
            || t == fireWireTransportType
    }

    private static func discoverVideoDevices() -> [AVCaptureDevice] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external, .builtInWideAngleCamera, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        )
        // Deduplicate by uniqueID just in case macOS reports a device under multiple types
        var seen = Set<String>()
        var result: [AVCaptureDevice] = []
        for device in discovery.devices where seen.insert(device.uniqueID).inserted {
            result.append(device)
        }
        return result
    }

    static func listDevices() -> [CameraDeviceInfo] {
        discoverVideoDevices().map { device in
            CameraDeviceInfo(
                uniqueID: device.uniqueID,
                modelID: device.modelID,
                localizedName: device.localizedName,
                transportKind: classifyTransport(for: device),
                isSuspended: device.isSuspended
            )
        }
    }

    static func selectDevice(preferred: CameraPreference?) -> AVCaptureDevice? {
        let devices = discoverVideoDevices()
        guard !devices.isEmpty else { return nil }

        if let preferred {
            // 1. Exact uniqueID match
            if let exact = devices.first(where: { $0.uniqueID == preferred.uniqueID && !$0.isSuspended }) {
                return exact
            }
            if let exact = devices.first(where: { $0.uniqueID == preferred.uniqueID }) {
                return exact
            }
            // 2. Same camera moved to another USB port (uniqueID embeds port locationID on macOS)
            if !preferred.modelID.isEmpty,
               let byModel = devices.first(where: {
                   $0.modelID == preferred.modelID
                       && $0.localizedName == preferred.localizedName
                       && !$0.isSuspended
               })
            {
                return byModel
            }
        }

        let available = devices.filter { !$0.isSuspended }
        let pool = available.isEmpty ? devices : available

        // Auto priority:
        // 1. Real wired USB / Thunderbolt / PCIe external camera (excludes Continuity & virtual cams)
        if let usb = pool.first(where: { classifyTransport(for: $0) == .usb }) {
            return usb
        }
        if let wired = pool.first(where: { isWiredExternal($0) }) {
            return wired
        }
        // 2. Built-in camera (avoid accidentally waking iPhone Continuity or picking blank OBS Virtual)
        if let builtIn = pool.first(where: { classifyTransport(for: $0) == .builtIn }) {
            return builtIn
        }
        // 3. Non-virtual external camera
        if let nonVirtual = pool.first(where: { $0.transportType != virtualTransportType }) {
            return nonVirtual
        }
        return pool.first
    }

    static func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .video)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private func configureAutoControls(for device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }

        if device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposureMode = .continuousAutoExposure
        }
        if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
            device.whiteBalanceMode = .continuousAutoWhiteBalance
        }
        if device.isFocusModeSupported(.continuousAutoFocus) {
            device.focusMode = .continuousAutoFocus
        }
    }

    private func selectBestDeviceFormat(for device: AVCaptureDevice) {
        guard !device.formats.isEmpty else { return }

        // Prefer highest usable resolution up to 1080p with >= 20 fps, fallback to widest available
        var bestFormat: AVCaptureDevice.Format?
        var bestScore: Double = -1

        for format in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dims.width > 0, dims.height > 0 else { continue }
            let pixels = Double(dims.width) * Double(dims.height)
            let maxFps = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            let cappedPixels = min(pixels, 1920.0 * 1080.0)
            let fpsBonus = maxFps >= 20 ? 1.0 : 0.25
            let score = cappedPixels * fpsBonus + min(maxFps, 60.0)
            if score > bestScore {
                bestScore = score
                bestFormat = format
            }
        }

        if let bestFormat, (try? device.lockForConfiguration()) != nil {
            device.activeFormat = bestFormat
            device.unlockForConfiguration()
        }
    }

    private func computeAspectRatio(for device: AVCaptureDevice, connection: AVCaptureConnection?) -> CGFloat {
        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        guard dims.width > 0, dims.height > 0 else { return 16.0 / 9.0 }
        var w = CGFloat(dims.width)
        var h = CGFloat(dims.height)
        if let angle = connection?.videoRotationAngle {
            let normalized = Int(angle.rounded()) % 180
            if normalized == 90 {
                swap(&w, &h)
            }
        }
        return w / h
    }

    func start(
        completion: @escaping @Sendable (Result<(deviceName: String, aspectRatio: CGFloat), CameraError>) -> Void
    ) {
        let preferred = preferredCamera
        let token: UInt64 = withStateLock {
            activeToken &+= 1
            latestPixelBuffer = nil
            lastFrameSize = nil
            hasDeliveredFirstFrame = false
            return activeToken
        }

        sessionQueue.async { [weak self] in
            guard let self else { return }
            let stillValid = self.withStateLock { self.activeToken == token }
            guard stillValid else { return }

            guard let device = Self.selectDevice(preferred: preferred) else {
                completion(.failure(.noCameraAvailable))
                return
            }

            if self.session.isRunning {
                self.session.stopRunning()
            }

            self.session.beginConfiguration()
            for input in self.session.inputs {
                self.session.removeInput(input)
            }
            for output in self.session.outputs {
                self.session.removeOutput(output)
            }

            let input: AVCaptureDeviceInput
            do {
                input = try AVCaptureDeviceInput(device: device)
            } catch {
                self.session.commitConfiguration()
                completion(.failure(.cannotCreateInput(error.localizedDescription)))
                return
            }

            // Pick a preset this device actually supports BEFORE adding the input,
            // so a stale preset from a previous camera never rejects a new device.
            let candidatePresets: [AVCaptureSession.Preset] = [
                .high, .hd1920x1080, .hd1280x720, .medium, .vga640x480, .low
            ]
            var appliedPreset = false
            for preset in candidatePresets {
                if device.supportsSessionPreset(preset) && self.session.canSetSessionPreset(preset) {
                    self.session.sessionPreset = preset
                    if self.session.canAddInput(input) {
                        appliedPreset = true
                        break
                    }
                }
            }

            guard self.session.canAddInput(input) else {
                self.session.commitConfiguration()
                completion(.failure(.cannotCreateInput("设备不支持当前会话输入")))
                return
            }
            self.session.addInput(input)

            if !appliedPreset {
                self.selectBestDeviceFormat(for: device)
            }

            let videoOutput = AVCaptureVideoDataOutput()
            let availableFormats = videoOutput.availableVideoPixelFormatTypes
            if availableFormats.isEmpty || availableFormats.contains(kCVPixelFormatType_32BGRA) {
                videoOutput.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ]
            } else {
                videoOutput.videoSettings = [:]
            }
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: self.videoOutputQueue)

            var outputAdded = false
            if self.session.canAddOutput(videoOutput) {
                self.session.addOutput(videoOutput)
                outputAdded = true
            } else {
                // Retry with native pixel format if BGRA conversion is rejected
                videoOutput.videoSettings = [:]
                if self.session.canAddOutput(videoOutput) {
                    self.session.addOutput(videoOutput)
                    outputAdded = true
                }
            }

            guard outputAdded else {
                self.session.removeInput(input)
                self.session.commitConfiguration()
                completion(.failure(.cannotCreateOutput("无法向会话添加视频输出通道")))
                return
            }

            // Honor user's camera preview mirror preference (default false for physical objects / notes / whiteboards)
            let mirrorPreview = UserDefaults.standard.bool(forKey: "com.lanblip.camera.mirrorPreview.v1")
            let videoConnection = videoOutput.connection(with: .video)
            if let videoConnection, videoConnection.isVideoMirroringSupported {
                videoConnection.automaticallyAdjustsVideoMirroring = false
                videoConnection.isVideoMirrored = mirrorPreview
            }

            self.session.commitConfiguration()

            // Re-check token before starting hardware stream
            let stillValidBeforeStart = self.withStateLock { self.activeToken == token }
            guard stillValidBeforeStart else {
                self.teardownSessionLockedOnQueue()
                return
            }

            self.configureAutoControls(for: device)
            let aspect = self.computeAspectRatio(for: device, connection: videoConnection)

            self.withStateLock {
                self.currentDeviceID = device.uniqueID
                self.currentDeviceName = device.localizedName
            }

            self.session.startRunning()

            // Re-apply auto controls after startRunning because some UVC drivers ignore writes while idle
            self.configureAutoControls(for: device)

            let stillValidAfterStart = self.withStateLock { self.activeToken == token }
            guard stillValidAfterStart else {
                self.teardownSessionLockedOnQueue()
                return
            }

            completion(.success((deviceName: device.localizedName, aspectRatio: aspect)))
        }
    }

    func stop() {
        withStateLock {
            activeToken &+= 1
            currentDeviceID = nil
            currentDeviceName = nil
            latestPixelBuffer = nil
            lastFrameSize = nil
            hasDeliveredFirstFrame = false
        }

        sessionQueue.async { [weak self] in
            self?.teardownSessionLockedOnQueue()
        }
    }

    private func teardownSessionLockedOnQueue() {
        if session.isRunning {
            session.stopRunning()
        }
        session.beginConfiguration()
        for input in session.inputs {
            session.removeInput(input)
        }
        for output in session.outputs {
            session.removeOutput(output)
        }
        session.commitConfiguration()

        withStateLock {
            latestPixelBuffer = nil
            lastFrameSize = nil
            hasDeliveredFirstFrame = false
        }
    }

    func captureCurrentFramePNG() -> Result<Data, CameraError> {
        let pixelBuffer: CVPixelBuffer? = withStateLock { latestPixelBuffer }

        guard let pixelBuffer else {
            return .failure(.noFrameAvailable)
        }

        var cgImage: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImage)
        guard status == noErr, let image = cgImage else {
            return .failure(.imageEncodingFailed)
        }

        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return .failure(.imageEncodingFailed)
        }

        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            return .failure(.imageEncodingFailed)
        }

        return .success(mutableData as Data)
    }
}

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)

        enum FrameTransition {
            case none
            case firstFrame(CGFloat)
            case resized(CGFloat)
        }

        let transition: FrameTransition = withStateLock {
            guard currentDeviceID != nil else { return .none }
            latestPixelBuffer = pixelBuffer
            guard w > 0, h > 0 else { return .none }
            let aspect = CGFloat(w) / CGFloat(h)
            if !hasDeliveredFirstFrame {
                hasDeliveredFirstFrame = true
                lastFrameSize = (w, h)
                return .firstFrame(aspect)
            }
            if let prev = lastFrameSize, (prev.width != w || prev.height != h) {
                lastFrameSize = (w, h)
                return .resized(aspect)
            }
            return .none
        }

        switch transition {
        case .none:
            break
        case .firstFrame(let aspect):
            emitRuntimeEvent(.firstFrameReady(aspectRatio: aspect))
        case .resized(let aspect):
            emitRuntimeEvent(.dimensionsChanged(aspectRatio: aspect))
        }
    }
}
