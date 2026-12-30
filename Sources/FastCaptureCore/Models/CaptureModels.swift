import Foundation
import CoreVideo

public enum CaptureBackendKind: String, Codable, Sendable, CaseIterable {
    case avFoundation
    case directUSBHDR
    case synthetic

    public var displayName: String {
        switch self {
        case .avFoundation: return "AVFoundation (System UVC)"
        case .directUSBHDR: return "Direct USB (IOUSBHost P010)"
        case .synthetic: return "Synthetic Test Signal"
        }
    }
}

public enum DynamicRangeMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case sdr
    case hdr

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .sdr: return "SDR"
        case .hdr: return "HDR"
        }
    }
}

public enum PreviewDynamicRangeMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case auto
    case hdrEDR
    case toneMappedSDR

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto"
        case .hdrEDR: return "HDR (EDR)"
        case .toneMappedSDR: return "SDR (Tone-Mapped)"
        }
    }
}

public enum ValueProvenance: String, Codable, Sendable {
    case measured
    case negotiated
    case infoFrame
    case inferred
    case requested
    case unavailable

    public var displayName: String {
        switch self {
        case .measured: return "Measured"
        case .negotiated: return "Negotiated"
        case .infoFrame: return "InfoFrame"
        case .inferred: return "Inferred"
        case .requested: return "Requested"
        case .unavailable: return "Unavailable"
        }
    }
}

public struct TaggedValue<T: Sendable>: Sendable {
    public let value: T
    public let provenance: ValueProvenance

    public init(_ value: T, provenance: ValueProvenance) {
        self.value = value
        self.provenance = provenance
    }
}

extension TaggedValue: Equatable where T: Equatable {}

public struct CaptureResolution: Hashable, Codable, Sendable, Comparable, CustomStringConvertible {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public var description: String { "\(width)×\(height)" }
    public var aspectRatio: Double { height > 0 ? Double(width) / Double(height) : 16.0 / 9.0 }

    public static func < (lhs: CaptureResolution, rhs: CaptureResolution) -> Bool {
        if lhs.width != rhs.width { return lhs.width < rhs.width }
        return lhs.height < rhs.height
    }
}

public struct CaptureFormatDescriptor: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let backend: CaptureBackendKind
    public let resolution: CaptureResolution
    public let frameRates: [Double]
    public let uvcIntervals100ns: [UInt32]
    public let pixelFormatFourCC: String
    public let pixelFormatType: UInt32
    public let bitDepth: Int
    public let supportsHDR: Bool
    public let formatIndex: Int
    public let frameIndex: Int
    public let avFormatIndex: Int?

    public init(
        id: String,
        backend: CaptureBackendKind,
        resolution: CaptureResolution,
        frameRates: [Double],
        uvcIntervals100ns: [UInt32] = [],
        pixelFormatFourCC: String,
        pixelFormatType: UInt32,
        bitDepth: Int,
        supportsHDR: Bool,
        formatIndex: Int = 0,
        frameIndex: Int = 0,
        avFormatIndex: Int? = nil
    ) {
        self.id = id
        self.backend = backend
        self.resolution = resolution
        self.frameRates = frameRates
        self.uvcIntervals100ns = uvcIntervals100ns
        self.pixelFormatFourCC = pixelFormatFourCC
        self.pixelFormatType = pixelFormatType
        self.bitDepth = bitDepth
        self.supportsHDR = supportsHDR
        self.formatIndex = formatIndex
        self.frameIndex = frameIndex
        self.avFormatIndex = avFormatIndex
    }

    public func nearestInterval(for fps: Double) -> UInt32? {
        guard !uvcIntervals100ns.isEmpty else { return nil }
        let targetInterval = 10_000_000.0 / max(1.0, fps)
        return uvcIntervals100ns.min { abs(Double($0) - targetInterval) < abs(Double($1) - targetInterval) }
    }

    public func supportsFrameRate(_ fps: Double, tolerance: Double = 0.25) -> Bool {
        frameRates.contains { abs($0 - fps) <= tolerance }
    }
}

