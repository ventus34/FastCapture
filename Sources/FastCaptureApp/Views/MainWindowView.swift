import SwiftUI
import AppKit
import FastCaptureCore

struct MainWindowView: View {
    @ObservedObject var controller: AppController

    var body: some View {
        HStack(spacing: 0) {
            ZStack {
                Color.black.ignoresSafeArea()

                MetalVideoView(renderer: controller.previewRenderer) { headroom in
                    controller.updateEDRHeadroom(headroom)
                }
                .ignoresSafeArea(edges: controller.isPresentationMode ? .all : [])

                if !controller.lifecycleState.isActive || controller.lifecycleState == .signalLost || controller.lifecycleState == .authorizing {
                    statusOverlay
                }

                if let banner = controller.lastBannerMessage, !controller.isPresentationMode {
                    VStack {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.yellow)
                            Text(banner)
                                .font(.caption)
                                .lineLimit(2)
                            Button {
                                controller.lastBannerMessage = nil
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.top, 12)
                        Spacer()
                    }
                }

                if controller.isPresentationMode {
                    VStack {
                        HStack {
                            Spacer()
                            Button("Exit Presentation (⇧⌘F)") {
                                controller.togglePresentationMode()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(12)
                            .opacity(controller.isHoveringExit ? 1.0 : 0.0)
                            .animation(.easeInOut(duration: 0.15), value: controller.isHoveringExit)
                            .contentShape(Rectangle())
                            .onHover { hovering in
                                controller.isHoveringExit = hovering
                            }
                        }
                        Spacer()
                    }
                }
            }
            .frame(minWidth: 640, minHeight: 360)

            if controller.showDiagnostics && !controller.isPresentationMode {
                Divider()
                DiagnosticsView(snapshot: controller.diagnostics)
                    .frame(width: 280)
                    .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .toolbar {
            if !controller.isPresentationMode {
                toolbarContent
            }
        }
        .navigationTitle(windowTitle)
    }

    private var windowTitle: String {
        if let dev = controller.selectedDevice, controller.lifecycleState == .running {
            return "FastCapture — \(dev.name)"
        }
        return "FastCapture"
    }

    private var statusOverlay: some View {
        VStack(spacing: 14) {
            switch controller.lifecycleState {
            case .idle:
                Image(systemName: "video.slash")
                    .font(.system(size: 36))
                    .foregroundStyle(.secondary)
                Text(controller.videoDevices.isEmpty ? "No Capture Devices Found" : "Ready to Capture")
                    .font(.headline)
                if let dev = controller.selectedDevice {
                    Text("\(dev.name) • \(controller.settings.requestedDynamicRange.displayName) \(controller.settings.requestedResolution.description) @ \(Int(controller.settings.requestedFrameRate)) fps")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("Start Capture") {
                        controller.startCapture()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!controller.canStartCapture)
                }
            case .authorizing, .starting, .reconnecting:
                ProgressView()
                    .controlSize(.large)
                Text(controller.lifecycleState.statusText)
                    .font(.headline)
            case .signalLost:
                Image(systemName: "bolt.slash")
                    .font(.system(size: 32))
                    .foregroundStyle(.orange)
                Text("No HDMI Signal")
                    .font(.headline)
                Text("Waiting for frames to resume…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            case .error(let msg):
                Image(systemName: "exclamationmark.octagon")
                    .font(.system(size: 32))
                    .foregroundStyle(.red)
                Text("Capture Error")
                    .font(.headline)
                Text(msg)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                Button("Retry") {
                    controller.startCapture()
                }
                .buttonStyle(.borderedProminent)
            default:
                EmptyView()
            }
        }
        .padding(28)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            // Capture toggle
            Button {
                controller.toggleCapture()
            } label: {
                Label(
                    controller.lifecycleState.isActive ? "Stop" : "Start",
                    systemImage: controller.lifecycleState.isActive ? "stop.fill" : "play.fill"
                )
            }
            .help(controller.lifecycleState.isActive ? "Stop Capture (⌘K)" : "Start Capture (⌘K)")

            // Device picker
            Picker("Device", selection: $controller.settings.selectedDeviceID) {
                ForEach(controller.videoDevices) { dev in
                    Text(dev.name).tag(Optional(dev.id))
                }
            }
            .frame(maxWidth: 190)
            .disabled(controller.isRecording)
            .onChange(of: controller.settings.selectedDeviceID) { _, _ in
                controller.restartCaptureIfActive()
            }

            // Capture DR
            Picker("Range", selection: $controller.settings.requestedDynamicRange) {
                ForEach(DynamicRangeMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 96)
            .disabled(controller.isRecording)
            .help("Capture Dynamic Range (SDR uses AVFoundation; HDR uses Direct USB P010)")
            .onChange(of: controller.settings.requestedDynamicRange) { _, _ in
                controller.restartCaptureIfActive()
            }

            // Resolution picker
            Picker("Resolution", selection: $controller.settings.requestedResolution) {
                ForEach(controller.availableResolutions, id: \.self) { res in
                    Text(res.description).tag(res)
                }
            }
            .frame(width: 105)
            .disabled(controller.isRecording || controller.availableResolutions.isEmpty)
            .onChange(of: controller.settings.requestedResolution) { _, _ in
                controller.restartCaptureIfActive()
            }

            // Frame rate picker
            Picker("FPS", selection: $controller.settings.requestedFrameRate) {
                ForEach(controller.availableFrameRates, id: \.self) { fps in
                    Text(String(format: "%.0f fps", fps)).tag(fps)
                }
            }
            .frame(width: 78)
            .disabled(controller.isRecording || controller.availableFrameRates.isEmpty)
            .onChange(of: controller.settings.requestedFrameRate) { _, _ in
                controller.restartCaptureIfActive()
            }
        }

        ToolbarItemGroup(placement: .primaryAction) {
            // Live signal indicator & instant manual override popover
            if controller.lifecycleState.isActive {
                Button {
                    controller.showSignalPopover.toggle()
                } label: {
                    Text(controller.detectedSignalLabel)
                        .font(.system(.caption2, design: .rounded).weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .foregroundStyle(controller.detectedSignalIsHDR ? Color.orange : Color.secondary)
                        .background(
                            (controller.detectedSignalIsHDR ? Color.orange : Color.secondary).opacity(0.16),
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .help("Incoming signal & color interpretation override")
                .popover(isPresented: $controller.showSignalPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Signal Interpretation")
                            .font(.headline)
                        Text("InfoFrame: \(controller.diagnostics.infoFrameSummary)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker("Input Signal", selection: $controller.settings.inputSignalOverride) {
                            ForEach(InputSignalOverride.allCases) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .pickerStyle(.radioGroup)
                        Text("Use Auto for consoles that switch HDR off in menus (Xbox). Use Force SDR if a console wraps SDR menus in HDR or reports stale metadata.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(width: 270)
                }
            }

            // Preview mode
            Picker("Preview", selection: $controller.settings.previewMode) {
                ForEach(PreviewDynamicRangeMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .frame(width: 132)
            .help("Preview Dynamic Range")

            // Audio monitor quick controls + volume popover
            Button {
                controller.showAudioPopover.toggle()
            } label: {
                Label(
                    "Audio",
                    systemImage: controller.settings.monitoringEnabled
                        ? (controller.settings.monitoringMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        : "speaker.slash"
                )
            }
            .help("Audio Monitoring & Volume")
            .popover(isPresented: $controller.showAudioPopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Monitor Audio Locally", isOn: $controller.settings.monitoringEnabled)
                    Toggle("Mute Local Playback", isOn: $controller.settings.monitoringMuted)
                        .disabled(!controller.settings.monitoringEnabled)
                    HStack(spacing: 8) {
                        Image(systemName: "speaker.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Slider(value: $controller.settings.monitoringVolume, in: 0.0...1.0)
                            .frame(width: 140)
                        Text("\(Int(controller.settings.monitoringVolume * 100))%")
                            .font(.monospacedDigit(.caption)())
                            .frame(width: 36, alignment: .trailing)
                    }
                    Text("Muting local playback does not mute recordings.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(width: 260)
            }

            AudioLevelMeterView(leftDB: controller.audioPeakLeftDB, rightDB: controller.audioPeakRightDB)
                .frame(width: 34, height: 14)

            // Record button + live timer
            Button {
                controller.toggleRecording()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: controller.isRecording ? "record.circle.fill" : "record.circle")
                        .foregroundStyle(controller.isRecording ? .red : .primary)
                    if controller.isRecording {
                        Text(formatDuration(controller.recordingDurationSeconds))
                            .font(.system(.caption, design: .monospaced))
                    } else {
                        Text("Record")
                    }
                }
            }
            .disabled(!controller.lifecycleState.isActive && !controller.isRecording)
            .help("Start/Stop Recording (⌘R)")

            // Sharing window toggle
            Button {
                controller.toggleSharingWindow()
            } label: {
                Label("Share", systemImage: controller.isSharingWindowOpen ? "rectangle.on.rectangle.fill" : "rectangle.on.rectangle")
            }
            .help("Toggle SDR Sharing Window (⇧⌘S)")

            // Full-screen toggle
            Button {
                NSApp.keyWindow?.toggleFullScreen(nil)
            } label: {
                Label("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            .help("Toggle Full Screen")

            // Diagnostics inspector toggle
            Button {
                controller.showDiagnostics.toggle()
            } label: {
                Label("Diagnostics", systemImage: "waveform.path.ecg.rectangle")
            }
            .help("Toggle Diagnostics (⇧⌘D)")
        }
    }

    private func formatDuration(_ seconds: Double) -> String {
        let total = Int(max(0, seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

struct AudioLevelMeterView: View {
    let leftDB: Float
    let rightDB: Float

    var body: some View {
        VStack(spacing: 2) {
            meterBar(db: leftDB)
            meterBar(db: rightDB)
        }
    }

    private func meterBar(db: Float) -> some View {
        let norm = CGFloat(max(0, min(1, (db + 60.0) / 60.0)))
        let color: Color = db > -3 ? .red : (db > -12 ? .yellow : .green)
        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.25))
                Capsule().fill(color).frame(width: geo.size.width * norm)
            }
        }
    }
}
