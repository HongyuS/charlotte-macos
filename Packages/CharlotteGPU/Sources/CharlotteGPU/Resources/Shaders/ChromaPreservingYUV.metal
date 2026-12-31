// SPDX-License-Identifier: GPL-3.0-only

#include <metal_stdlib>
using namespace metal;

struct ColorMatrixParams {
    uint count;
    float kr;
    float kb;
};

struct BicubicParams {
    uint srcWidth;
    uint srcHeight;
    uint dstWidth;
    uint dstHeight;
    /// `0.5` for center alignment, `0.25` for MPEG-2 left-sited chroma horizontal subsampling.
    float srcOffset;
    float dstOffset;
};

struct QuantizeParams {
    uint count;
    float scale;
    float offset;
    int maxValue;
};

static inline int clamp_coord(int idx, int len) {
    return min(max(idx, 0), len - 1);
}

/// Catmull-Rom bicubic kernel (`b = 0.0, c = 0.5`), matching VapourSynth `core.resize.Bicubic` default.
static inline float catrom_weight(float x) {
    float ax = abs(x);
    if (ax < 1.0f) {
        return (1.5f * ax - 2.5f) * ax * ax + 1.0f;
    } else if (ax < 2.0f) {
        return ((-0.5f * ax + 2.5f) * ax - 4.0f) * ax + 2.0f;
    }
    return 0.0f;
}

kernel void rgb_to_yuv444_f32(
    device const float* r [[buffer(0)]],
    device const float* g [[buffer(1)]],
    device const float* b [[buffer(2)]],
    device float* yOut [[buffer(3)]],
    device float* uOut [[buffer(4)]],
    device float* vOut [[buffer(5)]],
    constant ColorMatrixParams& p [[buffer(6)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= p.count) return;
    float rv = r[gid];
    float gv = g[gid];
    float bv = b[gid];
    float kg = 1.0f - p.kr - p.kb;
    float y = p.kr * rv + kg * gv + p.kb * bv;
    float u = (bv - y) / (2.0f * (1.0f - p.kb));
    float v = (rv - y) / (2.0f * (1.0f - p.kr));
    yOut[gid] = y;
    uOut[gid] = u;
    vOut[gid] = v;
}

kernel void yuv444_to_rgb_f32(
    device const float* yIn [[buffer(0)]],
    device const float* uIn [[buffer(1)]],
    device const float* vIn [[buffer(2)]],
    device float* rOut [[buffer(3)]],
    device float* gOut [[buffer(4)]],
    device float* bOut [[buffer(5)]],
    constant ColorMatrixParams& p [[buffer(6)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= p.count) return;
    float y = yIn[gid];
    float u = uIn[gid];
    float v = vIn[gid];
    float kg = 1.0f - p.kr - p.kb;
    float r = y + 2.0f * (1.0f - p.kr) * v;
    float b = y + 2.0f * (1.0f - p.kb) * u;
    float g = y - (2.0f * p.kr * (1.0f - p.kr) / kg) * v - (2.0f * p.kb * (1.0f - p.kb) / kg) * u;
    rOut[gid] = r;
    gOut[gid] = g;
    bOut[gid] = b;
}

/// Separable horizontal Catmull-Rom bicubic resampler supporting MPEG-2 left-sited 4:2:0 chroma.
///
/// Mapping: `center = (dst + dstOffset) * (srcWidth / dstWidth) - srcOffset`.
/// - Downscale 4:4:4 -> 4:2:0 left-sited H: `dstOffset = 0.25`, `srcOffset = 0.5` -> `center = 2 * dst`!
/// - Upscale   4:2:0 -> 4:4:4 left-sited H: `dstOffset = 0.5`,  `srcOffset = 0.25` -> `center = 0.5 * dst`!
/// - Vertical 4:4:4 <-> 4:2:0 (center-sited): `dstOffset = 0.5`, `srcOffset = 0.5`.
kernel void bicubic_f32_h(
    device const float* src [[buffer(0)]],
    device float* dst [[buffer(1)]],
    constant BicubicParams& p [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.dstWidth || gid.y >= p.srcHeight) return;
    int sw = int(p.srcWidth);
    float ratio = float(p.srcWidth) / float(p.dstWidth);
    float scale = max(1.0f, ratio);
    float support = 2.0f * scale;
    float center = (float(gid.x) + p.dstOffset) * ratio - p.srcOffset;
    int left = int(ceil(center - support));
    int right = int(floor(center + support));
    int row = int(gid.y) * sw;

    float sum = 0.0f;
    float wsum = 0.0f;
    for (int sx = left; sx <= right; ++sx) {
        float wt = catrom_weight((float(sx) - center) / scale);
        if (wt != 0.0f) {
            sum += src[row + clamp_coord(sx, sw)] * wt;
            wsum += wt;
        }
    }
    dst[gid.y * p.dstWidth + gid.x] = (wsum != 0.0f) ? (sum / wsum) : src[row + clamp_coord(int(rint(center)), sw)];
}

kernel void bicubic_f32_v(
    device const float* src [[buffer(0)]],
    device float* dst [[buffer(1)]],
    constant BicubicParams& p [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.dstWidth || gid.y >= p.dstHeight) return;
    int sh = int(p.srcHeight);
    float ratio = float(p.srcHeight) / float(p.dstHeight);
    float scale = max(1.0f, ratio);
    float support = 2.0f * scale;
    float center = (float(gid.y) + p.dstOffset) * ratio - p.srcOffset;
    int top = int(ceil(center - support));
    int bottom = int(floor(center + support));

    float sum = 0.0f;
    float wsum = 0.0f;
    for (int sy = top; sy <= bottom; ++sy) {
        float wt = catrom_weight((float(sy) - center) / scale);
        if (wt != 0.0f) {
            sum += src[uint(clamp_coord(sy, sh)) * p.dstWidth + gid.x] * wt;
            wsum += wt;
        }
    }
    dst[gid.y * p.dstWidth + gid.x] = (wsum != 0.0f) ? (sum / wsum) : src[uint(clamp_coord(int(rint(center)), sh)) * p.dstWidth + gid.x];
}

kernel void diff_f32(
    device const float* a [[buffer(0)]],
    device const float* b [[buffer(1)]],
    device float* dst [[buffer(2)]],
    constant uint& count [[buffer(3)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= count) return;
    dst[gid] = a[gid] - b[gid];
}

kernel void add_inplace_f32(
    device float* acc [[buffer(0)]],
    device const float* delta [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= count) return;
    acc[gid] += delta[gid];
}

kernel void quantize_f32_to_u8(
    device const float* src [[buffer(0)]],
    device uint8_t* dst [[buffer(1)]],
    constant QuantizeParams& p [[buffer(2)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= p.count) return;
    int q = int(floor(src[gid] * p.scale + p.offset + 0.5f));
    dst[gid] = uint8_t(clamp(q, 0, p.maxValue));
}

kernel void quantize_f32_to_u16(
    device const float* src [[buffer(0)]],
    device uint16_t* dst [[buffer(1)]],
    constant QuantizeParams& p [[buffer(2)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= p.count) return;
    int q = int(floor(src[gid] * p.scale + p.offset + 0.5f));
    dst[gid] = uint16_t(clamp(q, 0, p.maxValue));
}
