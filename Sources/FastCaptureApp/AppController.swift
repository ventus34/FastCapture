import Foundation
import AppKit
import SwiftUI
import CoreMedia
import os
import FastCaptureCore

@MainActor
final class AppController: ObservableObject, @unchecked Sendable {
    // Persisted & active settings
    @Published var settings: AppSettings {
        didSet {
            settings.save()
            applyRendererSettings()
            applyAudioSettings()
            applyWindowLevel()
            FastCaptureLog.isVerboseEnabled = settings.verboseLogging
        }
    }

    // Hardware lists
    @Published private(set) var videoDevices: [CaptureDeviceDescriptor] = []
    @Published private(set) var audioInputs: [AudioDeviceDescriptor] = []
    @Published private(set) var audioOutputs: [AudioDeviceDescriptor] = []

    // UI state (low-frequency only — never video frames!)
    @Published private(set) var lifecycleState: CaptureLifecycleState = .idle
    @Published private(set) var diagnostics: DiagnosticsSnapshot = DiagnosticsSnapshot()
    @Published var lastBannerMessage: String?
    @Published private(set) var isRecording: Bool = false
    @Published private(set) var recordingDurationSeconds: Double = 0
    @Published private(set) var recordingFileSizeBytes: Int64 = 0
    @Published private(set) var recordingStateText: String = "Idle"
    @Published private(set) var lastRecordingURL: URL?
    @Published private(set) var isSharingWindowOpen: Bool = false
    @Published var showDiagnostics: Bool = false
    @Published var showAudioPopover: Bool = false
    @Published var showSignalPopover: Bool = false
    @Published var isHoveringExit: Bool = false
    @Published private(set) var detectedSignalLabel: String = "—"
    @Published private(set) var detectedSignalIsHDR: Bool = false
    @Published var isPresentationMode: Bool = false
    @Published var includeSyntheticDevice: Bool = false {
        didSet { refreshDevices() }
    }
    @Published private(set) var audioPeakLeftDB: Float = -60
    @Published private(set) var audioPeakRightDB: Float = -60
    @Published private(set) var usbHelperAvailable: Bool = false
    @Published private(set) var edrHeadroom: Double = 1.0

    // Core subsystems
    let previewRenderer: MetalVideoRenderer?
    let sharingWindowController: SharingWindowController
    let telemetry = TelemetryCollector()
    let distributor: FrameDistributor

    private let discovery = DeviceDiscovery()
    private let audioDeviceManager = CoreAudioDeviceManager()
    private let audioInputCapture = CoreAudioInputCapture()
    private let audioMonitor = AudioMonitorEngine()
    private let recorder = AVAssetRecorder()

    private struct RealTimeState: Sendable {
        var captureColor: ColorDescriptor = .sdrBT709
        var usesUSBAudio: Bool = false
        var monitoringEnabled: Bool = false
        var inputSignalOverride: InputSignalOverride = .auto
    }
    private let rtState = OSAllocatedUnfairLock(initialState: RealTimeState())

    private var activeBackend: (any CaptureBackend)?
    private var activeNegotiatedResolution: CaptureResolution = CaptureResolution(width: 1920, height: 1080)
    private var activeNegotiatedFPS: Double = 60.0
    private var activeAudioSampleRate: Double = 48_000
    nonisolated(unsafe) private var uiTimer: Timer?
    nonisolated(unsafe) private var workspaceObservers: [NSObjectProtocol] = []
    private var shouldResumeAfterWake = false

    init() {
        self.settings = AppSettings.load()
        self.previewRenderer = MetalVideoRenderer(label: "preview", isSharingOutput: false)
        let sharingRenderer = MetalVideoRenderer(label: "sharing", isSharingOutput: true)
        self.sharingWindowController = SharingWindowController(renderer: sharingRenderer)
        self.distributor = FrameDistributor(telemetry: telemetry)

        self.distributor.previewRenderer = self.previewRenderer
        self.distributor.sharingRenderer = sharingRenderer
        self.usbHelperAvailable = DeviceDiscovery.locateUSBHelper() != nil
        FastCaptureLog.isVerboseEnabled = settings.verboseLogging

        setupCallbacks()
        applyRendererSettings()
        applyAudioSettings()
        refreshDevices()
        startUITimer()
        observeSystemPowerEvents()
    }

