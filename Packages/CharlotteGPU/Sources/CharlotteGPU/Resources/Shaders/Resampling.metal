// SPDX-License-Identifier: GPL-3.0-only

#include <metal_stdlib>
using namespace metal;

struct LanczosParams {
    uint srcWidth;
    uint srcHeight;
    uint dstWidth;
    uint dstHeight;
    /// Sub-pixel alignment offset (`0.5` for center-sited luma & vertical chroma,
    /// `0.25` for MPEG-2 left-sited horizontal 4:2:0 chroma).
    float sitingOffset;
};

struct NormalizePlaneParams {
    uint count;
    float offset;
    float scale;
};

static inline int clamp_coord(int idx, int len) {
    return min(max(idx, 0), len - 1);
}

static inline float sinc(float x) {
    float ax = abs(x);
    if (ax < 1e-6f) return 1.0f;
    float pix = M_PI_F * x;
    return sin(pix) / pix;
}

static inline float lanczos3_weight(float x) {
    float ax = abs(x);
    if (ax >= 3.0f) return 0.0f;
    return sinc(ax) * sinc(ax * (1.0f / 3.0f));
}

kernel void normalize_u8_to_f32(
    device const uint8_t* src [[buffer(0)]],
    device float* dst [[buffer(1)]],
    constant NormalizePlaneParams& p [[buffer(2)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= p.count) return;
    dst[gid] = (float(src[gid]) - p.offset) * p.scale;
}

kernel void normalize_u16_to_f32_scaled(
    device const uint16_t* src [[buffer(0)]],
    device float* dst [[buffer(1)]],
    constant NormalizePlaneParams& p [[buffer(2)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= p.count) return;
    dst[gid] = (float(src[gid]) - p.offset) * p.scale;
}

kernel void lanczos3_f32_h(
    device const float* src [[buffer(0)]],
    device float* dst [[buffer(1)]],
    constant LanczosParams& p [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.dstWidth || gid.y >= p.srcHeight) return;
    int sw = int(p.srcWidth);
    float ratio = float(p.srcWidth) / float(p.dstWidth);
    float scale = max(1.0f, ratio);
    float support = 3.0f * scale;
    float center = (float(gid.x) + p.sitingOffset) * ratio - p.sitingOffset;
    int left = int(ceil(center - support));
    int right = int(floor(center + support));
    int row = int(gid.y) * sw;

    float sum = 0.0f;
    float wsum = 0.0f;
    for (int sx = left; sx <= right; ++sx) {
        float wt = lanczos3_weight((float(sx) - center) / scale);
        if (wt != 0.0f) {
            sum += src[row + clamp_coord(sx, sw)] * wt;
            wsum += wt;
        }
    }
    dst[gid.y * p.dstWidth + gid.x] = (wsum != 0.0f) ? (sum / wsum) : src[row + clamp_coord(int(rint(center)), sw)];
}

kernel void lanczos3_f32_v(
    device const float* src [[buffer(0)]],
    device float* dst [[buffer(1)]],
    constant LanczosParams& p [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.dstWidth || gid.y >= p.dstHeight) return;
    int sh = int(p.srcHeight);
    float ratio = float(p.srcHeight) / float(p.dstHeight);
    float scale = max(1.0f, ratio);
    float support = 3.0f * scale;
    float center = (float(gid.y) + p.sitingOffset) * ratio - p.sitingOffset;
    int top = int(ceil(center - support));
    int bottom = int(floor(center + support));

    float sum = 0.0f;
    float wsum = 0.0f;
    for (int sy = top; sy <= bottom; ++sy) {
        float wt = lanczos3_weight((float(sy) - center) / scale);
        if (wt != 0.0f) {
            sum += src[uint(clamp_coord(sy, sh)) * p.dstWidth + gid.x] * wt;
            wsum += wt;
        }
    }
    dst[gid.y * p.dstWidth + gid.x] = (wsum != 0.0f) ? (sum / wsum) : src[uint(clamp_coord(int(rint(center)), sh)) * p.dstWidth + gid.x];
}

kernel void quantize_f32_to_u10_round(
    device const float* src [[buffer(0)]],
    device uint16_t* dst [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= count) return;
    dst[gid] = uint16_t(clamp(int(floor(src[gid] + 0.5f)), 0, 1023));
}
