// SPDX-License-Identifier: GPL-3.0-only

#include <metal_stdlib>
using namespace metal;

struct DeblockParams {
    uint width;
    uint height;
    uint blocksX;
    uint blocksY;
    int alpha;
    int beta;
    int c0;
    int one;
    int peak;
};

static inline int clamp_int(int v, int lo, int hi) {
    return min(max(v, lo), hi);
}

static inline void deblock_line(
    device uint16_t* base,
    int stride,
    int alpha,
    int beta,
    int c0,
    int one,
    int peak
) {
    int p2 = int(base[-3 * stride]);
    int p1 = int(base[-2 * stride]);
    int p0 = int(base[-1 * stride]);
    int q0 = int(base[0]);
    int q1 = int(base[1 * stride]);
    int q2 = int(base[2 * stride]);

    if (abs(p0 - q0) < alpha && abs(p1 - p0) < beta && abs(q1 - q0) < beta) {
        bool ap = abs(p2 - p0) < beta;
        bool aq = abs(q2 - q0) < beta;
        int c = c0 + (ap ? one : 0) + (aq ? one : 0);

        int delta = clamp_int((((q0 - p0) << 2) + (p1 - q1) + 4) >> 3, -c, c);
        int newP0 = clamp_int(p0 + delta, 0, peak);
        int newQ0 = clamp_int(q0 - delta, 0, peak);

        if (ap) {
            int dp1 = clamp_int((p2 + ((p0 + q0 + 1) >> 1) - (p1 << 1)) >> 1, -c0, c0);
            base[-2 * stride] = uint16_t(clamp_int(p1 + dp1, 0, peak));
        }
        if (aq) {
            int dq1 = clamp_int((q2 + ((p0 + q0 + 1) >> 1) - (q1 << 1)) >> 1, -c0, c0);
            base[1 * stride] = uint16_t(clamp_int(q1 + dq1, 0, peak));
        }

        base[-1 * stride] = uint16_t(newP0);
        base[0] = uint16_t(newQ0);
    }
}

/// Executes one diagonal wavefront `d = 2 * by + bx` of VapourSynth-Deblock's
/// sequential 4x4 in-place H.264 loop filter (`HorEdge` then `VerEdge`).
///
/// Every block `(by, bx)` on diagonal `d` depends strictly on `(by - 1, bx)` (`d - 2`),
/// `(by - 1, bx + 1)` (`d - 1`), and `(by, bx - 1)` (`d - 1`), so all blocks on the same
/// diagonal touch completely disjoint memory and execute in parallel with bit-exact parity.
kernel void deblock_wavefront_16(
    device uint16_t* plane [[buffer(0)]],
    constant DeblockParams& p [[buffer(1)]],
    constant uint& diagonal [[buffer(2)]],
    constant uint& minBy [[buffer(3)]],
    uint tid [[thread_position_in_grid]]
) {
    uint by = minBy + tid;
    if (by >= p.blocksY) return;
    if (2 * by > diagonal) return;
    uint bx = diagonal - 2 * by;
    if (bx >= p.blocksX) return;

    uint x0 = bx * 4;
    uint y0 = by * 4;
    int w = int(p.width);

    // 1. Horizontal edge at row y0 (spans columns x0 .. x0 + 3, reads y0-3 .. y0+2).
    if (by > 0 && y0 + 2 < p.height) {
        uint xMax = min(x0 + 4, p.width);
        for (uint x = x0; x < xMax; ++x) {
            device uint16_t* ptr = plane + y0 * p.width + x;
            deblock_line(ptr, w, p.alpha, p.beta, p.c0, p.one, p.peak);
        }
    }

    // 2. Vertical edge at column x0 (spans rows y0 .. y0 + 3, reads x0-3 .. x0+2).
    if (bx > 0 && x0 + 2 < p.width) {
        uint yMax = min(y0 + 4, p.height);
        for (uint y = y0; y < yMax; ++y) {
            device uint16_t* ptr = plane + y * p.width + x0;
            deblock_line(ptr, 1, p.alpha, p.beta, p.c0, p.one, p.peak);
        }
    }
}

/// Single-threadgroup wavefront kernel executing ALL diagonals `d = 0 ... 2*(blocksY - 1) + (blocksX - 1)`
/// inside ONE threadgroup of `blocksY` threads (`blocksY <= maxTotalThreadsPerThreadgroup`, covering up to
/// 4096px vertical height). Replaces 1000+ global command-encoder barriers with fast on-chip
/// `threadgroup_barrier(mem_flags::mem_device)` while preserving exact `deblock_wavefront_16` dependency order.
kernel void deblock_wavefront_tg_16(
    device uint16_t* plane [[buffer(0)]],
    constant DeblockParams& p [[buffer(1)]],
    uint by [[thread_index_in_threadgroup]]
) {
    uint maxDiag = 2u * (p.blocksY - 1u) + (p.blocksX - 1u);
    int w = int(p.width);

    for (uint d = 0u; d <= maxDiag; ++d) {
        if (by < p.blocksY && 2u * by <= d) {
            uint bx = d - 2u * by;
            if (bx < p.blocksX) {
                uint x0 = bx * 4u;
                uint y0 = by * 4u;

                if (by > 0u && y0 + 2u < p.height) {
                    uint xMax = min(x0 + 4u, p.width);
                    for (uint x = x0; x < xMax; ++x) {
                        device uint16_t* ptr = plane + y0 * p.width + x;
                        deblock_line(ptr, w, p.alpha, p.beta, p.c0, p.one, p.peak);
                    }
                }

                if (bx > 0u && x0 + 2u < p.width) {
                    uint yMax = min(y0 + 4u, p.height);
                    for (uint y = y0; y < yMax; ++y) {
                        device uint16_t* ptr = plane + y * p.width + x0;
                        deblock_line(ptr, 1, p.alpha, p.beta, p.c0, p.one, p.peak);
                    }
                }
            }
        }
        threadgroup_barrier(mem_flags::mem_device);
    }
}

