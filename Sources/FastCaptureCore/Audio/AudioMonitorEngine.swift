import Foundation
import CoreAudio
import AudioToolbox
import os

/// Low-latency audio monitoring engine playing game audio to any CoreAudio output device.
/// Handles arbitrary sample-rate mismatches (e.g., 48 kHz -> 96 kHz Mac mini Speakers)
/// and crystal clock drift via `DriftCompensator`. Volume and mute affect ONLY local monitoring.
public final class AudioMonitorEngine: @unchecked Sendable {
    public private(set) var isRunning = false
    private let ringBuffer = AudioRingBuffer(capacityFrames: 16384, channels: 2)
    private var audioUnit: AudioComponentInstance?
    private var outputSampleRate: Double = 48_000
    private var inputSampleRate: Double = 48_000

    private struct MonitorState {
        var volume: Float = 0.8
        var muted: Bool = false
        var lastDriftPPM: Double = 0
        var lastFillMs: Double = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: MonitorState())

    // Resampler state touched only by output render callback
    private var phase: Double = 0
    private var prevL: Float = 0
    private var prevR: Float = 0
    private var nextL: Float = 0
    private var nextR: Float = 0
    private var hasPrimedSample = false
    private var drift = DriftCompensator(targetLatencyMs: 18.0, maxAdjustmentPPM: 2000.0)

    public init() {}

    deinit {
        stop()
    }

    public func setVolume(_ volume: Double) {
        let clamped = Float(max(0.0, min(1.0, volume)))
        state.withLock { $0.volume = clamped }
    }

    public func setMuted(_ muted: Bool) {
        state.withLock { $0.muted = muted }
    }

    public var metrics: (fillMs: Double, driftPPM: Double) {
        state.withLock { ($0.lastFillMs, $0.lastDriftPPM) }
    }

    public func pushAudio(_ buffer: CapturedAudioBuffer) {
        guard isRunning else { return }
        if buffer.sampleRate > 0 && abs(buffer.sampleRate - inputSampleRate) > 1.0 {
            inputSampleRate = buffer.sampleRate
        }
        buffer.samples.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            _ = ringBuffer.write(samples: base, frameCount: buffer.frameCount)
        }
    }

    public func start(outputDeviceID: AudioDeviceID, inputSampleRate: Double = 48_000) throws {
        stop()
        self.inputSampleRate = max(8_000, inputSampleRate)
        self.ringBuffer.reset()
        self.drift.reset()
        self.phase = 0
        self.hasPrimedSample = false

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            throw CaptureError.sessionFailed("Unable to locate HALOutput AudioComponent.")
        }
        var auOpt: AudioComponentInstance?
        guard AudioComponentInstanceNew(comp, &auOpt) == noErr, let au = auOpt else {
            throw CaptureError.sessionFailed("Unable to create output AudioUnit.")
        }

        var devID = outputDeviceID
        var status = AudioUnitSetProperty(
            au,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &devID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else {
            AudioComponentInstanceDispose(au)
            throw CaptureError.sessionFailed("Unable to select CoreAudio output device (\(status)).")
        }

        let devRate = CoreAudioDeviceManager.nominalSampleRate(outputDeviceID)
        self.outputSampleRate = devRate > 0 ? devRate : 48_000

        var streamFormat = AudioStreamBasicDescription(
            mSampleRate: self.outputSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        status = AudioUnitSetProperty(
            au,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            0,
            &streamFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard status == noErr else {
            AudioComponentInstanceDispose(au)
            throw CaptureError.sessionFailed("Failed to configure output stream format (\(status)).")
        }

        var cb = AURenderCallbackStruct(
            inputProc: Self.outputCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        status = AudioUnitSetProperty(
            au,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &cb,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard status == noErr else {
            AudioComponentInstanceDispose(au)
            throw CaptureError.sessionFailed("Failed to set audio render callback (\(status)).")
        }

        status = AudioUnitInitialize(au)
        guard status == noErr else {
            AudioComponentInstanceDispose(au)
            throw CaptureError.sessionFailed("Output AudioUnitInitialize failed (\(status)).")
        }

        status = AudioOutputUnitStart(au)
        guard status == noErr else {
            AudioUnitUninitialize(au)
            AudioComponentInstanceDispose(au)
            throw CaptureError.sessionFailed("Output AudioOutputUnitStart failed (\(status)).")
        }

        self.audioUnit = au
        self.isRunning = true
    }

    public func stop() {
        isRunning = false
        if let au = audioUnit {
            AudioOutputUnitStop(au)
            AudioUnitUninitialize(au)
            AudioComponentInstanceDispose(au)
            audioUnit = nil
        }
        ringBuffer.reset()
    }

    private static let outputCallback: AURenderCallback = { refCon, _, _, _, inNumberFrames, ioData in
        let me = Unmanaged<AudioMonitorEngine>.fromOpaque(refCon).takeUnretainedValue()
        guard let ioData else { return noErr }
        let abl = UnsafeMutableAudioBufferListPointer(ioData)
        guard let first = abl.first, let outRaw = first.mData else { return noErr }
        let out = outRaw.assumingMemoryBound(to: Float.self)
        let frames = Int(inNumberFrames)

        let (vol, muted) = me.state.withLock { ($0.volume, $0.muted) }
        // Perceptual volume curve (quadratic)
        let gain: Float = muted ? 0.0 : (vol * vol)

        let fillFrames = me.ringBuffer.availableFrames
        let fillMs = Double(fillFrames) * 1000.0 / max(1.0, me.inputSampleRate)
        let dt = Double(frames) / max(1.0, me.outputSampleRate)
        let (driftRatio, ppm) = me.drift.update(currentFillMs: fillMs, deltaTimeSeconds: dt)
        me.state.withLock { s in
            s.lastFillMs = fillMs
            s.lastDriftPPM = ppm
        }

        let step = (me.inputSampleRate / max(1.0, me.outputSampleRate)) * driftRatio

        if !me.hasPrimedSample {
            if let s0 = me.ringBuffer.popFrame() {
                me.prevL = s0.0
                me.prevR = s0.1
                if let s1 = me.ringBuffer.popFrame() {
                    me.nextL = s1.0
                    me.nextR = s1.1
                } else {
                    me.nextL = s0.0
                    me.nextR = s0.1
                }
                me.hasPrimedSample = true
                me.phase = 0
            } else {
                memset(out, 0, frames * 2 * MemoryLayout<Float>.stride)
                return noErr
            }
        }

        for i in 0..<frames {
            while me.phase >= 1.0 {
                me.phase -= 1.0
                me.prevL = me.nextL
                me.prevR = me.nextR
                if let sample = me.ringBuffer.popFrame() {
                    me.nextL = sample.0
                    me.nextR = sample.1
                } else {
                    me.nextL = 0
                    me.nextR = 0
                    me.hasPrimedSample = false
                    break
                }
            }
            let frac = Float(me.phase)
            let l = me.prevL + (me.nextL - me.prevL) * frac
            let r = me.prevR + (me.nextR - me.prevR) * frac
            out[i * 2] = l * gain
            out[i * 2 + 1] = r * gain
            me.phase += step
        }

        return noErr
    }
}
