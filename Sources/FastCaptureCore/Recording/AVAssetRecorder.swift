import Foundation
@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import VideoToolbox
import os

public struct RecordingStatusSnapshot: Sendable {
    public let state: RecordingState
    public let durationSeconds: Double
    public let fileSizeBytes: Int64
    public let queueDepth: Int
    public let queueCapacity: Int
    public let droppedFrames: UInt64
    public let encoderStatus: String
}

/// Native hardware-accelerated video/audio recorder using `AVAssetWriter` + VideoToolbox.
/// Never blocks the capture or preview hot path: frames enter strictly bounded queues and are
/// drained on a dedicated serial writer queue.
public final class AVAssetRecorder: @unchecked Sendable {
    public var onStatusChanged: (@Sendable (RecordingStatusSnapshot) -> Void)?
    public var onError: (@Sendable (String) -> Void)?

    private let writerQueue = DispatchQueue(label: "com.fastcapture.recorder", qos: .userInitiated)
    private let videoQueue = BoundedFrameQueue<CapturedVideoFrame>(capacity: 24)
    private let audioQueue = BoundedFrameQueue<CapturedAudioBuffer>(capacity: 128)
    private let stateLock = OSAllocatedUnfairLock(initialState: RecordingStateMachine())

    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var toneMapConverter: GPUToneMapConverter?

    private var outputURL: URL?
    private var resolvedDR: DynamicRangeMode = .sdr
    private var sourceIsHDR = false
    private var toneMappingConfig: ToneMappingConfig = .default
    private var includeAudio = true

    private var sessionStarted = false
    private var videoPacer = RecordingTimestampPacer(nominalFPS: 60.0)
    private var audioPacer = RecordingAudioTimestampPacer(sampleRate: 48_000)
    private var adaptorPixelFormat: OSType = kCVPixelFormatType_32BGRA
    private var drainScheduled = false
    private var retryScheduled = false
    private var isAcceptingFrames = false
    private var lastDiskCheckUptime: Double = 0
    private var lastStatusEmitUptime: Double = 0
    private var startUptime: Double = 0
    private var recordedVideoFrames: UInt64 = 0
    private var audioFormatDesc: CMAudioFormatDescription?

    public static let minimumStartFreeBytes: Int64 = 500 * 1024 * 1024
    public static let minimumRunningFreeBytes: Int64 = 250 * 1024 * 1024

    public init() {}

    public var currentState: RecordingState {
        stateLock.withLock { $0.state }
    }

    public func updateToneMapping(_ config: ToneMappingConfig) {
        writerQueue.async { [weak self] in
            self?.toneMappingConfig = config
        }
    }

