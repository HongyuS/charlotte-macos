// SPDX-License-Identifier: GPL-3.0-only

#include <metal_stdlib>
using namespace metal;

struct LanczosParams {
    uint srcWidth;
    uint srcHeight;
    uint dstWidth;
    uint dstHeight;
    /// Sub-pixel alignment offset of the source grid (`0.5` center-sited, `0.25` MPEG-2 left-sited).
    float srcOffset;
    /// Sub-pixel alignment offset of the destination grid (`0.5` center-sited, `0.25` MPEG-2 left-sited).
    float dstOffset;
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
    uint channels;
};

struct ChromaCNNInputParams {
    uint lumaWidth;
    uint lumaHeight;
    uint chromaWidth;
    uint chromaHeight;
    uint ySrcOffset;
    uint uSrcOffset;
    uint vSrcOffset;
    float yOffset;
    float yScale;
    float uvMidpoint;
    float uvScale;
    uint convert601To709;
};

struct ChromaCNNOutputParams {
    uint count;
    float uvOutScale;
    uint convert709To601;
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
    uint ch = p.channels;
    uint srcBase = ((p.srcY0 + gid.y) * p.srcWidth + (p.srcX0 + gid.x)) * ch;
    uint dstBase = ((p.dstY0 + gid.y) * p.dstWidth + (p.dstX0 + gid.x)) * ch;
    for (uint c = 0u; c < ch; ++c) {
        dst[dstBase + c] = src[srcBase + c];
    }
}

kernel void copy_tile_f16(
    device const half* src [[buffer(0)]],
    device half* dst [[buffer(1)]],
    constant TileCopyParams& p [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.copyWidth || gid.y >= p.copyHeight) return;
    uint ch = p.channels;
    uint srcBase = ((p.srcY0 + gid.y) * p.srcWidth + (p.srcX0 + gid.x)) * ch;
    uint dstBase = ((p.dstY0 + gid.y) * p.dstWidth + (p.dstX0 + gid.x)) * ch;
    for (uint c = 0u; c < ch; ++c) {
        dst[dstBase + c] = src[srcBase + c];
    }
}

kernel void stitch_tile_f16_to_f32(
    device const half* src [[buffer(0)]],
    device float* dst [[buffer(1)]],
    constant TileCopyParams& p [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.copyWidth || gid.y >= p.copyHeight) return;
    uint ch = p.channels;
    uint srcBase = ((p.srcY0 + gid.y) * p.srcWidth + (p.srcX0 + gid.x)) * ch;
    uint dstBase = ((p.dstY0 + gid.y) * p.dstWidth + (p.dstX0 + gid.x)) * ch;
    for (uint c = 0u; c < ch; ++c) {
        dst[dstBase + c] = float(src[srcBase + c]);
    }
}

static inline float sample_bilinear_u8(
    device const uint8_t* plane,
    uint baseOffset,
    uint w,
    uint h,
    float fx,
    float fy
) {
    int iw = int(w);
    int ih = int(h);
    int x0 = int(floor(fx));
    int y0 = int(floor(fy));
    float tx = fx - float(x0);
    float ty = fy - float(y0);
    int cx0 = clamp_coord(x0, iw);
    int cx1 = clamp_coord(x0 + 1, iw);
    int cy0 = clamp_coord(y0, ih);
    int cy1 = clamp_coord(y0 + 1, ih);
    float p00 = float(plane[baseOffset + uint(cy0) * w + uint(cx0)]);
    float p10 = float(plane[baseOffset + uint(cy0) * w + uint(cx1)]);
    float p01 = float(plane[baseOffset + uint(cy1) * w + uint(cx0)]);
    float p11 = float(plane[baseOffset + uint(cy1) * w + uint(cx1)]);
    return mix(mix(p00, p10, tx), mix(p01, p11, tx), ty);
}

static inline float sample_bilinear_u16(
    device const uint16_t* plane,
    uint baseOffset,
    uint w,
    uint h,
    float fx,
    float fy
) {
    int iw = int(w);
    int ih = int(h);
    int x0 = int(floor(fx));
    int y0 = int(floor(fy));
    float tx = fx - float(x0);
    float ty = fy - float(y0);
    int cx0 = clamp_coord(x0, iw);
    int cx1 = clamp_coord(x0 + 1, iw);
    int cy0 = clamp_coord(y0, ih);
    int cy1 = clamp_coord(y0 + 1, ih);
    float p00 = float(plane[baseOffset + uint(cy0) * w + uint(cx0)]);
    float p10 = float(plane[baseOffset + uint(cy0) * w + uint(cx1)]);
    float p01 = float(plane[baseOffset + uint(cy1) * w + uint(cx0)]);
    float p11 = float(plane[baseOffset + uint(cy1) * w + uint(cx1)]);
    return mix(mix(p00, p10, tx), mix(p01, p11, tx), ty);
}

