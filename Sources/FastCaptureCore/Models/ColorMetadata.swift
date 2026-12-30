import Foundation
import CoreVideo
import CoreMedia
import CUVCFrame

public enum ColorPrimaries: String, Codable, Sendable {
    case bt709 = "BT.709"
    case bt2020 = "BT.2020"
    case displayP3 = "Display P3"
    case smpteC = "SMPTE-C"
    case unknown = "Unknown"

    public var cvAttachmentValue: CFString? {
        switch self {
        case .bt709: return kCVImageBufferColorPrimaries_ITU_R_709_2
        case .bt2020: return kCVImageBufferColorPrimaries_ITU_R_2020
        case .displayP3: return kCVImageBufferColorPrimaries_P3_D65
        case .smpteC: return kCVImageBufferColorPrimaries_SMPTE_C
        case .unknown: return nil
        }
    }

    public static func from(attachment: CFTypeRef?) -> ColorPrimaries {
        guard let str = attachment as? String else { return .unknown }
        if str == (kCVImageBufferColorPrimaries_ITU_R_709_2 as String) { return .bt709 }
        if str == (kCVImageBufferColorPrimaries_ITU_R_2020 as String) { return .bt2020 }
        if str == (kCVImageBufferColorPrimaries_P3_D65 as String) { return .displayP3 }
        if str == (kCVImageBufferColorPrimaries_SMPTE_C as String) { return .smpteC }
        return .unknown
    }
}

public enum TransferFunction: String, Codable, Sendable {
    case srgb = "sRGB"
    case bt709 = "BT.709"
    case smpte240M = "SMPTE 240M"
    case pq = "PQ (ST 2084)"
    case hlg = "HLG (BT.2100)"
    case linear = "Linear"
    case unknown = "Unknown"

    public var isHDR: Bool {
        self == .pq || self == .hlg
    }

    public var cvAttachmentValue: CFString? {
        switch self {
        case .srgb: return kCVImageBufferTransferFunction_sRGB
        case .bt709: return kCVImageBufferTransferFunction_ITU_R_709_2
        case .smpte240M: return kCVImageBufferTransferFunction_SMPTE_240M_1995
        case .pq: return kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        case .hlg: return kCVImageBufferTransferFunction_ITU_R_2100_HLG
        case .linear: return kCVImageBufferTransferFunction_Linear
        case .unknown: return nil
        }
    }

    public static func from(attachment: CFTypeRef?) -> TransferFunction {
        guard let str = attachment as? String else { return .unknown }
        if str == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) { return .pq }
        if str == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) { return .hlg }
        if str == (kCVImageBufferTransferFunction_ITU_R_709_2 as String) { return .bt709 }
        if str == (kCVImageBufferTransferFunction_sRGB as String) { return .srgb }
        if str == (kCVImageBufferTransferFunction_SMPTE_240M_1995 as String) { return .smpte240M }
        if str == (kCVImageBufferTransferFunction_Linear as String) { return .linear }
        return .unknown
    }
}

public enum YCbCrMatrix: String, Codable, Sendable {
    case bt709 = "BT.709"
    case bt2020NCL = "BT.2020 NCL"
    case bt601 = "BT.601"
    case unknown = "Unknown"

    public var cvAttachmentValue: CFString? {
        switch self {
        case .bt709: return kCVImageBufferYCbCrMatrix_ITU_R_709_2
        case .bt2020NCL: return kCVImageBufferYCbCrMatrix_ITU_R_2020
        case .bt601: return kCVImageBufferYCbCrMatrix_ITU_R_601_4
        case .unknown: return nil
        }
    }

    public static func from(attachment: CFTypeRef?) -> YCbCrMatrix {
        guard let str = attachment as? String else { return .unknown }
        if str == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String) { return .bt2020NCL }
        if str == (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String) { return .bt709 }
        if str == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String) { return .bt601 }
        return .unknown
    }
}

public enum ColorRange: String, Codable, Sendable {
    case video = "Limited (Video)"
    case full = "Full"
    case unknown = "Unknown"

    public static func from(pixelFormat: OSType) -> ColorRange {
        switch pixelFormat {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr8,
             kCVPixelFormatType_422YpCbCr8_yuvs:
            return .video
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_32BGRA:
            return .full
        default:
            return .unknown
        }
    }
}

public struct HDMIHDRInfoFrame: Equatable, Sendable {
    public let valid: Bool
    public let eotf: TransferFunction
    public let rawEOTFCode: UInt8
    public let metadataID: UInt8
    public let hasMasteringMetadata: Bool
    public let maxDisplayLuminanceNits: Int
    public let minDisplayLuminanceNits: Double
    public let hasCLL: Bool
    public let maxCLLNits: Int
    public let maxFALLNits: Int
    public let displayPrimaryX: [UInt16]
    public let displayPrimaryY: [UInt16]
    public let whitePointX: UInt16
    public let whitePointY: UInt16
    public let rawPacket: [UInt8]

