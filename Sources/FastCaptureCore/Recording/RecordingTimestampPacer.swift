import Foundation
import CoreMedia

/// Converts noisy arrival timestamps from USB/AVFoundation capture callbacks into clean,
/// constant-frame-rate QuickTime presentation timestamps on a high-precision timescale
/// (60,000 or 120,000 ticks/sec) while preserving genuine dropped frames and signal-loss gaps.
public struct RecordingTimestampPacer: Sendable {
    public let mediaTimeScale: CMTimeScale
    public private(set) var stepTicks: Int64
    public private(set) var anchorSourceTime: CMTime = .invalid

    private let nominalFPS: Double
    private var lastSourceTime: CMTime = .invalid
    private var currentTicks: Int64 = 0
    private var hasStarted = false

    private var smoothedPhaseError: Double = 0
    private var isTrimmingPhase = false
    private var consecutiveLateFrames: Int = 0
    private var rateAnchorSourceSec: Double = 0
    private var rateAnchorFrames: Int64 = 0
    private var rateLocked = false

    private var lastUVCPTS: UInt32?
    private var expectedUVCDelta: UInt32 = 0
    private var uvcDeltaSamples: Int = 0

    public init(nominalFPS: Double, observedFPS: Double? = nil) {
        let safeNominal = max(1.0, nominalFPS)
        self.nominalFPS = safeNominal

        let is23976 = abs(safeNominal - 23.976) < 0.05 ||
            ((23.95...24.05).contains(safeNominal) && (observedFPS.map { (23.95...23.99).contains($0) } ?? false))
        let scale: CMTimeScale = (safeNominal > 65.0 || is23976) ? 120_000 : 60_000
        self.mediaTimeScale = scale

        if let obs = observedFPS, (59.5...60.5).contains(safeNominal) {
            if (59.90...59.965).contains(obs) {
                self.stepTicks = (scale == 120_000) ? 2002 : 1001
                self.rateLocked = true
            } else if (59.975...60.03).contains(obs) {
                self.stepTicks = (scale == 120_000) ? 2000 : 1000
                self.rateLocked = true
            } else {
                self.stepTicks = Self.snappedStepTicks(nominalFPS: safeNominal, observedFPS: obs, timeScale: scale)
            }
        } else if let obs = observedFPS, (29.5...30.5).contains(safeNominal) {
            if (29.94...29.985).contains(obs) {
                self.stepTicks = (scale == 120_000) ? 4004 : 2002
                self.rateLocked = true
            } else if (29.988...30.02).contains(obs) {
                self.stepTicks = (scale == 120_000) ? 4000 : 2000
                self.rateLocked = true
            } else {
                self.stepTicks = Self.snappedStepTicks(nominalFPS: safeNominal, observedFPS: obs, timeScale: scale)
            }
        } else {
            self.stepTicks = Self.snappedStepTicks(nominalFPS: safeNominal, observedFPS: observedFPS, timeScale: scale)
        }
    }

    private static func snappedStepTicks(nominalFPS: Double, observedFPS: Double?, timeScale: CMTimeScale) -> Int64 {
        if (59.5...60.5).contains(nominalFPS) {
            if let obs = observedFPS, (59.90...59.965).contains(obs) {
                return (timeScale == 120_000) ? 2002 : 1001
            }
            return (timeScale == 120_000) ? 2000 : 1000
        }
        if (29.5...30.5).contains(nominalFPS) {
            if let obs = observedFPS, (29.94...29.985).contains(obs) {
                return (timeScale == 120_000) ? 4004 : 2002
            }
            return (timeScale == 120_000) ? 4000 : 2000
        }
        if (49.5...50.5).contains(nominalFPS) {
            return (timeScale == 120_000) ? 2400 : 1200
        }
        if (24.5...25.5).contains(nominalFPS) {
            return (timeScale == 120_000) ? 4800 : 2400
        }
        if (23.95...24.05).contains(nominalFPS) {
            if timeScale == 120_000 {
                return 5005
            }
            return 2500
        }
        if (119.5...120.5).contains(nominalFPS) {
            if let obs = observedFPS, (119.80...119.94).contains(obs) {
                return 1001
            }
            return 1000
        }
        return max(1, Int64((Double(timeScale) / max(1.0, nominalFPS)).rounded()))
    }

