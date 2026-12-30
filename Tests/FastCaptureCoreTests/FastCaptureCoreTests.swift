import Foundation
import Testing
import CoreVideo
import CoreMedia
import os
@testable import FastCaptureCore

@Suite("FastCaptureCore")
struct FastCaptureCoreTests {
    // MARK: - Format Selection & No Silent Fallback

    @Test func formatSelectionRespectsDynamicRangeAndNeverFallsBack() {
        let r1080 = CaptureResolution(width: 1920, height: 1080)
        let r720 = CaptureResolution(width: 1280, height: 720)
        let dev = CaptureDeviceDescriptor(
            id: "hd60x",
            name: "Game Capture HD60 X",
            isExternal: true,
            usbRegistryID: 0x1000186e4,
            isElgatoHD60X: true,
            avFormats: [
                CaptureFormatDescriptor(
                    id: "av-1080",
                    backend: .avFoundation,
                    resolution: r1080,
                    frameRates: [60, 30],
                    pixelFormatFourCC: "420v",
                    pixelFormatType: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                    bitDepth: 8,
                    supportsHDR: false,
                    avFormatIndex: 11
                )
            ],
            usbHDRFormats: [
                CaptureFormatDescriptor(
                    id: "usb-1080",
                    backend: .directUSBHDR,
                    resolution: r1080,
                    frameRates: [60, 50, 30, 25],
                    uvcIntervals100ns: [166666, 200000, 333333, 400000],
                    pixelFormatFourCC: "x420",
                    pixelFormatType: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                    bitDepth: 10,
                    supportsHDR: true,
                    formatIndex: 3,
                    frameIndex: 1
                )
            ]
        )

        let hdrPick = dev.selectFormat(dynamicRange: .hdr, resolution: r1080, frameRate: 60)
        #expect(hdrPick?.format.backend == .directUSBHDR)
        #expect(hdrPick?.format.pixelFormatFourCC == "x420")
        #expect(hdrPick?.format.nearestInterval(for: 60) == 166666)

        #expect(dev.selectFormat(dynamicRange: .hdr, resolution: r720, frameRate: 60) == nil)
        #expect(dev.selectFormat(dynamicRange: .sdr, resolution: r1080, frameRate: 120) == nil)
    }

    // MARK: - Color Metadata Rules

    @Test func doesNotInferHDRSolelyFromBitDepth() {
        let desc = ColorDescriptor.fromDirectUSB(
            pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            bitDepth: 10,
            infoFrame: nil
        )
        #expect(desc.bitDepth == 10)
        #expect(!desc.isHDR)
        #expect(!desc.isVerifiedHDR)
        #expect(desc.transfer.provenance == .unavailable)
    }

    @Test func directUSBHDRInfoFrameTagsProvenanceHonestly() {
        var packet = [UInt8](repeating: 0, count: 32)
        packet[0] = 0x87; packet[1] = 0x01; packet[2] = 0x1a; packet[3] = 0x5c; packet[4] = 0x02; packet[31] = 0x01
        let info = HDMIHDRInfoFrame(rawPacket32: packet)
        #expect(info.valid)

        let desc = ColorDescriptor.fromDirectUSB(
            pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            bitDepth: 10,
            infoFrame: info
        )
        #expect(desc.isHDR)
        #expect(desc.isVerifiedHDR)
        #expect(desc.transfer.provenance == .infoFrame)
        #expect(desc.primaries.value == .bt2020)
        #expect(desc.primaries.provenance == .inferred)
        #expect(desc.matrix.provenance == .inferred)
    }

    // MARK: - Settings Persistence & Validation

    @Test func settingsRoundTripAndValidation() throws {
        let suiteName = "com.fastcapture.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var original = AppSettings()
        original.selectedDeviceID = "disconnected-card"
        original.requestedResolution = CaptureResolution(width: 3840, height: 2160)
        original.requestedFrameRate = 120
        original.selectedAudioInputID = "missing-mic"
        original.monitoringVolume = 0.55
        original.save(to: defaults)

        let loaded = AppSettings.load(from: defaults)
        #expect(abs(loaded.monitoringVolume - 0.55) < 0.0001)

        let presentDev = CaptureDeviceDescriptor(
            id: "live-card",
            name: "Live Card",
            isExternal: true,
            avFormats: [
                CaptureFormatDescriptor(
                    id: "f1",
                    backend: .avFoundation,
                    resolution: CaptureResolution(width: 1920, height: 1080),
                    frameRates: [60, 30],
                    pixelFormatFourCC: "420v",
                    pixelFormatType: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                    bitDepth: 8,
                    supportsHDR: false
                )
            ]
        )
        let validated = loaded.validated(devices: [presentDev], audioInputIDs: ["built-in"], audioOutputIDs: ["speakers"])
        #expect(validated.settings.selectedDeviceID == "live-card")
        #expect(validated.settings.requestedResolution == CaptureResolution(width: 1920, height: 1080))
        #expect(validated.settings.requestedFrameRate == 60)
        #expect(validated.settings.selectedAudioInputID == nil)
        #expect(!validated.warnings.isEmpty)
    }

