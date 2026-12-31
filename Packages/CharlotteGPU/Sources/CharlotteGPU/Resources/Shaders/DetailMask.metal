// SPDX-License-Identifier: GPL-3.0-only

#include <metal_stdlib>
using namespace metal;

struct PlaneSize {
    uint width;
    uint height;
};

struct GaussParams {
    uint width;
    uint height;
    float sigma;
    int radius;
};

struct ResampleParams {
    uint srcWidth;
    uint srcHeight;
    uint dstWidth;
    uint dstHeight;
    float sigma;
    int taps;
};

struct BoxBlurParams {
    uint width;
    uint height;
    int radius;
};

static inline int mirror_repeat(int idx, int len) {
    if (len <= 1) return 0;
    while (idx < 0 || idx >= len) {
        if (idx < 0) {
            idx = -1 - idx;
        } else {
            idx = 2 * len - 1 - idx;
        }
    }
    return idx;
}

static inline int clamp_coord(int idx, int len) {
    return min(max(idx, 0), len - 1);
}

// MARK: - Separable Gaussian Blur (UInt16 -> Float -> UInt16)

kernel void gauss_blur_u16_to_f32_h(
    device const uint16_t* src [[buffer(0)]],
    device float* dst [[buffer(1)]],
    constant GaussParams& p [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.width || gid.y >= p.height) return;
    int w = int(p.width);
    int x = int(gid.x);
    int row = int(gid.y) * w;
    float inv2s2 = 1.0f / (2.0f * p.sigma * p.sigma);

    float sum = 0.0f;
    float wsum = 0.0f;
    for (int k = -p.radius; k <= p.radius; ++k) {
        float wt = exp(-float(k * k) * inv2s2);
        int sx = clamp_coord(x + k, w);
        sum += float(src[row + sx]) * wt;
        wsum += wt;
    }
    dst[row + x] = sum / wsum;
}

kernel void gauss_blur_f32_to_u16_v(
    device const float* src [[buffer(0)]],
    device uint16_t* dst [[buffer(1)]],
    constant GaussParams& p [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.width || gid.y >= p.height) return;
    int w = int(p.width);
    int h = int(p.height);
    int x = int(gid.x);
    int y = int(gid.y);
    float inv2s2 = 1.0f / (2.0f * p.sigma * p.sigma);

    float sum = 0.0f;
    float wsum = 0.0f;
    for (int k = -p.radius; k <= p.radius; ++k) {
        float wt = exp(-float(k * k) * inv2s2);
        int sy = clamp_coord(y + k, h);
        sum += src[sy * w + x] * wt;
        wsum += wt;
    }
    dst[y * w + x] = uint16_t(clamp(rint(sum / wsum), 0.0f, 65535.0f));
}

// MARK: - Plane Statistics, GPU Reductions & Normalization

struct U16StatsPartial {
    uint minVal;
    uint maxVal;
    ulong sum;
};

struct DetailMaskStats {
    float minVal;
    float invRange;
    float avgNorm;
    float _pad;
};

struct ReduceCountParams {
    uint count;
    uint numGroups;
};

struct QuantileParams {
    ulong lowLimit;
    ulong highLimit;
};

/// Exact IEEE-754 round-to-nearest-even conversion of `ulong(num) / uint(den)` to `float`.
/// Matches `Float(Double(sum) / Double(count))` bit-for-bit for all `count < 2^28`.
static inline float div_u64_u32_to_f32(ulong num, uint den) {
    if (num == 0ul || den == 0u) return 0.0f;
    ulong d = ulong(den);
    ulong q = num / d;
    ulong r = num % d;

    int exp;
    ulong mant;
    ulong rem;
    if (q > 0ul) {
        exp = 31 - int(clz(uint(q)));
        uint shift = uint(23 - exp);
        ulong scaledR = r << shift;
        mant = (q << shift) + (scaledR / d);
        rem = scaledR % d;
    } else {
        exp = 0;
        ulong cur = r;
        while (cur < d) {
            cur <<= 1ul;
            exp -= 1;
        }
        ulong scaled = cur << 23ul;
        mant = scaled / d;
        rem = scaled % d;
    }

    ulong twiceRem = rem << 1ul;
    if (twiceRem > d || (twiceRem == d && (mant & 1ul) != 0ul)) {
        mant += 1ul;
        if (mant == (1ul << 24ul)) {
            mant >>= 1ul;
            exp += 1;
        }
    }

    int biasedExp = exp + 127;
    if (biasedExp <= 0) return 0.0f;
    uint bits = (uint(biasedExp) << 23u) | (uint(mant) & 0x7FFFFFu);
    return as_type<float>(bits);
}