    public func start(
        config: RecordingConfiguration,
        resolution: CaptureResolution,
        frameRate: Double,
        captureColor: ColorDescriptor,
        toneMapping: ToneMappingConfig,
        audioSampleRate: Double = 48_000,
        audioChannels: Int = 2,
        observedFrameRate: Double? = nil,
        explicitOutputURL: URL? = nil,
        skipDiskSpaceCheck: Bool = false
    ) throws -> URL {
        let validated = try config.validate(captureIsHDR: captureColor.isHDR)

        try stateLock.withLock { try $0.beginStarting() }

        let dirURL = explicitOutputURL?.deletingLastPathComponent() ?? URL(fileURLWithPath: config.outputDirectoryPath)
        do {
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        } catch {
            stateLock.withLock { $0.fail("Cannot create output directory: \(error.localizedDescription)") }
            throw error
        }

        if !skipDiskSpaceCheck {
            let freeBytes = Self.availableDiskSpaceBytes(at: dirURL)
            if freeBytes > 0 && freeBytes < Self.minimumStartFreeBytes {
                let msg = "Insufficient disk space (\(freeBytes / (1024 * 1024)) MB free; need at least 500 MB)."
                stateLock.withLock { $0.fail(msg) }
                throw CaptureError.sessionFailed(msg)
            }
        }

        let targetURL = explicitOutputURL ?? dirURL.appendingPathComponent(
            RecordingConfiguration.generateFilename(dynamicRange: validated.resolvedDR, container: validated.effectiveContainer)
        )
        if FileManager.default.fileExists(atPath: targetURL.path) {
            try? FileManager.default.removeItem(at: targetURL)
        }

        let fileType: AVFileType = validated.effectiveContainer == .mov ? .mov : .mp4
        let writer = try AVAssetWriter(outputURL: targetURL, fileType: fileType)
        if config.useFragmentedContainer {
            writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
            writer.shouldOptimizeForNetworkUse = false
        } else {
            writer.shouldOptimizeForNetworkUse = true
        }

        let videoSettings = Self.buildVideoSettings(
            resolution: resolution,
            frameRate: frameRate,
            dynamicRange: validated.resolvedDR,
            codec: validated.effectiveCodec,
            quality: config.quality,
            color: captureColor
        )
        let vPacer = RecordingTimestampPacer(nominalFPS: frameRate, observedFPS: observedFrameRate)
        let aPacer = RecordingAudioTimestampPacer(sampleRate: audioSampleRate)

        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        vInput.mediaTimeScale = vPacer.mediaTimeScale

        // Adaptor pixel format: 10-bit P010 ('x420') for native HDR, native 8-bit 420v for SDR NV12, BGRA otherwise
        let targetAdaptorPixelFormat: OSType
        if validated.resolvedDR == .hdr {
            targetAdaptorPixelFormat = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        } else if !captureColor.isHDR && captureColor.pixelFormatFourCC == "420v" {
            targetAdaptorPixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        } else {
            targetAdaptorPixelFormat = kCVPixelFormatType_32BGRA
        }

        let srcPBAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: targetAdaptorPixelFormat,
            kCVPixelBufferWidthKey as String: resolution.width,
            kCVPixelBufferHeightKey as String: resolution.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vInput, sourcePixelBufferAttributes: srcPBAttrs)

        guard writer.canAdd(vInput) else {
            let msg = "AVAssetWriter rejected video configuration for \(validated.effectiveCodec.displayName) in \(validated.effectiveContainer.displayName)."
            stateLock.withLock { $0.fail(msg) }
            throw CaptureError.sessionFailed(msg)
        }
        writer.add(vInput)

