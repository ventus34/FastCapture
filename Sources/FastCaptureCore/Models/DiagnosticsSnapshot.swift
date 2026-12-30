import Foundation
import os

public struct DiagnosticsSnapshot: Sendable {
    public var deviceName: String = "None"
    public var backend: CaptureBackendKind?
    public var lifecycleState: CaptureLifecycleState = .idle

    public var requestedResolution: String = "—"
    public var negotiatedResolution: TaggedValue<String> = TaggedValue("—", provenance: .unavailable)
    public var requestedFrameRate: String = "—"
    public var negotiatedFrameRate: TaggedValue<String> = TaggedValue("—", provenance: .unavailable)
    public var observedFrameRate: TaggedValue<Double> = TaggedValue(0, provenance: .unavailable)

    public var pixelFormat: TaggedValue<String> = TaggedValue("—", provenance: .unavailable)
    public var bitDepth: TaggedValue<Int> = TaggedValue(0, provenance: .unavailable)
    public var colorPrimaries: TaggedValue<String> = TaggedValue("Unknown", provenance: .unavailable)
    public var transferFunction: TaggedValue<String> = TaggedValue("Unknown", provenance: .unavailable)
    public var ycbcrMatrix: TaggedValue<String> = TaggedValue("Unknown", provenance: .unavailable)
    public var colorRange: TaggedValue<String> = TaggedValue("Unknown", provenance: .unavailable)
    public var hdrStatus: TaggedValue<String> = TaggedValue("Unknown", provenance: .unavailable)
    public var infoFrameSummary: String = "Unavailable"
    public var toneMapHardwareState: String = "N/A"
    public var uvcClockFrequencyHz: TaggedValue<UInt32> = TaggedValue(0, provenance: .unavailable)

    // Preview & Sharing renderer stats
    public var previewRenderedFPS: Double = 0
    public var previewDroppedFrames: UInt64 = 0
    public var previewInternalLatencyMs: Double = 0
    public var previewEDRHeadroom: Double = 1.0
    public var sharingActive: Bool = false
    public var sharingRenderedFPS: Double = 0
    public var sharingDroppedFrames: UInt64 = 0

    // Capture drop/error counters
    public var capturedFrames: UInt64 = 0
    public var captureDroppedOrRejectedFrames: UInt64 = 0
    public var uvcErrorPackets: UInt64 = 0

    // Recording stats
    public var recordingStateText: String = "Idle"
    public var recordingQueueDepth: Int = 0
    public var recordingQueueCapacity: Int = 24
    public var recordingDroppedFrames: UInt64 = 0
    public var recordingDurationSeconds: Double = 0
    public var recordingFileSizeBytes: Int64 = 0
    public var recordingEncoderStatus: String = "Idle"

    // Audio & A/V sync stats
    public var audioFormatSummary: TaggedValue<String> = TaggedValue("Unavailable", provenance: .unavailable)
    public var audioSourceDescription: String = "None"
    public var audioPeakLeftDB: Float = -60
    public var audioPeakRightDB: Float = -60
    public var audioRingBufferMs: Double = 0
    public var audioDriftPPM: Double = 0
    public var avSyncDeltaMs: TaggedValue<Double> = TaggedValue(0, provenance: .unavailable)

    public init() {}
}

public enum FastCaptureLog {
    private static let subsystem = "com.fastcapture.app"
    public static let capture = Logger(subsystem: subsystem, category: "capture")
    public static let usb = Logger(subsystem: subsystem, category: "usb")
    public static let render = Logger(subsystem: subsystem, category: "render")
    public static let audio = Logger(subsystem: subsystem, category: "audio")
    public static let recording = Logger(subsystem: subsystem, category: "recording")
    public static let app = Logger(subsystem: subsystem, category: "app")

    public static let verbose = OSAllocatedUnfairLock(initialState: false)

    public static var isVerboseEnabled: Bool {
        get { verbose.withLock { $0 } }
        set { verbose.withLock { $0 = newValue } }
    }
}

public final class TelemetryCollector: Sendable {
    private struct State: Sendable {
        var snapshot = DiagnosticsSnapshot()
        var frameTimestamps: [Double] = []
        var lastVideoHostTimeSec: Double?
        var lastAudioHostTimeSec: Double?
        var steadyStartSec: Double?
        var steadyFrameCount: Int = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public func update(_ transform: @Sendable (inout DiagnosticsSnapshot) -> Void) {
        state.withLock { transform(&$0.snapshot) }
    }