    deinit {
        uiTimer?.invalidate()
        for obs in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
    }

    // MARK: - Derived Selections

    var selectedDevice: CaptureDeviceDescriptor? {
        videoDevices.first { $0.id == settings.selectedDeviceID }
    }

    var availableResolutions: [CaptureResolution] {
        guard let dev = selectedDevice else { return [] }
        return dev.availableResolutions(for: settings.requestedDynamicRange)
    }

    var availableFrameRates: [Double] {
        guard let dev = selectedDevice else { return [] }
        return dev.availableFrameRates(for: settings.requestedDynamicRange, resolution: settings.requestedResolution)
    }

    var canStartCapture: Bool {
        guard let dev = selectedDevice else { return false }
        return dev.selectFormat(
            dynamicRange: settings.requestedDynamicRange,
            resolution: settings.requestedResolution,
            frameRate: settings.requestedFrameRate
        ) != nil
    }

    // MARK: - Setup

    private func setupCallbacks() {
        sharingWindowController.onVisibilityChanged = { [weak self] open in
            Task { @MainActor in
                self?.isSharingWindowOpen = open
                self?.distributor.setSharingEnabled(open)
                self?.telemetry.update { $0.sharingActive = open }
            }
        }

        distributor.onSignalStateChanged = { [weak self] hasSignal in
            Task { @MainActor in
                guard let self, self.lifecycleState.isActive else { return }
                let newState: CaptureLifecycleState = hasSignal ? .running : .signalLost
                self.lifecycleState = newState
                self.telemetry.update { $0.lifecycleState = newState }
            }
        }

        distributor.recordingHandler = { [weak self] frame in
            self?.recorder.enqueueVideo(frame)
        }

        audioInputCapture.onAudioBuffer = { [weak self] buffer in
            self?.handleIncomingAudio(buffer, sourceName: "CoreAudio")
        }

        recorder.onStatusChanged = { [weak self] status in
            Task { @MainActor in
                guard let self else { return }
                self.isRecording = status.state.isRecording
                self.recordingDurationSeconds = status.durationSeconds
                self.recordingFileSizeBytes = status.fileSizeBytes
                self.recordingStateText = status.state.displayText
                self.telemetry.update { s in
                    s.recordingStateText = status.state.displayText
                    s.recordingQueueDepth = status.queueDepth
                    s.recordingQueueCapacity = status.queueCapacity
                    s.recordingDroppedFrames = status.droppedFrames
                    s.recordingDurationSeconds = status.durationSeconds
                    s.recordingFileSizeBytes = status.fileSizeBytes
                    s.recordingEncoderStatus = status.encoderStatus
                }
            }
        }

        recorder.onError = { [weak self] message in
            Task { @MainActor in
                self?.lastBannerMessage = message
            }
        }

        discovery.onDevicesChanged = { [weak self] in
            Task { @MainActor in
                self?.refreshDevices()
            }
        }

        audioDeviceManager.onDevicesChanged = { [weak self] in
            Task { @MainActor in
                self?.refreshAudioDevices()
            }
        }
    }