kernel void reduce_stats_u16_part1(
    device const uint16_t* src [[buffer(0)]],
    device U16StatsPartial* partials [[buffer(1)]],
    constant ReduceCountParams& p [[buffer(2)]],
    uint tid [[thread_index_in_threadgroup]],
    uint tgId [[threadgroup_position_in_grid]],
    uint tgSize [[threads_per_threadgroup]]
) {
    uint localMin = 65535u;
    uint localMax = 0u;
    ulong localSum = 0ul;

    uint stride = p.numGroups * tgSize;
    for (uint i = tgId * tgSize + tid; i < p.count; i += stride) {
        uint v = uint(src[i]);
        localMin = min(localMin, v);
        localMax = max(localMax, v);
        localSum += ulong(v);
    }

    threadgroup uint tgMin[256];
    threadgroup uint tgMax[256];
    threadgroup ulong tgSum[256];
    tgMin[tid] = localMin;
    tgMax[tid] = localMax;
    tgSum[tid] = localSum;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (uint offset = tgSize >> 1u; offset > 0u; offset >>= 1u) {
        if (tid < offset) {
            tgMin[tid] = min(tgMin[tid], tgMin[tid + offset]);
            tgMax[tid] = max(tgMax[tid], tgMax[tid + offset]);
            tgSum[tid] += tgSum[tid + offset];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    if (tid == 0u) {
        partials[tgId] = U16StatsPartial{ tgMin[0], tgMax[0], tgSum[0] };
    }
}

kernel void reduce_stats_u16_part2(
    device const U16StatsPartial* partials [[buffer(0)]],
    device DetailMaskStats* outStats [[buffer(1)]],
    constant ReduceCountParams& p [[buffer(2)]],
    uint tid [[thread_index_in_threadgroup]],
    uint tgSize [[threads_per_threadgroup]]
) {
    uint localMin = 65535u;
    uint localMax = 0u;
    ulong localSum = 0ul;
    if (tid < p.numGroups) {
        U16StatsPartial item = partials[tid];
        localMin = item.minVal;
        localMax = item.maxVal;
        localSum = item.sum;
    }

    threadgroup uint tgMin[256];
    threadgroup uint tgMax[256];
    threadgroup ulong tgSum[256];
    tgMin[tid] = localMin;
    tgMax[tid] = localMax;
    tgSum[tid] = localSum;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (uint offset = tgSize >> 1u; offset > 0u; offset >>= 1u) {
        if (tid < offset) {
            tgMin[tid] = min(tgMin[tid], tgMin[tid + offset]);
            tgMax[tid] = max(tgMax[tid], tgMax[tid + offset]);
            tgSum[tid] += tgSum[tid + offset];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    if (tid == 0u) {
        float minF = float(tgMin[0]);
        float maxF = float(tgMax[0]);
        float avgF = div_u64_u32_to_f32(tgSum[0], p.count);
        float range = maxF - minF;
        float invRange = (range > 0.0f) ? (1.0f / range) : 0.0f;
        float avgNorm = (range > 0.0f) ? ((avgF - minF) * invRange) : 0.0f;
        outStats[0] = DetailMaskStats{ minF, invRange, avgNorm, 0.0f };
    }
}

kernel void normalize_u16_to_f32(
    device const uint16_t* src [[buffer(0)]],
    device float* dst [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    constant float2& minAndInvRange [[buffer(3)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= count) return;
    float minVal = minAndInvRange.x;
    float invRange = minAndInvRange.y;
    dst[gid] = (invRange == 0.0f) ? 0.0f : (float(src[gid]) - minVal) * invRange;
}

kernel void normalize_u16_to_f32_from_stats(
    device const uint16_t* src [[buffer(0)]],
    device float* dst [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    device const DetailMaskStats* stats [[buffer(3)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= count) return;
    DetailMaskStats st = stats[0];
    dst[gid] = (st.invRange == 0.0f) ? 0.0f : (float(src[gid]) - st.minVal) * st.invRange;
}

kernel void reduce_minmax_f32_part1(
    device const float* src [[buffer(0)]],
    device float2* partials [[buffer(1)]],
    constant ReduceCountParams& p [[buffer(2)]],
    uint tid [[thread_index_in_threadgroup]],
    uint tgId [[threadgroup_position_in_grid]],
    uint tgSize [[threads_per_threadgroup]]
) {
    float localMin = INFINITY;
    float localMax = -INFINITY;

    uint stride = p.numGroups * tgSize;
    for (uint i = tgId * tgSize + tid; i < p.count; i += stride) {
        float v = src[i];
        if (v < localMin) localMin = v;
        if (v > localMax) localMax = v;
    }

    threadgroup float tgMin[256];
    threadgroup float tgMax[256];
    tgMin[tid] = localMin;
    tgMax[tid] = localMax;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (uint offset = tgSize >> 1u; offset > 0u; offset >>= 1u) {
        if (tid < offset) {
            float oMin = tgMin[tid + offset];
            float oMax = tgMax[tid + offset];
            if (oMin < tgMin[tid]) tgMin[tid] = oMin;
            if (oMax > tgMax[tid]) tgMax[tid] = oMax;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    if (tid == 0u) {
        partials[tgId] = float2(tgMin[0], tgMax[0]);
    }
}

kernel void reduce_minmax_f32_part2(
    device const float2* partials [[buffer(0)]],
    device float2* outMinAndInvRange [[buffer(1)]],
    constant ReduceCountParams& p [[buffer(2)]],
    uint tid [[thread_index_in_threadgroup]],
    uint tgSize [[threads_per_threadgroup]]
) {
    float localMin = INFINITY;
    float localMax = -INFINITY;
    if (tid < p.numGroups) {
        float2 item = partials[tid];
        localMin = item.x;
        localMax = item.y;
    }

    threadgroup float tgMin[256];
    threadgroup float tgMax[256];
    tgMin[tid] = localMin;
    tgMax[tid] = localMax;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (uint offset = tgSize >> 1u; offset > 0u; offset >>= 1u) {
        if (tid < offset) {
            float oMin = tgMin[tid + offset];
            float oMax = tgMax[tid + offset];
            if (oMin < tgMin[tid]) tgMin[tid] = oMin;
            if (oMax > tgMax[tid]) tgMax[tid] = oMax;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    if (tid == 0u) {
        float minV = tgMin[0];
        float maxV = tgMax[0];
        float invRange = (maxV > minV) ? (1.0f / (maxV - minV)) : 0.0f;
        outMinAndInvRange[0] = float2(minV, invRange);
    }
}

kernel void zero_u32(
    device uint* dst [[buffer(0)]],
    constant uint& count [[buffer(1)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= count) return;
    dst[gid] = 0u;
}

kernel void compute_histogram_quantiles_65536(
    device const uint* hist [[buffer(0)]],
    device float2* outMinMax [[buffer(1)]],
    constant QuantileParams& p [[buffer(2)]],
    uint tid [[thread_index_in_threadgroup]]
) {
    // 256 threads, each sums 256 consecutive bins -> 65536 bins total.
    uint base = tid * 256u;
    uint chunkSum = 0u;
    for (uint j = 0u; j < 256u; ++j) {
        chunkSum += hist[base + j];
    }

    threadgroup uint chunkSums[256];
    threadgroup uint results[2];
    chunkSums[tid] = chunkSum;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tid == 0u) {
        ulong acc = 0ul;
        uint minBin = 0u;
        for (uint c = 0u; c < 256u; ++c) {
            ulong nextAcc = acc + ulong(chunkSums[c]);
            if (nextAcc > p.lowLimit) {
                uint cBase = c * 256u;
                for (uint j = 0u; j < 256u; ++j) {
                    acc += ulong(hist[cBase + j]);
                    if (acc > p.lowLimit) {
                        minBin = cBase + j;
                        break;
                    }
                }
                break;
            }
            acc = nextAcc;
        }
        results[0] = minBin;
    } else if (tid == 1u) {
        ulong acc = 0ul;
        uint maxBin = 65535u;
        for (int c = 255; c >= 0; --c) {
            ulong nextAcc = acc + ulong(chunkSums[c]);
            if (nextAcc > p.highLimit) {
                uint cBase = uint(c) * 256u;
                for (int j = 255; j >= 0; --j) {
                    acc += ulong(hist[cBase + uint(j)]);
                    if (acc > p.highLimit) {
                        maxBin = cBase + uint(j);
                        break;
                    }
                }
                break;
            }
            acc = nextAcc;
        }
        results[1] = maxBin;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tid == 0u) {
        float scale = 1.0f / 65535.0f;
        outMinMax[0] = float2(float(results[0]) * scale, float(results[1]) * scale);
    }
}

// MARK: - Fast Retinex Downscale (Bilinear) & Upscale (Gaussian sigma=0.9, taps=3)

kernel void bilinear_downscale_f32_h(
    device const float* src [[buffer(0)]],
    device float* dst [[buffer(1)]],
    constant ResampleParams& p [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.dstWidth || gid.y >= p.srcHeight) return;
    int sw = int(p.srcWidth);
    float ratio = float(p.srcWidth) / float(p.dstWidth);
    float scale = max(1.0f, ratio);
    float support = scale;
    float center = (float(gid.x) + 0.5f) * ratio - 0.5f;
    int left = int(ceil(center - support));
    int right = int(floor(center + support));
    int row = int(gid.y) * sw;

    float sum = 0.0f;
    float wsum = 0.0f;
    for (int sx = left; sx <= right; ++sx) {
        float d = abs((float(sx) - center) / scale);
        float wt = max(1.0f - d, 0.0f);
        if (wt > 0.0f) {
            sum += src[row + clamp_coord(sx, sw)] * wt;
            wsum += wt;
        }
    }
    dst[gid.y * p.dstWidth + gid.x] = (wsum > 0.0f) ? (sum / wsum) : src[row + clamp_coord(int(rint(center)), sw)];
}

kernel void bilinear_downscale_f32_v(
    device const float* src [[buffer(0)]],
    device float* dst [[buffer(1)]],
    constant ResampleParams& p [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.dstWidth || gid.y >= p.dstHeight) return;
    int sh = int(p.srcHeight);
    float ratio = float(p.srcHeight) / float(p.dstHeight);
    float scale = max(1.0f, ratio);
    float support = scale;
    float center = (float(gid.y) + 0.5f) * ratio - 0.5f;
    int top = int(ceil(center - support));
    int bottom = int(floor(center + support));

    float sum = 0.0f;
    float wsum = 0.0f;
    for (int sy = top; sy <= bottom; ++sy) {
        float d = abs((float(sy) - center) / scale);
        float wt = max(1.0f - d, 0.0f);
        if (wt > 0.0f) {
            sum += src[uint(clamp_coord(sy, sh)) * p.dstWidth + gid.x] * wt;
            wsum += wt;
        }
    }
    dst[gid.y * p.dstWidth + gid.x] = (wsum > 0.0f) ? (sum / wsum) : src[uint(clamp_coord(int(rint(center)), sh)) * p.dstWidth + gid.x];
}

kernel void gaussian_upscale_f32_h(
    device const float* src [[buffer(0)]],
    device float* dst [[buffer(1)]],
    constant ResampleParams& p [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.dstWidth || gid.y >= p.srcHeight) return;
    int sw = int(p.srcWidth);
    float ratio = float(p.srcWidth) / float(p.dstWidth);
    float scale = max(1.0f, ratio);
    float support = float(p.taps) * scale;
    float center = (float(gid.x) + 0.5f) * ratio - 0.5f;
    int left = int(ceil(center - support));
    int right = int(floor(center + support));
    float inv2s2 = 1.0f / (2.0f * p.sigma * p.sigma);
    int row = int(gid.y) * sw;

    float sum = 0.0f;
    float wsum = 0.0f;
    for (int sx = left; sx <= right; ++sx) {
        float d = (float(sx) - center) / scale;
        if (abs(d) < float(p.taps)) {
            float wt = exp(-(d * d) * inv2s2);
            sum += src[row + clamp_coord(sx, sw)] * wt;
            wsum += wt;
        }
    }
    dst[gid.y * p.dstWidth + gid.x] = (wsum > 0.0f) ? (sum / wsum) : src[row + clamp_coord(int(rint(center)), sw)];
}

kernel void gaussian_upscale_f32_v(
    device const float* src [[buffer(0)]],
    device float* dst [[buffer(1)]],
    constant ResampleParams& p [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.dstWidth || gid.y >= p.dstHeight) return;
    int sh = int(p.srcHeight);
    float ratio = float(p.srcHeight) / float(p.dstHeight);
    float scale = max(1.0f, ratio);
    float support = float(p.taps) * scale;
    float center = (float(gid.y) + 0.5f) * ratio - 0.5f;
    int top = int(ceil(center - support));
    int bottom = int(floor(center + support));
    float inv2s2 = 1.0f / (2.0f * p.sigma * p.sigma);

    float sum = 0.0f;
    float wsum = 0.0f;
    for (int sy = top; sy <= bottom; ++sy) {
        float d = (float(sy) - center) / scale;
        if (abs(d) < float(p.taps)) {
            float wt = exp(-(d * d) * inv2s2);
            sum += src[uint(clamp_coord(sy, sh)) * p.dstWidth + gid.x] * wt;
            wsum += wt;
        }
    }
    dst[gid.y * p.dstWidth + gid.x] = (wsum > 0.0f) ? (sum / wsum) : src[uint(clamp_coord(int(rint(center)), sh)) * p.dstWidth + gid.x];
}

// MARK: - Multi-Scale Retinex Combine & Quantile Stretch

kernel void msr_combine_3scale_f32(
    device const float* lumaNorm [[buffer(0)]],
    device const float* g1 [[buffer(1)]],
    device const float* g2 [[buffer(2)]],
    device float* dst [[buffer(3)]],
    constant uint& count [[buffer(4)]],
    constant float& avgNorm [[buffer(5)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= count) return;
    float x = lumaNorm[gid];
    float b1 = g1[gid];
    float b2 = g2[gid];
    float t1 = (b1 <= 0.0f) ? 1.0f : (x / b1 + 1.0f);
    float t2 = (b2 <= 0.0f) ? 1.0f : (x / b2 + 1.0f);
    float t3 = (avgNorm <= 0.0f) ? 1.0f : (x / avgNorm + 1.0f);
    float prod = max(t1 * t2 * t3, 1e-30f);
    dst[gid] = log(prod) * (1.0f / 3.0f);
}

kernel void msr_combine_3scale_f32_from_stats(
    device const float* lumaNorm [[buffer(0)]],
    device const float* g1 [[buffer(1)]],
    device const float* g2 [[buffer(2)]],
    device float* dst [[buffer(3)]],
    constant uint& count [[buffer(4)]],
    device const DetailMaskStats* stats [[buffer(5)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= count) return;
    float avgNorm = stats[0].avgNorm;
    float x = lumaNorm[gid];
    float b1 = g1[gid];
    float b2 = g2[gid];
    float t1 = (b1 <= 0.0f) ? 1.0f : (x / b1 + 1.0f);
    float t2 = (b2 <= 0.0f) ? 1.0f : (x / b2 + 1.0f);
    float t3 = (avgNorm <= 0.0f) ? 1.0f : (x / avgNorm + 1.0f);
    float prod = max(t1 * t2 * t3, 1e-30f);
    dst[gid] = log(prod) * (1.0f / 3.0f);
}

kernel void normalize_and_histogram_f32(
    device float* msr [[buffer(0)]],
    device atomic_uint* histogram [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    constant float2& minAndInvRange [[buffer(3)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= count) return;
    float v = (minAndInvRange.y == 0.0f) ? 0.0f : (msr[gid] - minAndInvRange.x) * minAndInvRange.y;
    v = clamp(v, 0.0f, 1.0f);
    msr[gid] = v;
    uint bin = min(uint(v * 65535.0f + 0.5f), 65535u);
    atomic_fetch_add_explicit(&histogram[bin], 1u, memory_order_relaxed);
}

kernel void normalize_and_histogram_f32_from_stats(
    device float* msr [[buffer(0)]],
    device atomic_uint* histogram [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    device const float2* minAndInvRangeBuf [[buffer(3)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= count) return;
    float2 minAndInvRange = minAndInvRangeBuf[0];
    float v = (minAndInvRange.y == 0.0f) ? 0.0f : (msr[gid] - minAndInvRange.x) * minAndInvRange.y;
    v = clamp(v, 0.0f, 1.0f);
    msr[gid] = v;
    uint bin = min(uint(v * 65535.0f + 0.5f), 65535u);
    atomic_fetch_add_explicit(&histogram[bin], 1u, memory_order_relaxed);
}

kernel void quantile_stretch_f32_to_u16(
    device const float* msrNorm [[buffer(0)]],
    device uint16_t* dst [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    constant float2& psmMinMax [[buffer(3)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= count) return;
    float lo = psmMinMax.x;
    float hi = psmMinMax.y;
    float x = msrNorm[gid];
    float bal = (hi <= lo) ? x : (x - lo) / (hi - lo);
    dst[gid] = uint16_t(clamp(rint(bal * 65535.0f), 0.0f, 65535.0f));
}

kernel void quantile_stretch_f32_to_u16_from_buf(
    device const float* msrNorm [[buffer(0)]],
    device uint16_t* dst [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    device const float2* psmMinMaxBuf [[buffer(3)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= count) return;
    float2 psmMinMax = psmMinMaxBuf[0];
    float lo = psmMinMax.x;
    float hi = psmMinMax.y;
    float x = msrNorm[gid];
    float bal = (hi <= lo) ? x : (x - lo) / (hi - lo);
    dst[gid] = uint16_t(clamp(rint(bal * 65535.0f), 0.0f, 65535.0f));
}

// MARK: - Detail Mask Morphology, Prewitt, BoxBlur & RemoveGrain Mode 17

kernel void sub_saturate_u16(
    device const uint16_t* a [[buffer(0)]],
    device const uint16_t* b [[buffer(1)]],
    device uint16_t* dst [[buffer(2)]],
    constant uint& count [[buffer(3)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= count) return;
    int diff = int(a[gid]) - int(b[gid]);
    dst[gid] = uint16_t(max(diff, 0));
}

kernel void deflate_3x3_u16(
    device const uint16_t* src [[buffer(0)]],
    device uint16_t* dst [[buffer(1)]],
    constant PlaneSize& s [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= s.width || gid.y >= s.height) return;
    int w = int(s.width);
    int h = int(s.height);
    int x = int(gid.x);
    int y = int(gid.y);
    int xm = max(x - 1, 0), xp = min(x + 1, w - 1);
    int ym = max(y - 1, 0), yp = min(y + 1, h - 1);

    uint sum =
        uint(src[ym * w + xm]) + uint(src[ym * w + x]) + uint(src[ym * w + xp]) +
        uint(src[y  * w + xm])                         + uint(src[y  * w + xp]) +
        uint(src[yp * w + xm]) + uint(src[yp * w + x]) + uint(src[yp * w + xp]);
    uint avg = (sum + 4u) >> 3;
    uint center = uint(src[y * w + x]);
    dst[y * w + x] = uint16_t(min(center, avg));
}

kernel void inflate_3x3_u16(
    device const uint16_t* src [[buffer(0)]],
    device uint16_t* dst [[buffer(1)]],
    constant PlaneSize& s [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= s.width || gid.y >= s.height) return;
    int w = int(s.width);
    int h = int(s.height);
    int x = int(gid.x);
    int y = int(gid.y);
    int xm = max(x - 1, 0), xp = min(x + 1, w - 1);
    int ym = max(y - 1, 0), yp = min(y + 1, h - 1);

    uint sum =
        uint(src[ym * w + xm]) + uint(src[ym * w + x]) + uint(src[ym * w + xp]) +
        uint(src[y  * w + xm])                         + uint(src[y  * w + xp]) +
        uint(src[yp * w + xm]) + uint(src[yp * w + x]) + uint(src[yp * w + xp]);
    uint avg = (sum + 4u) >> 3;
    uint center = uint(src[y * w + x]);
    dst[y * w + x] = uint16_t(max(center, avg));
}

kernel void box_blur_u16_h(
    device const uint16_t* src [[buffer(0)]],
    device uint16_t* dst [[buffer(1)]],
    constant BoxBlurParams& p [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.width || gid.y >= p.height) return;
    int w = int(p.width);
    int x = int(gid.x);
    int row = int(gid.y) * w;
    uint sum = 0u;
    int kSize = 2 * p.radius + 1;
    for (int k = -p.radius; k <= p.radius; ++k) {
        sum += uint(src[row + mirror_repeat(x + k, w)]);
    }
    dst[row + x] = uint16_t((sum + uint(kSize / 2)) / uint(kSize));
}

kernel void box_blur_u16_v(
    device const uint16_t* src [[buffer(0)]],
    device uint16_t* dst [[buffer(1)]],
    constant BoxBlurParams& p [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.width || gid.y >= p.height) return;
    int w = int(p.width);
    int h = int(p.height);
    int x = int(gid.x);
    int y = int(gid.y);
    uint sum = 0u;
    int kSize = 2 * p.radius + 1;
    for (int k = -p.radius; k <= p.radius; ++k) {
        sum += uint(src[mirror_repeat(y + k, h) * w + x]);
    }
    dst[y * w + x] = uint16_t((sum + uint(kSize / 2)) / uint(kSize));
}

kernel void max_and_binarize_u16(
    device const uint16_t* a [[buffer(0)]],
    device const uint16_t* b [[buffer(1)]],
    device uint16_t* dst [[buffer(2)]],
    constant uint& count [[buffer(3)]],
    constant uint& threshold [[buffer(4)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= count) return;
    uint v = max(uint(a[gid]), uint(b[gid]));
    dst[gid] = (v < threshold) ? 0u : 65535u;
}

kernel void binarize_u16(
    device const uint16_t* src [[buffer(0)]],
    device uint16_t* dst [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    constant uint& threshold [[buffer(3)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= count) return;
    dst[gid] = (uint(src[gid]) < threshold) ? 0u : 65535u;
}

kernel void maximum_3x3_u16(
    device const uint16_t* src [[buffer(0)]],
    device uint16_t* dst [[buffer(1)]],
    constant PlaneSize& s [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= s.width || gid.y >= s.height) return;
    int w = int(s.width);
    int h = int(s.height);
    int x = int(gid.x);
    int y = int(gid.y);
    int xm = max(x - 1, 0), xp = min(x + 1, w - 1);
    int ym = max(y - 1, 0), yp = min(y + 1, h - 1);

    uint16_t m = src[ym * w + xm];
    m = max(m, src[ym * w + x]);
    m = max(m, src[ym * w + xp]);
    m = max(m, src[y  * w + xm]);
    m = max(m, src[y  * w + x]);
    m = max(m, src[y  * w + xp]);
    m = max(m, src[yp * w + xm]);
    m = max(m, src[yp * w + x]);
    m = max(m, src[yp * w + xp]);
    dst[y * w + x] = m;
}

kernel void minimum_3x3_u16(
    device const uint16_t* src [[buffer(0)]],
    device uint16_t* dst [[buffer(1)]],
    constant PlaneSize& s [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= s.width || gid.y >= s.height) return;
    int w = int(s.width);
    int h = int(s.height);
    int x = int(gid.x);
    int y = int(gid.y);
    int xm = max(x - 1, 0), xp = min(x + 1, w - 1);
    int ym = max(y - 1, 0), yp = min(y + 1, h - 1);

    uint16_t m = src[ym * w + xm];
    m = min(m, src[ym * w + x]);
    m = min(m, src[ym * w + xp]);
    m = min(m, src[y  * w + xm]);
    m = min(m, src[y  * w + x]);
    m = min(m, src[y  * w + xp]);
    m = min(m, src[yp * w + xm]);
    m = min(m, src[yp * w + x]);
    m = min(m, src[yp * w + xp]);
    dst[y * w + x] = m;
}

/// Computes `Prewitt.edgemask(clip_y, brz1, brz1)` matching `vapoursynth-edgemasks` Euclidean Prewitt
/// followed by hard binarization (`mag >= threshold ? 65535 : 0`).
kernel void prewitt_edgemask_binarize_u16(
    device const uint16_t* src [[buffer(0)]],
    device uint16_t* dst [[buffer(1)]],
    constant PlaneSize& s [[buffer(2)]],
    constant uint& threshold [[buffer(3)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= s.width || gid.y >= s.height) return;
    int w = int(s.width);
    int h = int(s.height);
    int x = int(gid.x);
    int y = int(gid.y);
    int xm = max(x - 1, 0), xp = min(x + 1, w - 1);
    int ym = max(y - 1, 0), yp = min(y + 1, h - 1);

    float tl = float(src[ym * w + xm]);
    float t  = float(src[ym * w + x ]);
    float tr = float(src[ym * w + xp]);
    float l  = float(src[y  * w + xm]);
    float r  = float(src[y  * w + xp]);
    float bl = float(src[yp * w + xm]);
    float b  = float(src[yp * w + x ]);
    float br = float(src[yp * w + xp]);

    float gx = (tl + l + bl) - (tr + r + br);
    float gy = (tl + t + tr) - (bl + b + br);
    uint mag = uint(min(65535.0f, rint(sqrt(gx * gx + gy * gy))));
    dst[y * w + x] = (mag >= threshold) ? 65535u : 0u;
}

kernel void add_saturate_u16(
    device const uint16_t* a [[buffer(0)]],
    device const uint16_t* b [[buffer(1)]],
    device uint16_t* dst [[buffer(2)]],
    constant uint& count [[buffer(3)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= count) return;
    dst[gid] = uint16_t(min(65535u, uint(a[gid]) + uint(b[gid])));
}

/// Exact `zsmooth.RemoveGrain(mode=17)` (`MINMAX_MEDIAN_OPP`):
/// Clamps center pixel to `[min(maxmil, minmal), max(maxmil, minmal)]` from 4 opposing pairs.
kernel void remove_grain_mode17_u16(
    device const uint16_t* src [[buffer(0)]],
    device uint16_t* dst [[buffer(1)]],
    constant PlaneSize& s [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= s.width || gid.y >= s.height) return;
    uint w = s.width;
    uint idx = gid.y * w + gid.x;
    if (gid.x == 0u || gid.x == s.width - 1u || gid.y == 0u || gid.y == s.height - 1u) {
        dst[idx] = src[idx];
        return;
    }

    uint16_t a1 = src[(gid.y - 1u) * w + (gid.x - 1u)];
    uint16_t a2 = src[(gid.y - 1u) * w + gid.x];
    uint16_t a3 = src[(gid.y - 1u) * w + (gid.x + 1u)];
    uint16_t a4 = src[gid.y * w + (gid.x - 1u)];
    uint16_t c  = src[idx];
    uint16_t a5 = src[gid.y * w + (gid.x + 1u)];
    uint16_t a6 = src[(gid.y + 1u) * w + (gid.x - 1u)];
    uint16_t a7 = src[(gid.y + 1u) * w + gid.x];
    uint16_t a8 = src[(gid.y + 1u) * w + (gid.x + 1u)];

    uint16_t maxmil = max(max(min(a1, a8), min(a2, a7)), max(min(a3, a6), min(a4, a5)));
    uint16_t minmal = min(min(max(a1, a8), max(a2, a7)), min(max(a3, a6), max(a4, a5)));
    uint16_t lo = min(maxmil, minmal);
    uint16_t hi = max(maxmil, minmal);
    dst[idx] = min(max(c, lo), hi);
}
