import Foundation

public enum FastCaptureShaders {
    /// Complete Metal shader source compiled at runtime (works with Command Line Tools without `metal` CLI).
    public static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct RenderUniforms {
        int inputFormat;      // 0=P010 video('x420'), 1=P010 full('xf20'), 2=NV12 video('420v'), 3=NV12 full('420f'), 4=YUY2('yuvs'), 5=UYVY('2vuy'), 6=BGRA
        int ycbcrMatrix;      // 0=BT.709, 1=BT.2020 NCL, 2=BT.601
        int transferFunction; // 0=BT.709/sRGB, 1=PQ(ST2084), 2=HLG(BT.2100), 3=Linear
        int colorPrimaries;   // 0=BT.709, 1=BT.2020, 2=DisplayP3
        int outputMode;       // 0=EDR Linear Rec.2020 (nits/100), 1=ToneMapped sRGB, 2=ToneMapped BT.709
        int toneMapOperator;  // 0=BT.2390, 1=ACES Filmic, 2=Reinhard Extended
        float sourcePeakNits;
        float targetWhiteNits;
        float exposureScale;
        float srcWidth;
        float srcHeight;
        float dstScaleX;      // Aspect-fit quad scale
        float dstScaleY;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 texCoord;
    };

    vertex VertexOut fc_vertex(uint vid [[vertex_id]], constant RenderUniforms &u [[buffer(0)]]) {
        const float2 positions[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        const float2 texCoords[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0)
        };
        VertexOut out;
        out.position = float4(positions[vid].x * u.dstScaleX, positions[vid].y * u.dstScaleY, 0.0, 1.0);
        out.texCoord = texCoords[vid];
        return out;
    }

    static inline float3 ycbcrToRGB(float y, float cb, float cr, int matrix) {
        if (matrix == 1) {
            // BT.2020 NCL
            return float3(
                y + 1.4746f * cr,
                y - 0.1645531268f * cb - 0.5713531268f * cr,
                y + 1.8814f * cb
            );
        } else if (matrix == 2) {
            // BT.601
            return float3(
                y + 1.402f * cr,
                y - 0.3441362862f * cb - 0.7141362862f * cr,
                y + 1.772f * cb
            );
        } else {
            // BT.709
            return float3(
                y + 1.5748f * cr,
                y - 0.1873242729f * cb - 0.4681242729f * cr,
                y + 1.8556f * cb
            );
        }
    }

    static inline float pqEOTF(float e) {
        const float m1 = 2610.0f / 16384.0f;
        const float m2 = 2523.0f / 32.0f;
        const float c1 = 3424.0f / 4096.0f;
        const float c2 = 2413.0f / 128.0f;
        const float c3 = 2392.0f / 128.0f;
        float v = clamp(e, 0.0f, 1.0f);
        float p = pow(v, 1.0f / m2);
        float num = max(p - c1, 0.0f);
        float den = max(c2 - c3 * p, 1e-6f);
        return 10000.0f * pow(num / den, 1.0f / m1);
    }

    static inline float pqInvEOTF(float nits) {
        const float m1 = 2610.0f / 16384.0f;
        const float m2 = 2523.0f / 32.0f;
        const float c1 = 3424.0f / 4096.0f;
        const float c2 = 2413.0f / 128.0f;
        const float c3 = 2392.0f / 128.0f;
        float y = clamp(nits, 0.0f, 10000.0f) / 10000.0f;
        float p = pow(y, m1);
        return pow((c1 + c2 * p) / (1.0f + c3 * p), m2);
    }

    static inline float hlgInvOETF(float x) {
        float v = clamp(x, 0.0f, 1.0f);
        if (v <= 0.5f) {
            return (v * v) / 3.0f;
        }
        return (exp((v - 0.55991073f) / 0.17883277f) + 0.28466892f) / 12.0f;
    }

    static inline float3 srgbToLinear(float3 s) {
        float3 c = clamp(s, 0.0f, 1.0f);
        float3 lo = c / 12.92f;
        float3 hi = pow((c + 0.055f) / 1.055f, float3(2.4f));
        return select(hi, lo, c <= 0.04045f);
    }