    private func observeSystemPowerEvents() {
        let wsnc = NSWorkspace.shared.notificationCenter
        let sleepObs = wsnc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.shouldResumeAfterWake = self.lifecycleState.isActive
                if self.shouldResumeAfterWake {
                    await self.stopCapture()
                }
            }
        }
        let wakeObs = wsnc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshDevices()
                if self.shouldResumeAfterWake {
                    self.shouldResumeAfterWake = false
                    try? await Task.sleep(for: .milliseconds(800))
                    self.startCapture()
                }
            }
        }
        workspaceObservers = [sleepObs, wakeObs]
    }

    private func startUITimer() {
        uiTimer?.invalidate()
        uiTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshUITelemetry()
            }
        }
    }

    private func refreshUITelemetry() {
        if let pStats = previewRenderer?.stats() {
            telemetry.update { s in
                s.previewRenderedFPS = pStats.renderedFPS
                s.previewDroppedFrames = pStats.droppedFrames
                s.previewInternalLatencyMs = pStats.internalLatencyMs
                s.previewEDRHeadroom = pStats.edrHeadroom
            }
        }
        if isSharingWindowOpen, let sStats = sharingWindowController.renderer?.stats() {
            telemetry.update { s in
                s.sharingRenderedFPS = sStats.renderedFPS
                s.sharingDroppedFrames = sStats.droppedFrames
            }
        }
        let snap = telemetry.snapshot()
        self.diagnostics = snap
        self.audioPeakLeftDB = snap.audioPeakLeftDB
        self.audioPeakRightDB = snap.audioPeakRightDB

        let effectiveTransfer = snap.transferFunction.value
        let isForced = settings.inputSignalOverride != .auto
        if lifecycleState.isActive {
            let base: String
            if effectiveTransfer.contains("PQ") {
                base = "HDR10"
                detectedSignalIsHDR = true
            } else if effectiveTransfer.contains("HLG") {
                base = "HLG"
                detectedSignalIsHDR = true
            } else if effectiveTransfer == "Unknown" {
                base = "—"
                detectedSignalIsHDR = false
            } else {
                base = "SDR"
                detectedSignalIsHDR = false
            }
            detectedSignalLabel = (isForced && base != "—") ? "\(base)*" : base
        } else {
            detectedSignalLabel = "—"
            detectedSignalIsHDR = false
        }
    }

    // MARK: - Device Enumeration

    func refreshDevices() {
        self.usbHelperAvailable = DeviceDiscovery.locateUSBHelper() != nil
        self.videoDevices = discovery.discoverDevices(includeSynthetic: includeSyntheticDevice)
        refreshAudioDevices()

        let result = settings.validated(
            devices: videoDevices,
            audioInputIDs: audioInputs.map(\.id),
            audioOutputIDs: audioOutputs.map(\.id)
        )
        if result.settings != settings {
            settings = result.settings
        }
        if !result.warnings.isEmpty && lifecycleState == .idle {
            lastBannerMessage = result.warnings.first
        }

        // Handle active device disconnect gracefully
        if lifecycleState.isActive, let devID = settings.selectedDeviceID, !videoDevices.contains(where: { $0.id == devID }) {
            Task {
                await stopCapture()
                lastBannerMessage = "Capture device disconnected."
            }
        }
    }

    func refreshAudioDevices() {
        self.audioInputs = CoreAudioDeviceManager.inputDevices()
        self.audioOutputs = CoreAudioDeviceManager.outputDevices()
    }

    // MARK: - Capture Lifecycle

    func toggleCapture() {
        if lifecycleState.isActive {
            Task { await stopCapture() }
        } else {
            startCapture()
        }
    }

    func startCapture() {
        lastBannerMessage = nil
        guard let device = selectedDevice else {
            lifecycleState = .error("No capture device selected.")
            return
        }
        guard let picked = device.selectFormat(
            dynamicRange: settings.requestedDynamicRange,
            resolution: settings.requestedResolution,
            frameRate: settings.requestedFrameRate
        ) else {
            let msg = CaptureError.formatUnavailable(
                "\(device.name) does not support \(settings.requestedDynamicRange.displayName) \(settings.requestedResolution) @ \(Int(settings.requestedFrameRate)) fps"
            ).localizedDescription
            lifecycleState = .error(msg)
            lastBannerMessage = msg
            return
        }

        let config = CaptureConfiguration(
            deviceID: device.id,
            dynamicRange: settings.requestedDynamicRange,
            resolution: settings.requestedResolution,
            frameRate: picked.exactFrameRate,
            backend: picked.format.backend,
            format: picked.format
        )

        telemetry.resetFrameCounters()
        telemetry.update { s in
            s.deviceName = device.name
            s.backend = config.backend
            s.requestedResolution = config.resolution.description
            s.requestedFrameRate = String(format: "%.2f fps", config.frameRate)
            s.infoFrameSummary = "Waiting…"
            s.toneMapHardwareState = config.backend == .directUSBHDR ? "Pending" : "N/A"
        }

        let newLifecycle: CaptureLifecycleState = config.backend == .directUSBHDR ? .authorizing : .starting
        lifecycleState = newLifecycle
        telemetry.update { $0.lifecycleState = newLifecycle }

        let backend: any CaptureBackend
        switch config.backend {
        case .directUSBHDR:
            let usb = DirectUSBHDRBackend()
            usb.autoPollInfoFrame = settings.autoPollHDMIInfoFrame
            backend = usb
        case .avFoundation:
            backend = AVFoundationCaptureBackend()
        case .synthetic:
            backend = SyntheticCaptureBackend(patternNits: 600.0)
        }
        backend.delegate = self
        self.activeBackend = backend
        self.rtState.withLock { $0.usesUSBAudio = (config.backend == .directUSBHDR || config.backend == .synthetic) }
        self.sharingWindowController.updateAspectRatio(config.resolution)

        do {
            try backend.start(configuration: config, device: device, restoreToneMapOnExit: settings.restoreElgatoToneMapOnExit)
            distributor.startWatchdog(timeoutSeconds: 1.5)
            startAudioPipeline(for: device, backend: config.backend)
        } catch {
            activeBackend = nil
            let msg = error.localizedDescription
            let errState: CaptureLifecycleState = .error(msg)
            lifecycleState = errState
            lastBannerMessage = msg
            telemetry.update { $0.lifecycleState = errState }
        }
    }

    func stopCapture() async {
        if isRecording {
            await stopRecording()
        }
        distributor.stopWatchdog()
        activeBackend?.stop()
        activeBackend = nil
        audioInputCapture.stop()
        audioMonitor.stop()
        previewRenderer?.clear()
        sharingWindowController.renderer?.clear()
        lifecycleState = .idle
        telemetry.update { $0.lifecycleState = .idle }
    }

    func restartCaptureIfActive() {
        guard lifecycleState.isActive, !isRecording else { return }
        Task {
            await stopCapture()
            startCapture()
        }
    }

    // MARK: - Audio Pipeline

    private func startAudioPipeline(for device: CaptureDeviceDescriptor, backend: CaptureBackendKind) {
        audioInputCapture.stop()
        audioMonitor.stop()

        let useUSBAudioFromHelper = (backend == .directUSBHDR || backend == .synthetic) && settings.selectedAudioInputID == nil
        let monEnabled = settings.monitoringEnabled
        self.rtState.withLock {
            $0.usesUSBAudio = useUSBAudioFromHelper
            $0.monitoringEnabled = monEnabled
        }

        var selectedInput: AudioDeviceDescriptor?
        if !useUSBAudioFromHelper {
            if let uid = settings.selectedAudioInputID {
                selectedInput = audioInputs.first { $0.id == uid }
            } else {
                selectedInput = CoreAudioDeviceManager.matchingInputDevice(forVideoDeviceName: device.name)
            }
            if let inputDev = selectedInput {
                do {
                    try audioInputCapture.start(deviceID: inputDev.deviceID)
                    self.activeAudioSampleRate = audioInputCapture.activeSampleRate
                    telemetry.update { s in
                        s.audioSourceDescription = inputDev.name
                        s.audioFormatSummary = TaggedValue(
                            "\(Int(audioInputCapture.activeSampleRate)) Hz • Stereo",
                            provenance: .negotiated
                        )
                    }
                } catch {
                    FastCaptureLog.audio.error("Audio input start failed: \(error.localizedDescription)")
                    lastBannerMessage = "Audio input error: \(error.localizedDescription)"
                }
            } else {
                telemetry.update { s in
                    s.audioSourceDescription = "Unavailable"
                    s.audioFormatSummary = TaggedValue("No matching CoreAudio input", provenance: .unavailable)
                }
            }
        } else {
            telemetry.update { s in
                s.audioSourceDescription = backend == .synthetic ? "Synthetic 440 Hz" : "USB Isochronous"
            }
        }

        if settings.monitoringEnabled {
            startMonitorOutput(sampleRate: activeAudioSampleRate)
        }
    }

    private func startMonitorOutput(sampleRate: Double) {
        let outID: AudioDeviceID
        if let uid = settings.selectedAudioOutputID, let dev = audioOutputs.first(where: { $0.id == uid }) {
            outID = dev.deviceID
        } else {
            outID = CoreAudioDeviceManager.defaultDeviceID(isInput: false)
        }
        guard outID != 0 else { return }
        audioMonitor.setVolume(settings.monitoringVolume)
        audioMonitor.setMuted(settings.monitoringMuted)
        do {
            try audioMonitor.start(outputDeviceID: outID, inputSampleRate: sampleRate)
        } catch {
            FastCaptureLog.audio.error("Audio monitor start failed: \(error.localizedDescription)")
        }
    }

    nonisolated private func handleIncomingAudio(_ buffer: CapturedAudioBuffer, sourceName: String) {
        let monEnabled = rtState.withLock { $0.monitoringEnabled }
        if monEnabled && audioMonitor.isRunning {
            audioMonitor.pushAudio(buffer)
        }
        recorder.enqueueAudio(buffer)
        let peaks = buffer.computePeakLevels()
        let metrics = audioMonitor.metrics
        telemetry.recordAudioChunk(
            hostTimeSeconds: ProcessInfo.processInfo.systemUptime,
            peakL: peaks.left,
            peakR: peaks.right,
            ringBufferMs: metrics.fillMs,
            driftPPM: metrics.driftPPM
        )
    }

    // MARK: - Recording Controls

    func toggleRecording() {
        if isRecording {
            Task { await stopRecording() }
        } else {
            startRecording()
        }
    }

    func startRecording() {
        guard lifecycleState.isActive else {
            lastBannerMessage = "Start capture before recording."
            return
        }
        do {
            let color = rtState.withLock { $0.captureColor }
            let url = try recorder.start(
                config: settings.recording,
                resolution: activeNegotiatedResolution,
                frameRate: activeNegotiatedFPS,
                captureColor: color,
                toneMapping: settings.previewToneMapping,
                audioSampleRate: activeAudioSampleRate,
                audioChannels: 2,
                observedFrameRate: telemetry.steadyObservedFrameRate()
            )
            lastRecordingURL = url
            lastBannerMessage = nil
        } catch {
            lastBannerMessage = error.localizedDescription
        }
    }

    func stopRecording() async {
        do {
            if let url = try await recorder.stop() {
                lastRecordingURL = url
            }
        } catch {
            lastBannerMessage = error.localizedDescription
        }
    }

    // MARK: - Settings Propagation

    func applyRendererSettings() {
        let override = settings.inputSignalOverride
        rtState.withLock { $0.inputSignalOverride = override }
        distributor.setInputSignalOverride(override)
        previewRenderer?.configure(
            previewMode: settings.previewMode,
            toneMapping: settings.previewToneMapping,
            displaySyncEnabled: settings.displaySyncEnabled,
            edrHeadroom: edrHeadroom
        )
        sharingWindowController.renderer?.configure(
            previewMode: .toneMappedSDR,
            toneMapping: settings.sharingToneMapping,
            displaySyncEnabled: settings.displaySyncEnabled,
            edrHeadroom: 1.0
        )
        recorder.updateToneMapping(settings.previewToneMapping)
    }

    func updateEDRHeadroom(_ headroom: Double) {
        if abs(edrHeadroom - headroom) > 0.01 {
            self.edrHeadroom = headroom
            previewRenderer?.updateEDRHeadroom(headroom)
        }
    }

    private func applyAudioSettings() {
        let monEnabled = settings.monitoringEnabled
        rtState.withLock { $0.monitoringEnabled = monEnabled }
        audioMonitor.setVolume(settings.monitoringVolume)
        audioMonitor.setMuted(settings.monitoringMuted)
        if lifecycleState.isActive {
            if settings.monitoringEnabled && !audioMonitor.isRunning {
                startMonitorOutput(sampleRate: activeAudioSampleRate)
            } else if !settings.monitoringEnabled && audioMonitor.isRunning {
                audioMonitor.stop()
            }
        }
    }

    func applyWindowLevel() {
        let level: NSWindow.Level = settings.alwaysOnTop ? .floating : .normal
        for window in NSApp.windows where window !== sharingWindowController.window {
            window.level = level
        }
    }

    func toggleSharingWindow() {
        sharingWindowController.toggle()
    }

    func togglePresentationMode() {
        isPresentationMode.toggle()
    }

    func handleTermination() async {
        await stopCapture()
        settings.save()
    }

    // MARK: - Utility

    func copySudoersCommand() {
        guard let helperURL = DeviceDiscovery.locateUSBHelper() else { return }
        let user = NSUserName()
        let line = "\(user) ALL=(root) NOPASSWD: \(helperURL.path)"
        let cmd = "echo '\(line)' | sudo tee /etc/sudoers.d/fastcapture && sudo chmod 0440 /etc/sudoers.d/fastcapture"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        lastBannerMessage = "Copied sudoers setup command to clipboard."
    }
}

