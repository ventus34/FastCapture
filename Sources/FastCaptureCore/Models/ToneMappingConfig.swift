import Foundation

public enum ToneMappingOperator: String, Codable, Sendable, CaseIterable, Identifiable {
    case auto
    case bt2390
    case acesFilmic
    case reinhardExtended

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto (BT.2390)"
        case .bt2390: return "BT.2390 EETF"
        case .acesFilmic: return "ACES Filmic"
        case .reinhardExtended: return "Reinhard Extended"
        }
    }

    public var resolvedOperator: ToneMappingOperator {
        self == .auto ? .bt2390 : self
    }

    public var shaderIndex: Int32 {
        switch resolvedOperator {
        case .bt2390, .auto: return 0
        case .acesFilmic: return 1
        case .reinhardExtended: return 2
        }
    }
}

public enum PeakLuminanceMode: Codable, Equatable, Sendable {
    case auto
    case manual(Double)

    public var manualNits: Double? {
        if case .manual(let nits) = self { return nits }
        return nil
    }
}

public struct ToneMappingConfig: Codable, Equatable, Sendable {
    public var `operator`: ToneMappingOperator
    public var peakLuminanceMode: PeakLuminanceMode
    public var exposureEV: Double
    public var targetSDRWhiteNits: Double

    public init(
        operator op: ToneMappingOperator = .auto,
        peakLuminanceMode: PeakLuminanceMode = .auto,
        exposureEV: Double = 0.0,
        targetSDRWhiteNits: Double = 203.0
    ) {
        self.operator = op
        self.peakLuminanceMode = peakLuminanceMode
        self.exposureEV = max(-2.0, min(2.0, exposureEV))
        self.targetSDRWhiteNits = max(80.0, min(400.0, targetSDRWhiteNits))
    }

    public func effectiveSourcePeakNits(infoFrame: HDMIHDRInfoFrame?) -> Double {
        if case .manual(let nits) = peakLuminanceMode {
            return max(203.0, min(10_000.0, nits))
        }
        if let infoFrame, infoFrame.hasCLL, infoFrame.maxCLLNits >= 200 {
            return Double(infoFrame.maxCLLNits)
        }
        if let infoFrame, infoFrame.hasMasteringMetadata, infoFrame.maxDisplayLuminanceNits >= 200 {
            return Double(infoFrame.maxDisplayLuminanceNits)
        }
        return 1000.0
    }

    public static let `default` = ToneMappingConfig()
}
