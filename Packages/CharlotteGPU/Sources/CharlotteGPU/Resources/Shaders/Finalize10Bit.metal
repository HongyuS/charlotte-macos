// SPDX-License-Identifier: GPL-3.0-only

#include <metal_stdlib>
using namespace metal;

struct FinalizeParams {
    uint width;
    uint height;
    uint frameIndex;
    uint planeSalt;
    uint minVal;
    uint maxVal;
    uint enableDither;
};

static inline float pcg_uniform_01(uint3 s) {
    s = 1664525u * s + uint3(1013904223u);
    s.x += s.y * s.z;
    s.y += s.z * s.x;
    s.z += s.x * s.y;
    s ^= s >> 16u;
    s.x += s.y * s.z;
    s.y += s.z * s.x;
    s.z += s.x * s.y;
    return float(s.x >> 8u) * (1.0f / 16777216.0f);
}

/// Exact VapourSynth `std.MaskedMerge(clipa=deband, clipb=orig, mask=detailMask)`.
///
/// `mask == 0` selects `clipA` (debanded); `mask == 65535` selects `clipB` (original detail).
kernel void masked_merge_u16(
    device const uint16_t* clipA [[buffer(0)]],
    device const uint16_t* clipB [[buffer(1)]],
    device const uint16_t* mask [[buffer(2)]],
    device uint16_t* dst [[buffer(3)]],
    constant uint& count [[buffer(4)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= count) return;
    int a = int(clipA[gid]);
    int b = int(clipB[gid]);
    uint m = uint(mask[gid]);
    // VapourSynth 16-bit MaskedMerge uses exact half-up scaling across [0, 65535].
    float t = float(m) * (1.0f / 65535.0f);
    float merged = float(a) + float(b - a) * t;
    dst[gid] = uint16_t(clamp(rint(merged), 0.0f, 65535.0f));
}

/// Converts 16-bit planar YUV samples to 10-bit (`0...1023`) with optional uniform `RANDOM` dithering
/// (`vszip.Dither(RANDOM)` equivalent) and optional TV limited-range clamping (`[64, 940]` Y, `[64, 960]` UV).
kernel void finalize_u16_to_u10(
    device const uint16_t* src [[buffer(0)]],
    device uint16_t* dst [[buffer(1)]],
    constant FinalizeParams& p [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.width || gid.y >= p.height) return;
    uint idx = gid.y * p.width + gid.x;
    float scaled = float(src[idx]) * (1.0f / 64.0f);
    if (p.enableDither != 0u) {
        float noise = pcg_uniform_01(uint3(gid.x, gid.y, p.frameIndex ^ p.planeSalt)) - 0.5f;
        scaled += noise;
    }
    int quantized = int(floor(scaled + 0.5f));
    dst[idx] = uint16_t(clamp(quantized, int(p.minVal), int(p.maxVal)));
}
