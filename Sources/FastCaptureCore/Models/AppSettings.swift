import Foundation

public struct AppSettings: Codable, Equatable, Sendable {
    public var selectedDeviceID: String?
    public var requestedDynamicRange: DynamicRangeMode
    public var requestedResolution: CaptureResolution
    public var requestedFrameRate: Double

    public var previewMode: PreviewDynamicRangeMode
    public var inputSignalOverride: InputSignalOverride
    public var autoPollHDMIInfoFrame: Bool
    public var previewToneMapping: ToneMappingConfig
    public var sharingToneMapping: ToneMappingConfig
    public var alwaysOnTop: Bool
    public var displaySyncEnabled: Bool

    public var selectedAudioInputID: String? // nil = follow capture card / default
    public var selectedAudioOutputID: String? // nil = system default output
    public var monitoringEnabled: Bool
    public var monitoringVolume: Double // 0.0 ... 1.0
    public var monitoringMuted: Bool

    public var recording: RecordingConfiguration
    public var restoreElgatoToneMapOnExit: Bool
    public var verboseLogging: Bool

    public init(
        selectedDeviceID: String? = nil,
        requestedDynamicRange: DynamicRangeMode = .sdr,
        requestedResolution: CaptureResolution = CaptureResolution(width: 1920, height: 1080),
        requestedFrameRate: Double = 60.0,
        previewMode: PreviewDynamicRangeMode = .auto,
        inputSignalOverride: InputSignalOverride = .auto,
        autoPollHDMIInfoFrame: Bool = true,
        previewToneMapping: ToneMappingConfig = .default,
        sharingToneMapping: ToneMappingConfig = .default,
        alwaysOnTop: Bool = false,
        displaySyncEnabled: Bool = true,
        selectedAudioInputID: String? = nil,
        selectedAudioOutputID: String? = nil,
        monitoringEnabled: Bool = false,
        monitoringVolume: Double = 0.8,
        monitoringMuted: Bool = false,
        recording: RecordingConfiguration = RecordingConfiguration(),
        restoreElgatoToneMapOnExit: Bool = false,
        verboseLogging: Bool = false
    ) {
        self.selectedDeviceID = selectedDeviceID
        self.requestedDynamicRange = requestedDynamicRange
        self.requestedResolution = requestedResolution
        self.requestedFrameRate = requestedFrameRate
        self.previewMode = previewMode
        self.inputSignalOverride = inputSignalOverride
        self.autoPollHDMIInfoFrame = autoPollHDMIInfoFrame
        self.previewToneMapping = previewToneMapping
        self.sharingToneMapping = sharingToneMapping
        self.alwaysOnTop = alwaysOnTop
        self.displaySyncEnabled = displaySyncEnabled
        self.selectedAudioInputID = selectedAudioInputID
        self.selectedAudioOutputID = selectedAudioOutputID
        self.monitoringEnabled = monitoringEnabled
        self.monitoringVolume = max(0.0, min(1.0, monitoringVolume))
        self.monitoringMuted = monitoringMuted
        self.recording = recording
        self.restoreElgatoToneMapOnExit = restoreElgatoToneMapOnExit
        self.verboseLogging = verboseLogging
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        self.selectedDeviceID = try c.decodeIfPresent(String.self, forKey: .selectedDeviceID)
        self.requestedDynamicRange = try c.decodeIfPresent(DynamicRangeMode.self, forKey: .requestedDynamicRange) ?? d.requestedDynamicRange
        self.requestedResolution = try c.decodeIfPresent(CaptureResolution.self, forKey: .requestedResolution) ?? d.requestedResolution
        self.requestedFrameRate = try c.decodeIfPresent(Double.self, forKey: .requestedFrameRate) ?? d.requestedFrameRate
        self.previewMode = try c.decodeIfPresent(PreviewDynamicRangeMode.self, forKey: .previewMode) ?? d.previewMode
        self.inputSignalOverride = try c.decodeIfPresent(InputSignalOverride.self, forKey: .inputSignalOverride) ?? d.inputSignalOverride
        self.autoPollHDMIInfoFrame = try c.decodeIfPresent(Bool.self, forKey: .autoPollHDMIInfoFrame) ?? d.autoPollHDMIInfoFrame
        self.previewToneMapping = try c.decodeIfPresent(ToneMappingConfig.self, forKey: .previewToneMapping) ?? d.previewToneMapping
        self.sharingToneMapping = try c.decodeIfPresent(ToneMappingConfig.self, forKey: .sharingToneMapping) ?? d.sharingToneMapping
        self.alwaysOnTop = try c.decodeIfPresent(Bool.self, forKey: .alwaysOnTop) ?? d.alwaysOnTop
        self.displaySyncEnabled = try c.decodeIfPresent(Bool.self, forKey: .displaySyncEnabled) ?? d.displaySyncEnabled
        self.selectedAudioInputID = try c.decodeIfPresent(String.self, forKey: .selectedAudioInputID)
        self.selectedAudioOutputID = try c.decodeIfPresent(String.self, forKey: .selectedAudioOutputID)
        self.monitoringEnabled = try c.decodeIfPresent(Bool.self, forKey: .monitoringEnabled) ?? d.monitoringEnabled
        self.monitoringVolume = max(0.0, min(1.0, try c.decodeIfPresent(Double.self, forKey: .monitoringVolume) ?? d.monitoringVolume))
        self.monitoringMuted = try c.decodeIfPresent(Bool.self, forKey: .monitoringMuted) ?? d.monitoringMuted
        self.recording = try c.decodeIfPresent(RecordingConfiguration.self, forKey: .recording) ?? d.recording
        self.restoreElgatoToneMapOnExit = try c.decodeIfPresent(Bool.self, forKey: .restoreElgatoToneMapOnExit) ?? d.restoreElgatoToneMapOnExit
        self.verboseLogging = try c.decodeIfPresent(Bool.self, forKey: .verboseLogging) ?? d.verboseLogging
    }

