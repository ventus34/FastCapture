import Foundation
@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import os

public final class AVFoundationCaptureBackend: NSObject, CaptureBackend, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    public let kind: CaptureBackendKind = .avFoundation
    public weak var delegate: CaptureBackendDelegate?

    private let sessionQueue = DispatchQueue(label: "com.fastcapture.avf.session", qos: .userInitiated)
    private let callbackQueue = DispatchQueue(label: "com.fastcapture.avf.frames", qos: .userInteractive)
    private var session: AVCaptureSession?
    private var errorObserver: NSObjectProtocol?
    private var sequenceNumber: UInt64 = 0
    private var isStopped = false

    public override init() {
        super.init()
    }

    public func start(configuration: CaptureConfiguration, device deviceDesc: CaptureDeviceDescriptor, restoreToneMapOnExit: Bool) throws {
        guard let avUID = deviceDesc.avUniqueID,
              let avDevice = AVCaptureDevice(uniqueID: avUID) else {
            throw CaptureError.deviceNotFound(deviceDesc.name)
        }

        let authStatus = AVCaptureDevice.authorizationStatus(for: .video)
        if authStatus == .denied || authStatus == .restricted {
            throw CaptureError.cameraPermissionDenied
        }
        if authStatus == .notDetermined {
            let sem = DispatchSemaphore(value: 0)
            let grantedLock = OSAllocatedUnfairLock(initialState: false)
            AVCaptureDevice.requestAccess(for: .video) { ok in
                grantedLock.withLock { $0 = ok }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 60)
            if !grantedLock.withLock({ $0 }) {
                throw CaptureError.cameraPermissionDenied
            }
        }

        guard let avIdx = configuration.format.avFormatIndex,
              avIdx >= 0, avIdx < avDevice.formats.count else {
            throw CaptureError.formatUnavailable("\(configuration.resolution) @ \(Int(configuration.frameRate)) fps")
        }
        let targetFormat = avDevice.formats[avIdx]

        let newSession = AVCaptureSession()
        newSession.beginConfiguration()

        let input = try AVCaptureDeviceInput(device: avDevice)
        guard newSession.canAddInput(input) else {
            newSession.commitConfiguration()
            throw CaptureError.sessionFailed("Cannot add capture device input.")
        }
        newSession.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [:] // Keep native pixel format; avoid CPU conversion
        output.setSampleBufferDelegate(self, queue: callbackQueue)
        guard newSession.canAddOutput(output) else {
            newSession.commitConfiguration()
            throw CaptureError.sessionFailed("Cannot add video data output.")
        }
        newSession.addOutput(output)
        newSession.commitConfiguration()

        // Lock and configure exact format + frame rate
        try avDevice.lockForConfiguration()
        defer { avDevice.unlockForConfiguration() }
        avDevice.activeFormat = targetFormat

        if let matchingRange = targetFormat.videoSupportedFrameRateRanges.min(by: {
            abs($0.maxFrameRate - configuration.frameRate) < abs($1.maxFrameRate - configuration.frameRate)
        }), abs(matchingRange.maxFrameRate - configuration.frameRate) <= 0.5 {
            avDevice.activeVideoMinFrameDuration = matchingRange.minFrameDuration
            avDevice.activeVideoMaxFrameDuration = matchingRange.minFrameDuration
        }

        self.isStopped = false
        self.sequenceNumber = 0
        self.session = newSession

        errorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: newSession,
            queue: nil
        ) { [weak self] note in
            guard let self else { return }
            let err = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            self.delegate?.captureBackend(self, didFailWithError: CaptureError.sessionFailed(err?.localizedDescription ?? "AVCaptureSession runtime error"))
        }

        sessionQueue.async { [weak self] in
            guard let self else { return }
            newSession.startRunning()

            // Inspect ACTUAL negotiated activeFormat & frame duration (macOS may substitute!).
            let activeDesc = avDevice.activeFormat.formatDescription
            let dims = CMVideoFormatDescriptionGetDimensions(activeDesc)
            let negRes = CaptureResolution(width: Int(dims.width), height: Int(dims.height))
            let negFourCC = fourCCString(CMFormatDescriptionGetMediaSubType(activeDesc))
            let negMinDur = CMTimeGetSeconds(avDevice.activeVideoMinFrameDuration)
            let negFPS = negMinDur > 0 ? (1.0 / negMinDur) : 0
            let is10Bit = (negFourCC == "x420" || negFourCC == "xf20")

            var warnings: [String] = []
            if negRes != configuration.resolution {
                warnings.append("Resolution negotiated \(negRes) instead of \(configuration.resolution)")
            }
            if negFourCC != configuration.format.pixelFormatFourCC {
                warnings.append("Pixel format negotiated \(negFourCC) instead of \(configuration.format.pixelFormatFourCC)")
            }
            if abs(negFPS - configuration.frameRate) > 1.0 && negFPS > 0 {
                warnings.append(String(format: "Frame rate negotiated %.2f fps instead of %.2f fps", negFPS, configuration.frameRate))
            }

            let info = NegotiatedCaptureInfo(
                resolution: negRes,
                frameRate: negFPS,
                pixelFormatFourCC: negFourCC,
                bitDepth: is10Bit ? 10 : 8,
                backend: .avFoundation,
                warning: warnings.isEmpty ? nil : warnings.joined(separator: "; ")
            )
            self.delegate?.captureBackend(self, didNegotiate: info)
        }
    }

    public func stop() {
        isStopped = true
        if let obs = errorObserver {
            NotificationCenter.default.removeObserver(obs)
            errorObserver = nil
        }
        let s = session
        session = nil
        if let s {
            sessionQueue.sync {
                if s.isRunning {
                    s.stopRunning()
                }
            }
        }
    }

    public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard !isStopped, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let hostNs = monotonicHostTimeNanoseconds()
        let sbPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let pts = (sbPTS.isValid && sbPTS.isNumeric && !sbPTS.isIndefinite) ? sbPTS : hostCMTimeNow()
        sequenceNumber &+= 1
        let color = ColorDescriptor.from(pixelBuffer: pixelBuffer)

        let frame = CapturedVideoFrame(
            pixelBuffer: pixelBuffer,
            presentationTime: pts,
            hostTimeNanoseconds: hostNs,
            sequenceNumber: sequenceNumber,
            color: color
        )
        delegate?.captureBackend(self, didOutputVideo: frame)
    }
}