static inline float3 prepare_chroma_cnn_pixel(
    float yRaw,
    float uRaw,
    float vRaw,
    constant ChromaCNNInputParams& p
) {
    float y = (yRaw - p.yOffset) * p.yScale;
    float cb = (uRaw - p.uvMidpoint) * p.uvScale;
    float cr = (vRaw - p.uvMidpoint) * p.uvScale;

    float yOut = y;
    float cbOut = cb;
    float crOut = cr;
    if (p.convert601To709 != 0u) {
        // Exact SMPTE 170M (BT.601) -> BT.709 YCbCr linear matrix (shared BT.709 primaries).
        yOut  = y - 0.118187872f * cb - 0.212685072f * cr;
        cbOut =     1.018639724f * cb + 0.114617952f * cr;
        crOut =     0.075049449f * cb + 1.025327071f * cr;
    }
    return float3(
        clamp(yOut, 0.0f, 1.0f),
        clamp(cbOut + 0.5f, 0.0f, 1.0f),
        clamp(crOut + 0.5f, 0.0f, 1.0f)
    );
}

/// Builds NHWC `[1, H, W, 3]` FP32 input `[Y_709, Cb_709, Cr_709]` for `ArtCNN_R8F64_Chroma`
/// from 8-bit 4:2:0 planes using MPEG-2 left-sited bilinear chroma upsampling.
kernel void prepare_chroma_cnn_input_u8_f32(
    device const uint8_t* ySrc [[buffer(0)]],
    device const uint8_t* uSrc [[buffer(1)]],
    device const uint8_t* vSrc [[buffer(2)]],
    device float* dst [[buffer(3)]],
    constant ChromaCNNInputParams& p [[buffer(4)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.lumaWidth || gid.y >= p.lumaHeight) return;
    uint lumaIdx = gid.y * p.lumaWidth + gid.x;
    float fx = (float(gid.x) + 0.5f) * (float(p.chromaWidth) / float(p.lumaWidth)) - 0.25f;
    float fy = (float(gid.y) + 0.5f) * (float(p.chromaHeight) / float(p.lumaHeight)) - 0.5f;
    float yRaw = float(ySrc[p.ySrcOffset + lumaIdx]);
    float uRaw = sample_bilinear_u8(uSrc, p.uSrcOffset, p.chromaWidth, p.chromaHeight, fx, fy);
    float vRaw = sample_bilinear_u8(vSrc, p.vSrcOffset, p.chromaWidth, p.chromaHeight, fx, fy);
    float3 px = prepare_chroma_cnn_pixel(yRaw, uRaw, vRaw, p);
    uint dstBase = lumaIdx * 3u;
    dst[dstBase + 0u] = px.x;
    dst[dstBase + 1u] = px.y;
    dst[dstBase + 2u] = px.z;
}

kernel void prepare_chroma_cnn_input_u8_f16(
    device const uint8_t* ySrc [[buffer(0)]],
    device const uint8_t* uSrc [[buffer(1)]],
    device const uint8_t* vSrc [[buffer(2)]],
    device half* dst [[buffer(3)]],
    constant ChromaCNNInputParams& p [[buffer(4)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.lumaWidth || gid.y >= p.lumaHeight) return;
    uint lumaIdx = gid.y * p.lumaWidth + gid.x;
    float fx = (float(gid.x) + 0.5f) * (float(p.chromaWidth) / float(p.lumaWidth)) - 0.25f;
    float fy = (float(gid.y) + 0.5f) * (float(p.chromaHeight) / float(p.lumaHeight)) - 0.5f;
    float yRaw = float(ySrc[p.ySrcOffset + lumaIdx]);
    float uRaw = sample_bilinear_u8(uSrc, p.uSrcOffset, p.chromaWidth, p.chromaHeight, fx, fy);
    float vRaw = sample_bilinear_u8(vSrc, p.vSrcOffset, p.chromaWidth, p.chromaHeight, fx, fy);
    float3 px = prepare_chroma_cnn_pixel(yRaw, uRaw, vRaw, p);
    uint dstBase = lumaIdx * 3u;
    dst[dstBase + 0u] = half(px.x);
    dst[dstBase + 1u] = half(px.y);
    dst[dstBase + 2u] = half(px.z);
}

kernel void prepare_chroma_cnn_input_u16_f32(
    device const uint16_t* ySrc [[buffer(0)]],
    device const uint16_t* uSrc [[buffer(1)]],
    device const uint16_t* vSrc [[buffer(2)]],
    device float* dst [[buffer(3)]],
    constant ChromaCNNInputParams& p [[buffer(4)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.lumaWidth || gid.y >= p.lumaHeight) return;
    uint lumaIdx = gid.y * p.lumaWidth + gid.x;
    float fx = (float(gid.x) + 0.5f) * (float(p.chromaWidth) / float(p.lumaWidth)) - 0.25f;
    float fy = (float(gid.y) + 0.5f) * (float(p.chromaHeight) / float(p.lumaHeight)) - 0.5f;
    float yRaw = float(ySrc[p.ySrcOffset + lumaIdx]);
    float uRaw = sample_bilinear_u16(uSrc, p.uSrcOffset, p.chromaWidth, p.chromaHeight, fx, fy);
    float vRaw = sample_bilinear_u16(vSrc, p.vSrcOffset, p.chromaWidth, p.chromaHeight, fx, fy);
    float3 px = prepare_chroma_cnn_pixel(yRaw, uRaw, vRaw, p);
    uint dstBase = lumaIdx * 3u;
    dst[dstBase + 0u] = px.x;
    dst[dstBase + 1u] = px.y;
    dst[dstBase + 2u] = px.z;
}

kernel void prepare_chroma_cnn_input_u16_f16(
    device const uint16_t* ySrc [[buffer(0)]],
    device const uint16_t* uSrc [[buffer(1)]],
    device const uint16_t* vSrc [[buffer(2)]],
    device half* dst [[buffer(3)]],
    constant ChromaCNNInputParams& p [[buffer(4)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.lumaWidth || gid.y >= p.lumaHeight) return;
    uint lumaIdx = gid.y * p.lumaWidth + gid.x;
    float fx = (float(gid.x) + 0.5f) * (float(p.chromaWidth) / float(p.lumaWidth)) - 0.25f;
    float fy = (float(gid.y) + 0.5f) * (float(p.chromaHeight) / float(p.lumaHeight)) - 0.5f;
    float yRaw = float(ySrc[p.ySrcOffset + lumaIdx]);
    float uRaw = sample_bilinear_u16(uSrc, p.uSrcOffset, p.chromaWidth, p.chromaHeight, fx, fy);
    float vRaw = sample_bilinear_u16(vSrc, p.vSrcOffset, p.chromaWidth, p.chromaHeight, fx, fy);
    float3 px = prepare_chroma_cnn_pixel(yRaw, uRaw, vRaw, p);
    uint dstBase = lumaIdx * 3u;
    dst[dstBase + 0u] = half(px.x);
    dst[dstBase + 1u] = half(px.y);
    dst[dstBase + 2u] = half(px.z);
}

/// Unpacks NHWC `[1, H, W, 2]` FP32 `[Cb_709, Cr_709]` to planar 10-bit-scaled `U` and `V` FP32 buffers,
/// applying the exact Y-independent 2x2 BT.709 -> SMPTE 170M inverse matrix when requested.
kernel void unpack_chroma_nhwc2_f32_to_planar(
    device const float* src [[buffer(0)]],
    device float* uDst [[buffer(1)]],
    device float* vDst [[buffer(2)]],
    constant ChromaCNNOutputParams& p [[buffer(3)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= p.count) return;
    float cb709 = src[gid * 2u + 0u] - 0.5f;
    float cr709 = src[gid * 2u + 1u] - 0.5f;
    float cbOut = cb709;
    float crOut = cr709;
    if (p.convert709To601 != 0u) {
        cbOut =  0.989853808f * cb709 - 0.110652512f * cr709;
        crOut = -0.072452961f * cb709 + 0.983397823f * cr709;
    }
    uDst[gid] = cbOut * p.uvOutScale + 512.0f;
    vDst[gid] = crOut * p.uvOutScale + 512.0f;
}

kernel void unpack_chroma_nhwc2_f16_to_planar(
    device const half* src [[buffer(0)]],
    device float* uDst [[buffer(1)]],
    device float* vDst [[buffer(2)]],
    constant ChromaCNNOutputParams& p [[buffer(3)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= p.count) return;
    float cb709 = float(src[gid * 2u + 0u]) - 0.5f;
    float cr709 = float(src[gid * 2u + 1u]) - 0.5f;
    float cbOut = cb709;
    float crOut = cr709;
    if (p.convert709To601 != 0u) {
        cbOut =  0.989853808f * cb709 - 0.110652512f * cr709;
        crOut = -0.072452961f * cb709 + 0.983397823f * cr709;
    }
    uDst[gid] = cbOut * p.uvOutScale + 512.0f;
    vDst[gid] = crOut * p.uvOutScale + 512.0f;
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
    float center = (float(gid.x) + p.dstOffset) * ratio - p.srcOffset;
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
    float center = (float(gid.y) + p.dstOffset) * ratio - p.srcOffset;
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
