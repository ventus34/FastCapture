import Foundation

public enum RecordingDynamicRange: String, Codable, Sendable, CaseIterable, Identifiable {
    case matchCapture
    case hdr
    case sdr

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .matchCapture: return "Match Capture"
        case .hdr: return "HDR (Native 10-bit)"
        case .sdr: return "SDR (Tone-Mapped)"
        }
    }
}

public enum RecordingCodec: String, Codable, Sendable, CaseIterable, Identifiable {
    case hevcMain10
    case hevc
    case h264
    case proRes422

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .hevcMain10: return "HEVC Main 10 (10-bit)"
        case .hevc: return "HEVC (8-bit)"
        case .h264: return "H.264 (8-bit)"
        case .proRes422: return "Apple ProRes 422"
        }
    }

    public var supportsHDR: Bool {
        self == .hevcMain10 || self == .proRes422
    }

    public var supportsMP4: Bool {
        self != .proRes422
    }
}

public enum RecordingContainer: String, Codable, Sendable, CaseIterable, Identifiable {
    case mov
    case mp4

    public var id: String { rawValue }

    public var fileExtension: String { rawValue }

    public var displayName: String {
        rawValue.uppercased()
    }
}

public enum RecordingQualityPreset: Equatable, Codable, Sendable {
    case standard
    case high
    case ultra
    case custom(mbps: Double)

    public var displayName: String {
        switch self {
        case .standard: return "Standard"
        case .high: return "High"
        case .ultra: return "Ultra"
        case .custom(let mbps): return String(format: "Custom (%.0f Mbps)", mbps)
        }
    }

    public func targetBitrateBps(for resolution: CaptureResolution, fps: Double, isHDR: Bool, codec: RecordingCodec) -> Int {
        if case .custom(let mbps) = self {
            return Int(max(4.0, min(300.0, mbps)) * 1_000_000)
        }
        let pixels = Double(resolution.width * resolution.height)
        let refPixels = 1920.0 * 1080.0
        let scale = max(0.35, min(4.0, pixels / refPixels)) * max(0.5, min(2.0, fps / 60.0))

        let baseMbps: Double
        switch (self, codec) {
        case (.standard, .h264): baseMbps = 20
        case (.high, .h264): baseMbps = 35
        case (.ultra, .h264): baseMbps = 55
        case (.standard, .hevc), (.standard, .hevcMain10): baseMbps = isHDR ? 25 : 16
        case (.high, .hevc), (.high, .hevcMain10): baseMbps = isHDR ? 50 : 30
        case (.ultra, .hevc), (.ultra, .hevcMain10): baseMbps = isHDR ? 80 : 50
        default: baseMbps = 120
        }
        return Int((baseMbps * scale * 1_000_000).rounded())
    }
}

public struct RecordingConfiguration: Codable, Equatable, Sendable {
    public var dynamicRange: RecordingDynamicRange
    public var codec: RecordingCodec
    public var container: RecordingContainer
    public var quality: RecordingQualityPreset
    public var outputDirectoryPath: String
    public var useFragmentedContainer: Bool
    public var includeAudio: Bool

    public init(
        dynamicRange: RecordingDynamicRange = .matchCapture,
        codec: RecordingCodec = .hevcMain10,
        container: RecordingContainer = .mov,
        quality: RecordingQualityPreset = .high,
        outputDirectoryPath: String = RecordingConfiguration.defaultOutputDirectoryPath,
        useFragmentedContainer: Bool = false,
        includeAudio: Bool = true
    ) {
        self.dynamicRange = dynamicRange
        self.codec = codec
        self.container = container
        self.quality = quality
        self.outputDirectoryPath = outputDirectoryPath
        self.useFragmentedContainer = useFragmentedContainer
        self.includeAudio = includeAudio
    }

    public static var defaultOutputDirectoryPath: String {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
        return (movies?.appendingPathComponent("FastCapture") ?? URL(fileURLWithPath: NSTemporaryDirectory())).path
    }

    public func resolvedDynamicRange(forCaptureIsHDR captureIsHDR: Bool) -> DynamicRangeMode {
        switch dynamicRange {
        case .matchCapture: return captureIsHDR ? .hdr : .sdr
        case .hdr: return .hdr
        case .sdr: return .sdr
        }
    }

    public enum ValidationError: LocalizedError, Equatable, Sendable {
        case hdrRequestedForSDRSource
        case codecDoesNotSupportHDR(RecordingCodec)
        case proResRequiresMOV
        case emptyOutputDirectory

        public var errorDescription: String? {
            switch self {
            case .hdrRequestedForSDRSource:
                return "Cannot record HDR from an SDR capture source. FastCapture prevents creating falsely tagged HDR files."
            case .codecDoesNotSupportHDR(let codec):
                return "\(codec.displayName) does not support 10-bit HDR recording. Choose HEVC Main 10 or Apple ProRes 422."
            case .proResRequiresMOV:
                return "Apple ProRes 422 requires the MOV container."
            case .emptyOutputDirectory:
                return "Please choose a valid output directory for recordings."
            }
        }
    }

    public func validate(captureIsHDR: Bool) throws -> (resolvedDR: DynamicRangeMode, effectiveCodec: RecordingCodec, effectiveContainer: RecordingContainer) {
        guard !outputDirectoryPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ValidationError.emptyOutputDirectory
        }
        let resolvedDR = resolvedDynamicRange(forCaptureIsHDR: captureIsHDR)
        if resolvedDR == .hdr && !captureIsHDR {
            throw ValidationError.hdrRequestedForSDRSource
        }
        var effectiveCodec = codec
        if resolvedDR == .hdr && !effectiveCodec.supportsHDR {
            throw ValidationError.codecDoesNotSupportHDR(effectiveCodec)
        }
        if resolvedDR == .sdr && effectiveCodec == .hevcMain10 {
            effectiveCodec = .hevc
        }
        if effectiveCodec == .proRes422 && container != .mov {
            throw ValidationError.proResRequiresMOV
        }
        return (resolvedDR, effectiveCodec, container)
    }

    public static func generateFilename(
        date: Date = Date(),
        dynamicRange: DynamicRangeMode,
        container: RecordingContainer
    ) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let drTag = dynamicRange == .hdr ? "HDR" : "SDR"
        return "FastCapture_\(fmt.string(from: date))_\(drTag).\(container.fileExtension)"
    }
}