        var aInput: AVAssetWriterInput?
        if config.includeAudio {
            let audioSettings: [String: Any]
            if validated.effectiveCodec == .proRes422 && validated.effectiveContainer == .mov {
                audioSettings = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: audioSampleRate,
                    AVNumberOfChannelsKey: audioChannels,
                    AVLinearPCMBitDepthKey: 24,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ]
            } else {
                audioSettings = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: audioSampleRate,
                    AVNumberOfChannelsKey: audioChannels,
                    AVEncoderBitRateKey: 256_000
                ]
            }
            let candidate = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            candidate.expectsMediaDataInRealTime = true
            if writer.canAdd(candidate) {
                writer.add(candidate)
                aInput = candidate
            }
        }

        if validated.resolvedDR == .sdr && captureColor.isHDR {
            self.toneMapConverter = GPUToneMapConverter()
        } else {
            self.toneMapConverter = nil
        }

        guard writer.startWriting() else {
            let msg = writer.error?.localizedDescription ?? "AVAssetWriter failed to start writing."
            stateLock.withLock { $0.fail(msg) }
            throw CaptureError.sessionFailed(msg)
        }

        self.assetWriter = writer
        self.videoInput = vInput
        self.audioInput = aInput
        self.pixelBufferAdaptor = adaptor
        self.outputURL = targetURL
        self.resolvedDR = validated.resolvedDR
        self.sourceIsHDR = captureColor.isHDR
        self.toneMappingConfig = toneMapping
        self.includeAudio = aInput != nil
        self.sessionStarted = false
        self.videoPacer = vPacer
        self.audioPacer = aPacer
        self.adaptorPixelFormat = targetAdaptorPixelFormat
        self.retryScheduled = false
        self.recordedVideoFrames = 0
        self.audioFormatDesc = nil
        self.startUptime = ProcessInfo.processInfo.systemUptime
        self.lastDiskCheckUptime = self.startUptime
        self.lastStatusEmitUptime = 0
        self.videoQueue.clear()
        self.audioQueue.clear()
        self.isAcceptingFrames = true

        try stateLock.withLock { try $0.markRecording(outputURL: targetURL) }
        emitStatus(encoderStatus: "Recording (\(validated.effectiveCodec.displayName))")
        return targetURL
    }

    public func enqueueVideo(_ frame: CapturedVideoFrame) {
        guard isAcceptingFrames else { return }
        _ = videoQueue.enqueue(frame)
        scheduleDrain()
    }

    public func enqueueAudio(_ buffer: CapturedAudioBuffer) {
        guard isAcceptingFrames, includeAudio else { return }
        _ = audioQueue.enqueue(buffer)
        scheduleDrain()
    }

    public func stop() async throws -> URL? {
        let current = currentState
        guard case .recording(let url) = current else {
            return nil
        }
        isAcceptingFrames = false
        try stateLock.withLock { try $0.beginStopping() }
        emitStatus(encoderStatus: "Finalizing…")

        return try await withCheckedThrowingContinuation { continuation in
            writerQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                self.drainAllPending(forceFinish: true)
                self.videoInput?.markAsFinished()
                self.audioInput?.markAsFinished()

                guard let writer = self.assetWriter else {
                    try? self.stateLock.withLock { try $0.finishStopped() }
                    continuation.resume(returning: url)
                    return
                }

                if !self.sessionStarted {
                    writer.cancelWriting()
                    self.resetWriterObjects()
                    try? self.stateLock.withLock { try $0.finishStopped() }
                    self.emitStatus(encoderStatus: "Idle (no frames recorded)")
                    continuation.resume(returning: nil)
                    return
                }

                nonisolated(unsafe) let finishingWriter = writer
                finishingWriter.finishWriting {
                    let status = finishingWriter.status
                    let errMsg = finishingWriter.error?.localizedDescription
                    self.resetWriterObjects()
                    if status == .completed {
                        try? self.stateLock.withLock { try $0.finishStopped() }
                        self.emitStatus(encoderStatus: "Idle")
                        continuation.resume(returning: url)
                    } else {
                        let msg = errMsg ?? "Recording finalization failed."
                        self.stateLock.withLock { $0.fail(msg) }
                        self.emitStatus(encoderStatus: "Failed")
                        continuation.resume(throwing: CaptureError.sessionFailed(msg))
                    }
                }
            }
        }
    }

    private func scheduleDrain() {
        writerQueue.async { [weak self] in
            guard let self, !self.drainScheduled else { return }
            self.drainScheduled = true
            self.drainAllPending(forceFinish: false)
            self.drainScheduled = false
        }
    }

    private func drainAllPending(forceFinish: Bool) {
        guard let writer = assetWriter else { return }

        // Periodic disk space check
        let now = ProcessInfo.processInfo.systemUptime
        if !forceFinish, let url = outputURL, (now - lastDiskCheckUptime) > 3.0 {
            lastDiskCheckUptime = now
            let free = Self.availableDiskSpaceBytes(at: url.deletingLastPathComponent())
            if free > 0 && free < Self.minimumRunningFreeBytes {
                isAcceptingFrames = false
                onError?("Low disk space (< 250 MB remaining). Stopping recording safely.")
                Task { _ = try? await self.stop() }
                return
            }
        }

        // Interleaved drain: alternate video and audio until neither can make progress.
        var madeProgress = true
        while madeProgress {
            madeProgress = false

            if let vInput = videoInput, let adaptor = pixelBufferAdaptor {
                if writer.status == .failed {
                    let msg = writer.error?.localizedDescription ?? "AVAssetWriter failed."
                    isAcceptingFrames = false
                    stateLock.withLock { $0.fail(msg) }
                    onError?(msg)
                    return
                }

                if videoQueue.depth > 0 {
                    var ready = vInput.isReadyForMoreMediaData
                    if !ready && forceFinish {
                        var attempts = 0
                        while !ready && attempts < 50 {
                            usleep(2000)
                            attempts += 1
                            ready = vInput.isReadyForMoreMediaData
                        }
                    }
                    if ready, let frame = videoQueue.dequeue() {
                        let pts = videoPacer.nextPTS(sourceTime: frame.presentationTime, uvcPTS: frame.uvcPTS)
                        if !sessionStarted {
                            writer.startSession(atSourceTime: CMTime(value: 0, timescale: videoPacer.mediaTimeScale))
                            sessionStarted = true
                        }

                        var pbToWrite: CVPixelBuffer?
                        if resolvedDR == .sdr && sourceIsHDR, let converter = toneMapConverter {
                            pbToWrite = converter.convertToSDRBGRA(
                                pixelBuffer: frame.pixelBuffer.buffer,
                                color: frame.color,
                                toneMapping: toneMappingConfig,
                                outputSRGB: false
                            )
                        } else if resolvedDR == .sdr &&
                                    CVPixelBufferGetPixelFormatType(frame.pixelBuffer.buffer) != adaptorPixelFormat,
                                  let converter = ensureConverterIfNeeded() {
                            pbToWrite = converter.convertToSDRBGRA(
                                pixelBuffer: frame.pixelBuffer.buffer,
                                color: frame.color,
                                toneMapping: toneMappingConfig,
                                outputSRGB: false
                            )
                        } else {
                            pbToWrite = frame.pixelBuffer.buffer
                        }

                        if let pb = pbToWrite, adaptor.append(pb, withPresentationTime: pts) {
                            recordedVideoFrames &+= 1
                        }
                        madeProgress = true
                    }
                }
            }

            if sessionStarted, let aInput = audioInput, audioQueue.depth > 0 {
                var ready = aInput.isReadyForMoreMediaData
                if !ready && forceFinish {
                    var attempts = 0
                    while !ready && attempts < 50 {
                        usleep(2000)
                        attempts += 1
                        ready = aInput.isReadyForMoreMediaData
                    }
                }
                if ready, let chunk = audioQueue.dequeue() {
                    if let pts = audioPacer.nextPTS(
                        chunkSourceTime: chunk.presentationTime,
                        frameCount: chunk.frameCount,
                        anchorVideoSourceTime: videoPacer.anchorSourceTime
                    ), let sb = makeAudioSampleBuffer(from: chunk, pts: pts) {
                        _ = aInput.append(sb)
                    }
                    madeProgress = true
                }
            }
        }

        // Coalesced retry wake when encoder temporarily applies backpressure.
        if !forceFinish && (videoQueue.depth > 0 || (sessionStarted && audioQueue.depth > 0)) && !retryScheduled {
            retryScheduled = true
            writerQueue.asyncAfter(deadline: .now() + .milliseconds(4)) { [weak self] in
                guard let self else { return }
                self.retryScheduled = false
                if !self.drainScheduled {
                    self.drainScheduled = true
                    self.drainAllPending(forceFinish: false)
                    self.drainScheduled = false
                }
            }
        }

        if (now - lastStatusEmitUptime) >= 0.25 {
            lastStatusEmitUptime = now
            emitStatus(encoderStatus: "Recording (\(recordedVideoFrames) frames)")
        }
    }

    private func ensureConverterIfNeeded() -> GPUToneMapConverter? {
        if toneMapConverter == nil {
            toneMapConverter = GPUToneMapConverter()
        }
        return toneMapConverter
    }

    private func makeAudioSampleBuffer(from chunk: CapturedAudioBuffer, pts: CMTime) -> CMSampleBuffer? {
        if audioFormatDesc == nil {
            var asbd = AudioStreamBasicDescription(
                mSampleRate: chunk.sampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: UInt32(chunk.channels * MemoryLayout<Float>.stride),
                mFramesPerPacket: 1,
                mBytesPerFrame: UInt32(chunk.channels * MemoryLayout<Float>.stride),
                mChannelsPerFrame: UInt32(chunk.channels),
                mBitsPerChannel: 32,
                mReserved: 0
            )
            var desc: CMAudioFormatDescription?
            guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &desc) == noErr else {
                return nil
            }
            self.audioFormatDesc = desc
        }
        guard let fmtDesc = audioFormatDesc else { return nil }

        let byteCount = chunk.samples.count * MemoryLayout<Float>.stride
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == noErr, let block = blockBuffer else {
            return nil
        }

        let copyStatus = chunk.samples.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount)
        }
        guard copyStatus == noErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(max(1, chunk.sampleRate))),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let createStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: fmtDesc,
            sampleCount: chunk.frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        return createStatus == noErr ? sampleBuffer : nil
    }

    private func resetWriterObjects() {
        assetWriter = nil
        videoInput = nil
        audioInput = nil
        pixelBufferAdaptor = nil
        toneMapConverter = nil
        videoQueue.clear()
        audioQueue.clear()
    }

    private func emitStatus(encoderStatus: String) {
        let q = videoQueue.stats
        let st = currentState
        var sizeBytes: Int64 = 0
        if let url = outputURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let num = attrs[.size] as? NSNumber {
            sizeBytes = num.int64Value
        }
        let duration = st.isRecording ? max(0, ProcessInfo.processInfo.systemUptime - startUptime) : 0
        let snap = RecordingStatusSnapshot(
            state: st,
            durationSeconds: duration,
            fileSizeBytes: sizeBytes,
            queueDepth: q.depth,
            queueCapacity: q.capacity,
            droppedFrames: q.dropped,
            encoderStatus: encoderStatus
        )
        onStatusChanged?(snap)
    }

    public static func buildVideoSettings(
        resolution: CaptureResolution,
        frameRate: Double,
        dynamicRange: DynamicRangeMode,
        codec: RecordingCodec,
        quality: RecordingQualityPreset,
        color: ColorDescriptor
    ) -> [String: Any] {
        let isHDR = (dynamicRange == .hdr)
        let avCodec: AVVideoCodecType
        switch codec {
        case .hevcMain10, .hevc: avCodec = .hevc
        case .h264: avCodec = .h264
        case .proRes422: avCodec = .proRes422
        }

        var settings: [String: Any] = [
            AVVideoCodecKey: avCodec,
            AVVideoWidthKey: resolution.width,
            AVVideoHeightKey: resolution.height
        ]

        if codec != .proRes422 {
            let avgBitrate = quality.targetBitrateBps(for: resolution, fps: frameRate, isHDR: isHDR, codec: codec)
            let peakBytesPerSec = max(1_000_000, Int((Double(avgBitrate) * 1.5 / 8.0).rounded()))
            var compression: [String: Any] = [
                AVVideoAverageBitRateKey: avgBitrate,
                AVVideoExpectedSourceFrameRateKey: max(1, Int(frameRate.rounded())),
                AVVideoMaxKeyFrameIntervalKey: max(1, Int(frameRate.rounded())),
                AVVideoAllowFrameReorderingKey: false,
                kVTCompressionPropertyKey_RealTime as String: true,
                kVTCompressionPropertyKey_DataRateLimits as String: [NSNumber(value: peakBytesPerSec), NSNumber(value: 1.0)]
            ]
            if codec == .hevcMain10 && isHDR {
                compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
                compression[kVTCompressionPropertyKey_HDRMetadataInsertionMode as String] = kVTHDRMetadataInsertionMode_Auto as String
            } else if codec == .h264 {
                compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
            }
            settings[AVVideoCompressionPropertiesKey] = compression
        }

        if isHDR {
            let transferKey = (color.transfer.value == .hlg)
                ? AVVideoTransferFunction_ITU_R_2100_HLG
                : AVVideoTransferFunction_SMPTE_ST_2084_PQ
            settings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: transferKey,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ]
        } else {
            settings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        }

        return settings
    }

    public static func availableDiskSpaceBytes(at url: URL) -> Int64 {
        var st = statfs()
        if statfs(url.path, &st) == 0 {
            return Int64(st.f_bavail) * Int64(st.f_bsize)
        }
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        if let regular = values?.volumeAvailableCapacity {
            return Int64(regular)
        }
        return -1
    }
}
