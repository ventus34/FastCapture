import Foundation
import CoreVideo
import CoreMedia
import CUVCFrame

/// Manages the privileged `FastCaptureUSBHelper` subprocess, POSIX shared memory ring buffers,
/// and Unix domain socket event loop for Direct USB P010 HDR capture.
public final class DirectUSBHDRBackend: CaptureBackend, @unchecked Sendable {
    public let kind: CaptureBackendKind = .directUSBHDR
    public weak var delegate: CaptureBackendDelegate?

    private let ioQueue = DispatchQueue(label: "com.fastcapture.directusb.ipc", qos: .userInteractive)
    private var readSource: DispatchSourceRead?
    private var listenFD: Int32 = -1
    private var clientFD: Int32 = -1
    private var socketPath: String = ""
    private var shmName: String = ""
    private var shmPointer: UnsafeMutableRawPointer?
    private var shmSize: Int = 0
    private var headerPointer: UnsafeMutablePointer<FCSharedMemoryHeader>?
    private var pixelBufferPool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0

    private var helperProcess: Process?
    private var activeDevice: CaptureDeviceDescriptor?
    private var requestedConfig: CaptureConfiguration?
    private var infoFrameState: DirectUSBInfoFrameState = .unavailable
    private var isRunning = false
    private var audioReadIndex: UInt64 = 0
    private var pendingEventBytes = Data()
    public var autoPollInfoFrame: Bool = true

    public init() {}

    deinit {
        stop()
    }

