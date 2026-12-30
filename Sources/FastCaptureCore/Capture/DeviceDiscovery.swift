import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

public final class DeviceDiscovery: @unchecked Sendable {
    public struct ProbeResponse: Decodable {
        public let devices: [ProbeUSBDevice]
    }

    public struct ProbeUSBDevice: Decodable {
        public let vendorID: Int
        public let productID: Int
        public let locationID: UInt32
        public let registryID: String
        public let productName: String
        public let hasP010: Bool
        public let isElgatoHD60X: Bool
        public let config: ProbeUSBConfig
    }

    public struct ProbeUSBConfig: Decodable {
        public let bcdUVC: UInt16
        public let hasHID: Bool
        public let formats: [ProbeUSBFormat]
        public let audio: ProbeUSBAudio
    }

    public struct ProbeUSBFormat: Decodable {
        public let formatIndex: Int
        public let fourCC: String
        public let isP010: Bool
        public let bitsPerPixel: Int
        public let frames: [ProbeUSBFrame]
    }

    public struct ProbeUSBFrame: Decodable {
        public let frameIndex: Int
        public let width: Int
        public let height: Int
        public let intervals: [UInt32]
    }

    public struct ProbeUSBAudio: Decodable {
        public let present: Bool
        public let isUAC2: Bool
        public let streamingInterface: Int
        public let altSetting: Int
        public let endpointAddress: Int
        public let maxPacketSize: Int
        public let channels: Int
        public let bitResolution: Int
        public let sampleRates: [Int]
    }

    public var onDevicesChanged: (@Sendable () -> Void)?
    private var observers: [NSObjectProtocol] = []