    public init(cInfo: FCHDMIHDRInfoFrame) {
        self.valid = cInfo.valid
        self.rawEOTFCode = cInfo.eotf
        switch cInfo.eotf {
        case UInt8(FC_HDMI_EOTF_PQ.rawValue): self.eotf = .pq
        case UInt8(FC_HDMI_EOTF_HLG.rawValue): self.eotf = .hlg
        case UInt8(FC_HDMI_EOTF_SDR.rawValue): self.eotf = .bt709
        default: self.eotf = .unknown
        }
        self.metadataID = cInfo.metadata_id
        self.hasMasteringMetadata = cInfo.has_mastering_metadata
        self.maxDisplayLuminanceNits = Int(cInfo.max_display_luminance_nits)
        self.minDisplayLuminanceNits = cInfo.min_display_luminance_nits
        self.hasCLL = cInfo.has_cll
        self.maxCLLNits = Int(cInfo.max_cll_nits)
        self.maxFALLNits = Int(cInfo.max_fall_nits)
        self.displayPrimaryX = [cInfo.display_primary_x.0, cInfo.display_primary_x.1, cInfo.display_primary_x.2]
        self.displayPrimaryY = [cInfo.display_primary_y.0, cInfo.display_primary_y.1, cInfo.display_primary_y.2]
        self.whitePointX = cInfo.white_point_x
        self.whitePointY = cInfo.white_point_y
        self.rawPacket = withUnsafeBytes(of: cInfo.raw_packet) { Array($0) }
    }

    public init(rawPacket32: [UInt8]) {
        var report = [UInt8](repeating: 0, count: 33)
        report[0] = 0x00
        let copyLen = min(32, rawPacket32.count)
        for i in 0..<copyLen {
            report[i + 1] = rawPacket32[i]
        }
        var cInfo = FCHDMIHDRInfoFrame()
        _ = report.withUnsafeBufferPointer { ptr in
            fc_elgato_parse_hdr_infoframe(ptr.baseAddress, ptr.count, &cInfo)
        }
        self.init(cInfo: cInfo)
    }

    /// Big-endian 24-byte HEVC D.2.28 Mastering Display Colour Volume SEI payload if present.
    public var masteringDisplayColorVolumeData: Data? {
        guard hasMasteringMetadata,
              displayPrimaryX.count == 3,
              displayPrimaryY.count == 3,
              maxDisplayLuminanceNits > 0 else {
            return nil
        }
        var bytes = [UInt8]()
        bytes.reserveCapacity(24)
        func appendBE16(_ v: UInt16) {
            bytes.append(UInt8(v >> 8))
            bytes.append(UInt8(v & 0xFF))
        }
        func appendBE32(_ v: UInt32) {
            bytes.append(UInt8((v >> 24) & 0xFF))
            bytes.append(UInt8((v >> 16) & 0xFF))
            bytes.append(UInt8((v >> 8) & 0xFF))
            bytes.append(UInt8(v & 0xFF))
        }
        // HEVC MDCV order is G, B, R
        let order = [1, 2, 0]
        for idx in order {
            appendBE16(displayPrimaryX[idx])
            appendBE16(displayPrimaryY[idx])
        }
        appendBE16(whitePointX)
        appendBE16(whitePointY)
        appendBE32(UInt32(maxDisplayLuminanceNits) * 10_000)
        appendBE32(UInt32(max(0.0, minDisplayLuminanceNits * 10_000.0).rounded()))
        return Data(bytes)
    }

    /// Big-endian 4-byte HEVC D.2.35 Content Light Level Info SEI payload if present.
    public var contentLightLevelInfoData: Data? {
        guard hasCLL else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(4)
        let cll = UInt16(clamping: maxCLLNits)
        let fall = UInt16(clamping: maxFALLNits)
        bytes.append(UInt8(cll >> 8))
        bytes.append(UInt8(cll & 0xFF))
        bytes.append(UInt8(fall >> 8))
        bytes.append(UInt8(fall & 0xFF))
        return Data(bytes)
    }
}

public enum InputSignalOverride: String, Codable, Sendable, CaseIterable, Identifiable {
    case auto
    case forceSDR
    case forceHDR10PQ
    case forceHLG

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto (InfoFrame)"
        case .forceSDR: return "Force SDR (BT.709)"
        case .forceHDR10PQ: return "Force HDR10 (PQ)"
        case .forceHLG: return "Force HLG"
        }
    }
}

public enum DirectUSBInfoFrameState: Equatable, Sendable {
    case unavailable
    case absentSDR
    case valid(HDMIHDRInfoFrame)
}