// MARK: - CaptureBackendDelegate

extension AppController: CaptureBackendDelegate {
    nonisolated func captureBackend(_ backend: any CaptureBackend, didNegotiate info: NegotiatedCaptureInfo) {
        Task { @MainActor in
            self.activeNegotiatedResolution = info.resolution
            self.activeNegotiatedFPS = info.frameRate > 0 ? info.frameRate : self.settings.requestedFrameRate
            self.sharingWindowController.updateAspectRatio(info.resolution)
            if info.usbAudioActive {
                self.activeAudioSampleRate = Double(max(8000, info.usbAudioSampleRate))
            }
            if let warn = info.warning {
                self.lastBannerMessage = warn
            }
            self.lifecycleState = .running
            self.telemetry.update { s in
                s.lifecycleState = .running
                s.negotiatedResolution = TaggedValue(info.resolution.description, provenance: .negotiated)
                s.negotiatedFrameRate = TaggedValue(String(format: "%.2f fps", info.frameRate), provenance: .negotiated)
                s.pixelFormat = TaggedValue(info.pixelFormatFourCC, provenance: .negotiated)
                s.bitDepth = TaggedValue(info.bitDepth, provenance: .negotiated)
                s.uvcClockFrequencyHz = TaggedValue(info.uvcClockHz, provenance: info.uvcClockHz > 0 ? .negotiated : .unavailable)
                s.toneMapHardwareState = info.toneMapHardwareState
                if info.usbAudioActive {
                    s.audioFormatSummary = TaggedValue(
                        "\(info.usbAudioSampleRate) Hz • \(info.usbAudioChannels)ch • \(info.usbAudioBitDepth)-bit",
                        provenance: .negotiated
                    )
                }
            }
        }
    }