    public struct ValidationResult: Sendable {
        public let settings: AppSettings
        public let warnings: [String]
    }

    /// Validate persisted settings against currently connected hardware without silently hiding changes.
    public func validated(
        devices: [CaptureDeviceDescriptor],
        audioInputIDs: [String],
        audioOutputIDs: [String]
    ) -> ValidationResult {
        var copy = self
        var warnings: [String] = []

        if let devID = copy.selectedDeviceID, !devices.contains(where: { $0.id == devID }) {
            warnings.append("Previously selected video device is unavailable.")
            copy.selectedDeviceID = devices.first(where: \.isExternal)?.id ?? devices.first?.id
        } else if copy.selectedDeviceID == nil {
            copy.selectedDeviceID = devices.first(where: \.isExternal)?.id ?? devices.first?.id
        }

        if let devID = copy.selectedDeviceID, let dev = devices.first(where: { $0.id == devID }) {
            let drFormats = dev.formats(for: copy.requestedDynamicRange)
            if drFormats.isEmpty {
                warnings.append("Device '\(dev.name)' does not advertise \(copy.requestedDynamicRange.displayName) formats.")
            } else {
                let resolutions = dev.availableResolutions(for: copy.requestedDynamicRange)
                if !resolutions.contains(copy.requestedResolution), let fallback = resolutions.first {
                    warnings.append("Requested resolution \(copy.requestedResolution) is not advertised by '\(dev.name)'.")
                    copy.requestedResolution = fallback
                }
                let rates = dev.availableFrameRates(for: copy.requestedDynamicRange, resolution: copy.requestedResolution)
                if let exact = rates.first(where: { abs($0 - copy.requestedFrameRate) <= 0.25 }) {
                    copy.requestedFrameRate = exact
                } else if let nearest = rates.min(by: { abs($0 - copy.requestedFrameRate) < abs($1 - copy.requestedFrameRate) }) {
                    warnings.append("Requested frame rate \(Int(copy.requestedFrameRate)) fps is unavailable for \(copy.requestedResolution).")
                    copy.requestedFrameRate = nearest
                }
            }
        }

        if let inputID = copy.selectedAudioInputID, !audioInputIDs.contains(inputID) {
            warnings.append("Previously selected audio input device is unavailable.")
            copy.selectedAudioInputID = nil
        }

        if let outputID = copy.selectedAudioOutputID, !audioOutputIDs.contains(outputID) {
            warnings.append("Previously selected audio output device is unavailable.")
            copy.selectedAudioOutputID = nil
        }

        copy.monitoringVolume = max(0.0, min(1.0, copy.monitoringVolume))
        return ValidationResult(settings: copy, warnings: warnings)
    }

    private static let defaultsKey = "com.fastcapture.settings.v1"

    public static func load(from userDefaults: UserDefaults = .standard) -> AppSettings {
        guard let data = userDefaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return decoded
    }

    public func save(to userDefaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            userDefaults.set(data, forKey: Self.defaultsKey)
        }
    }
}