    static inline float3 linearToSRGB(float3 l) {
        float3 c = clamp(l, 0.0f, 1.0f);
        float3 lo = c * 12.92f;
        float3 hi = 1.055f * pow(c, float3(1.0f / 2.4f)) - 0.055f;
        return select(hi, lo, c <= 0.0031308f);
    }

    static inline float3 linearToBT709(float3 l) {
        float3 c = clamp(l, 0.0f, 1.0f);
        float3 lo = c * 4.5f;
        float3 hi = 1.099f * pow(c, float3(0.45f)) - 0.099f;
        return select(hi, lo, c < 0.018f);
    }

    static inline float3 rec2020ToRec709(float3 c) {
        return float3(
             1.6604910f * c.r - 0.5876411f * c.g - 0.0728499f * c.b,
            -0.1245505f * c.r + 1.1328999f * c.g - 0.0083494f * c.b,
            -0.0181508f * c.r - 0.1005789f * c.g + 1.1187297f * c.b
        );
    }

    static inline float3 rec709ToRec2020(float3 c) {
        return float3(
            0.6274040f * c.r + 0.3292820f * c.g + 0.0433136f * c.b,
            0.0690970f * c.r + 0.9195400f * c.g + 0.0113612f * c.b,
            0.0163916f * c.r + 0.0880132f * c.g + 0.8955950f * c.b
        );
    }

    static inline float3 p3ToRec709(float3 c) {
        return float3(
             1.2249401f * c.r - 0.2249401f * c.g,
            -0.0420569f * c.r + 1.0420569f * c.g,
            -0.0196376f * c.r - 0.0786361f * c.g + 1.0982737f * c.b
        );
    }

    static inline float bt2390Map(float nits, float sourcePeakNits, float targetPeakNits) {
        float srcPeak = max(targetPeakNits, max(1.0f, sourcePeakNits));
        float maxPQ = pqInvEOTF(srcPeak);
        if (maxPQ <= 1e-6f) return 0.0f;
        float e1 = clamp(pqInvEOTF(max(nits, 0.0f)) / maxPQ, 0.0f, 1.0f);
        float maxLum = clamp(pqInvEOTF(targetPeakNits) / maxPQ, 0.0f, 1.0f);
        float ks = clamp(1.5f * maxLum - 0.5f, 0.0f, 1.0f);
        float e2 = e1;
        if (e1 > ks && ks < 0.9999f) {
            float t = clamp((e1 - ks) / (1.0f - ks), 0.0f, 1.0f);
            float t2 = t * t;
            float t3 = t2 * t;
            float h00 = 2.0f * t3 - 3.0f * t2 + 1.0f;
            float h10 = t3 - 2.0f * t2 + t;
            float h01 = -2.0f * t3 + 3.0f * t2;
            e2 = h00 * ks + h10 * (1.0f - ks) + h01 * maxLum;
        }
        return clamp(pqEOTF(e2 * maxPQ) / max(targetPeakNits, 1.0f), 0.0f, 1.0f);
    }

    static inline float3 toneMapNitsToSDRLinear(float3 rgbNits, int op, float srcPeak, float targetWhite) {
        rgbNits = max(rgbNits, float3(0.0f));
        if (op == 1) {
            // ACES Filmic
            float3 x = rgbNits / max(targetWhite, 1.0f);
            return clamp((x * (2.51f * x + 0.03f)) / (x * (2.43f * x + 0.59f) + 0.14f), 0.0f, 1.0f);
        } else if (op == 2) {
            // Reinhard Extended
            float3 x = rgbNits / max(targetWhite, 1.0f);
            float w = max(1.0f, srcPeak / max(targetWhite, 1.0f));
            float w2 = w * w;
            return clamp((x * (1.0f + x / w2)) / (1.0f + x), 0.0f, 1.0f);
        } else {
            // BT.2390 EETF on luminance with hue preservation + soft peak desaturation
            float luma = dot(rgbNits, float3(0.2627f, 0.6780f, 0.0593f));
            if (luma <= 1e-6f) return float3(0.0f);
            float mappedLuma = bt2390Map(luma, srcPeak, targetWhite);
            float scale = mappedLuma / (luma / max(targetWhite, 1.0f));
            float3 mapped = (rgbNits / max(targetWhite, 1.0f)) * scale;
            // Per-channel soft clamp if saturated highlights exceed 1.0
            float peak = max(mapped.r, max(mapped.g, mapped.b));
            if (peak > 1.0f) {
                float desat = clamp((peak - 1.0f) / 1.5f, 0.0f, 1.0f);
                mapped = mix(mapped / peak, float3(clamp(mappedLuma, 0.0f, 1.0f)), desat * 0.35f);
            }
            return clamp(mapped, 0.0f, 1.0f);
        }
    }