    public func start(configuration: CaptureConfiguration, device: CaptureDeviceDescriptor, restoreToneMapOnExit: Bool) throws {
        stop()

        guard let helperURL = DeviceDiscovery.locateUSBHelper() else {
            throw CaptureError.helperNotFound
        }
        guard let regID = device.usbRegistryID else {
            throw CaptureError.sessionFailed("USB registryID unavailable for \(device.name).")
        }
        guard let interval = configuration.format.nearestInterval(for: configuration.frameRate) else {
            throw CaptureError.formatUnavailable("No discrete UVC interval found for \(Int(configuration.frameRate)) fps.")
        }

        let width = configuration.resolution.width
        let height = configuration.resolution.height
        let frameBytes = UInt32(width * height * 3) // P010
        let slotStride = UInt32(fc_align_up_4096(UInt64(frameBytes)))
        let totalSize = Int(fc_shm_total_size(FC_SHM_VIDEO_SLOTS, slotStride))

        // Short POSIX shm name (<= 30 chars on macOS)
        let nonce = String(format: "%04x", arc4random_uniform(0xFFFF))
        let pid = getpid()
        let shm = "/fc_\(pid)_\(nonce)"
        let sock = "/tmp/fc-\(pid)-\(nonce).sock"

        let shmFD = fc_shm_open_create(shm, O_CREAT | O_EXCL | O_RDWR, 0o600)
        guard shmFD >= 0 else {
            throw CaptureError.sessionFailed("shm_open failed (errno=\(errno)).")
        }
        if ftruncate(shmFD, off_t(totalSize)) != 0 {
            let e = errno
            close(shmFD)
            shm_unlink(shm)
            throw CaptureError.sessionFailed("ftruncate failed (errno=\(e)).")
        }
        guard let mapped = mmap(nil, totalSize, PROT_READ | PROT_WRITE, MAP_SHARED, shmFD, 0),
              mapped != MAP_FAILED else {
            let e = errno
            close(shmFD)
            shm_unlink(shm)
            throw CaptureError.sessionFailed("mmap failed (errno=\(e)).")
        }
        close(shmFD)

        // Initialize shared memory header
        memset(mapped, 0, MemoryLayout<FCSharedMemoryHeader>.stride)
        let hdr = mapped.assumingMemoryBound(to: FCSharedMemoryHeader.self)
        hdr.pointee.magic = FC_IPC_MAGIC
        hdr.pointee.version = FC_IPC_VERSION
        hdr.pointee.width = UInt32(width)
        hdr.pointee.height = UInt32(height)
        hdr.pointee.pixel_format_fourcc = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        hdr.pointee.frame_bytes = frameBytes
        hdr.pointee.slot_count = FC_SHM_VIDEO_SLOTS
        hdr.pointee.slot_stride = slotStride
        hdr.pointee.video_offset = fc_shm_video_offset()
        hdr.pointee.audio_offset = fc_shm_audio_offset(FC_SHM_VIDEO_SLOTS, slotStride)
        hdr.pointee.audio_capacity_frames = FC_SHM_AUDIO_FRAMES
        hdr.pointee.audio_channels = FC_SHM_AUDIO_CHANNELS

        // Create Unix domain listening socket
        let lfd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard lfd >= 0 else {
            munmap(mapped, totalSize)
            shm_unlink(shm)
            throw CaptureError.sessionFailed("Unix socket creation failed.")
        }
        unlink(sock)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let sunPathMax = MemoryLayout.size(ofValue: addr.sun_path) - 1
        withUnsafeMutablePointer(to: &addr.sun_path) { pathPtr in
            let raw = UnsafeMutableRawPointer(pathPtr).assumingMemoryBound(to: CChar.self)
            strncpy(raw, sock, sunPathMax)
        }
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(lfd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0, listen(lfd, 1) == 0 else {
            let e = errno
            close(lfd)
            unlink(sock)
            munmap(mapped, totalSize)
            shm_unlink(shm)
            throw CaptureError.sessionFailed("Unix socket bind/listen failed (errno=\(e)).")
        }

        self.shmName = shm
        self.socketPath = sock
        self.shmPointer = mapped
        self.shmSize = totalSize
        self.headerPointer = hdr
        self.listenFD = lfd
        self.activeDevice = device
        self.requestedConfig = configuration
        self.infoFrameState = .unavailable
        self.audioReadIndex = 0
        self.pendingEventBytes.removeAll(keepingCapacity: true)
        self.isRunning = true

        // Build helper arguments
        var helperArgs = [
            "--stream",
            "--registry-id", String(format: "0x%llx", regID),
            "--socket", sock,
            "--shm", shm,
            "--format-index", "\(configuration.format.formatIndex)",
            "--frame-index", "\(configuration.format.frameIndex)",
            "--interval", "\(interval)",
            "--tonemap", device.isElgatoHD60X ? "off" : "leave"
        ]
        if let vid = device.usbVendorID {
            helperArgs += ["--vendor-id", String(format: "0x%04x", vid)]
        }
        if let pid = device.usbProductID {
            helperArgs += ["--product-id", String(format: "0x%04x", pid)]
        }
        if restoreToneMapOnExit {
            helperArgs.append("--restore-tonemap-on-exit")
        }
        if !autoPollInfoFrame {
            helperArgs.append("--no-infoframe-poll")
        }

        do {
            try launchHelper(url: helperURL, arguments: helperArgs)
        } catch {
            stop()
            throw error
        }

        // Accept helper connection on background queue with timeout
        ioQueue.async { [weak self] in
            self?.acceptAndPumpEvents()
        }
    }

    public func stop() {
        guard isRunning || listenFD >= 0 || shmPointer != nil else { return }
        isRunning = false

        if let hdr = headerPointer {
            hdr.pointee.stop_requested = 1
        }
        if clientFD >= 0 {
            var stopCmd = FCIPCControlMessage(type: FC_IPC_CMD_STOP.rawValue, value: 0, reserved: 0)
            _ = withUnsafeBytes(of: &stopCmd) { ptr in
                send(clientFD, ptr.baseAddress, ptr.count, MSG_DONTWAIT)
            }
        }
        if let src = readSource {
            src.cancel()
            readSource = nil
        }
        if clientFD >= 0 {
            close(clientFD)
            clientFD = -1
        }
        if listenFD >= 0 {
            close(listenFD)
            listenFD = -1
        }
        if let proc = helperProcess, proc.isRunning {
            proc.terminate()
            helperProcess = nil
        }
        if !socketPath.isEmpty {
            unlink(socketPath)
            socketPath = ""
        }
        if let ptr = shmPointer, shmSize > 0 {
            munmap(ptr, shmSize)
            shmPointer = nil
            shmSize = 0
            headerPointer = nil
        }
        if !shmName.isEmpty {
            shm_unlink(shmName)
            shmName = ""
        }
        pixelBufferPool = nil
    }

    public func sendSetToneMapping(enabled: Bool) {
        guard clientFD >= 0 else { return }
        var cmd = FCIPCControlMessage(type: FC_IPC_CMD_SET_TONEMAP.rawValue, value: enabled ? 1 : 0, reserved: 0)
        _ = withUnsafeBytes(of: &cmd) { ptr in
            send(clientFD, ptr.baseAddress, ptr.count, MSG_DONTWAIT)
        }
    }

    public func pollInfoFrame() {
        guard clientFD >= 0 else { return }
        var cmd = FCIPCControlMessage(type: FC_IPC_CMD_POLL_INFOFRAME.rawValue, value: 0, reserved: 0)
        _ = withUnsafeBytes(of: &cmd) { ptr in
            send(clientFD, ptr.baseAddress, ptr.count, MSG_DONTWAIT)
        }
    }

    // MARK: - Helper Launch

    private func launchHelper(url: URL, arguments: [String]) throws {
        // 1. Try running directly if already root
        if geteuid() == 0 {
            let proc = Process()
            proc.executableURL = url
            proc.arguments = arguments
            proc.standardError = FileHandle.standardError
            try proc.run()
            self.helperProcess = proc
            return
        }

        // 2. Try passwordless sudo -n scoped to this exact helper binary
        let sudoCheck = Process()
        sudoCheck.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        sudoCheck.arguments = ["-n", url.path, "--check-root"]
        sudoCheck.standardOutput = FileHandle.nullDevice
        sudoCheck.standardError = FileHandle.nullDevice
        if (try? sudoCheck.run()) != nil {
            sudoCheck.waitUntilExit()
            if sudoCheck.terminationStatus == 0 {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
                proc.arguments = ["-n", url.path] + arguments
                try proc.run()
                self.helperProcess = proc
                return
            }
        }

        // 3. Fall back to native macOS administrator authorization dialog (spawns helper in background)
        let escapedBinary = shellQuote(url.path)
        let escapedArgs = arguments.map(shellQuote).joined(separator: " ")
        let logFile = "/tmp/fastcapture-usb-helper.log"
        let shellCmd = "\(escapedBinary) \(escapedArgs) >\(logFile) 2>&1 </dev/null &"
        let asEscaped = shellCmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let scriptSource = "do shell script \"\(asEscaped)\" with administrator privileges"

        guard let script = NSAppleScript(source: scriptSource) else {
            throw CaptureError.helperLaunchFailed("Unable to construct authorization request.")
        }
        var errInfo: NSDictionary?
        _ = script.executeAndReturnError(&errInfo)
        if let errInfo {
            let num = (errInfo[NSAppleScript.errorNumber] as? Int) ?? 0
            if num == -128 {
                throw CaptureError.authorizationCancelled
            }
            let msg = (errInfo[NSAppleScript.errorMessage] as? String) ?? "Authorization failed (\(num))"
            throw CaptureError.helperLaunchFailed(msg)
        }
    }

    private func shellQuote(_ str: String) -> String {
        "'" + str.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Event Pumping

    private func acceptAndPumpEvents() {
        guard isRunning, listenFD >= 0 else { return }

        // Wait up to 8s for helper to connect
        var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
        let ready = poll(&pfd, 1, 8000)
        guard isRunning else { return }
        if ready <= 0 {
            let msg = "Direct USB helper did not connect within 8 seconds."
            delegate?.captureBackend(self, didFailWithError: CaptureError.helperLaunchFailed(msg))
            return
        }

        let cfd = accept(listenFD, nil, nil)
        guard cfd >= 0 else {
            delegate?.captureBackend(self, didFailWithError: CaptureError.helperLaunchFailed("accept() failed (errno=\(errno))"))
            return
        }
        self.clientFD = cfd

        let flags = fcntl(cfd, F_GETFL, 0)
        _ = fcntl(cfd, F_SETFL, flags | O_NONBLOCK)

        let src = DispatchSource.makeReadSource(fileDescriptor: cfd, queue: ioQueue)
        src.setEventHandler { [weak self] in
            self?.drainSocketEvents()
        }
        src.resume()
        self.readSource = src
    }

    private func drainSocketEvents() {
        guard isRunning, clientFD >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 4096)
        while isRunning {
            let n = recv(clientFD, &buf, buf.count, 0)
            if n > 0 {
                pendingEventBytes.append(contentsOf: buf[0..<n])
                let stride = MemoryLayout<FCIPCEventMessage>.stride
                while pendingEventBytes.count >= stride {
                    let evt: FCIPCEventMessage = pendingEventBytes.withUnsafeBytes { raw in
                        raw.load(as: FCIPCEventMessage.self)
                    }
                    pendingEventBytes.removeFirst(stride)
                    handleEvent(evt)
                }
            } else if n == 0 {
                if isRunning {
                    let statusMsg = readStatusMessage()
                    delegate?.captureBackend(self, didFailWithError: CaptureError.sessionFailed(statusMsg.isEmpty ? "Direct USB helper exited unexpectedly." : statusMsg))
                }
                return
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                }
                return
            }
        }
    }

