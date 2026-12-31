// SPDX-License-Identifier: GPL-3.0-only

#include <metal_stdlib>
using namespace metal;

struct PlaceboDebandParams {
    uint width;
    uint height;
    uint iterations;
    uint frameIndex;
    float radius;
    float threshold;
    float grain;
};

/// Exact PCG3D hash from `libplacebo` (`src/shaders.c:sh_prng`).
static inline float3 libplacebo_prng(thread uint3& s) {
    s = 1664525u * s + uint3(1013904223u);
    s.x += s.y * s.z;
    s.y += s.z * s.x;
    s.z += s.x * s.y;
    s ^= s >> 16u;
    s.x += s.y * s.z;
    s.y += s.z * s.x;
    s.z += s.x * s.y;
    return float3(s >> 8u) * (1.0f / 16777216.0f);
}

/// Faithful Metal port of `libplacebo` `pl_shader_deband` (`src/shaders/sampling.c`).
///
/// Samples 4 symmetric bilinear taps per iteration at pseudo-random `(dist, angle)` offsets
/// and replaces the current pixel with the 4-tap average when `|res - avg| <= (threshold / 1000.0) / i`.
kernel void placebo_deband_r16unorm(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    texture2d<float, access::write> dstTex [[texture(1)]],
    constant PlaceboDebandParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.width || gid.y >= p.height) return;

    constexpr sampler linearClamp(
        coord::normalized,
        address::clamp_to_edge,
        filter::linear
    );

    float2 pt = float2(1.0f / float(p.width), 1.0f / float(p.height));
    float2 pos = (float2(gid) + 0.5f) * pt;

    float res = srcTex.sample(linearClamp, pos, level(0.0f)).r;
    uint3 state = uint3(gid.x, gid.y, p.frameIndex);

    // libplacebo measures threshold in 1000ths of the normalized signal range.
    float baseThreshold = p.threshold * 0.001f;

    for (uint i = 1u; i <= p.iterations; ++i) {
        float3 rnd = libplacebo_prng(state);
        float dist = rnd.x * (float(i) * p.radius);
        float angle = rnd.y * (2.0f * M_PI_F);
        float2 d = dist * float2(cos(angle), sin(angle));

        float avg = 0.0f;
        avg += srcTex.sample(linearClamp, pos + pt * float2(+d.x, +d.y), level(0.0f)).r;
        avg += srcTex.sample(linearClamp, pos + pt * float2(-d.x, +d.y), level(0.0f)).r;
        avg += srcTex.sample(linearClamp, pos + pt * float2(-d.x, -d.y), level(0.0f)).r;
        avg += srcTex.sample(linearClamp, pos + pt * float2(+d.x, -d.y), level(0.0f)).r;
        avg *= 0.25f;

        float diff = abs(res - avg);
        float bound = baseThreshold / float(i);
        res = (diff > bound) ? res : avg;
    }

    if (p.grain > 0.0f) {
        float3 rnd = libplacebo_prng(state);
        float grainScale = p.grain * 0.001f;
        float strength = min(min(res, 1.0f - res), grainScale);
        res = clamp(res + strength * (rnd.x - 0.5f) * 2.0f, 0.0f, 1.0f);
    }

    dstTex.write(float4(clamp(res, 0.0f, 1.0f), 0.0f, 0.0f, 1.0f), gid);
}
