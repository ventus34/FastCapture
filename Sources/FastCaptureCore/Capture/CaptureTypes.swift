import Foundation
import CoreVideo
import CoreMedia
import CUVCFrame

/// Lightweight Sendable wrapper for immutable ownership transfer of a CVPixelBuffer across queues.
public final class SendablePixelBuffer: @unchecked Sendable {
    public let buffer: CVPixelBuffer

    public init(_ buffer: CVPixelBuffer) {
        self.buffer = buffer
    }
}

public struct CapturedVideoFrame: Sendable {
    public let pixelBuffer: SendablePixelBuffer
    public let presentationTime: CMTime
    public let hostTimeNanoseconds: UInt64
    public let sequenceNumber: UInt64
    public let color: ColorDescriptor
    public let uvcPTS: UInt32?
    public let uvcFID: UInt8?

    public init(
        pixelBuffer: CVPixelBuffer,
        presentationTime: CMTime,
        hostTimeNanoseconds: UInt64,
        sequenceNumber: UInt64,
        color: ColorDescriptor,
        uvcPTS: UInt32? = nil,
        uvcFID: UInt8? = nil
    ) {
        self.pixelBuffer = SendablePixelBuffer(pixelBuffer)
        self.presentationTime = presentationTime
        self.hostTimeNanoseconds = hostTimeNanoseconds
        self.sequenceNumber = sequenceNumber
        self.color = color
        self.uvcPTS = uvcPTS
        self.uvcFID = uvcFID
    }
}

public struct CapturedAudioBuffer: Sendable {
    /// Interleaved Float32 stereo PCM samples (2 * frameCount elements).
    public let samples: [Float]
    public let frameCount: Int
    public let sampleRate: Double
    public let channels: Int
    public let presentationTime: CMTime
    public let hostTimeNanoseconds: UInt64

    public init(
        samples: [Float],
        frameCount: Int,
        sampleRate: Double,
        channels: Int = 2,
        presentationTime: CMTime,
        hostTimeNanoseconds: UInt64
    ) {
        self.samples = samples
        self.frameCount = frameCount
        self.sampleRate = sampleRate
        self.channels = channels
        self.presentationTime = presentationTime
        self.hostTimeNanoseconds = hostTimeNanoseconds
    }

    public func computePeakLevels() -> (left: Float, right: Float) {
        var peakL: Float = 0
        var peakR: Float = 0
        let stride = max(1, channels)
        samples.withUnsafeBufferPointer { ptr in
            var i = 0
            while i < frameCount {
                let l = abs(ptr[i * stride])
                if l > peakL { peakL = l }
                if stride > 1 {
                    let r = abs(ptr[i * stride + 1])
                    if r > peakR { peakR = r }
                } else {
                    peakR = peakL
                }
                i += 1
            }
        }
        return (peakL, peakR)
    }
}

public struct NegotiatedCaptureInfo: Sendable {
    public let resolution: CaptureResolution
    public let frameRate: Double
    public let pixelFormatFourCC: String
    public let bitDepth: Int
    public let backend: CaptureBackendKind
    public let uvcClockHz: UInt32
    public let toneMapHardwareState: String
    public let usbAudioActive: Bool
    public let usbAudioSampleRate: Int
    public let usbAudioChannels: Int
    public let usbAudioBitDepth: Int
    public let warning: String?

    public init(
        resolution: CaptureResolution,
        frameRate: Double,
        pixelFormatFourCC: String,
        bitDepth: Int,
        backend: CaptureBackendKind,
        uvcClockHz: UInt32 = 0,
        toneMapHardwareState: String = "N/A",
        usbAudioActive: Bool = false,
        usbAudioSampleRate: Int = 0,
        usbAudioChannels: Int = 0,
        usbAudioBitDepth: Int = 0,
        warning: String? = nil
    ) {
        self.resolution = resolution
        self.frameRate = frameRate
        self.pixelFormatFourCC = pixelFormatFourCC
        self.bitDepth = bitDepth
        self.backend = backend
        self.uvcClockHz = uvcClockHz
        self.toneMapHardwareState = toneMapHardwareState
        self.usbAudioActive = usbAudioActive
        self.usbAudioSampleRate = usbAudioSampleRate
        self.usbAudioChannels = usbAudioChannels
        self.usbAudioBitDepth = usbAudioBitDepth
        self.warning = warning
    }
}

public protocol CaptureBackendDelegate: AnyObject, Sendable {
    func captureBackend(_ backend: any CaptureBackend, didNegotiate info: NegotiatedCaptureInfo)
    func captureBackend(_ backend: any CaptureBackend, didOutputVideo frame: CapturedVideoFrame)
    func captureBackend(_ backend: any CaptureBackend, didOutputAudio buffer: CapturedAudioBuffer)
    func captureBackend(_ backend: any CaptureBackend, didUpdateInfoFrame infoFrame: HDMIHDRInfoFrame)
    func captureBackend(_ backend: any CaptureBackend, didUpdateInfoFrameState state: DirectUSBInfoFrameState)
    func captureBackend(_ backend: any CaptureBackend, didUpdateErrorCounts errorPackets: UInt64, rejectedFrames: UInt64)
    func captureBackend(_ backend: any CaptureBackend, didFailWithError error: Error)
}

public extension CaptureBackendDelegate {
    func captureBackend(_ backend: any CaptureBackend, didUpdateInfoFrameState state: DirectUSBInfoFrameState) {}
}

public protocol CaptureBackend: AnyObject, Sendable {
    var kind: CaptureBackendKind { get }
    var delegate: CaptureBackendDelegate? { get set }
    func start(configuration: CaptureConfiguration, device: CaptureDeviceDescriptor, restoreToneMapOnExit: Bool) throws
    func stop()
}

public func monotonicHostTimeNanoseconds() -> UInt64 {
    fc_monotonic_now_ns()
}

public func hostCMTimeNow() -> CMTime {
    CMClockGetTime(CMClockGetHostTimeClock())
}