    static inline float3 sampleInputRGB(
        float2 uv,
        texture2d<float, access::sample> tex0,
        texture2d<float, access::sample> tex1,
        constant RenderUniforms &u
    ) {
        constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
        constexpr sampler pointSampler(filter::nearest, address::clamp_to_edge);

        if (u.inputFormat == 6) {
            return tex0.sample(linearSampler, uv).rgb;
        }

        float y = 0.0f, cb = 0.0f, cr = 0.0f;
        if (u.inputFormat == 0 || u.inputFormat == 1) {
            // P010: 10-bit code stored in MSBs of 16-bit LE word
            float yRaw = tex0.sample(linearSampler, uv).r * (65535.0f / 64.0f);
            float2 cRaw = tex1.sample(linearSampler, uv).rg * (65535.0f / 64.0f);
            if (u.inputFormat == 0) {
                // Video range (narrow)
                y = clamp((yRaw - 64.0f) / 876.0f, 0.0f, 1.0f);
                cb = (cRaw.x - 512.0f) / 896.0f;
                cr = (cRaw.y - 512.0f) / 896.0f;
            } else {
                // Full range
                y = clamp(yRaw / 1023.0f, 0.0f, 1.0f);
                cb = (cRaw.x - 512.0f) / 1023.0f;
                cr = (cRaw.y - 512.0f) / 1023.0f;
            }
        } else if (u.inputFormat == 2 || u.inputFormat == 3) {
            // NV12
            float yRaw = tex0.sample(linearSampler, uv).r;
            float2 cRaw = tex1.sample(linearSampler, uv).rg;
            if (u.inputFormat == 2) {
                y = clamp((yRaw * 255.0f - 16.0f) / 219.0f, 0.0f, 1.0f);
                cb = (cRaw.x * 255.0f - 128.0f) / 224.0f;
                cr = (cRaw.y * 255.0f - 128.0f) / 224.0f;
            } else {
                y = clamp(yRaw, 0.0f, 1.0f);
                cb = cRaw.x - 0.5f;
                cr = cRaw.y - 0.5f;
            }
        } else {
            // Packed 4:2:2 (width/2 RGBA8 texture)
            float4 pair = tex0.sample(pointSampler, uv);
            int px = int(clamp(floor(uv.x * u.srcWidth), 0.0f, u.srcWidth - 1.0f));
            bool odd = (px & 1) != 0;
            float yRaw, cbRaw, crRaw;
            if (u.inputFormat == 4) {
                // yuvs: Y0(r), U(g), Y1(b), V(a)
                yRaw = odd ? pair.b : pair.r;
                cbRaw = pair.g;
                crRaw = pair.a;
            } else {
                // 2vuy: U(r), Y0(g), V(b), Y1(a)
                yRaw = odd ? pair.a : pair.g;
                cbRaw = pair.r;
                crRaw = pair.b;
            }
            y = clamp((yRaw * 255.0f - 16.0f) / 219.0f, 0.0f, 1.0f);
            cb = (cbRaw * 255.0f - 128.0f) / 224.0f;
            cr = (crRaw * 255.0f - 128.0f) / 224.0f;
        }
        return clamp(ycbcrToRGB(y, cb, cr, u.ycbcrMatrix), 0.0f, 1.0f);
    }