    public mutating func nextPTS(sourceTime: CMTime, uvcPTS: UInt32? = nil) -> CMTime {
        if !hasStarted {
            hasStarted = true
            anchorSourceTime = sourceTime
            lastSourceTime = sourceTime
            rateAnchorSourceSec = 0
            rateAnchorFrames = 0
            lastUVCPTS = uvcPTS
            currentTicks = 0
            return CMTime(value: 0, timescale: mediaTimeScale)
        }

        // Non-monotonic source timestamp: keep strict forward CFR progression.
        if CMTimeCompare(sourceTime, lastSourceTime) <= 0 {
            currentTicks += stepTicks
            return CMTime(value: currentTicks, timescale: mediaTimeScale)
        }

        let elapsedSourceSec = CMTimeGetSeconds(CMTimeSubtract(sourceTime, anchorSourceTime))
        let frameDurSec = Double(stepTicks) / Double(mediaTimeScale)
        let candidateTicks = currentTicks + stepTicks
        let candidateSec = Double(candidateTicks) / Double(mediaTimeScale)
        let rawPhaseError = elapsedSourceSec - candidateSec

        // Check UVC hardware PTS for genuine dropped frame (wrap-safe 32-bit delta).
        var hardwareDropDetected = false
        if let curUVC = uvcPTS, let prevUVC = lastUVCPTS {
            let uvcDelta = curUVC &- prevUVC
            if expectedUVCDelta > 0 && uvcDelta > 0 {
                let lowDrop = UInt64(expectedUVCDelta) * 7 / 4
                let highDrop = UInt64(expectedUVCDelta) * 60
                if UInt64(uvcDelta) > lowDrop && UInt64(uvcDelta) < highDrop && rawPhaseError > 0.65 * frameDurSec {
                    hardwareDropDetected = true
                } else if UInt64(uvcDelta) >= UInt64(expectedUVCDelta) * 3 / 4 &&
                          UInt64(uvcDelta) <= UInt64(expectedUVCDelta) * 5 / 4 {
                    expectedUVCDelta = UInt32((UInt64(expectedUVCDelta) * 7 + UInt64(uvcDelta)) / 8)
                    uvcDeltaSamples += 1
                }
            } else if uvcDelta > 0 {
                expectedUVCDelta = uvcDelta
                uvcDeltaSamples = 1
            }
        }

        if rawPhaseError > 1.5 * frameDurSec {
            consecutiveLateFrames += 1
        } else {
            consecutiveLateFrames = 0
        }

        rateAnchorFrames += 1

        if rawPhaseError > 0.5 {
            // Signal-loss pause or extended stall.
            currentTicks = max(candidateTicks, Int64((elapsedSourceSec * Double(mediaTimeScale)).rounded()))
            smoothedPhaseError = 0
            isTrimmingPhase = false
            consecutiveLateFrames = 0
            rateAnchorSourceSec = elapsedSourceSec
            rateAnchorFrames = 0
        } else if hardwareDropDetected || rawPhaseError > 2.5 * frameDurSec || consecutiveLateFrames >= 2 {
            // Genuine dropped frame(s).
            let extraFrames = max(1, Int64((rawPhaseError / frameDurSec).rounded()))
            currentTicks = candidateTicks + extraFrames * stepTicks
            smoothedPhaseError = 0
            isTrimmingPhase = false
            consecutiveLateFrames = 0
            rateAnchorSourceSec = elapsedSourceSec
            rateAnchorFrames = 0
        } else {
            // Normal jitter deadband.
            smoothedPhaseError = smoothedPhaseError * 0.98 + rawPhaseError * 0.02

            // Auto-lock 60 <-> 59.94 and 30 <-> 29.97 once we have ~8 seconds of continuous capture.
            if !rateLocked && rateAnchorFrames >= 480 {
                let dt = elapsedSourceSec - rateAnchorSourceSec
                if dt > 0.001 {
                    let measuredFPS = Double(rateAnchorFrames) / dt
                    if (59.5...60.5).contains(nominalFPS) {
                        if (59.90...59.965).contains(measuredFPS) {
                            stepTicks = (mediaTimeScale == 120_000) ? 2002 : 1001
                            rateLocked = true
                        } else if (59.975...60.03).contains(measuredFPS) {
                            stepTicks = (mediaTimeScale == 120_000) ? 2000 : 1000
                            rateLocked = true
                        }
                    } else if (29.5...30.5).contains(nominalFPS) {
                        if (29.94...29.985).contains(measuredFPS) {
                            stepTicks = (mediaTimeScale == 120_000) ? 4004 : 2002
                            rateLocked = true
                        } else if (29.988...30.02).contains(measuredFPS) {
                            stepTicks = (mediaTimeScale == 120_000) ? 4000 : 2000
                            rateLocked = true
                        }
                    }
                }
            }

            // Gentle crystal-drift guard for un-snapped / drifting clocks over long sessions.
            if smoothedPhaseError > 0.90 * frameDurSec {
                isTrimmingPhase = false
                currentTicks = candidateTicks + stepTicks
                smoothedPhaseError -= frameDurSec
            } else if smoothedPhaseError < -0.90 * frameDurSec || (isTrimmingPhase && smoothedPhaseError <= -0.25 * frameDurSec) {
                isTrimmingPhase = true
                let trimmed = max(1, stepTicks - max(1, stepTicks / 10))
                currentTicks += trimmed
                smoothedPhaseError += Double(stepTicks - trimmed) / Double(mediaTimeScale)
            } else {
                isTrimmingPhase = false
                currentTicks = candidateTicks
            }
        }

        lastSourceTime = sourceTime
        lastUVCPTS = uvcPTS
        return CMTime(value: currentTicks, timescale: mediaTimeScale)
    }
}