public struct ColorDescriptor: Equatable, Sendable {
    public let primaries: TaggedValue<ColorPrimaries>
    public let transfer: TaggedValue<TransferFunction>
    public let matrix: TaggedValue<YCbCrMatrix>
    public let range: TaggedValue<ColorRange>
    public let bitDepth: Int
    public let pixelFormatFourCC: String
    public let infoFrame: HDMIHDRInfoFrame?

    public init(
        primaries: TaggedValue<ColorPrimaries>,
        transfer: TaggedValue<TransferFunction>,
        matrix: TaggedValue<YCbCrMatrix>,
        range: TaggedValue<ColorRange>,
        bitDepth: Int,
        pixelFormatFourCC: String,
        infoFrame: HDMIHDRInfoFrame? = nil
    ) {
        self.primaries = primaries
        self.transfer = transfer
        self.matrix = matrix
        self.range = range
        self.bitDepth = bitDepth
        self.pixelFormatFourCC = pixelFormatFourCC
        self.infoFrame = infoFrame
    }

    /// True only when transfer function explicitly indicates PQ or HLG.
    /// Never inferred solely from resolution, pixel format, or bit depth.
    public var isHDR: Bool {
        transfer.value.isHDR
    }

    /// True when HDR transfer function is confirmed via HDMI InfoFrame or native buffer metadata.
    public var isVerifiedHDR: Bool {
        isHDR && (transfer.provenance == .infoFrame || transfer.provenance == .measured)
    }

