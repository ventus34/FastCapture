import SwiftUI
import AppKit
import FastCaptureCore

struct SettingsView: View {
    @ObservedObject var controller: AppController

    var body: some View {
        TabView {
            captureTab
                .tabItem { Label("Capture", systemImage: "video") }
            hdrTab
                .tabItem { Label("HDR & Tone Mapping", systemImage: "sun.max") }
            audioTab
                .tabItem { Label("Audio", systemImage: "speaker.wave.2") }
            recordingTab
                .tabItem { Label("Recording", systemImage: "record.circle") }
        }
        .padding(20)
        .frame(width: 520, height: 420)
    }

    private var captureTab: some View {
        Form {
            Toggle("Display Sync (VSync)", isOn: $controller.settings.displaySyncEnabled)
            Toggle("Always on Top", isOn: $controller.settings.alwaysOnTop)
            Toggle("Restore Elgato Tone Mapping ON When Closing HDR Session", isOn: $controller.settings.restoreElgatoToneMapOnExit)
            Toggle("Verbose Diagnostic Logging", isOn: $controller.settings.verboseLogging)
            Toggle("Show Synthetic HDR10 Test Signal in Device List", isOn: $controller.includeSyntheticDevice)

            Section("Direct USB HDR Helper") {
                HStack {
                    Text(controller.usbHelperAvailable ? "FastCaptureUSBHelper Ready" : "Helper Not Found")
                        .foregroundStyle(controller.usbHelperAvailable ? .green : .red)
                    Spacer()
                    Button("Copy Passwordless sudo Setup") {
                        controller.copySudoersCommand()
                    }
                    .disabled(!controller.usbHelperAvailable)
                }
                Text("Direct USB P010 HDR capture on macOS requires exclusive IOUSBHost access. FastCapture requests admin authentication per session unless you install a narrow sudoers rule for FastCaptureUSBHelper.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var hdrTab: some View {
        Form {
            Section("HDMI Signal Detection") {
                Toggle("Auto-Detect HDR/SDR Signal (Live InfoFrame Polling)", isOn: $controller.settings.autoPollHDMIInfoFrame)
                    .help("Polls the Elgato HD60 X HDMI DR InfoFrame at 2 Hz during Direct USB capture so SDR menus render accurately without restart.")
                Picker("Input Signal Mode", selection: $controller.settings.inputSignalOverride) {
                    ForEach(InputSignalOverride.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
            }

            Section("Local Preview Tone Mapping (when viewing HDR as SDR)") {
                Picker("Algorithm", selection: $controller.settings.previewToneMapping.operator) {
                    ForEach(ToneMappingOperator.allCases) { op in
                        Text(op.displayName).tag(op)
                    }
                }
                HStack {
                    Text("Exposure (EV)")
                    Slider(value: $controller.settings.previewToneMapping.exposureEV, in: -2.0...2.0, step: 0.1)
                    Text(String(format: "%+.1f", controller.settings.previewToneMapping.exposureEV))
                        .font(.monospacedDigit(.caption)())
                        .frame(width: 40)
                }
                peakLuminancePicker(binding: $controller.settings.previewToneMapping.peakLuminanceMode)
            }

            Section("Sharing Window Tone Mapping (Discord / SDR Output)") {
                Picker("Algorithm", selection: $controller.settings.sharingToneMapping.operator) {
                    ForEach(ToneMappingOperator.allCases) { op in
                        Text(op.displayName).tag(op)
                    }
                }
                HStack {
                    Text("Exposure (EV)")
                    Slider(value: $controller.settings.sharingToneMapping.exposureEV, in: -2.0...2.0, step: 0.1)
                    Text(String(format: "%+.1f", controller.settings.sharingToneMapping.exposureEV))
                        .font(.monospacedDigit(.caption)())
                        .frame(width: 40)
                }
                peakLuminancePicker(binding: $controller.settings.sharingToneMapping.peakLuminanceMode)
            }
        }
        .formStyle(.grouped)
    }

    private func peakLuminancePicker(binding: Binding<PeakLuminanceMode>) -> some View {
        let isManual = binding.wrappedValue.manualNits != nil
        return VStack(alignment: .leading) {
            Toggle("Manual Source Peak Luminance", isOn: Binding(
                get: { isManual },
                set: { binding.wrappedValue = $0 ? .manual(1000.0) : .auto }
            ))
            if let nits = binding.wrappedValue.manualNits {
                HStack {
                    Slider(
                        value: Binding(get: { nits }, set: { binding.wrappedValue = .manual($0) }),
                        in: 400...4000,
                        step: 100
                    )
                    Text("\(Int(nits)) nits")
                        .font(.monospacedDigit(.caption)())
                        .frame(width: 64)
                }
            }
        }
    }

    private var audioTab: some View {
        Form {
            Picker("Audio Input", selection: $controller.settings.selectedAudioInputID) {
                Text("Follow Capture Device / Default").tag(Optional<String>.none)
                ForEach(controller.audioInputs) { dev in
                    Text("\(dev.name) (\(Int(dev.nominalSampleRate)) Hz)").tag(Optional(dev.id))
                }
            }
            Picker("Monitoring Output", selection: $controller.settings.selectedAudioOutputID) {
                Text("System Default Output").tag(Optional<String>.none)
                ForEach(controller.audioOutputs) { dev in
                    Text("\(dev.name) (\(Int(dev.nominalSampleRate)) Hz)").tag(Optional(dev.id))
                }
            }
            Toggle("Enable Local Audio Monitoring", isOn: $controller.settings.monitoringEnabled)
            Toggle("Mute Local Monitoring (recording stays active)", isOn: $controller.settings.monitoringMuted)
            HStack {
                Text("Monitoring Volume")
                Slider(value: $controller.settings.monitoringVolume, in: 0.0...1.0)
                Text("\(Int(controller.settings.monitoringVolume * 100))%")
                    .font(.monospacedDigit(.caption)())
                    .frame(width: 42)
            }
        }
        .formStyle(.grouped)
    }

    private var recordingTab: some View {
        Form {
            Picker("Dynamic Range", selection: $controller.settings.recording.dynamicRange) {
                ForEach(RecordingDynamicRange.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            Picker("Video Codec", selection: $controller.settings.recording.codec) {
                ForEach(RecordingCodec.allCases) { codec in
                    Text(codec.displayName).tag(codec)
                }
            }
            Picker("Container", selection: $controller.settings.recording.container) {
                ForEach(RecordingContainer.allCases) { container in
                    Text(container.displayName).tag(container)
                }
            }
            Picker("Quality Preset", selection: Binding(
                get: {
                    switch controller.settings.recording.quality {
                    case .standard: return 0
                    case .high: return 1
                    case .ultra: return 2
                    case .custom: return 3
                    }
                },
                set: { idx in
                    switch idx {
                    case 0: controller.settings.recording.quality = .standard
                    case 1: controller.settings.recording.quality = .high
                    case 2: controller.settings.recording.quality = .ultra
                    default: controller.settings.recording.quality = .custom(mbps: 50)
                    }
                }
            )) {
                Text("Standard").tag(0)
                Text("High (Recommended)").tag(1)
                Text("Ultra").tag(2)
                Text("Custom Bitrate").tag(3)
            }
            if case .custom(let mbps) = controller.settings.recording.quality {
                HStack {
                    Text("Target Bitrate")
                    Slider(
                        value: Binding(get: { mbps }, set: { controller.settings.recording.quality = .custom(mbps: $0) }),
                        in: 8...200,
                        step: 2
                    )
                    Text("\(Int(mbps)) Mbps")
                        .font(.monospacedDigit(.caption)())
                        .frame(width: 68)
                }
            }
            Toggle("Include Audio", isOn: $controller.settings.recording.includeAudio)
            Toggle("Fragmented Container (5s fragments)", isOn: $controller.settings.recording.useFragmentedContainer)

            HStack {
                Text("Output Folder")
                Spacer()
                Text(URL(fileURLWithPath: controller.settings.recording.outputDirectoryPath).lastPathComponent)
                    .foregroundStyle(.secondary)
                Button("Choose…") {
                    chooseOutputDirectory()
                }
            }
        }
        .formStyle(.grouped)
    }

    private func chooseOutputDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            controller.settings.recording.outputDirectoryPath = url.path
        }
    }
}
