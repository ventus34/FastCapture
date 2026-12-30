import Foundation
import CoreAudio
import AudioToolbox
import CoreMedia

/// Low-latency CoreAudio HAL input capture outputting interleaved 48 kHz Float32 stereo PCM.
public final class CoreAudioInputCapture: @unchecked Sendable {
    public var onAudioBuffer: (@Sendable (CapturedAudioBuffer) -> Void)?
    public private(set) var isRunning = false
    public private(set) var activeSampleRate: Double = 48_000
    public private(set) var activeChannels: Int = 2

    private var audioUnit: AudioComponentInstance?
    private var captureBuffer: UnsafeMutablePointer<Float>?
    private var captureBufferCapacityFrames: Int = 0
    private var inputDeviceID: AudioDeviceID = 0

    public init() {}

    deinit {
        stop()
    }

    public func start(deviceID: AudioDeviceID) throws {
        stop()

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
            throw CaptureError.sessionFailed("Unable to create input AudioUnit.")
        }

        // Enable input (bus 1), disable output (bus 0)
        var enableIO: UInt32 = 1
        var disableIO: UInt32 = 0
        AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enableIO, UInt32(MemoryLayout<UInt32>.size))
        AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disableIO, UInt32(MemoryLayout<UInt32>.size))

        var devID = deviceID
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
            throw CaptureError.sessionFailed("Unable to select CoreAudio input device (\(status)).")
        }

        // Read device native format on input scope bus 1 to determine sample rate
        var devFormat = AudioStreamBasicDescription()
        var fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        _ = AudioUnitGetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &devFormat, &fmtSize)
        let rate = devFormat.mSampleRate > 0 ? devFormat.mSampleRate : CoreAudioDeviceManager.nominalSampleRate(deviceID)
        self.activeSampleRate = rate > 0 ? rate : 48_000
        self.activeChannels = 2

        // Ask AUHAL to give us interleaved Float32 stereo at the device sample rate (zero extra AudioConverter needed).
        var clientFormat = AudioStreamBasicDescription(
            mSampleRate: self.activeSampleRate,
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
            kAudioUnitScope_Output,
            1,
            &clientFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard status == noErr else {
            AudioComponentInstanceDispose(au)
            throw CaptureError.sessionFailed("Failed to configure input stream format (\(status)).")
        }

        // Low-latency buffer frame size (128 frames ~2.6 ms @ 48 kHz)
        var maxFrames: UInt32 = 1024
        var mfSize = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioUnitGetProperty(au, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, &mfSize)
        let allocFrames = max(2048, Int(maxFrames))
        self.captureBufferCapacityFrames = allocFrames
        self.captureBuffer = UnsafeMutablePointer<Float>.allocate(capacity: allocFrames * 2)
        self.captureBuffer?.initialize(repeating: 0, count: allocFrames * 2)

        var cb = AURenderCallbackStruct(
            inputProc: Self.inputCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        status = AudioUnitSetProperty(
            au,
            kAudioOutputUnitProperty_SetInputCallback,
            kAudioUnitScope_Global,
            0,
            &cb,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard status == noErr else {
            cleanupBuffer()
            AudioComponentInstanceDispose(au)
            throw CaptureError.sessionFailed("Failed to set audio input callback (\(status)).")
        }

        status = AudioUnitInitialize(au)
        guard status == noErr else {
            cleanupBuffer()
            AudioComponentInstanceDispose(au)
            throw CaptureError.sessionFailed("AudioUnitInitialize failed (\(status)).")
        }

        status = AudioOutputUnitStart(au)
        guard status == noErr else {
            AudioUnitUninitialize(au)
            cleanupBuffer()
            AudioComponentInstanceDispose(au)
            throw CaptureError.sessionFailed("AudioOutputUnitStart failed (\(status)).")
        }

        self.audioUnit = au
        self.inputDeviceID = deviceID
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
        cleanupBuffer()
    }

    private func cleanupBuffer() {
        if let ptr = captureBuffer {
            ptr.deallocate()
            captureBuffer = nil
            captureBufferCapacityFrames = 0
        }
    }

    private static let inputCallback: AURenderCallback = { refCon, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, _ in
        let me = Unmanaged<CoreAudioInputCapture>.fromOpaque(refCon).takeUnretainedValue()
        guard me.isRunning, let au = me.audioUnit, let bufPtr = me.captureBuffer else {
            return noErr
        }
        let frames = Int(inNumberFrames)
        guard frames > 0, frames <= me.captureBufferCapacityFrames else {
            return noErr
        }
        var abl = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
                mNumberChannels: 2,
                mDataByteSize: UInt32(frames * 2 * MemoryLayout<Float>.stride),
                mData: bufPtr
            )
        )
        let status = AudioUnitRender(au, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, &abl)
        guard status == noErr else { return status }

        let samples = Array(UnsafeBufferPointer(start: bufPtr, count: frames * 2))
        let buffer = CapturedAudioBuffer(
            samples: samples,
            frameCount: frames,
            sampleRate: me.activeSampleRate,
            channels: 2,
            presentationTime: hostCMTimeNow(),
            hostTimeNanoseconds: monotonicHostTimeNanoseconds()
        )
        me.onAudioBuffer?(buffer)
        return noErr
    }
}
