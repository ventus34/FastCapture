import Foundation
import os

/// Bounded stereo Float32 audio ring buffer with damped PI drift compensator.
/// Designed for low-latency audio monitoring across mismatched input/output clocks (e.g., 48 kHz -> 96 kHz).
public final class AudioRingBuffer: @unchecked Sendable {
    public let capacityFrames: Int
    public let channels: Int
    private let buffer: UnsafeMutablePointer<Float>
    private let capacityFramesInternal: Int
    private var unfairLock = os_unfair_lock_s()
    private var readFrame: Int64 = 0
    private var writeFrame: Int64 = 0
    private var underruns: UInt64 = 0
    private var overruns: UInt64 = 0
    private var lastFillFrames: Int = 0

    public init(capacityFrames: Int = 16384, channels: Int = 2) {
        self.capacityFrames = max(512, capacityFrames)
        self.capacityFramesInternal = self.capacityFrames
        self.channels = max(1, channels)
        self.buffer = UnsafeMutablePointer<Float>.allocate(capacity: self.capacityFrames * self.channels)
        self.buffer.initialize(repeating: 0, count: self.capacityFrames * self.channels)
    }

    deinit {
        buffer.deallocate()
    }

    public var availableFrames: Int {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }
        return Int(max(0, writeFrame - readFrame))
    }

    public var stats: (available: Int, underruns: UInt64, overruns: UInt64) {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }
        return (Int(max(0, writeFrame - readFrame)), underruns, overruns)
    }

    public func reset() {
        os_unfair_lock_lock(&unfairLock)
        readFrame = 0
        writeFrame = 0
        lastFillFrames = 0
        os_unfair_lock_unlock(&unfairLock)
    }

    /// Write interleaved Float32 samples into the ring buffer. Drops oldest if overflowing.
    @discardableResult
    public func write(samples: UnsafePointer<Float>, frameCount: Int) -> Int {
        guard frameCount > 0 else { return 0 }
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }
        let avail = Int(writeFrame - readFrame)
        if frameCount >= capacityFrames {
            let skip = frameCount - capacityFrames
            let src = samples.advanced(by: skip * channels)
            memcpy(buffer, src, capacityFrames * channels * MemoryLayout<Float>.stride)
            readFrame = writeFrame
            writeFrame += Int64(capacityFrames)
            overruns &+= 1
            lastFillFrames = capacityFrames
            return capacityFrames
        }
        if avail + frameCount > capacityFrames {
            let drop = (avail + frameCount) - capacityFrames
            readFrame += Int64(drop)
            overruns &+= 1
        }

        let startIdx = Int(writeFrame % Int64(capacityFrames))
        let firstChunk = min(frameCount, capacityFrames - startIdx)
        memcpy(
            buffer.advanced(by: startIdx * channels),
            samples,
            firstChunk * channels * MemoryLayout<Float>.stride
        )
        let remaining = frameCount - firstChunk
        if remaining > 0 {
            memcpy(
                buffer,
                samples.advanced(by: firstChunk * channels),
                remaining * channels * MemoryLayout<Float>.stride
            )
        }
        writeFrame += Int64(frameCount)
        lastFillFrames = Int(writeFrame - readFrame)
        return frameCount
    }

    /// Peek or pop interleaved Float32 frames. Returns actual frames read; zero-pads on underrun.
    public func read(into destination: UnsafeMutablePointer<Float>, frameCount: Int) -> Int {
        guard frameCount > 0 else { return 0 }
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }
        let avail = Int(max(0, writeFrame - readFrame))
        let toRead = min(avail, frameCount)
        if toRead > 0 {
            let startIdx = Int(readFrame % Int64(capacityFrames))
            let firstChunk = min(toRead, capacityFrames - startIdx)
            memcpy(
                destination,
                buffer.advanced(by: startIdx * channels),
                firstChunk * channels * MemoryLayout<Float>.stride
            )
            let remaining = toRead - firstChunk
            if remaining > 0 {
                memcpy(
                    destination.advanced(by: firstChunk * channels),
                    buffer,
                    remaining * channels * MemoryLayout<Float>.stride
                )
            }
            readFrame += Int64(toRead)
        }
        if toRead < frameCount {
            let zeroOffset = toRead * channels
            let zeroCount = (frameCount - toRead) * channels
            memset(destination.advanced(by: zeroOffset), 0, zeroCount * MemoryLayout<Float>.stride)
            underruns &+= 1
        }
        lastFillFrames = Int(max(0, writeFrame - readFrame))
        return toRead
    }

    /// Read one stereo frame at current read index without advancing; used by fractional-phase resampler.
    public func popFrame() -> (Float, Float)? {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }
        guard writeFrame > readFrame else {
            underruns &+= 1
            return nil
        }
        let idx = Int(readFrame % Int64(capacityFrames)) * channels
        let l = buffer[idx]
        let r = channels > 1 ? buffer[idx + 1] : l
        readFrame += 1
        lastFillFrames = Int(max(0, writeFrame - readFrame))
        return (l, r)
    }
}

/// Damped PI controller that nudges the audio monitor resampling ratio within ±2000 ppm
/// to absorb clock drift between independent capture and output devices without audible pitch wobble.
public struct DriftCompensator: Sendable {
    public let targetLatencyMs: Double
    public let maxAdjustmentPPM: Double
    private var integralErrorMs: Double = 0

    public init(targetLatencyMs: Double = 18.0, maxAdjustmentPPM: Double = 2000.0) {
        self.targetLatencyMs = targetLatencyMs
        self.maxAdjustmentPPM = maxAdjustmentPPM
    }

    public mutating func reset() {
        integralErrorMs = 0
    }

    /// Given current ring-buffer fill duration in ms and elapsed interval in seconds,
    /// returns the playback ratio multiplier (1.0 = nominal, >1.0 = consume faster when buffer too full).
    public mutating func update(currentFillMs: Double, deltaTimeSeconds: Double) -> (ratio: Double, ppm: Double) {
        let errorMs = currentFillMs - targetLatencyMs
        let dt = max(0.001, min(0.25, deltaTimeSeconds))
        integralErrorMs = max(-50.0, min(50.0, integralErrorMs + errorMs * dt))

        // Gentle proportional + integral gains (ppm per ms)
        let kp = 28.0
        let ki = 3.5
        let rawPPM = kp * errorMs + ki * integralErrorMs
        let clampedPPM = max(-maxAdjustmentPPM, min(maxAdjustmentPPM, rawPPM))
        return (1.0 + clampedPPM / 1_000_000.0, clampedPPM)
    }
}