    // MARK: - Recording State Machine & Validation

    @Test func recordingGuardrailsPreventFalselyTaggedHDR() {
        var cfg = RecordingConfiguration()
        cfg.dynamicRange = .hdr
        cfg.codec = .hevcMain10
        #expect(throws: RecordingConfiguration.ValidationError.hdrRequestedForSDRSource) {
            try cfg.validate(captureIsHDR: false)
        }

        cfg.codec = .h264
        #expect(throws: RecordingConfiguration.ValidationError.codecDoesNotSupportHDR(.h264)) {
            try cfg.validate(captureIsHDR: true)
        }

        cfg.codec = .proRes422
        cfg.container = .mp4
        #expect(throws: RecordingConfiguration.ValidationError.proResRequiresMOV) {
            try cfg.validate(captureIsHDR: true)
        }

        cfg.container = .mov
        let ok = try? cfg.validate(captureIsHDR: true)
        #expect(ok?.resolvedDR == .hdr)
        #expect(ok?.effectiveCodec == .proRes422)
    }

    @Test func recordingStateMachineTransitions() throws {
        var sm = RecordingStateMachine()
        #expect(sm.state == .idle)
        #expect(throws: RecordingStateTransitionError.self) {
            try sm.beginStopping()
        }

        try sm.beginStarting()
        let url = URL(fileURLWithPath: "/tmp/test.mov")
        try sm.markRecording(outputURL: url)
        #expect(sm.state.isRecording)
        #expect(throws: RecordingStateTransitionError.self) {
            try sm.beginStarting()
        }

        try sm.beginStopping()
        try sm.finishStopped()
        #expect(sm.state == .idle)

        let name = RecordingConfiguration.generateFilename(dynamicRange: .hdr, container: .mov)
        #expect(name.hasPrefix("FastCapture_"))
        #expect(name.hasSuffix("_HDR.mov"))
    }

    // MARK: - Queue Backpressure & Audio Ring Buffer

    @Test func boundedFrameQueueDropsWhenFull() {
        let q = BoundedFrameQueue<Int>(capacity: 3)
        #expect(q.enqueue(1))
        #expect(q.enqueue(2))
        #expect(q.enqueue(3))
        #expect(!q.enqueue(4))
        #expect(q.depth == 3)
        #expect(q.droppedCount == 1)
        #expect(q.dequeue() == 1)
        #expect(q.dequeue() == 2)
        #expect(q.enqueue(5))
        #expect(q.dequeue() == 3)
        #expect(q.dequeue() == 5)
        #expect(q.dequeue() == nil)
    }

    @Test func audioRingBufferAndDriftCompensator() {
        let ring = AudioRingBuffer(capacityFrames: 512, channels: 2)
        let samples: [Float] = [0.25, -0.25, 0.5, -0.5, 0.75, -0.75]
        let written = samples.withUnsafeBufferPointer { ptr in
            ring.write(samples: ptr.baseAddress!, frameCount: 3)
        }
        #expect(written == 3)
        #expect(ring.availableFrames == 3)
        let f0 = ring.popFrame()
        #expect(abs((f0?.0 ?? 0) - 0.25) < 1e-6)
        #expect(abs((f0?.1 ?? 0) + 0.25) < 1e-6)

        var comp = DriftCompensator(targetLatencyMs: 18.0, maxAdjustmentPPM: 2000.0)
        let high = comp.update(currentFillMs: 30.0, deltaTimeSeconds: 0.01)
        #expect(high.ratio > 1.0)
        let low = comp.update(currentFillMs: 5.0, deltaTimeSeconds: 0.01)
        #expect(low.ratio < 1.0)
    }

    // MARK: - Tone Mapping Math & Metal GPU Verification

    @Test func pqReferenceCodesMatchResearch() {
        #expect(ToneMappingMath.nitsToPQ10VideoCode(600.0) == 674)
        #expect(ToneMappingMath.nitsToPQ10VideoCode(1000.0) == 723)
        #expect(abs(ToneMappingMath.pq10VideoCodeToNits(674) - 600.0) < 6.0)
        #expect(abs(ToneMappingMath.pq10VideoCodeToNits(723) - 1000.0) < 10.0)
    }

    @Test func toneMappingOperatorsAreMonotonic() {
        for op in [ToneMappingOperator.bt2390, .acesFilmic, .reinhardExtended] {
            let cfg = ToneMappingConfig(operator: op, peakLuminanceMode: .manual(1000.0), exposureEV: 0.0, targetSDRWhiteNits: 203.0)
            var prev = -1.0
            for nits in [0.0, 10.0, 50.0, 100.0, 203.0, 400.0, 600.0, 1000.0] {
                let mapped = ToneMappingMath.toneMapLuminance(nits: nits, config: cfg)
                #expect(mapped >= prev)
                #expect(mapped <= 1.0001)
                prev = mapped
            }
        }
    }

    @Test func metalGPUToneMappingMatchesReferenceOnP010() throws {
        let converter = try #require(GPUToneMapConverter())
        let hdrPB = try #require(SyntheticCaptureBackend.makeHDR10CalibrationFrame(width: 256, height: 144, patchNits: 600.0))
        let cfg = ToneMappingConfig(operator: .bt2390, peakLuminanceMode: .manual(1000.0), exposureEV: 0.0, targetSDRWhiteNits: 203.0)
        let sdrPB = try #require(converter.convertToSDRBGRA(pixelBuffer: hdrPB, color: .hdr10PQ, toneMapping: cfg, outputSRGB: true))

        #expect(CVPixelBufferGetPixelFormatType(sdrPB) == kCVPixelFormatType_32BGRA)
        #expect(CVPixelBufferLockBaseAddress(sdrPB, .readOnly) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(sdrPB, .readOnly) }

        let base = try #require(CVPixelBufferGetBaseAddress(sdrPB)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(sdrPB)

        let patchOffset = 72 * stride + 128 * 4
        let b = Double(base[patchOffset]) / 255.0
        let g = Double(base[patchOffset + 1]) / 255.0
        let r = Double(base[patchOffset + 2]) / 255.0

        #expect(abs(r - g) < 0.02)
        #expect(abs(g - b) < 0.02)

        let expectedLinear = ToneMappingMath.bt2390EETF(nits: 600.0, sourcePeakNits: 1000.0, targetPeakNits: 203.0)
        let expectedSRGB = ToneMappingMath.linearToSRGB(expectedLinear)
        #expect(abs(r - expectedSRGB) < 0.03)

        let bgR = Double(base[16 * stride + 16 * 4 + 2]) / 255.0
        #expect(bgR < r - 0.1)
    }

    // MARK: - FrameDistributor Watchdog

    @Test func frameDistributorSignalLossAndRestore() async throws {
        let telemetry = TelemetryCollector()
        let distributor = FrameDistributor(telemetry: telemetry)
        let eventsLock = OSAllocatedUnfairLock(initialState: [Bool]())

        distributor.onSignalStateChanged = { hasSignal in
            eventsLock.withLock { $0.append(hasSignal) }
        }

        let pb = try #require(SyntheticCaptureBackend.makeSDRTestFrame(width: 64, height: 64))
        distributor.startWatchdog(timeoutSeconds: 0.25)
        defer { distributor.stopWatchdog() }

        distributor.distribute(videoFrame: CapturedVideoFrame(
            pixelBuffer: pb,
            presentationTime: CMTime(value: 0, timescale: 600),
            hostTimeNanoseconds: monotonicHostTimeNanoseconds(),
            sequenceNumber: 1,
            color: .sdrBT709
        ))

        try await Task.sleep(for: .milliseconds(900))
        #expect(eventsLock.withLock { $0 } == [false])

        distributor.distribute(videoFrame: CapturedVideoFrame(
            pixelBuffer: pb,
            presentationTime: CMTime(value: 600, timescale: 600),
            hostTimeNanoseconds: monotonicHostTimeNanoseconds(),
            sequenceNumber: 2,
            color: .sdrBT709
        ))

        #expect(eventsLock.withLock { $0 } == [false, true])
    }

    // MARK: - End-to-End AVAssetRecorder Verification

    private func runFFprobe(_ url: URL) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe")
        proc.arguments = [
            "-v", "error",
            "-show_entries", "stream=codec_type,codec_name,profile,pix_fmt,color_range,color_space,color_transfer,color_primaries,width,height,nb_frames,time_base",
            "-of", "default=nw=1",
            url.path
        ]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = Pipe()
        try proc.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func runFFprobeVideoDurations(_ url: URL) throws -> [Int] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe")
        proc.arguments = [
            "-v", "error",
            "-select_streams", "v:0",
            "-show_entries", "packet=duration",
            "-of", "csv=p=0",
            url.path
        ]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = Pipe()
        try proc.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)
        let text = String(data: data, encoding: .utf8) ?? ""
        return text.split(whereSeparator: \.isNewline).compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    private func verifyFFmpegDecode(_ url: URL) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        proc.arguments = ["-v", "warning", "-xerror", "-i", url.path, "-f", "null", "-"]
        let err = Pipe()
        proc.standardError = err
        try proc.run()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let errText = String(data: errData, encoding: .utf8) ?? ""
        #expect(proc.terminationStatus == 0, "ffmpeg decode failed: \(errText)")
        #expect(!errText.contains("non monotonically increasing dts"), "ffmpeg reported non-monotonic DTS: \(errText)")
    }

    private func recordClip(
        config: RecordingConfiguration,
        resolution: CaptureResolution,
        frameCount: Int,
        fps: Double,
        captureColor: ColorDescriptor,
        frameBuilder: (Int) -> CVPixelBuffer?,
        fileName: String
    ) async throws -> (URL, String) {
        let outURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: outURL)

        let recorder = AVAssetRecorder()
        let startedURL = try recorder.start(
            config: config,
            resolution: resolution,
            frameRate: fps,
            captureColor: captureColor,
            toneMapping: .default,
            audioSampleRate: 48_000,
            audioChannels: 2,
            explicitOutputURL: outURL,
            skipDiskSpaceCheck: true
        )

        // Feed audio strictly BEFORE first video PTS — must be dropped by anchor logic.
        let preSamples = [Float](repeating: 0.05, count: 800 * 2)
        recorder.enqueueAudio(CapturedAudioBuffer(
            samples: preSamples,
            frameCount: 800,
            sampleRate: 48_000,
            channels: 2,
            presentationTime: CMTime(value: 0, timescale: 48_000),
            hostTimeNanoseconds: 0
        ))

        for i in 0..<frameCount {
            let pb = try #require(frameBuilder(i))
            var pts = CMTime(value: Int64(1000 + i * Int((1000.0 / fps).rounded())), timescale: 1000)
            if i == 3 {
                pts = CMTime(value: 1000, timescale: 1000) // earlier than previous -> clamped forward
            }
            recorder.enqueueVideo(CapturedVideoFrame(
                pixelBuffer: pb,
                presentationTime: pts,
                hostTimeNanoseconds: monotonicHostTimeNanoseconds(),
                sequenceNumber: UInt64(i + 1),
                color: captureColor
            ))
            let chunk = [Float](repeating: Float(sin(Double(i) * 0.3) * 0.1), count: 800 * 2)
            recorder.enqueueAudio(CapturedAudioBuffer(
                samples: chunk,
                frameCount: 800,
                sampleRate: 48_000,
                channels: 2,
                presentationTime: CMTime(value: Int64(48_000 + i * 800), timescale: 48_000),
                hostTimeNanoseconds: monotonicHostTimeNanoseconds()
            ))
            try? await Task.sleep(for: .milliseconds(5))
        }

        let finished = try await recorder.stop()
        #expect(finished == startedURL)
        let probe = try runFFprobe(startedURL)
        try verifyFFmpegDecode(startedURL)
        return (startedURL, probe)
    }

    @Test func avAssetRecorderHDRAndSDRAndFragmentedOutputs() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/ffprobe") else {
            return
        }
        let res = CaptureResolution(width: 640, height: 360)
        var urlsToClean: [URL] = []
        defer { urlsToClean.forEach { try? FileManager.default.removeItem(at: $0) } }

        let scenarios: [(String, RecordingConfiguration, Bool)] = [
            ("fc_test_hdr.mov", RecordingConfiguration(dynamicRange: .hdr, codec: .hevcMain10, container: .mov, quality: .high), true),
            ("fc_test_hdr.mp4", RecordingConfiguration(dynamicRange: .hdr, codec: .hevcMain10, container: .mp4, quality: .high), true),
            ("fc_test_hdr_frag.mov", RecordingConfiguration(dynamicRange: .hdr, codec: .hevcMain10, container: .mov, quality: .high, useFragmentedContainer: true), true),
            ("fc_test_sdr_hevc.mp4", RecordingConfiguration(dynamicRange: .sdr, codec: .hevc, container: .mp4, quality: .standard), false),
            ("fc_test_sdr_h264.mov", RecordingConfiguration(dynamicRange: .sdr, codec: .h264, container: .mov, quality: .standard), false)
        ]

        for (name, cfg, expectHDR) in scenarios {
            let (url, probe) = try await recordClip(
                config: cfg,
                resolution: res,
                frameCount: 15,
                fps: 60.0,
                captureColor: .hdr10PQ,
                frameBuilder: { idx in
                    SyntheticCaptureBackend.makeHDR10CalibrationFrame(width: res.width, height: res.height, patchNits: 600.0, frameIndex: idx)
                },
                fileName: name
            )
            urlsToClean.append(url)
            print("=== ffprobe \(name) ===\n\(probe)")
            #expect(probe.contains("codec_name=aac"), "\(name) missing AAC audio")
            #expect(probe.contains("time_base=1/60000"), "\(name) expected time_base=1/60000:\n\(probe)")
            let durations = try runFFprobeVideoDurations(url)
            #expect(durations.count == 15, "\(name) expected 15 video packets, got \(durations.count)")
            #expect(durations.allSatisfy { $0 == 1000 }, "\(name) expected uniform 1000-tick durations, got \(Set(durations))")
            if expectHDR {
                #expect(probe.contains("codec_name=hevc"), "\(name) expected hevc")
                #expect(probe.contains("profile=Main 10"), "\(name) expected Main 10:\n\(probe)")
                #expect(probe.contains("pix_fmt=yuv420p10le"), "\(name) expected yuv420p10le:\n\(probe)")
                #expect(probe.contains("color_primaries=bt2020"), "\(name) expected bt2020 primaries:\n\(probe)")
                #expect(probe.contains("color_transfer=smpte2084"), "\(name) expected smpte2084:\n\(probe)")
                #expect(probe.contains("color_space=bt2020nc"), "\(name) expected bt2020nc:\n\(probe)")
                #expect(probe.contains("color_range=tv"), "\(name) expected tv range:\n\(probe)")
            } else {
                #expect(probe.contains("color_primaries=bt709"), "\(name) expected bt709 primaries:\n\(probe)")
                #expect(probe.contains("color_transfer=bt709"), "\(name) expected bt709 transfer:\n\(probe)")
                #expect(probe.contains("color_space=bt709"), "\(name) expected bt709 matrix:\n\(probe)")
            }
        }
    }

    @Test func recordRealReadOnlyOff600SampleIfPresent() async throws {
        guard let samplePath = ProcessInfo.processInfo.environment["FASTCAPTURE_OFF600_SAMPLE"],
              !samplePath.isEmpty,
              FileManager.default.fileExists(atPath: samplePath),
              FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/ffprobe") else {
            return
        }
        let raw = try Data(contentsOf: URL(fileURLWithPath: samplePath), options: .mappedIfSafe)
        let width = 1920
        let height = 1080
        #expect(raw.count == width * height * 3)

        func makeBufferFromRaw() -> CVPixelBuffer? {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ]
            var pbOpt: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, attrs as CFDictionary, &pbOpt) == kCVReturnSuccess,
                  let pb = pbOpt, CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(pb, []) }
            raw.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                let rowBytes = width * 2
                if let yDst = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
                    let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
                    for r in 0..<height {
                        memcpy(yDst.advanced(by: r * yStride), base.advanced(by: r * rowBytes), rowBytes)
                    }
                }
                let uvSrc = base.advanced(by: rowBytes * height)
                if let uvDst = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
                    let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
                    for r in 0..<(height / 2) {
                        memcpy(uvDst.advanced(by: r * uvStride), uvSrc.advanced(by: r * rowBytes), rowBytes)
                    }
                }
            }
            ColorDescriptor.hdr10PQ.attach(to: pb)
            return pb
        }

        let (hdrURL, hdrProbe) = try await recordClip(
            config: RecordingConfiguration(dynamicRange: .hdr, codec: .hevcMain10, container: .mov, quality: .high, includeAudio: false),
            resolution: CaptureResolution(width: width, height: height),
            frameCount: 5,
            fps: 60.0,
            captureColor: .hdr10PQ,
            frameBuilder: { _ in makeBufferFromRaw() },
            fileName: "fc_real_off600_hdr.mov"
        )
        defer { try? FileManager.default.removeItem(at: hdrURL) }
        print("=== ffprobe real off600 HDR ===\n\(hdrProbe)")
        #expect(hdrProbe.contains("profile=Main 10"))
        #expect(hdrProbe.contains("color_transfer=smpte2084"))

        let (sdrURL, sdrProbe) = try await recordClip(
            config: RecordingConfiguration(dynamicRange: .sdr, codec: .h264, container: .mp4, quality: .high, includeAudio: false),
            resolution: CaptureResolution(width: width, height: height),
            frameCount: 5,
            fps: 60.0,
            captureColor: .hdr10PQ,
            frameBuilder: { _ in makeBufferFromRaw() },
            fileName: "fc_real_off600_sdr.mp4"
        )
        defer { try? FileManager.default.removeItem(at: sdrURL) }
        print("=== ffprobe real off600 SDR ===\n\(sdrProbe)")
        #expect(sdrProbe.contains("color_transfer=bt709"))
    }

    @Test func directUSBHDRInfoFrameTransitionsAndOverrides() {
        // Valid PQ InfoFrame
        var pqPacket = [UInt8](repeating: 0, count: 32)
        pqPacket[0] = 0x87; pqPacket[1] = 0x01; pqPacket[2] = 0x1a; pqPacket[3] = 0x5c; pqPacket[4] = 0x02
        let pqInfo = HDMIHDRInfoFrame(rawPacket32: pqPacket)

        let pqDesc = ColorDescriptor.fromDirectUSB(
            pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            bitDepth: 10,
            infoFrameState: .valid(pqInfo)
        )
        #expect(pqDesc.isHDR)
        #expect(pqDesc.primaries.value == .bt2020)
        #expect(pqDesc.transfer.provenance == .infoFrame)

        // Transition to absent-SDR (console stopped sending DRM InfoFrame in menu)
        let absentDesc = ColorDescriptor.fromDirectUSB(
            pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            bitDepth: 10,
            infoFrameState: .absentSDR
        )
        #expect(!absentDesc.isHDR)
        #expect(absentDesc.primaries.value == .bt709)
        #expect(absentDesc.matrix.value == .bt709)
        #expect(absentDesc.transfer.value == .bt709)
        #expect(absentDesc.transfer.provenance == .inferred)

        // Transition to valid SDR InfoFrame (EOTF = 0)
        var sdrPacket = [UInt8](repeating: 0, count: 32)
        sdrPacket[0] = 0x87; sdrPacket[1] = 0x01; sdrPacket[2] = 0x1a; sdrPacket[3] = 0x5e; sdrPacket[4] = 0x00
        let sdrInfo = HDMIHDRInfoFrame(rawPacket32: sdrPacket)
        let validSDRDesc = ColorDescriptor.fromDirectUSB(
            pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            bitDepth: 10,
            infoFrameState: .valid(sdrInfo)
        )
        #expect(!validSDRDesc.isHDR)
        #expect(validSDRDesc.transfer.value == .bt709)
        #expect(validSDRDesc.transfer.provenance == .infoFrame)

        // Manual overrides
        #expect(pqDesc.applying(override: .auto) == pqDesc)
        let forcedSDR = pqDesc.applying(override: .forceSDR)
        #expect(!forcedSDR.isHDR)
        #expect(forcedSDR.primaries.value == .bt709)
        #expect(forcedSDR.transfer.provenance == .requested)
        #expect(forcedSDR.bitDepth == 10)

        let forcedPQ = absentDesc.applying(override: .forceHDR10PQ)
        #expect(forcedPQ.isHDR)
        #expect(forcedPQ.transfer.value == .pq)
        #expect(forcedPQ.primaries.value == .bt2020)
        #expect(forcedPQ.transfer.provenance == .requested)

        let forcedHLG = absentDesc.applying(override: .forceHLG)
        #expect(forcedHLG.isHDR)
        #expect(forcedHLG.transfer.value == .hlg)
        #expect(forcedHLG.transfer.provenance == .requested)
    }

    @Test func appSettingsDecodesLegacyJSONWithoutNewKeys() throws {
        let legacyJSON = """
        {
          "requestedDynamicRange": "hdr",
          "requestedResolution": { "width": 1920, "height": 1080 },
          "requestedFrameRate": 60,
          "previewMode": "hdrEDR",
          "previewToneMapping": { "operator": "auto", "peakLuminanceMode": { "auto": {} }, "exposureEV": 0, "targetSDRWhiteNits": 203 },
          "sharingToneMapping": { "operator": "auto", "peakLuminanceMode": { "auto": {} }, "exposureEV": 0, "targetSDRWhiteNits": 203 },
          "alwaysOnTop": false,
          "displaySyncEnabled": true,
          "monitoringEnabled": true,
          "monitoringVolume": 0.75,
          "monitoringMuted": false,
          "recording": {
            "dynamicRange": "matchCapture",
            "codec": "hevcMain10",
            "container": "mov",
            "quality": { "high": {} },
            "outputDirectoryPath": "/tmp",
            "useFragmentedContainer": false,
            "includeAudio": true
          },
          "restoreElgatoToneMapOnExit": false,
          "verboseLogging": false
        }
        """
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacyJSON.utf8))
        #expect(decoded.requestedDynamicRange == .hdr)
        #expect(decoded.inputSignalOverride == .auto)
        #expect(decoded.autoPollHDMIInfoFrame == true)
        #expect(abs(decoded.monitoringVolume - 0.75) < 0.0001)
    }

    @Test func metalGPUP010SDRBT709PassesThroughWithoutPQCrushing() throws {
        let converter = try #require(GPUToneMapConverter())
        // Build a 10-bit P010 ('x420') neutral mid-gray buffer (code 502 ≈ 0.5 normalized video range)
        let width = 64
        let height = 64
        var pbOpt: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, attrs as CFDictionary, &pbOpt) == kCVReturnSuccess)
        let pb = try #require(pbOpt)
        #expect(CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess)
        let yCode: UInt16 = 502 << 6 // ~50% SDR code
        let cCode: UInt16 = 512 << 6 // neutral chroma
        if let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / 2
            let ptr = yBase.assumingMemoryBound(to: UInt16.self)
            for r in 0..<height {
                for c in 0..<width { ptr[r * stride + c] = yCode }
            }
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1) / 2
            let ptr = uvBase.assumingMemoryBound(to: UInt16.self)
            for r in 0..<(height / 2) {
                for c in 0..<width { ptr[r * stride + c] = cCode }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        // Even with +2.0 EV HDR exposure configured, SDR 1:1 pass-through must stay at ~0.5
        let cfg = ToneMappingConfig(operator: .bt2390, peakLuminanceMode: .manual(1000.0), exposureEV: 2.0, targetSDRWhiteNits: 203.0)
        let sdrColor = ColorDescriptor.fromDirectUSB(
            pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            bitDepth: 10,
            infoFrameState: .absentSDR
        )
        let outPB = try #require(converter.convertToSDRBGRA(pixelBuffer: pb, color: sdrColor, toneMapping: cfg, outputSRGB: true))
        #expect(CVPixelBufferLockBaseAddress(outPB, .readOnly) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(outPB, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(outPB)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(outPB)
        let px = 32 * stride + 32 * 4
        let b = Double(base[px]) / 255.0
        let g = Double(base[px + 1]) / 255.0
        let r = Double(base[px + 2]) / 255.0
        #expect(abs(r - 0.50) < 0.02)
        #expect(abs(g - 0.50) < 0.02)
        #expect(abs(b - 0.50) < 0.02)
    }

    @Test func recordingTimestampPacerAbsorbsUSBJitterIntoPureCFR() {
        var pacer = RecordingTimestampPacer(nominalFPS: 60.0, observedFPS: 59.94)
        #expect(pacer.mediaTimeScale == 60_000)
        #expect(pacer.stepTicks == 1001)

        let truePeriodSec = 1001.0 / 60_000.0
        var ptsValues: [Int64] = []
        var lastSourceNs: Int64 = 0
        for i in 0..<300 {
            let jitterMs = Double(((i * 37) % 17) - 8) // deterministic -8..+8 ms
            var tNs = Int64(((1.0 + Double(i) * truePeriodSec + jitterMs / 1000.0) * 1_000_000_000.0).rounded())
            if i > 0 && tNs <= lastSourceNs {
                tNs = lastSourceNs + 1_000_000
            }
            lastSourceNs = tNs
            let pts = pacer.nextPTS(sourceTime: CMTime(value: tNs, timescale: 1_000_000_000))
            #expect(pts.timescale == 60_000)
            ptsValues.append(pts.value)
        }
        #expect(ptsValues.first == 0)
        for i in 1..<ptsValues.count {
            #expect(ptsValues[i] - ptsValues[i - 1] == 1001)
        }
    }

    @Test func recordingTimestampPacerAutoLocks5994AndHandlesDropsAndSignalLoss() {
        var pacer = RecordingTimestampPacer(nominalFPS: 60.0, observedFPS: nil)
        #expect(pacer.stepTicks == 1000)

        let truePeriodSec = 1001.0 / 60_000.0
        let uvcStep: UInt32 = 1_666_666
        var uvcPTS: UInt32 = 1_000_000_000
        var tSec = 10.0

        // 600 continuous frames at 59.94 Hz -> should auto-lock stepTicks to 1001.
        for i in 0..<600 {
            let src = CMTime(value: Int64((tSec * 1_000_000_000.0).rounded()), timescale: 1_000_000_000)
            let pts = pacer.nextPTS(sourceTime: src, uvcPTS: uvcPTS)
            #expect(pts.timescale == 60_000)
            if i == 0 {
                #expect(pts.value == 0)
            }
            tSec += truePeriodSec
            uvcPTS &+= uvcStep
        }
        #expect(pacer.stepTicks == 1001)

        // Simulate 1 dropped frame (source jumps by 2 * period and UVC PTS jumps by 2 * step).
        let beforeDrop = pacer.nextPTS(sourceTime: CMTime(value: Int64((tSec * 1_000_000_000.0).rounded()), timescale: 1_000_000_000), uvcPTS: uvcPTS)
        tSec += 2.0 * truePeriodSec
        uvcPTS &+= 2 &* uvcStep
        let afterDrop = pacer.nextPTS(sourceTime: CMTime(value: Int64((tSec * 1_000_000_000.0).rounded()), timescale: 1_000_000_000), uvcPTS: uvcPTS)
        #expect(afterDrop.value - beforeDrop.value >= 2002)

        // Simulate a 1.5 s signal-loss pause.
        tSec += 1.5
        uvcPTS &+= uvcStep &* 90
        let afterPause = pacer.nextPTS(sourceTime: CMTime(value: Int64((tSec * 1_000_000_000.0).rounded()), timescale: 1_000_000_000), uvcPTS: uvcPTS)
        let pauseDeltaSec = Double(afterPause.value - afterDrop.value) / Double(pacer.mediaTimeScale)
        #expect(pauseDeltaSec > 1.3 && pauseDeltaSec < 1.7)
    }

    @Test func recordingAudioTimestampPacerSampleCountsAndDropsPreAnchor() {
        var pacer = RecordingAudioTimestampPacer(sampleRate: 48_000)
        let anchor = CMTime(value: 1_000_000_000, timescale: 1_000_000_000) // 1.0 s

        // Strictly before anchor -> dropped.
        let pre = pacer.nextPTS(chunkSourceTime: CMTime(value: 990_000_000, timescale: 1_000_000_000), frameCount: 384, anchorVideoSourceTime: anchor)
        #expect(pre == nil)

        // First accepted chunk at +10 ms (480 samples).
        let p0 = pacer.nextPTS(chunkSourceTime: CMTime(value: 1_010_000_000, timescale: 1_000_000_000), frameCount: 384, anchorVideoSourceTime: anchor)
        #expect(p0?.value == 480)
        #expect(p0?.timescale == 48_000)

        // Second chunk arrives with +20 ms jitter (still within 80 ms deadband) -> contiguous 480 + 384 = 864.
        let p1 = pacer.nextPTS(chunkSourceTime: CMTime(value: 1_038_000_000, timescale: 1_000_000_000), frameCount: 384, anchorVideoSourceTime: anchor)
        #expect(p1?.value == 864)

        // Third chunk arrives after a genuine 200 ms dropout -> jumps forward to match offset.
        let p2 = pacer.nextPTS(chunkSourceTime: CMTime(value: 1_226_000_000, timescale: 1_000_000_000), frameCount: 384, anchorVideoSourceTime: anchor)
        #expect((p2?.value ?? 0) > 10_000)
    }

    @Test func usbFrameRatesNormalizeForExactPickerMatching() {
        let rawInterval: UInt32 = 166666
        let raw = 10_000_000.0 / Double(rawInterval)
        let normalized = abs(raw - raw.rounded()) < 0.05 ? raw.rounded() : (raw * 100.0).rounded() / 100.0
        #expect(normalized == 60.0)

        let fmt = CaptureFormatDescriptor(
            id: "usb-1080",
            backend: .directUSBHDR,
            resolution: CaptureResolution(width: 1920, height: 1080),
            frameRates: [normalized],
            uvcIntervals100ns: [rawInterval],
            pixelFormatFourCC: "x420",
            pixelFormatType: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            bitDepth: 10,
            supportsHDR: true,
            formatIndex: 3,
            frameIndex: 1
        )
        #expect(fmt.frameRates.contains(60.0))
        #expect(fmt.nearestInterval(for: 60.0) == 166666)
    }

    @Test func liveDeviceDiscoveryDecodesUSBAndCoreAudioIfConnected() {
        let discovery = DeviceDiscovery()
        let devices = discovery.discoverDevices(includeSynthetic: false)
        let inputs = CoreAudioDeviceManager.inputDevices()
        let outputs = CoreAudioDeviceManager.outputDevices()
        print("Live video devices: \(devices.map { "\($0.name) [av=\($0.avFormats.count), usbHDR=\($0.usbHDRFormats.count), uac=\($0.usbAudioInfo?.present == true)]" })")
        print("Live audio inputs: \(inputs.map { "\($0.name) (\(Int($0.nominalSampleRate))Hz)" })")
        print("Live audio outputs: \(outputs.map { "\($0.name) (\(Int($0.nominalSampleRate))Hz)" })")

        if let hd60x = devices.first(where: \.isElgatoHD60X) {
            #expect(hd60x.supportsDirectUSBHDR)
            #expect(!hd60x.usbHDRFormats.isEmpty)
            #expect(hd60x.usbAudioInfo?.present == true)
            #expect(hd60x.usbAudioInfo?.isUAC2 == false)
            #expect(hd60x.usbAudioInfo?.sampleRates.contains(48000) == true)
        }
        #expect(!outputs.isEmpty)
    }
}