    public static func from(pixelBuffer: CVPixelBuffer) -> ColorDescriptor {
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let fourCC = fourCCString(fmt)
        let primariesAtt = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, nil)
        let transferAtt = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil)
        let matrixAtt = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil)

        let primaries = ColorPrimaries.from(attachment: primariesAtt)
        let transfer = TransferFunction.from(attachment: transferAtt)
        let matrix = YCbCrMatrix.from(attachment: matrixAtt)
        let range = ColorRange.from(pixelFormat: fmt)

        let bitDepth: Int
        switch fmt {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange:
            bitDepth = 10
        default:
            bitDepth = 8
        }

        return ColorDescriptor(
            primaries: TaggedValue(primaries, provenance: primaries == .unknown ? .unavailable : .measured),
            transfer: TaggedValue(transfer, provenance: transfer == .unknown ? .unavailable : .measured),
            matrix: TaggedValue(matrix, provenance: matrix == .unknown ? .unavailable : .measured),
            range: TaggedValue(range, provenance: range == .unknown ? .unavailable : .measured),
            bitDepth: bitDepth,
            pixelFormatFourCC: fourCC
        )
    }

    /// Build color descriptor for Direct USB P010 stream using live HDMI DR InfoFrame state.
    /// Explicitly tags BT.2020 primaries/matrix and limited range as `.inferred` because
    /// the Elgato HD60 X InfoFrame path does not supply AVI InfoFrame data.
    public static func fromDirectUSB(
        pixelFormat: OSType,
        bitDepth: Int,
        infoFrameState: DirectUSBInfoFrameState
    ) -> ColorDescriptor {
        let fourCC = fourCCString(pixelFormat)
        let range = ColorRange.from(pixelFormat: pixelFormat)
        switch infoFrameState {
        case .valid(let infoFrame) where infoFrame.valid && infoFrame.eotf.isHDR:
            return ColorDescriptor(
                primaries: TaggedValue(.bt2020, provenance: .inferred),
                transfer: TaggedValue(infoFrame.eotf, provenance: .infoFrame),
                matrix: TaggedValue(.bt2020NCL, provenance: .inferred),
                range: TaggedValue(range == .unknown ? .video : range, provenance: .inferred),
                bitDepth: bitDepth,
                pixelFormatFourCC: fourCC,
                infoFrame: infoFrame
            )
        case .valid(let infoFrame) where infoFrame.valid && infoFrame.eotf == .bt709:
            return ColorDescriptor(
                primaries: TaggedValue(.bt709, provenance: .inferred),
                transfer: TaggedValue(.bt709, provenance: .infoFrame),
                matrix: TaggedValue(.bt709, provenance: .inferred),
                range: TaggedValue(range == .unknown ? .video : range, provenance: .inferred),
                bitDepth: bitDepth,
                pixelFormatFourCC: fourCC,
                infoFrame: infoFrame
            )
        case .absentSDR:
            return ColorDescriptor(
                primaries: TaggedValue(.bt709, provenance: .inferred),
                transfer: TaggedValue(.bt709, provenance: .inferred),
                matrix: TaggedValue(.bt709, provenance: .inferred),
                range: TaggedValue(range == .unknown ? .video : range, provenance: .inferred),
                bitDepth: bitDepth,
                pixelFormatFourCC: fourCC,
                infoFrame: nil
            )
        case .valid(let infoFrame):
            return ColorDescriptor(
                primaries: TaggedValue(.unknown, provenance: .unavailable),
                transfer: TaggedValue(.unknown, provenance: .unavailable),
                matrix: TaggedValue(.unknown, provenance: .unavailable),
                range: TaggedValue(range, provenance: range == .unknown ? .unavailable : .inferred),
                bitDepth: bitDepth,
                pixelFormatFourCC: fourCC,
                infoFrame: infoFrame
            )
        case .unavailable:
            // InfoFrame unavailable — do NOT claim verified HDR solely from P010 bit depth.
            return ColorDescriptor(
                primaries: TaggedValue(.unknown, provenance: .unavailable),
                transfer: TaggedValue(.unknown, provenance: .unavailable),
                matrix: TaggedValue(.unknown, provenance: .unavailable),
                range: TaggedValue(range, provenance: range == .unknown ? .unavailable : .inferred),
                bitDepth: bitDepth,
                pixelFormatFourCC: fourCC,
                infoFrame: nil
            )
        }
    }

    /// Convenience wrapper preserving existing callers.
    public static func fromDirectUSB(
        pixelFormat: OSType,
        bitDepth: Int,
        infoFrame: HDMIHDRInfoFrame?
    ) -> ColorDescriptor {
        if let infoFrame {
            return fromDirectUSB(pixelFormat: pixelFormat, bitDepth: bitDepth, infoFrameState: .valid(infoFrame))
        }
        return fromDirectUSB(pixelFormat: pixelFormat, bitDepth: bitDepth, infoFrameState: .unavailable)
    }

    /// Apply a user-selected manual signal interpretation override (e.g., for consoles outputting SDR inside HDR or vice versa).
    public func applying(override: InputSignalOverride) -> ColorDescriptor {
        switch override {
        case .auto:
            return self
        case .forceSDR:
            return ColorDescriptor(
                primaries: TaggedValue(.bt709, provenance: .requested),
                transfer: TaggedValue(.bt709, provenance: .requested),
                matrix: TaggedValue(.bt709, provenance: .requested),
                range: range,
                bitDepth: bitDepth,
                pixelFormatFourCC: pixelFormatFourCC,
                infoFrame: infoFrame
            )
        case .forceHDR10PQ:
            return ColorDescriptor(
                primaries: TaggedValue(.bt2020, provenance: .requested),
                transfer: TaggedValue(.pq, provenance: .requested),
                matrix: TaggedValue(.bt2020NCL, provenance: .requested),
                range: range,
                bitDepth: bitDepth,
                pixelFormatFourCC: pixelFormatFourCC,
                infoFrame: infoFrame
            )
        case .forceHLG:
            return ColorDescriptor(
                primaries: TaggedValue(.bt2020, provenance: .requested),
                transfer: TaggedValue(.hlg, provenance: .requested),
                matrix: TaggedValue(.bt2020NCL, provenance: .requested),
                range: range,
                bitDepth: bitDepth,
                pixelFormatFourCC: pixelFormatFourCC,
                infoFrame: infoFrame
            )
        }
    }

    public static let sdrBT709 = ColorDescriptor(
        primaries: TaggedValue(.bt709, provenance: .inferred),
        transfer: TaggedValue(.bt709, provenance: .inferred),
        matrix: TaggedValue(.bt709, provenance: .inferred),
        range: TaggedValue(.video, provenance: .inferred),
        bitDepth: 8,
        pixelFormatFourCC: "420v"
    )

    public static let hdr10PQ = ColorDescriptor(
        primaries: TaggedValue(.bt2020, provenance: .inferred),
        transfer: TaggedValue(.pq, provenance: .inferred),
        matrix: TaggedValue(.bt2020NCL, provenance: .inferred),
        range: TaggedValue(.video, provenance: .inferred),
        bitDepth: 10,
        pixelFormatFourCC: "x420"
    )

    public func attach(to pixelBuffer: CVPixelBuffer) {
        if let p = primaries.value.cvAttachmentValue {
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, p, .shouldPropagate)
        }
        if let t = transfer.value.cvAttachmentValue {
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, t, .shouldPropagate)
        }
        if let m = matrix.value.cvAttachmentValue {
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, m, .shouldPropagate)
        }
        if let infoFrame {
            if let mdcv = infoFrame.masteringDisplayColorVolumeData {
                CVBufferSetAttachment(pixelBuffer, kCVImageBufferMasteringDisplayColorVolumeKey, mdcv as CFData, .shouldPropagate)
            }
            if let clli = infoFrame.contentLightLevelInfoData {
                CVBufferSetAttachment(pixelBuffer, kCVImageBufferContentLightLevelInfoKey, clli as CFData, .shouldPropagate)
            }
        }
    }
}
