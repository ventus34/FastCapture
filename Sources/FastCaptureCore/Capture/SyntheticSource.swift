import Foundation
import CoreVideo
import CoreMedia

/// Deterministic synthetic HDR10 PQ / SDR video + audio source for hardware-free automated tests
/// and optional in-app HDR verification without an attached capture card.
public final class SyntheticCaptureBackend: CaptureBackend, @unchecked Sendable {
    public let kind: CaptureBackendKind = .synthetic
    public weak var delegate: CaptureBackendDelegate?

    private let queue = DispatchQueue(label: "com.fastcapture.synthetic", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var sequenceNumber: UInt64 = 0
    private var audioSampleCursor: Int64 = 0
    private var running = false
    private var pool: CVPixelBufferPool?
    private var patternNits: Double = 600.0

    public init(patternNits: Double = 600.0) {
        self.patternNits = patternNits
    }

    public func start(configuration: CaptureConfiguration, device: CaptureDeviceDescriptor, restoreToneMapOnExit: Bool) throws {
        stop()
        let width = configuration.resolution.width
        let height = configuration.resolution.height
        let fps = max(1.0, configuration.frameRate)
        let isHDR = configuration.dynamicRange == .hdr
        let pixFmt = isHDR ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixFmt,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        var createdPool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &createdPool) == kCVReturnSuccess,
              let createdPool else {
            throw CaptureError.sessionFailed("Unable to allocate synthetic pixel buffer pool.")
        }
        self.pool = createdPool
        self.sequenceNumber = 0
        self.audioSampleCursor = 0
        self.running = true

        delegate?.captureBackend(self, didNegotiate: NegotiatedCaptureInfo(
            resolution: configuration.resolution,
            frameRate: fps,
            pixelFormatFourCC: fourCCString(pixFmt),
            bitDepth: isHDR ? 10 : 8,
            backend: .synthetic,
            toneMapHardwareState: "Synthetic"
        ))

        let timer = DispatchSource.makeTimerSource(queue: queue)
        let intervalNs = Int((1_000_000_000.0 / fps).rounded())
        timer.schedule(deadline: .now(), repeating: .nanoseconds(intervalNs))
        timer.setEventHandler { [weak self] in
            self?.emitTick(width: width, height: height, fps: fps, isHDR: isHDR)
        }
        timer.resume()
        self.timer = timer
    }

    public func stop() {
        running = false
        timer?.cancel()
        timer = nil
        pool = nil
    }

    private func emitTick(width: Int, height: Int, fps: Double, isHDR: Bool) {
        guard running, let pool else { return }
        sequenceNumber &+= 1
        guard let pb = isHDR
            ? Self.makeHDR10CalibrationFrame(width: width, height: height, pool: pool, patchNits: patternNits, frameIndex: Int(sequenceNumber))
            : Self.makeSDRTestFrame(width: width, height: height, pool: pool, frameIndex: Int(sequenceNumber)) else {
            return
        }

        let hostNs = monotonicHostTimeNanoseconds()
        let pts = hostCMTimeNow()
        let color = isHDR ? ColorDescriptor.hdr10PQ : ColorDescriptor.sdrBT709
        color.attach(to: pb)

        delegate?.captureBackend(self, didOutputVideo: CapturedVideoFrame(
            pixelBuffer: pb,
            presentationTime: pts,
            hostTimeNanoseconds: hostNs,
            sequenceNumber: sequenceNumber,
            color: color
        ))

        // Emit matching 48 kHz stereo sine tone (440 Hz)
        let audioFrames = max(1, Int((48_000.0 / fps).rounded()))
        var samples = [Float](repeating: 0, count: audioFrames * 2)
        for i in 0..<audioFrames {
            let t = Double(audioSampleCursor + Int64(i)) / 48_000.0
            let s = Float(sin(2.0 * .pi * 440.0 * t) * 0.1)
            samples[i * 2] = s
            samples[i * 2 + 1] = s
        }
        audioSampleCursor += Int64(audioFrames)
        delegate?.captureBackend(self, didOutputAudio: CapturedAudioBuffer(
            samples: samples,
            frameCount: audioFrames,
            sampleRate: 48_000,
            channels: 2,
            presentationTime: pts,
            hostTimeNanoseconds: hostNs
        ))
    }

    /// Generate a real P010 ('x420') HDR10 PQ frame containing a background (100 nit),
    /// a calibration patch (`patchNits`, e.g. 600 nit), a 1000-nit highlight band, and a moving marker bar.
    public static func makeHDR10CalibrationFrame(
        width: Int,
        height: Int,
        pool: CVPixelBufferPool? = nil,
        patchNits: Double = 600.0,
        frameIndex: Int = 0
    ) -> CVPixelBuffer? {
        var pbOpt: CVPixelBuffer?
        if let pool {
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOpt)
        } else {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ]
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, attrs as CFDictionary, &pbOpt)
        }
        guard let pb = pbOpt, CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        let yBg = ToneMappingMath.nitsToPQ10VideoCode(100.0) << 6
        let yPatch = ToneMappingMath.nitsToPQ10VideoCode(patchNits) << 6
        let yPeak = ToneMappingMath.nitsToPQ10VideoCode(1000.0) << 6
        let yBar = ToneMappingMath.nitsToPQ10VideoCode(400.0) << 6
        let neutralC: UInt16 = 512 << 6

        if let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / 2
            let yPtr = yBase.assumingMemoryBound(to: UInt16.self)
            let barX = (frameIndex * 16) % max(1, width)
            for row in 0..<height {
                let rowPtr = yPtr.advanced(by: row * stride)
                let inPatchY = row >= height / 4 && row < (height * 3) / 4
                let inPeakY = row >= (height * 3) / 4 && row < (height * 7) / 8
                for col in 0..<width {
                    if abs(col - barX) < 12 {
                        rowPtr[col] = yBar
                    } else if inPatchY && col >= width / 4 && col < (width * 3) / 4 {
                        rowPtr[col] = yPatch
                    } else if inPeakY && col >= width / 4 && col < (width * 3) / 4 {
                        rowPtr[col] = yPeak
                    } else {
                        rowPtr[col] = yBg
                    }
                }
            }
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1) / 2
            let uvPtr = uvBase.assumingMemoryBound(to: UInt16.self)
            for row in 0..<(height / 2) {
                let rowPtr = uvPtr.advanced(by: row * stride)
                for col in 0..<width {
                    rowPtr[col] = neutralC
                }
            }
        }
        ColorDescriptor.hdr10PQ.attach(to: pb)
        return pb
    }

    public static func makeSDRTestFrame(width: Int, height: Int, pool: CVPixelBufferPool? = nil, frameIndex: Int = 0) -> CVPixelBuffer? {
        var pbOpt: CVPixelBuffer?
        if let pool {
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOpt)
        } else {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ]
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &pbOpt)
        }
        guard let pb = pbOpt, CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        if let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let yPtr = yBase.assumingMemoryBound(to: UInt8.self)
            let barX = (frameIndex * 16) % max(1, width)
            for row in 0..<height {
                let rowPtr = yPtr.advanced(by: row * stride)
                let baseY = UInt8(16 + (row * 219) / max(1, height))
                for col in 0..<width {
                    rowPtr[col] = abs(col - barX) < 12 ? 235 : baseY
                }
            }
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            memset(uvBase, 128, stride * (height / 2))
        }
        ColorDescriptor.sdrBT709.attach(to: pb)
        return pb
    }
}