/// Sample-counts audio chunks anchored to the first video frame's source timestamp so
/// AAC encoding receives gapless, jitter-free PTS values while respecting real pauses (>80 ms).
public struct RecordingAudioTimestampPacer: Sendable {
    private let sampleRate: Double
    private let timeScale: CMTimeScale
    private var hasStarted = false
    private var anchorSampleOffset: Int64 = 0
    private var writtenSamples: Int64 = 0

    public init(sampleRate: Double) {
        self.sampleRate = max(1.0, sampleRate)
        self.timeScale = CMTimeScale(max(1, Int(sampleRate.rounded())))
    }

    public mutating func nextPTS(chunkSourceTime: CMTime, frameCount: Int, anchorVideoSourceTime: CMTime) -> CMTime? {
        guard anchorVideoSourceTime.isValid, frameCount > 0 else { return nil }
        let offsetSec = CMTimeGetSeconds(CMTimeSubtract(chunkSourceTime, anchorVideoSourceTime))
        if offsetSec < 0 {
            return nil
        }

        if !hasStarted {
            hasStarted = true
            anchorSampleOffset = Int64((offsetSec * sampleRate).rounded())
            writtenSamples = 0
        } else {
            let nominalSec = Double(anchorSampleOffset + writtenSamples) / sampleRate
            if abs(offsetSec - nominalSec) > 0.080 {
                let targetSample = Int64((offsetSec * sampleRate).rounded())
                anchorSampleOffset = max(anchorSampleOffset, targetSample - writtenSamples)
            }
        }

        let pts = CMTime(value: anchorSampleOffset + writtenSamples, timescale: timeScale)
        writtenSamples += Int64(frameCount)
        return pts
    }
}
