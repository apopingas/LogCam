#include <metal_stdlib>
using namespace metal;

// MARK: - Apple Log Official Transfer Curve Constants (Apple Log Profile White Paper)
// C1-continuous piecewise curve:
//   R >= Rt:       gamma * log2(R + beta) + delta
//   R0 <= R < Rt:  c * (R - R0)^2
//   R < R0:        0.0
// Normalized so 18% middle gray (R = 0.18) maps to ~0.4883 and R = 12.0 maps to 1.0.
// Continuity check at R = Rt = 0.01:
//   c * (0.01 - R0)^2 == 0.20855532
//   gamma * log2(0.01 + beta) + delta == 0.20855532

constant float kAppleLogR0    = -0.05641088f;
constant float kAppleLogRt    =  0.01f;
constant float kAppleLogC     = 47.28711236f;
constant float kAppleLogBeta  =  0.00964052f;
constant float kAppleLogGamma =  0.08550479f;
constant float kAppleLogDelta =  0.69336945f;

// MARK: - Transfer Functions

inline float linearToAppleLogChannel(float r) {
    if (r >= kAppleLogRt) {
        return kAppleLogGamma * log2(r + kAppleLogBeta) + kAppleLogDelta;
    } else if (r >= kAppleLogR0) {
        float d = r - kAppleLogR0;
        return kAppleLogC * d * d;
    } else {
        return 0.0f;
    }
}

inline float3 linearToAppleLog(float3 rgb) {
    return float3(
        linearToAppleLogChannel(rgb.r),
        linearToAppleLogChannel(rgb.g),
        linearToAppleLogChannel(rgb.b)
    );
}

inline float rec709ToLinearChannel(float v) {
    float c = max(v, 0.0f);
    if (c < 0.081f) {
        return c / 4.5f;
    }
    return pow((c + 0.099f) / 1.099f, 1.0f / 0.45f);
}

inline float3 rec709ToLinear(float3 rgb) {
    return float3(
        rec709ToLinearChannel(rgb.r),
        rec709ToLinearChannel(rgb.g),
        rec709ToLinearChannel(rgb.b)
    );
}

inline float linearToRec709Channel(float v) {
    float c = clamp(v, 0.0f, 1.0f);
    if (c < 0.018f) {
        return 4.5f * c;
    }
    return 1.099f * pow(c, 0.45f) - 0.099f;
}

inline float3 linearToRec709(float3 rgb) {
    return float3(
        linearToRec709Channel(rgb.r),
        linearToRec709Channel(rgb.g),
        linearToRec709Channel(rgb.b)
    );
}

// MARK: - Uniform Structs

struct LogProcessingParams {
    uint isTenBit;          // 1 if x420 (10-bit video range in r16Unorm/rg16Unorm), 0 if 8-bit full range
    uint isBT2020;          // 1 if BT.2020 matrix, 0 if BT.709 matrix
    uint enableAppleLog;    // 1 = Apple Log curve, 0 = Rec.709 standard
    uint inputIsAlreadyLog; // 1 if sensor is already capturing native Apple Log (avoid double-log)
};

struct PreviewVertexOut {
    float4 position [[position]];
    float2 texCoord;
};

struct PreviewFragmentParams {
    float2 scale;          // Aspect-fill UV scale
    uint enableZebras;     // Optional highlight zebra overlay
    float zebraThreshold;  // Luma threshold (e.g. 0.90)
    float zebraPhase;      // Subtle animated stripe phase
};

// MARK: - YCbCr -> RGB Helper

inline float3 decodeYCbCrToRGB(float rawY, float2 rawCbCr, constant LogProcessingParams& params) {
    float y;
    float cb;
    float cr;

    if (params.isTenBit != 0) {
        // kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange stores 10-bit sample in upper 10 bits of uint16.
        // Metal normalizes uint16 by 65535.0; unshift to [0, 1] 10-bit range.
        const float unshift = 65535.0f / 65472.0f;
        float y10  = rawY * unshift;
        float cb10 = rawCbCr.x * unshift;
        float cr10 = rawCbCr.y * unshift;

        // Video range: Y in [64..940]/1023, CbCr in [64..960]/1023 centered at 512/1023.
        y  = clamp((y10  - (64.0f  / 1023.0f)) * (1023.0f / 876.0f), 0.0f, 1.0f);
        cb = (cb10 - (512.0f / 1023.0f)) * (1023.0f / 896.0f);
        cr = (cr10 - (512.0f / 1023.0f)) * (1023.0f / 896.0f);
    } else {
        // kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        y  = rawY;
        cb = rawCbCr.x - 0.5f;
        cr = rawCbCr.y - 0.5f;
    }

    float3 rgb;
    if (params.isBT2020 != 0) {
        // BT.2020 non-constant luminance
        rgb.r = y + 1.47460f * cr;
        rgb.g = y - 0.16455f * cb - 0.57135f * cr;
        rgb.b = y + 1.88140f * cb;
    } else {
        // BT.709
        rgb.r = y + 1.57480f * cr;
        rgb.g = y - 0.18732f * cb - 0.46812f * cr;
        rgb.b = y + 1.85560f * cb;
    }

    return clamp(rgb, 0.0f, 1.0f);
}

