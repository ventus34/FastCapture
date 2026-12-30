import Foundation
import os

/// Fans out a single capture source non-blockingly to independent consumers:
/// 1. Primary low-latency preview (newest-frame mailbox)
/// 2. Optional secondary SDR sharing window (newest-frame mailbox; skipped when closed)
/// 3. Optional recording pipeline (bounded FIFO queue; skipped when idle)
/// Also monitors signal loss via a configurable watchdog timeout.
public final class FrameDistributor: @unchecked Sendable {
    public weak var previewRenderer: MetalVideoRenderer?
    public weak var sharingRenderer: MetalVideoRenderer?
    public var recordingHandler: (@Sendable (CapturedVideoFrame) -> Void)?
    public var onSignalStateChanged: (@Sendable (Bool) -> Void)?

    private let state = OSAllocatedUnfairLock(initialState: WatchdogState())
    private let telemetry: TelemetryCollector
    private var watchdogTimer: DispatchSourceTimer?
    private let watchdogQueue = DispatchQueue(label: "com.fastcapture.watchdog")

    private struct WatchdogState {
        var lastFrameUptime: Double = 0
        var hasReceivedFrame = false
        var signalLostReported = false
        var sharingEnabled = false
        var active = false
        var signalTimeoutSeconds: Double = 1.5
        var inputSignalOverride: InputSignalOverride = .auto
    }

    public init(telemetry: TelemetryCollector) {
        self.telemetry = telemetry
    }

    deinit {
        stopWatchdog()
    }

    public func setSharingEnabled(_ enabled: Bool) {
        state.withLock { $0.sharingEnabled = enabled }
    }

    public func setInputSignalOverride(_ override: InputSignalOverride) {
        state.withLock { $0.inputSignalOverride = override }
    }

    public func startWatchdog(timeoutSeconds: Double = 1.5) {
        stopWatchdog()
        state.withLock { s in
            s.active = true
            s.hasReceivedFrame = false
            s.signalLostReported = false
            s.lastFrameUptime = ProcessInfo.processInfo.systemUptime
            s.signalTimeoutSeconds = timeoutSeconds
        }
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            self?.checkWatchdog()
        }
        timer.resume()
        watchdogTimer = timer
    }

    public func stopWatchdog() {
        state.withLock { $0.active = false }
        watchdogTimer?.cancel()
        watchdogTimer = nil
    }

    public func distribute(videoFrame frame: CapturedVideoFrame, uvcErrorPackets: UInt64 = 0, rejectedFrames: UInt64 = 0) {
        let now = ProcessInfo.processInfo.systemUptime
        let (sharingOn, restoredSignal, signalOverride) = state.withLock { s -> (Bool, Bool, InputSignalOverride) in
            s.lastFrameUptime = now
            s.hasReceivedFrame = true
            let wasLost = s.signalLostReported
            s.signalLostReported = false
            return (s.sharingEnabled, wasLost, s.inputSignalOverride)
        }

        if restoredSignal {
            onSignalStateChanged?(true)
        }

        let resolvedColor = frame.color.applying(override: signalOverride)
        let resolvedFrame: CapturedVideoFrame
        if signalOverride != .auto {
            resolvedColor.attach(to: frame.pixelBuffer.buffer)
            resolvedFrame = CapturedVideoFrame(
                pixelBuffer: frame.pixelBuffer.buffer,
                presentationTime: frame.presentationTime,
                hostTimeNanoseconds: frame.hostTimeNanoseconds,
                sequenceNumber: frame.sequenceNumber,
                color: resolvedColor,
                uvcPTS: frame.uvcPTS,
                uvcFID: frame.uvcFID
            )
        } else {
            resolvedFrame = frame
        }

        telemetry.recordCapturedFrame(
            hostTimeSeconds: now,
            color: resolvedColor,
            uvcErrorPackets: uvcErrorPackets,
            rejectedFrames: rejectedFrames
        )

        // Independent consumers — none of these block the capture callback.
        previewRenderer?.enqueue(frame: resolvedFrame)
        if sharingOn {
            sharingRenderer?.enqueue(frame: resolvedFrame)
        }
        recordingHandler?(resolvedFrame)
    }

    private func checkWatchdog() {
        let now = ProcessInfo.processInfo.systemUptime
        let shouldReportLoss: Bool = state.withLock { s in
            guard s.active, s.hasReceivedFrame, !s.signalLostReported else { return false }
            if (now - s.lastFrameUptime) > s.signalTimeoutSeconds {
                s.signalLostReported = true
                return true
            }
            return false
        }
        if shouldReportLoss {
            onSignalStateChanged?(false)
        }
    }
}
