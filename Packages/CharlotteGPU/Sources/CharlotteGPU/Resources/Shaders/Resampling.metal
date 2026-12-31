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
    uint srcOffset;
    float offset;
    float scale;
};

struct Promote16Params {
    uint count;
    uint srcOffset;
    uint isFullRange; // 0 = limited, 1 = full
    uint isChroma;    // 0 = luma, 1 = chroma
};

struct TileCopyParams {
    uint srcWidth;
    uint dstWidth;
    uint srcX0;
    uint srcY0;
    uint dstX0;
    uint dstY0;
    uint copyWidth;
    uint copyHeight;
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

kernel void copy_u16(
    device const uint16_t* src [[buffer(0)]],
    device uint16_t* dst [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= count) return;
    dst[gid] = src[gid];
}

/// Bit-exact GPU port of `YUV420Frame.promotedTo16Bit()` for 8-bit (`yuv420p8`) planes.
kernel void promote_u8_to_u16(
    device const uint8_t* src [[buffer(0)]],
    device uint16_t* dst [[buffer(1)]],
    constant Promote16Params& p [[buffer(2)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= p.count) return;
    uint v = uint(src[p.srcOffset + gid]);
    if (p.isFullRange == 0u) {
        dst[gid] = uint16_t(v << 8u);
    } else if (p.isChroma == 0u) {
        dst[gid] = uint16_t((v << 8u) | v);
    } else {
        int scaled = (int(v) - 128) * 257 + 32768;
        dst[gid] = uint16_t(clamp(scaled, 0, 65535));
    }
}

/// Bit-exact GPU port of `YUV420Frame.promotedTo16Bit()` for 10-bit (`yuv420p10`) planes.
kernel void promote_u10_to_u16(
    device const uint16_t* src [[buffer(0)]],
    device uint16_t* dst [[buffer(1)]],
    constant Promote16Params& p [[buffer(2)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= p.count) return;
    uint v = min(uint(src[p.srcOffset + gid]), 1023u);
    if (p.isFullRange == 0u) {
        dst[gid] = uint16_t(v << 6u);
    } else if (p.isChroma == 0u) {
        dst[gid] = uint16_t((v * 65535u + 511u) / 1023u);
    } else {
        // Exact integer equivalent of floor((Double(v) - 512.0) * (65535.0 / 1023.0) + 32768.0 + 0.5),
        // using 65535 / 1023 == 21845 / 341 (exact, odd denominator => no half-integer ties).
        int num = (int(v) - 512) * 21845 + 32768 * 341;
        int res = (num <= 0) ? 0 : ((num + 170) / 341);
        dst[gid] = uint16_t(clamp(res, 0, 65535));
    }
}

kernel void normalize_u8_to_f32(
    device const uint8_t* src [[buffer(0)]],
    device float* dst [[buffer(1)]],
    constant NormalizePlaneParams& p [[buffer(2)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= p.count) return;
    dst[gid] = (float(src[p.srcOffset + gid]) - p.offset) * p.scale;
}

kernel void normalize_u16_to_f32_scaled(
    device const uint16_t* src [[buffer(0)]],
    device float* dst [[buffer(1)]],
    constant NormalizePlaneParams& p [[buffer(2)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= p.count) return;
    dst[gid] = (float(src[p.srcOffset + gid]) - p.offset) * p.scale;
}

kernel void normalize_u8_to_f16(
    device const uint8_t* src [[buffer(0)]],
    device half* dst [[buffer(1)]],
    constant NormalizePlaneParams& p [[buffer(2)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= p.count) return;
    float v = (float(src[p.srcOffset + gid]) - p.offset) * p.scale;
    dst[gid] = half(v);
}

kernel void normalize_u16_to_f16_scaled(
    device const uint16_t* src [[buffer(0)]],
    device half* dst [[buffer(1)]],
    constant NormalizePlaneParams& p [[buffer(2)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= p.count) return;
    float v = (float(src[p.srcOffset + gid]) - p.offset) * p.scale;
    dst[gid] = half(v);
}

kernel void convert_f32_to_f16(
    device const float* src [[buffer(0)]],
    device half* dst [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= count) return;
    dst[gid] = half(src[gid]);
}

kernel void convert_f16_to_f32(
    device const half* src [[buffer(0)]],
    device float* dst [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= count) return;
    dst[gid] = float(src[gid]);
}

kernel void copy_tile_f32(
    device const float* src [[buffer(0)]],
    device float* dst [[buffer(1)]],
    constant TileCopyParams& p [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.copyWidth || gid.y >= p.copyHeight) return;
    uint srcIdx = (p.srcY0 + gid.y) * p.srcWidth + (p.srcX0 + gid.x);
    uint dstIdx = (p.dstY0 + gid.y) * p.dstWidth + (p.dstX0 + gid.x);
    dst[dstIdx] = src[srcIdx];
}

kernel void copy_tile_f16(
    device const half* src [[buffer(0)]],
    device half* dst [[buffer(1)]],
    constant TileCopyParams& p [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.copyWidth || gid.y >= p.copyHeight) return;
    uint srcIdx = (p.srcY0 + gid.y) * p.srcWidth + (p.srcX0 + gid.x);
    uint dstIdx = (p.dstY0 + gid.y) * p.dstWidth + (p.dstX0 + gid.x);
    dst[dstIdx] = src[srcIdx];
}

kernel void stitch_tile_f16_to_f32(
    device const half* src [[buffer(0)]],
    device float* dst [[buffer(1)]],
    constant TileCopyParams& p [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.copyWidth || gid.y >= p.copyHeight) return;
    uint srcIdx = (p.srcY0 + gid.y) * p.srcWidth + (p.srcX0 + gid.x);
    uint dstIdx = (p.dstY0 + gid.y) * p.dstWidth + (p.dstX0 + gid.x);
    dst[dstIdx] = float(src[srcIdx]);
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
