import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

struct CameraDeviceInfo: Equatable, Sendable {
    let uniqueID: String
    let localizedName: String
    let isExternal: Bool
}

enum CameraError: Error, LocalizedError {
    case permissionDenied
    case noCameraAvailable
    case cannotCreateInput(String)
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
        case .noFrameAvailable:
            return "摄像头尚未输出画面，请稍后再试。"
        case .imageEncodingFailed:
            return "图像编码失败。"
        }
    }
}

final class CameraManager: NSObject, @unchecked Sendable {
    let session = AVCaptureSession()

    private let sessionQueue = DispatchQueue(label: "com.lanblip.camera.session", qos: .userInitiated)
    private let videoOutputQueue = DispatchQueue(label: "com.lanblip.camera.output", qos: .userInitiated)
    private let frameLock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?
    private var currentDeviceID: String?

    var preferredDeviceID: String?

    static func listDevices() -> [CameraDeviceInfo] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external, .builtInWideAngleCamera, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        )
        return discovery.devices.map { device in
            CameraDeviceInfo(
                uniqueID: device.uniqueID,
                localizedName: device.localizedName,
                isExternal: device.deviceType == .external
            )
        }
    }

    static func selectDevice(preferredID: String?) -> AVCaptureDevice? {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external, .builtInWideAngleCamera, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        )
        let devices = discovery.devices
        if let preferredID, let matched = devices.first(where: { $0.uniqueID == preferredID }) {
            return matched
        }
        // Prefer external USB camera over built-in camera
        if let external = devices.first(where: { $0.deviceType == .external }) {
            return external
        }
        return devices.first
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

    func start(completion: @escaping @Sendable (Result<(deviceName: String, aspectRatio: CGFloat), CameraError>) -> Void) {
        let preferred = preferredDeviceID
        sessionQueue.async { [weak self] in
            guard let self else { return }

            guard let device = Self.selectDevice(preferredID: preferred) else {
                completion(.failure(.noCameraAvailable))
                return
            }

            self.frameLock.lock()
            self.latestPixelBuffer = nil
            self.frameLock.unlock()

            self.session.beginConfiguration()
            for input in self.session.inputs {
                self.session.removeInput(input)
            }
            for output in self.session.outputs {
                self.session.removeOutput(output)
            }

            if self.session.canSetSessionPreset(.high) {
                self.session.sessionPreset = .high
            }

            do {
                let input = try AVCaptureDeviceInput(device: device)
                guard self.session.canAddInput(input) else {
                    self.session.commitConfiguration()
                    completion(.failure(.cannotCreateInput("无法添加输入源")))
                    return
                }
                self.session.addInput(input)
            } catch {
                self.session.commitConfiguration()
                completion(.failure(.cannotCreateInput(error.localizedDescription)))
                return
            }

            let videoOutput = AVCaptureVideoDataOutput()
            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: self.videoOutputQueue)

            if self.session.canAddOutput(videoOutput) {
                self.session.addOutput(videoOutput)
            }

            // Strictly disable mirroring for physical objects / notes / whiteboards / PCBs
            if let connection = videoOutput.connection(with: .video) {
                if connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = false
                }
            }

            self.session.commitConfiguration()
            self.currentDeviceID = device.uniqueID

            // Ensure USB cameras don't stay stuck in locked exposure/focus/WB
            if (try? device.lockForConfiguration()) != nil {
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                device.unlockForConfiguration()
            }

            let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
            let aspect: CGFloat = (dims.width > 0 && dims.height > 0)
                ? CGFloat(dims.width) / CGFloat(dims.height)
                : (16.0 / 9.0)

            self.session.startRunning()
            completion(.success((deviceName: device.localizedName, aspectRatio: aspect)))
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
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
            self.session.commitConfiguration()

            self.frameLock.lock()
            self.latestPixelBuffer = nil
            self.frameLock.unlock()
        }
    }

    func captureCurrentFramePNG() -> Result<Data, CameraError> {
        frameLock.lock()
        let pixelBuffer = latestPixelBuffer
        frameLock.unlock()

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
        frameLock.lock()
        latestPixelBuffer = pixelBuffer
        frameLock.unlock()
    }
}