    private func readStatusMessage() -> String {
        guard let hdr = headerPointer else { return "" }
        return withUnsafePointer(to: &hdr.pointee.status_message) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: 256) {
                String(cString: $0)
            }
        }
    }

    private func handleEvent(_ evt: FCIPCEventMessage) {
        guard let hdr = headerPointer, let base = shmPointer else { return }

        switch evt.type {
        case FC_IPC_EVT_READY.rawValue:
            let negW = Int(hdr.pointee.width)
            let negH = Int(hdr.pointee.height)
            let negFPS = hdr.pointee.negotiated_interval > 0 ? 10_000_000.0 / Double(hdr.pointee.negotiated_interval) : 0
            let tmState: String
            if hdr.pointee.tonemap_command_sent != 0 {
                tmState = hdr.pointee.tonemap_enabled_state == 0 ? "OFF (Verified)" : "ON (Verified)"
            } else {
                tmState = "Unchanged"
            }
            let info = NegotiatedCaptureInfo(
                resolution: CaptureResolution(width: negW, height: negH),
                frameRate: negFPS,
                pixelFormatFourCC: fourCCString(hdr.pointee.pixel_format_fourcc),
                bitDepth: 10,
                backend: .directUSBHDR,
                uvcClockHz: hdr.pointee.uvc_clock_hz,
                toneMapHardwareState: tmState,
                usbAudioActive: hdr.pointee.audio_active != 0,
                usbAudioSampleRate: Int(hdr.pointee.audio_sample_rate),
                usbAudioChannels: Int(hdr.pointee.audio_channels),
                usbAudioBitDepth: Int(hdr.pointee.audio_bits_per_sample)
            )
            delegate?.captureBackend(self, didNegotiate: info)

        case FC_IPC_EVT_INFOFRAME_UPDATE.rawValue:
            let state: DirectUSBInfoFrameState
            switch evt.slot_or_status {
            case 1:
                let raw32 = withUnsafeBytes(of: &hdr.pointee.infoframe_bytes) { Array($0) }
                let info = HDMIHDRInfoFrame(rawPacket32: raw32)
                state = .valid(info)
                self.infoFrameState = state
                delegate?.captureBackend(self, didUpdateInfoFrame: info)
            case 2:
                state = .absentSDR
                self.infoFrameState = state
            default:
                state = .unavailable
                self.infoFrameState = state
            }
            delegate?.captureBackend(self, didUpdateInfoFrameState: state)

        case FC_IPC_EVT_VIDEO_FRAME.rawValue:
            let slot = Int(evt.slot_or_status)
            let width = Int(hdr.pointee.width)
            let height = Int(hdr.pointee.height)
            let slotCount = Int(hdr.pointee.slot_count)
            guard slot >= 0, slot < slotCount, width > 0, height > 0 else { return }

            let srcPtr = base.advanced(by: Int(hdr.pointee.video_offset) + slot * Int(hdr.pointee.slot_stride))
            guard let pb = copyP010IntoPoolBuffer(src: srcPtr, width: width, height: height) else { return }

            let color = ColorDescriptor.fromDirectUSB(
                pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                bitDepth: 10,
                infoFrameState: infoFrameState
            )
            color.attach(to: pb)

            let slotMeta: FCVideoSlotMeta = withUnsafePointer(to: &hdr.pointee.video_slots) { ptr in
                ptr.withMemoryRebound(to: FCVideoSlotMeta.self, capacity: Int(FC_SHM_VIDEO_SLOTS)) {
                    $0[slot]
                }
            }

            let frame = CapturedVideoFrame(
                pixelBuffer: pb,
                presentationTime: evt.host_time_ns > 0
                    ? CMTime(value: Int64(evt.host_time_ns), timescale: 1_000_000_000)
                    : hostCMTimeNow(),
                hostTimeNanoseconds: evt.host_time_ns,
                sequenceNumber: evt.sequence,
                color: color,
                uvcPTS: (slotMeta.flags & 1) != 0 ? slotMeta.pts : nil,
                uvcFID: slotMeta.fid
            )
            delegate?.captureBackend(self, didOutputVideo: frame)
            delegate?.captureBackend(
                self,
                didUpdateErrorCounts: hdr.pointee.error_packets,
                rejectedFrames: hdr.pointee.rejected_frames
            )

        case FC_IPC_EVT_AUDIO_CHUNK.rawValue:
            drainSharedAudioRing(hdr: hdr, base: base, hostTimeNs: evt.host_time_ns)

        case FC_IPC_EVT_ERROR.rawValue:
            let msg = readStatusMessage()
            delegate?.captureBackend(self, didFailWithError: CaptureError.sessionFailed(msg.isEmpty ? "USB helper error 0x\(String(evt.slot_or_status, radix: 16))" : msg))

        case FC_IPC_EVT_STOPPED.rawValue:
            break

        default:
            break
        }
    }

    private func drainSharedAudioRing(hdr: UnsafeMutablePointer<FCSharedMemoryHeader>, base: UnsafeMutableRawPointer, hostTimeNs: UInt64) {
        let cap = Int(hdr.pointee.audio_capacity_frames)
        let channels = Int(hdr.pointee.audio_channels)
        guard cap > 0, channels > 0 else { return }

        let writeIdx = hdr.pointee.audio_write_frame_index
        guard writeIdx > audioReadIndex else { return }

        var available = Int(writeIdx - audioReadIndex)
        if available > cap {
            audioReadIndex = writeIdx - UInt64(cap)
            available = cap
        }

        let audioBase = base.advanced(by: Int(hdr.pointee.audio_offset)).assumingMemoryBound(to: Float.self)
        var outSamples = [Float](repeating: 0, count: available * channels)
        outSamples.withUnsafeMutableBufferPointer { dst in
            for i in 0..<available {
                let ringIdx = Int((audioReadIndex + UInt64(i)) % UInt64(cap))
                for ch in 0..<channels {
                    dst[i * channels + ch] = audioBase[ringIdx * channels + ch]
                }
            }
        }
        audioReadIndex = writeIdx
        hdr.pointee.audio_read_frame_index = audioReadIndex

        let sampleRate = Double(max(1, hdr.pointee.audio_sample_rate))
        let chunkDurationNs = UInt64((Double(available) / sampleRate * 1_000_000_000.0).rounded())
        let chunkStartNs = hostTimeNs > chunkDurationNs ? (hostTimeNs - chunkDurationNs) : hostTimeNs
        let buffer = CapturedAudioBuffer(
            samples: outSamples,
            frameCount: available,
            sampleRate: sampleRate,
            channels: channels,
            presentationTime: CMTime(value: Int64(chunkStartNs), timescale: 1_000_000_000),
            hostTimeNanoseconds: chunkStartNs
        )
        delegate?.captureBackend(self, didOutputAudio: buffer)
    }

    private func ensurePool(width: Int, height: Int) -> CVPixelBufferPool? {
        if let pool = pixelBufferPool, poolWidth == width, poolHeight == height {
            return pool
        }
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool) == kCVReturnSuccess,
              let created = pool else {
            return nil
        }
        self.pixelBufferPool = created
        self.poolWidth = width
        self.poolHeight = height
        return created
    }

    private func copyP010IntoPoolBuffer(src: UnsafeMutableRawPointer, width: Int, height: Int) -> CVPixelBuffer? {
        guard let pool = ensurePool(width: width, height: height) else { return nil }
        var dstOpt: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dstOpt) == kCVReturnSuccess,
              let dst = dstOpt else {
            return nil
        }
        guard CVPixelBufferLockBaseAddress(dst, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }

        let ySrcRowBytes = width * 2
        let uvHeight = height / 2
        let uvSrcRowBytes = width * 2 // interleaved 16-bit CbCr = (width/2)*4 = width*2

        if let yDst = CVPixelBufferGetBaseAddressOfPlane(dst, 0) {
            let yDstStride = CVPixelBufferGetBytesPerRowOfPlane(dst, 0)
            if yDstStride == ySrcRowBytes {
                memcpy(yDst, src, ySrcRowBytes * height)
            } else {
                for row in 0..<height {
                    memcpy(yDst.advanced(by: row * yDstStride), src.advanced(by: row * ySrcRowBytes), ySrcRowBytes)
                }
            }
        }

        let uvSrc = src.advanced(by: ySrcRowBytes * height)
        if let uvDst = CVPixelBufferGetBaseAddressOfPlane(dst, 1) {
            let uvDstStride = CVPixelBufferGetBytesPerRowOfPlane(dst, 1)
            if uvDstStride == uvSrcRowBytes {
                memcpy(uvDst, uvSrc, uvSrcRowBytes * uvHeight)
            } else {
                for row in 0..<uvHeight {
                    memcpy(uvDst.advanced(by: row * uvDstStride), uvSrc.advanced(by: row * uvSrcRowBytes), uvSrcRowBytes)
                }
            }
        }
        return dst
    }
}