/// Applies the `deblock_qed` 8x8 block-border mask when `quant2 == 0`.
///
/// Matches `vsdenoise.deblock_qed`:
/// `mask = "X 8 % 7 % Y 8 % 7 % and 0 255 ?"`
/// Border pixels (`x % 8 in {0, 7}` or `y % 8 in {0, 7}`) take `normal`;
/// interior pixels take `orig` (since `strong` is a mathematical no-op when `quant2 == 0`).
kernel void deblock_qed_merge_border_16(
    device const uint16_t* orig [[buffer(0)]],
    device const uint16_t* normal [[buffer(1)]],
    device uint16_t* dst [[buffer(2)]],
    constant uint2& size [[buffer(3)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= size.x || gid.y >= size.y) return;
    uint idx = gid.y * size.x + gid.x;
    uint rx = gid.x & 7u;
    uint ry = gid.y & 7u;
    bool isBorder = (rx == 0u || rx == 7u || ry == 0u || ry == 7u);
    dst[idx] = isBorder ? normal[idx] : orig[idx];
}

/// General `deblock_qed` interior 8x8 2D DCT low-pass path when `quant2 > 0`.
///
/// Computes `strong_diff = border ? 32768 : clamp(round((orig - strong) * 1.01 + 32768), 0, 65535)`,
/// filters each 8x8 block with separable DCT-II factors `[1, 1, 0, 0, 0, 0, 0, 0]`,
/// and outputs `border ? normal : clamp(orig - (strong_pp - 32768), 0, 65535)`.
kernel void deblock_qed_dct_block_16(
    device const uint16_t* orig [[buffer(0)]],
    device const uint16_t* normal [[buffer(1)]],
    device const uint16_t* strong [[buffer(2)]],
    device uint16_t* dst [[buffer(3)]],
    constant uint2& size [[buffer(4)]],
    uint2 blockId [[thread_position_in_grid]]
) {
    uint bx = blockId.x * 8u;
    uint by = blockId.y * 8u;
    if (bx >= size.x || by >= size.y) return;

    const float c0 = 0.35355339059327373f; // 1 / sqrt(8)
    const float c1 = 0.5f;                 // sqrt(2 / 8)
    const float piOver16 = 0.19634954084936207f;

    float basis[2][8];
    for (int i = 0; i < 8; ++i) {
        basis[0][i] = c0;
        basis[1][i] = c1 * cos(piOver16 * float(2 * i + 1));
    }

    float block[8][8];
    for (uint dy = 0; dy < 8u; ++dy) {
        uint y = min(by + dy, size.y - 1u);
        for (uint dx = 0; dx < 8u; ++dx) {
            uint x = min(bx + dx, size.x - 1u);
            bool isBorder = (dx == 0u || dx == 7u || dy == 0u || dy == 7u);
            if (isBorder) {
                block[dy][dx] = 32768.0f;
            } else {
                uint idx = y * size.x + x;
                float diff = (float(orig[idx]) - float(strong[idx])) * 1.01f + 32768.0f;
                block[dy][dx] = clamp(rint(diff), 0.0f, 65535.0f);
            }
        }
    }

    // Forward 2D DCT for only the surviving 2x2 low-frequency coefficients (u in 0..1, v in 0..1).
    float freq[2][2] = {{0.0f, 0.0f}, {0.0f, 0.0f}};
    for (int v = 0; v < 2; ++v) {
        for (int u = 0; u < 2; ++u) {
            float sum = 0.0f;
            for (int y = 0; y < 8; ++y) {
                float rowSum = 0.0f;
                for (int x = 0; x < 8; ++x) {
                    rowSum += block[y][x] * basis[u][x];
                }
                sum += rowSum * basis[v][y];
            }
            freq[v][u] = sum;
        }
    }

    // Inverse 2D DCT back into the 8x8 block and merge with normal on borders.
    for (uint dy = 0; dy < 8u; ++dy) {
        uint y = by + dy;
        if (y >= size.y) continue;
        for (uint dx = 0; dx < 8u; ++dx) {
            uint x = bx + dx;
            if (x >= size.x) continue;
            uint idx = y * size.x + x;
            bool isBorder = (dx == 0u || dx == 7u || dy == 0u || dy == 7u);
            if (isBorder) {
                dst[idx] = normal[idx];
            } else {
                float recon =
                    freq[0][0] * basis[0][dx] * basis[0][dy] +
                    freq[0][1] * basis[1][dx] * basis[0][dy] +
                    freq[1][0] * basis[0][dx] * basis[1][dy] +
                    freq[1][1] * basis[1][dx] * basis[1][dy];
                float strongPP = clamp(rint(recon), 0.0f, 65535.0f);
                float outVal = float(orig[idx]) - (strongPP - 32768.0f);
                dst[idx] = uint16_t(clamp(rint(outVal), 0.0f, 65535.0f));
            }
        }
    }
}