// MARK: - Compute Kernel: YCbCr Camera Buffer -> Pure Apple Log / Rec.709 RGBA Texture

kernel void ycbcrToLogKernel(
    texture2d<float, access::read>  lumaTexture   [[texture(0)]],
    texture2d<float, access::read>  chromaTexture [[texture(1)]],
    texture2d<float, access::write> outTexture    [[texture(2)]],
    constant LogProcessingParams&   params        [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outTexture.get_width() || gid.y >= outTexture.get_height()) {
        return;
    }

    float rawY = lumaTexture.read(gid).r;
    uint2 chromaCoord = uint2(gid.x >> 1, gid.y >> 1);
    float2 rawCbCr = chromaTexture.read(chromaCoord).rg;

    float3 rgb = decodeYCbCrToRGB(rawY, rawCbCr, params);

    float3 outputRGB;
    if (params.enableAppleLog != 0 && params.inputIsAlreadyLog == 0) {
        // Convert display-referred Rec.709/BT.2020 signal to linear scene-referred proxy (18% gray aligned)
        float3 linearRGB = rec709ToLinear(rgb);
        outputRGB = clamp(linearToAppleLog(linearRGB), 0.0f, 1.0f);
    } else if (params.enableAppleLog == 0 && params.inputIsAlreadyLog != 0) {
        // Optional passthrough fallback handled by LUT; leave linear/log values intact when input is native log
        outputRGB = rgb;
    } else {
        outputRGB = rgb;
    }

    outTexture.write(float4(outputRGB, 1.0f), gid);
}

// MARK: - Compute Kernel: Optional Lightweight Zebra Overlay on Preview Only

kernel void zebraOverlayKernel(
    texture2d<float, access::read_write> tex [[texture(0)]],
    constant float& threshold [[buffer(0)]],
    constant float& phase     [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= tex.get_width() || gid.y >= tex.get_height()) {
        return;
    }

    float4 color = tex.read(gid);
    float luma = dot(color.rgb, float3(0.2126f, 0.7152f, 0.0722f));

    if (luma >= threshold) {
        float stripe = fmod(float(gid.x + gid.y) * 0.12f + phase, 2.0f);
        if (stripe < 1.0f) {
            color.rgb = mix(color.rgb, float3(1.0f, 0.85f, 0.1f), 0.55f);
            tex.write(color, gid);
        }
    }
}

// MARK: - Fullscreen Quad Shaders for Zero-Overhead Metal Preview (LUT OFF path)

vertex PreviewVertexOut previewVertex(
    uint vertexID [[vertex_id]],
    constant PreviewFragmentParams& params [[buffer(0)]]
) {
    constexpr float2 positions[4] = {
        float2(-1.0f, -1.0f),
        float2( 1.0f, -1.0f),
        float2(-1.0f,  1.0f),
        float2( 1.0f,  1.0f)
    };
    constexpr float2 uvs[4] = {
        float2(0.0f, 1.0f),
        float2(1.0f, 1.0f),
        float2(0.0f, 0.0f),
        float2(1.0f, 0.0f)
    };

    PreviewVertexOut out;
    out.position = float4(positions[vertexID], 0.0f, 1.0f);
    // Aspect-fill crop centered around (0.5, 0.5)
    float2 centered = uvs[vertexID] - 0.5f;
    out.texCoord = centered * params.scale + 0.5f;
    return out;
}

fragment float4 previewFragment(
    PreviewVertexOut in [[stage_in]],
    texture2d<float, access::sample> colorTexture [[texture(0)]],
    constant PreviewFragmentParams& params [[buffer(0)]]
) {
    constexpr sampler texSampler(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float4 color = colorTexture.sample(texSampler, in.texCoord);

    if (params.enableZebras != 0) {
        float luma = dot(color.rgb, float3(0.2126f, 0.7152f, 0.0722f));
        if (luma >= params.zebraThreshold) {
            float stripe = fmod((in.position.x + in.position.y) * 0.14f + params.zebraPhase, 2.0f);
            if (stripe < 1.0f) {
                color.rgb = mix(color.rgb, float3(1.0f, 0.85f, 0.1f), 0.55f);
            }
        }
    }

    return float4(color.rgb, 1.0f);
}
