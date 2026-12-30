import Foundation
import simd

/// Pure Swift CPU reference implementations matching the Metal shader math 1:1.
public enum ToneMappingMath {
    // ST 2084 (PQ) constants per ITU-R BT.2100
    private static let m1: Double = 2610.0 / 16384.0
    private static let m2: Double = 2523.0 / 32.0
    private static let c1: Double = 3424.0 / 4096.0
    private static let c2: Double = 2413.0 / 128.0
    private static let c3: Double = 2392.0 / 128.0

    /// ST 2084 EOTF: electrical signal [0, 1] -> display luminance [0, 10000] cd/m^2.
    public static func pqEOTF(_ signal: Double) -> Double {
        let e = max(0.0, min(1.0, signal))
        let p = pow(e, 1.0 / m2)
        let num = max(p - c1, 0.0)
        let den = max(c2 - c3 * p, 1e-12)
        return 10_000.0 * pow(num / den, 1.0 / m1)
    }

    /// ST 2084 inverse EOTF: display luminance [0, 10000] cd/m^2 -> electrical signal [0, 1].
    public static func pqInverseEOTF(_ nits: Double) -> Double {
        let y = max(0.0, min(10_000.0, nits)) / 10_000.0
        let p = pow(y, m1)
        return pow((c1 + c2 * p) / (1.0 + c3 * p), m2)
    }

    /// HLG inverse OETF per ITU-R BT.2100 (signal [0, 1] -> scene linear [0, 1]).
    public static func hlgInverseOETF(_ e: Double) -> Double {
        let x = max(0.0, min(1.0, e))
        let a = 0.17883277
        let b = 0.28466892
        let c = 0.55991073
        if x <= 0.5 {
            return (x * x) / 3.0
        }
        return (exp((x - c) / a) + b) / 12.0
    }

    /// BT.2390 EETF mapping luminance in nits -> SDR linear [0, 1].
    public static func bt2390EETF(nits: Double, sourcePeakNits: Double, targetPeakNits: Double) -> Double {
        let srcPeak = max(targetPeakNits, max(1.0, sourcePeakNits))
        let maxPQ = pqInverseEOTF(srcPeak)
        guard maxPQ > 1e-6 else { return 0.0 }

        let e1 = max(0.0, min(1.0, pqInverseEOTF(max(0.0, nits)) / maxPQ))
        let maxLum = max(0.0, min(1.0, pqInverseEOTF(targetPeakNits) / maxPQ))
        let ks = max(0.0, min(1.0, 1.5 * maxLum - 0.5))

        let e2: Double
        if e1 <= ks || ks >= 0.9999 {
            e2 = e1
        } else {
            let t = max(0.0, min(1.0, (e1 - ks) / (1.0 - ks)))
            let t2 = t * t
            let t3 = t2 * t
            let h00 = 2.0 * t3 - 3.0 * t2 + 1.0
            let h10 = t3 - 2.0 * t2 + t
            let h01 = -2.0 * t3 + 3.0 * t2
            let h11 = t3 - t2
            e2 = h00 * ks + h10 * (1.0 - ks) + h01 * maxLum + h11 * 0.0
        }
        let mappedNits = pqEOTF(e2 * maxPQ)
        return max(0.0, min(1.0, mappedNits / max(1.0, targetPeakNits)))
    }

    /// ACES Filmic (Narkowicz approximation) on normalized linear RGB.
    public static func acesFilmic(_ x: Double) -> Double {
        let v = max(0.0, x)
        let a = 2.51
        let b = 0.03
        let c = 2.43
        let d = 0.59
        let e = 0.14
        return max(0.0, min(1.0, (v * (a * v + b)) / (v * (c * v + d) + e)))
    }

    /// Reinhard Extended tone mapping with white point L_white.
    public static func reinhardExtended(_ x: Double, whitePoint: Double) -> Double {
        let v = max(0.0, x)
        let w2 = max(1.0, whitePoint * whitePoint)
        return max(0.0, min(1.0, (v * (1.0 + v / w2)) / (1.0 + v)))
    }

    public static func toneMapLuminance(
        nits: Double,
        config: ToneMappingConfig,
        infoFrame: HDMIHDRInfoFrame? = nil
    ) -> Double {
        let exposedNits = max(0.0, nits) * pow(2.0, config.exposureEV)
        let sourcePeak = config.effectiveSourcePeakNits(infoFrame: infoFrame)
        let targetWhite = config.targetSDRWhiteNits

        switch config.operator.resolvedOperator {
        case .bt2390, .auto:
            return bt2390EETF(nits: exposedNits, sourcePeakNits: sourcePeak, targetPeakNits: targetWhite)
        case .acesFilmic:
            return acesFilmic(exposedNits / targetWhite)
        case .reinhardExtended:
            return reinhardExtended(exposedNits / targetWhite, whitePoint: sourcePeak / targetWhite)
        }
    }

    /// Linear Rec.2020 -> Linear Rec.709 matrix.
    public static func rec2020ToRec709(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3<Double>(
            1.6604910 * rgb.x - 0.5876411 * rgb.y - 0.0728499 * rgb.z,
            -0.1245505 * rgb.x + 1.1328999 * rgb.y - 0.0083494 * rgb.z,
            -0.0181508 * rgb.x - 0.1005789 * rgb.y + 1.1187297 * rgb.z
        )
    }

    /// sRGB OETF (linear [0, 1] -> encoded [0, 1]).
    public static func linearToSRGB(_ linear: Double) -> Double {
        let c = max(0.0, min(1.0, linear))
        if c <= 0.0031308 {
            return 12.92 * c
        }
        return 1.055 * pow(c, 1.0 / 2.4) - 0.055
    }

    /// BT.709 OETF (linear [0, 1] -> encoded [0, 1]).
    public static func linearToBT709(_ linear: Double) -> Double {
        let c = max(0.0, min(1.0, linear))
        if c < 0.018 {
            return 4.5 * c
        }
        return 1.099 * pow(c, 0.45) - 0.099
    }

    /// Convert a 10-bit PQ video-range code [64..940] to linear nits.
    public static func pq10VideoCodeToNits(_ code10: Int) -> Double {
        let normalized = max(0.0, min(1.0, Double(code10 - 64) / 876.0))
        return pqEOTF(normalized)
    }

    /// Convert linear nits to a 10-bit PQ video-range code [64..940].
    public static func nitsToPQ10VideoCode(_ nits: Double) -> UInt16 {
        let pq = pqInverseEOTF(nits)
        let code = Int((64.0 + 876.0 * pq).rounded())
        return UInt16(max(0, min(1023, code)))
    }
}