public struct USBAudioDescriptorInfo: Hashable, Codable, Sendable {
    public let present: Bool
    public let isUAC2: Bool
    public let streamingInterface: Int
    public let altSetting: Int
    public let endpointAddress: Int
    public let maxPacketSize: Int
    public let channels: Int
    public let bitResolution: Int
    public let sampleRates: [Int]

    public init(
        present: Bool,
        isUAC2: Bool,
        streamingInterface: Int,
        altSetting: Int,
        endpointAddress: Int,
        maxPacketSize: Int,
        channels: Int,
        bitResolution: Int,
        sampleRates: [Int]
    ) {
        self.present = present
        self.isUAC2 = isUAC2
        self.streamingInterface = streamingInterface
        self.altSetting = altSetting
        self.endpointAddress = endpointAddress
        self.maxPacketSize = maxPacketSize
        self.channels = channels
        self.bitResolution = bitResolution
        self.sampleRates = sampleRates
    }
}

public struct CaptureDeviceDescriptor: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let manufacturer: String
    public let isExternal: Bool
    public let avUniqueID: String?
    public let usbVendorID: Int?
    public let usbProductID: Int?
    public let usbRegistryID: UInt64?
    public let usbLocationID: UInt32?
    public let bcdUVC: UInt16?
    public let hasHIDControl: Bool
    public let isElgatoHD60X: Bool
    public let isSynthetic: Bool
    public let avFormats: [CaptureFormatDescriptor]
    public let usbHDRFormats: [CaptureFormatDescriptor]
    public let usbAudioInfo: USBAudioDescriptorInfo?

    public init(
        id: String,
        name: String,
        manufacturer: String = "",
        isExternal: Bool = true,
        avUniqueID: String? = nil,
        usbVendorID: Int? = nil,
        usbProductID: Int? = nil,
        usbRegistryID: UInt64? = nil,
        usbLocationID: UInt32? = nil,
        bcdUVC: UInt16? = nil,
        hasHIDControl: Bool = false,
        isElgatoHD60X: Bool = false,
        isSynthetic: Bool = false,
        avFormats: [CaptureFormatDescriptor] = [],
        usbHDRFormats: [CaptureFormatDescriptor] = [],
        usbAudioInfo: USBAudioDescriptorInfo? = nil
    ) {
        self.id = id
        self.name = name
        self.manufacturer = manufacturer
        self.isExternal = isExternal
        self.avUniqueID = avUniqueID
        self.usbVendorID = usbVendorID
        self.usbProductID = usbProductID
        self.usbRegistryID = usbRegistryID
        self.usbLocationID = usbLocationID
        self.bcdUVC = bcdUVC
        self.hasHIDControl = hasHIDControl
        self.isElgatoHD60X = isElgatoHD60X
        self.isSynthetic = isSynthetic
        self.avFormats = avFormats
        self.usbHDRFormats = usbHDRFormats
        self.usbAudioInfo = usbAudioInfo
    }

    public var supportsDirectUSBHDR: Bool {
        !usbHDRFormats.isEmpty && usbRegistryID != nil
    }

    public var supportsHDR: Bool {
        isSynthetic || supportsDirectUSBHDR || avFormats.contains(where: \.supportsHDR)
    }

    public func formats(for dynamicRange: DynamicRangeMode) -> [CaptureFormatDescriptor] {
        switch dynamicRange {
        case .hdr:
            if isSynthetic { return avFormats }
            let avHDR = avFormats.filter(\.supportsHDR)
            return usbHDRFormats + avHDR
        case .sdr:
            if isSynthetic { return avFormats }
            return avFormats
        }
    }

    public func availableResolutions(for dynamicRange: DynamicRangeMode) -> [CaptureResolution] {
        Array(Set(formats(for: dynamicRange).map(\.resolution))).sorted(by: >)
    }

    public func availableFrameRates(for dynamicRange: DynamicRangeMode, resolution: CaptureResolution) -> [Double] {
        let matching = formats(for: dynamicRange).filter { $0.resolution == resolution }
        var seen: [Double] = []
        for rate in matching.flatMap(\.frameRates).sorted(by: >) {
            if !seen.contains(where: { abs($0 - rate) < 0.2 }) {
                seen.append(rate)
            }
        }
        return seen
    }

    public func selectFormat(
        dynamicRange: DynamicRangeMode,
        resolution: CaptureResolution,
        frameRate: Double
    ) -> (format: CaptureFormatDescriptor, exactFrameRate: Double)? {
        let candidates = formats(for: dynamicRange).filter { $0.resolution == resolution }
        guard !candidates.isEmpty else { return nil }

        // Prefer exact frame rate match and 420v/x420 over yuvs when multiple formats match the same resolution.
        for format in candidates.sorted(by: { formatPreference($0) < formatPreference($1) }) {
            if let exactFPS = format.frameRates.first(where: { abs($0 - frameRate) <= 0.25 }) {
                return (format, exactFPS)
            }
        }
        return nil
    }

    private func formatPreference(_ fmt: CaptureFormatDescriptor) -> Int {
        switch fmt.pixelFormatFourCC {
        case "x420", "P010": return 0
        case "420v": return 1
        case "420f": return 2
        case "yuvs": return 3
        default: return 4
        }
    }
}