    public init() {
        let nc = NotificationCenter.default
        let connected = nc.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: nil) { [weak self] _ in
            self?.onDevicesChanged?()
        }
        let disconnected = nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: nil) { [weak self] _ in
            self?.onDevicesChanged?()
        }
        observers = [connected, disconnected]
    }

    deinit {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public static func locateUSBHelper() -> URL? {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["FASTCAPTURE_USB_HELPER_PATH"], !env.isEmpty,
           fm.isExecutableFile(atPath: env) {
            return URL(fileURLWithPath: env)
        }
        let bundleHelper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/FastCaptureUSBHelper")
        if fm.isExecutableFile(atPath: bundleHelper.path) {
            return bundleHelper
        }
        if let exeURL = Bundle.main.executableURL {
            let sibling = exeURL.deletingLastPathComponent().appendingPathComponent("FastCaptureUSBHelper")
            if fm.isExecutableFile(atPath: sibling.path) {
                return sibling
            }
        }
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        for rel in [".build/debug/FastCaptureUSBHelper", ".build/release/FastCaptureUSBHelper"] {
            let candidate = cwd.appendingPathComponent(rel)
            if fm.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    public static func syntheticTestDevice() -> CaptureDeviceDescriptor {
        let r1080 = CaptureResolution(width: 1920, height: 1080)
        let r720 = CaptureResolution(width: 1280, height: 720)
        let hdrFormats = [
            CaptureFormatDescriptor(
                id: "synthetic-hdr-1080",
                backend: .synthetic,
                resolution: r1080,
                frameRates: [60, 30],
                pixelFormatFourCC: "x420",
                pixelFormatType: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                bitDepth: 10,
                supportsHDR: true
            ),
            CaptureFormatDescriptor(
                id: "synthetic-hdr-720",
                backend: .synthetic,
                resolution: r720,
                frameRates: [60, 30],
                pixelFormatFourCC: "x420",
                pixelFormatType: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                bitDepth: 10,
                supportsHDR: true
            )
        ]
        return CaptureDeviceDescriptor(
            id: "synthetic-test-signal",
            name: "Test Signal (HDR10 600 nit)",
            manufacturer: "FastCapture",
            isExternal: false,
            isSynthetic: true,
            avFormats: hdrFormats
        )
    }

    public func discoverDevices(includeSynthetic: Bool = false) -> [CaptureDeviceDescriptor] {
        let usbDevices = probeUSBDevices()
        let avSession = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external, .builtInWideAngleCamera],
            mediaType: .video,
            position: .unspecified
        )

        var matchedUSBRegistryIDs = Set<String>()
        var result: [CaptureDeviceDescriptor] = []

        for avDev in avSession.devices {
            let avFormats = Self.extractAVFormats(from: avDev)
            let isExternal = avDev.deviceType == .external

            // Try matching an enumerated USB UVC device by product name or uniqueID
            let matchedUSB = usbDevices.first { usb in
                if matchedUSBRegistryIDs.contains(usb.registryID) { return false }
                let avName = avDev.localizedName.lowercased()
                let usbName = usb.productName.lowercased()
                return avName == usbName || avName.contains(usbName) || usbName.contains(avName)
            }

            if let usb = matchedUSB {
                matchedUSBRegistryIDs.insert(usb.registryID)
                let regID = parseHexUInt64(usb.registryID)
                let usbHDR = Self.extractUSBHDRFormats(from: usb)
                let audioInfo = USBAudioDescriptorInfo(
                    present: usb.config.audio.present,
                    isUAC2: usb.config.audio.isUAC2,
                    streamingInterface: usb.config.audio.streamingInterface,
                    altSetting: usb.config.audio.altSetting,
                    endpointAddress: usb.config.audio.endpointAddress,
                    maxPacketSize: usb.config.audio.maxPacketSize,
                    channels: usb.config.audio.channels,
                    bitResolution: usb.config.audio.bitResolution,
                    sampleRates: usb.config.audio.sampleRates
                )
                result.append(CaptureDeviceDescriptor(
                    id: avDev.uniqueID,
                    name: avDev.localizedName,
                    manufacturer: avDev.manufacturer,
                    isExternal: isExternal,
                    avUniqueID: avDev.uniqueID,
                    usbVendorID: usb.vendorID,
                    usbProductID: usb.productID,
                    usbRegistryID: regID,
                    usbLocationID: usb.locationID,
                    bcdUVC: usb.config.bcdUVC,
                    hasHIDControl: usb.config.hasHID,
                    isElgatoHD60X: usb.isElgatoHD60X,
                    avFormats: avFormats,
                    usbHDRFormats: usbHDR,
                    usbAudioInfo: audioInfo
                ))
            } else {
                result.append(CaptureDeviceDescriptor(
                    id: avDev.uniqueID,
                    name: avDev.localizedName,
                    manufacturer: avDev.manufacturer,
                    isExternal: isExternal,
                    avUniqueID: avDev.uniqueID,
                    avFormats: avFormats
                ))
            }
        }

        // Also expose unmatched USB P010 devices (e.g., if temporarily hidden from AVFoundation)
        for usb in usbDevices where !matchedUSBRegistryIDs.contains(usb.registryID) && usb.hasP010 {
            let regID = parseHexUInt64(usb.registryID)
            let usbHDR = Self.extractUSBHDRFormats(from: usb)
            let audioInfo = USBAudioDescriptorInfo(
                present: usb.config.audio.present,
                isUAC2: usb.config.audio.isUAC2,
                streamingInterface: usb.config.audio.streamingInterface,
                altSetting: usb.config.audio.altSetting,
                endpointAddress: usb.config.audio.endpointAddress,
                maxPacketSize: usb.config.audio.maxPacketSize,
                channels: usb.config.audio.channels,
                bitResolution: usb.config.audio.bitResolution,
                sampleRates: usb.config.audio.sampleRates
            )
            result.append(CaptureDeviceDescriptor(
                id: "usb:\(usb.vendorID):\(usb.productID):\(usb.locationID)",
                name: usb.productName,
                manufacturer: usb.isElgatoHD60X ? "Elgato" : "USB",
                isExternal: true,
                avUniqueID: nil,
                usbVendorID: usb.vendorID,
                usbProductID: usb.productID,
                usbRegistryID: regID,
                usbLocationID: usb.locationID,
                bcdUVC: usb.config.bcdUVC,
                hasHIDControl: usb.config.hasHID,
                isElgatoHD60X: usb.isElgatoHD60X,
                avFormats: [],
                usbHDRFormats: usbHDR,
                usbAudioInfo: audioInfo
            ))
        }

        // Sort external capture cards first, then Elgato HD60 X first among externals
        result.sort { lhs, rhs in
            if lhs.isExternal != rhs.isExternal { return lhs.isExternal }
            if lhs.isElgatoHD60X != rhs.isElgatoHD60X { return lhs.isElgatoHD60X }
            return lhs.name < rhs.name
        }

        if includeSynthetic {
            result.append(Self.syntheticTestDevice())
        }
        return result
    }

    public func probeUSBDevices() -> [ProbeUSBDevice] {
        guard let helperURL = Self.locateUSBHelper() else { return [] }
        let proc = Process()
        proc.executableURL = helperURL
        proc.arguments = ["--probe"]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0, !data.isEmpty else { return [] }
            let decoded = try JSONDecoder().decode(ProbeResponse.self, from: data)
            return decoded.devices
        } catch {
            FastCaptureLog.usb.error("USB probe failed: \(error.localizedDescription)")
            return []
        }
    }

    private static func extractAVFormats(from device: AVCaptureDevice) -> [CaptureFormatDescriptor] {
        var result: [CaptureFormatDescriptor] = []
        for (idx, fmt) in device.formats.enumerated() {
            let desc = fmt.formatDescription
            if CMFormatDescriptionGetMediaType(desc) != kCMMediaType_Video { continue }
            let dims = CMVideoFormatDescriptionGetDimensions(desc)
            guard dims.width > 0, dims.height > 0 else { continue }
            let subtype = CMFormatDescriptionGetMediaSubType(desc)
            let fourCC = fourCCString(subtype)

            let transferExt = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
            let transfer = TransferFunction.from(attachment: transferExt)
            let is10Bit = (subtype == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                           subtype == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
            let supportsHDR = transfer.isHDR

            var rates: [Double] = []
            for range in fmt.videoSupportedFrameRateRanges {
                let candidate = range.maxFrameRate
                if candidate > 0 && !rates.contains(where: { abs($0 - candidate) < 0.2 }) {
                    rates.append(candidate)
                }
            }
            rates.sort(by: >)

            result.append(CaptureFormatDescriptor(
                id: "av-\(device.uniqueID)-\(idx)-\(fourCC)-\(dims.width)x\(dims.height)",
                backend: .avFoundation,
                resolution: CaptureResolution(width: Int(dims.width), height: Int(dims.height)),
                frameRates: rates,
                pixelFormatFourCC: fourCC,
                pixelFormatType: subtype,
                bitDepth: is10Bit ? 10 : 8,
                supportsHDR: supportsHDR,
                avFormatIndex: idx
            ))
        }
        return result
    }

    private static func extractUSBHDRFormats(from usb: ProbeUSBDevice) -> [CaptureFormatDescriptor] {
        var result: [CaptureFormatDescriptor] = []
        for fmt in usb.config.formats where fmt.isP010 {
            for fr in fmt.frames {
                let rates = fr.intervals.compactMap { interval -> Double? in
                    guard interval > 0 else { return nil }
                    let raw = 10_000_000.0 / Double(interval)
                    return abs(raw - raw.rounded()) < 0.05 ? raw.rounded() : (raw * 100.0).rounded() / 100.0
                }.sorted(by: >)
                result.append(CaptureFormatDescriptor(
                    id: "usb-\(usb.registryID)-f\(fmt.formatIndex)-r\(fr.frameIndex)-\(fr.width)x\(fr.height)",
                    backend: .directUSBHDR,
                    resolution: CaptureResolution(width: fr.width, height: fr.height),
                    frameRates: rates,
                    uvcIntervals100ns: fr.intervals,
                    pixelFormatFourCC: "x420",
                    pixelFormatType: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                    bitDepth: 10,
                    supportsHDR: true,
                    formatIndex: fmt.formatIndex,
                    frameIndex: fr.frameIndex
                ))
            }
        }
        return result
    }

    private func parseHexUInt64(_ string: String) -> UInt64? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") {
            return UInt64(trimmed.dropFirst(2), radix: 16)
        }
        return UInt64(trimmed, radix: 10)
    }
}