    static inline float4 processPixel(
        float2 uv,
        texture2d<float, access::sample> tex0,
        texture2d<float, access::sample> tex1,
        constant RenderUniforms &u
    ) {
        float3 encoded = sampleInputRGB(uv, tex0, tex1, u);

        // Convert to display-referred linear nits (in input primaries)
        float3 linearNits;
        bool isHDRInput = (u.transferFunction == 1 || u.transferFunction == 2);

        // Exact 1:1 SDR BT.709 -> sRGB pass-through without HDR exposure distortion or double-gamma rounding
        if (!isHDRInput && u.outputMode == 1 && u.colorPrimaries == 0) {
            return float4(encoded, 1.0f);
        }

        if (u.transferFunction == 1) {
            linearNits = float3(pqEOTF(encoded.r), pqEOTF(encoded.g), pqEOTF(encoded.b));
        } else if (u.transferFunction == 2) {
            float3 scene = float3(hlgInvOETF(encoded.r), hlgInvOETF(encoded.g), hlgInvOETF(encoded.b));
            float ys = dot(scene, float3(0.2627f, 0.6780f, 0.0593f));
            float lw = max(u.sourcePeakNits, 1000.0f);
            float gamma = 1.2f + 0.42f * log10(lw / 1000.0f);
            float ootf = (ys > 1e-6f) ? pow(ys, gamma - 1.0f) : 0.0f;
            linearNits = scene * ootf * lw;
        } else if (u.transferFunction == 3) {
            linearNits = encoded * u.targetWhiteNits;
        } else {
            linearNits = srgbToLinear(encoded) * u.targetWhiteNits;
        }

        if (isHDRInput) {
            linearNits *= u.exposureScale;
        }

        if (u.outputMode == 0) {
            // EDR HDR output: linear Rec.2020 normalized to opticalOutputScale = 100 cd/m^2
            float3 rec2020Nits = linearNits;
            if (u.colorPrimaries == 0) {
                rec2020Nits = rec709ToRec2020(linearNits);
            } else if (u.colorPrimaries == 2) {
                rec2020Nits = rec709ToRec2020(p3ToRec709(linearNits));
            }
            return float4(max(rec2020Nits / 100.0f, float3(0.0f)), 1.0f);
        }

        // SDR output
        float3 sdrLinear;
        if (isHDRInput) {
            sdrLinear = toneMapNitsToSDRLinear(linearNits, u.toneMapOperator, u.sourcePeakNits, u.targetWhiteNits);
        } else {
            sdrLinear = clamp(linearNits / max(u.targetWhiteNits, 1.0f), 0.0f, 1.0f);
        }

        // Gamut convert to Rec.709 / sRGB
        if (u.colorPrimaries == 1) {
            sdrLinear = clamp(rec2020ToRec709(sdrLinear), 0.0f, 1.0f);
        } else if (u.colorPrimaries == 2) {
            sdrLinear = clamp(p3ToRec709(sdrLinear), 0.0f, 1.0f);
        }

        float3 outRGB = (u.outputMode == 2) ? linearToBT709(sdrLinear) : linearToSRGB(sdrLinear);
        return float4(outRGB, 1.0f);
    }

    fragment float4 fc_fragment(
        VertexOut in [[stage_in]],
        texture2d<float, access::sample> tex0 [[texture(0)]],
        texture2d<float, access::sample> tex1 [[texture(1)]],
        constant RenderUniforms &u [[buffer(0)]]
    ) {
        return processPixel(in.texCoord, tex0, tex1, u);
    }

    kernel void fc_tonemap_to_bgra(
        texture2d<float, access::sample> tex0 [[texture(0)]],
        texture2d<float, access::sample> tex1 [[texture(1)]],
        texture2d<float, access::write> outTex [[texture(2)]],
        constant RenderUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) {
            return;
        }
        float2 uv = (float2(gid) + 0.5f) / float2(outTex.get_width(), outTex.get_height());
        float4 color = processPixel(uv, tex0, tex1, u);
        outTex.write(color, gid);
    }
    """
}