    nonisolated func captureBackend(_ backend: any CaptureBackend, didOutputVideo frame: CapturedVideoFrame) {
        let override = self.rtState.withLock { $0.inputSignalOverride }
        let effective = frame.color.applying(override: override)
        self.rtState.withLock { $0.captureColor = effective }
        self.distributor.distribute(videoFrame: frame)
    }

    nonisolated func captureBackend(_ backend: any CaptureBackend, didOutputAudio buffer: CapturedAudioBuffer) {
        if self.rtState.withLock({ $0.usesUSBAudio }) {
            self.handleIncomingAudio(buffer, sourceName: "USB")
        }
    }

    nonisolated func captureBackend(_ backend: any CaptureBackend, didUpdateInfoFrame infoFrame: HDMIHDRInfoFrame) {
        // Handled cleanly via didUpdateInfoFrameState for all states (valid/absent/unavailable).
    }

    nonisolated func captureBackend(_ backend: any CaptureBackend, didUpdateInfoFrameState state: DirectUSBInfoFrameState) {
        let summary: String
        switch state {
        case .valid(let infoFrame):
            if infoFrame.valid {
                if infoFrame.eotf == .bt709 {
                    summary = "EOTF: SDR (BT.709)"
                } else {
                    var parts = ["EOTF: \(infoFrame.eotf.rawValue)"]
                    if infoFrame.hasMasteringMetadata {
                        parts.append("Max: \(infoFrame.maxDisplayLuminanceNits) nit")
                    }
                    if infoFrame.hasCLL {
                        parts.append("CLL: \(infoFrame.maxCLLNits)/\(infoFrame.maxFALLNits)")
                    }
                    summary = parts.joined(separator: " • ")
                }
            } else {
                summary = "Invalid / Malformed"
            }
        case .absentSDR:
            summary = "No HDR InfoFrame (SDR)"
        case .unavailable:
            summary = "Unavailable"
        }
        telemetry.update { $0.infoFrameSummary = summary }
    }

    nonisolated func captureBackend(_ backend: any CaptureBackend, didUpdateErrorCounts errorPackets: UInt64, rejectedFrames: UInt64) {
        telemetry.update { s in
            s.uvcErrorPackets = errorPackets
            s.captureDroppedOrRejectedFrames = rejectedFrames
        }
    }

    nonisolated func captureBackend(_ backend: any CaptureBackend, didFailWithError error: Error) {
        Task { @MainActor in
            let msg = error.localizedDescription
            self.lastBannerMessage = msg
            self.lifecycleState = .error(msg)
            self.telemetry.update { $0.lifecycleState = .error(msg) }
            if self.isRecording {
                await self.stopRecording()
            }
            self.activeBackend?.stop()
            self.activeBackend = nil
            self.distributor.stopWatchdog()
        }
    }
}