    public func recordCapturedFrame(hostTimeSeconds: Double, color: ColorDescriptor, uvcErrorPackets: UInt64 = 0, rejectedFrames: UInt64 = 0) {
        state.withLock { s in
            s.snapshot.capturedFrames &+= 1
            s.snapshot.uvcErrorPackets = uvcErrorPackets
            s.snapshot.captureDroppedOrRejectedFrames = rejectedFrames
            if let prev = s.lastVideoHostTimeSec, (hostTimeSeconds - prev) > 0.100 {
                s.steadyStartSec = hostTimeSeconds
                s.steadyFrameCount = 0
            } else if s.steadyStartSec == nil {
                s.steadyStartSec = hostTimeSeconds
                s.steadyFrameCount = 0
            } else {
                s.steadyFrameCount += 1
            }
            s.lastVideoHostTimeSec = hostTimeSeconds
            if let audioTime = s.lastAudioHostTimeSec {
                s.snapshot.avSyncDeltaMs = TaggedValue((audioTime - hostTimeSeconds) * 1000.0, provenance: .measured)
            }

            s.frameTimestamps.append(hostTimeSeconds)
            let cutoff = hostTimeSeconds - 1.0
            while let first = s.frameTimestamps.first, first < cutoff {
                s.frameTimestamps.removeFirst()
            }
            if s.frameTimestamps.count >= 2, let first = s.frameTimestamps.first, let last = s.frameTimestamps.last, last > first {
                let fps = Double(s.frameTimestamps.count - 1) / (last - first)
                s.snapshot.observedFrameRate = TaggedValue(fps, provenance: .measured)
            }

            s.snapshot.pixelFormat = TaggedValue(color.pixelFormatFourCC, provenance: .measured)
            s.snapshot.bitDepth = TaggedValue(color.bitDepth, provenance: .measured)
            s.snapshot.colorPrimaries = TaggedValue(color.primaries.value.rawValue, provenance: color.primaries.provenance)
            s.snapshot.transferFunction = TaggedValue(color.transfer.value.rawValue, provenance: color.transfer.provenance)
            s.snapshot.ycbcrMatrix = TaggedValue(color.matrix.value.rawValue, provenance: color.matrix.provenance)
            s.snapshot.colorRange = TaggedValue(color.range.value.rawValue, provenance: color.range.provenance)

            if color.isVerifiedHDR {
                s.snapshot.hdrStatus = TaggedValue("HDR (\(color.transfer.value.rawValue))", provenance: color.transfer.provenance)
            } else if color.isHDR {
                s.snapshot.hdrStatus = TaggedValue("HDR (Inferred)", provenance: color.transfer.provenance)
            } else if color.transfer.value == .unknown {
                s.snapshot.hdrStatus = TaggedValue("Unknown", provenance: .unavailable)
            } else {
                s.snapshot.hdrStatus = TaggedValue("SDR", provenance: color.transfer.provenance)
            }
        }
    }

    public func recordAudioChunk(hostTimeSeconds: Double, peakL: Float, peakR: Float, ringBufferMs: Double, driftPPM: Double) {
        state.withLock { s in
            s.lastAudioHostTimeSec = hostTimeSeconds
            if let videoTime = s.lastVideoHostTimeSec {
                s.snapshot.avSyncDeltaMs = TaggedValue((hostTimeSeconds - videoTime) * 1000.0, provenance: .measured)
            }
            s.snapshot.audioPeakLeftDB = linearToDB(peakL)
            s.snapshot.audioPeakRightDB = linearToDB(peakR)
            s.snapshot.audioRingBufferMs = ringBufferMs
            s.snapshot.audioDriftPPM = driftPPM
        }
    }

    public func snapshot() -> DiagnosticsSnapshot {
        state.withLock { $0.snapshot }
    }

    public func steadyObservedFrameRate() -> Double? {
        state.withLock { s in
            guard let start = s.steadyStartSec, let last = s.lastVideoHostTimeSec else { return nil }
            let elapsed = last - start
            guard elapsed >= 3.0, s.steadyFrameCount >= 60 else { return nil }
            return Double(s.steadyFrameCount) / elapsed
        }
    }

    public func resetFrameCounters() {
        state.withLock { s in
            s.frameTimestamps.removeAll()
            s.lastVideoHostTimeSec = nil
            s.lastAudioHostTimeSec = nil
            s.steadyStartSec = nil
            s.steadyFrameCount = 0
            s.snapshot.capturedFrames = 0
            s.snapshot.captureDroppedOrRejectedFrames = 0
            s.snapshot.uvcErrorPackets = 0
            s.snapshot.observedFrameRate = TaggedValue(0, provenance: .unavailable)
            s.snapshot.avSyncDeltaMs = TaggedValue(0, provenance: .unavailable)
        }
    }

    private func linearToDB(_ linear: Float) -> Float {
        if linear <= 0.0001 { return -60.0 }
        return max(-60.0, min(0.0, 20.0 * log10f(linear)))
    }
}