public struct CaptureConfiguration: Equatable, Sendable {
    public let deviceID: String
    public let dynamicRange: DynamicRangeMode
    public let resolution: CaptureResolution
    public let frameRate: Double
    public let backend: CaptureBackendKind
    public let format: CaptureFormatDescriptor

    public init(
        deviceID: String,
        dynamicRange: DynamicRangeMode,
        resolution: CaptureResolution,
        frameRate: Double,
        backend: CaptureBackendKind,
        format: CaptureFormatDescriptor
    ) {
        self.deviceID = deviceID
        self.dynamicRange = dynamicRange
        self.resolution = resolution
        self.frameRate = frameRate
        self.backend = backend
        self.format = format
    }
}

public enum CaptureLifecycleState: Equatable, Sendable {
    case idle
    case authorizing
    case starting
    case running
    case signalLost
    case reconnecting
    case stopping
    case error(String)

    public var isActive: Bool {
        switch self {
        case .authorizing, .starting, .running, .signalLost, .reconnecting:
            return true
        case .idle, .stopping, .error:
            return false
        }
    }

    public var statusText: String {
        switch self {
        case .idle: return "Idle"
        case .authorizing: return "Requesting Privileges…"
        case .starting: return "Starting Capture…"
        case .running: return "Capturing"
        case .signalLost: return "No Signal"
        case .reconnecting: return "Reconnecting…"
        case .stopping: return "Stopping…"
        case .error(let msg): return "Error: \(msg)"
        }
    }
}

public enum CaptureError: LocalizedError, Sendable {
    case deviceNotFound(String)
    case formatUnavailable(String)
    case negotiationMismatch(String)
    case cameraPermissionDenied
    case helperNotFound
    case helperLaunchFailed(String)
    case authorizationCancelled
    case sessionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .deviceNotFound(let name):
            return "Capture device not found: \(name)."
        case .formatUnavailable(let detail):
            return "Requested capture format is unavailable: \(detail). FastCapture does not silently fall back."
        case .negotiationMismatch(let detail):
            return "Device negotiated a different format than requested: \(detail)."
        case .cameraPermissionDenied:
            return "Camera permission was denied. Enable FastCapture in System Settings → Privacy & Security → Camera."
        case .helperNotFound:
            return "Direct USB helper binary (FastCaptureUSBHelper) was not found in the app bundle or build directory."
        case .helperLaunchFailed(let reason):
            return "Failed to start Direct USB HDR helper: \(reason)."
        case .authorizationCancelled:
            return "Administrator authorization was cancelled. HDR capture via Direct USB requires exclusive IOUSBHost access."
        case .sessionFailed(let reason):
            return "Capture session error: \(reason)."
        }
    }
}

public func fourCCString(_ code: FourCharCode) -> String {
    let bytes: [UInt8] = [
        UInt8((code >> 24) & 0xFF),
        UInt8((code >> 16) & 0xFF),
        UInt8((code >> 8) & 0xFF),
        UInt8(code & 0xFF)
    ]
    return String(bytes: bytes, encoding: .ascii) ?? String(format: "0x%08x", code)
}
