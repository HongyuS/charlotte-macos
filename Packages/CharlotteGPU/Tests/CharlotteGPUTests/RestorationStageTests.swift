// SPDX-License-Identifier: GPL-3.0-only

@testable import CharlotteGPU
import Darwin
import Foundation
import Testing

@Suite("Metal Restoration Pipeline & Chroma Converter Tests")
struct RestorationStageTests {
    @Test func `DeblockQED filters 8x8 block borders while preserving block interiors when quant2 is zero`() throws {
        let context = try GPUContext()
        let stage = DeblockQEDStage(context: context, configuration: .charlotteDefault)

        let w = 32
        let h = 32
        // Create 8x8 block checkerboard with small step (1000 < alpha=3328) so H.264 loop filter activates cleanly.
        var ySamples = [UInt16](repeating: 20000, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let blockParity = ((x / 8) + (y / 8)) & 1
                // Also inject a 4x4 interior bump to verify interior pixels stay bit-exact to source.
                var val: UInt16 = blockParity == 0 ? 20000 : 21000
                if (x % 8) == 4 && (y % 8) == 4 {
                    val = 20500
                }
                ySamples[y * w + x] = val
            }
        }
        let cw = w / 2
        let ch = h / 2
        var uSamples = [UInt16](repeating: 32000, count: cw * ch)
        for cy in 0..<ch {
            for cx in 0..<cw {
                uSamples[cy * cw + cx] = (((cx / 8) + (cy / 8)) & 1) == 0 ? 32000 : 32800
            }
        }
        let vSamples = [UInt16](repeating: 32768, count: cw * ch)

        let frame16 = try YUV420Frame(
            width: w,
            height: h,
            format: .yuv420p16,
            yPlane: YUV420Frame.packUInt16LE(ySamples),
            uPlane: YUV420Frame.packUInt16LE(uSamples),
            vPlane: YUV420Frame.packUInt16LE(vSamples)
        )

        let out = try stage.process(frame: frame16)
        #expect(out.format == .yuv420p16)

        var borderChangedY = 0
        for y in 0..<h {
            for x in 0..<w {
                let isBorder = (x % 8 == 0 || x % 8 == 7 || y % 8 == 0 || y % 8 == 7)
                let orig = frame16.ySample(x: x, y: y)
                let filtered = out.ySample(x: x, y: y)
                if isBorder {
                    if filtered != orig { borderChangedY += 1 }
                } else {
                    #expect(filtered == orig)
                }
            }
        }
        #expect(borderChangedY > 40)

        // With chromaMode = 0, chroma planes also obey 8x8 border masking in chroma coordinates.
        var borderChangedU = 0
        for cy in 0..<ch {
            for cx in 0..<cw {
                let isBorder = (cx % 8 == 0 || cx % 8 == 7 || cy % 8 == 0 || cy % 8 == 7)
                let orig = frame16.uSample(x: cx, y: cy)
                let filtered = out.uSample(x: cx, y: cy)
                if isBorder {
                    if filtered != orig { borderChangedU += 1 }
                } else {
                    #expect(filtered == orig)
                }
            }
        }
        #expect(borderChangedU > 8)
    }

    @Test func `DeblockQED general quant2 DCT path runs cleanly on block interiors`() throws {
        let context = try GPUContext()
        let stage = DeblockQEDStage(
            context: context,
            configuration: DeblockQEDConfiguration(quant1: 24, quant2: 26, chromaMode: 1)
        )
        let frame = try YUV420Frame.solid(width: 32, height: 32, format: .yuv420p8, y: 120, u: 128, v: 128)
        let out = try stage.process(frame: frame)
        // Constant frame must remain invariant under DCT interior filtering.
        #expect(out.ySample(x: 12, y: 12) == 120 << 8)
        #expect(out.uSample(x: 6, y: 6) == 128 << 8)
    }

    @Test func `DetailMask separates sharp lineart edges from flat regions and matches fast downscale rounding`() throws {
        let context = try GPUContext()
        let stage = DetailMaskStage(context: context, configuration: .charlotteDefault)

        // Verify exact Python banker's rounding for fast Retinex downscale dimensions on 1080p.
        #expect(DetailMaskStage.fastDownscaleDim(1920, sigma: 50.0) == 38)
        #expect(DetailMaskStage.fastDownscaleDim(1080, sigma: 50.0) == 22)
        #expect(DetailMaskStage.fastDownscaleDim(1920, sigma: 200.0) == 10)
        #expect(DetailMaskStage.fastDownscaleDim(1080, sigma: 200.0) == 4)

        let w = 128
        let h = 128

        // Constant flat plane produces all-zero mask.
        let flat = YUV420Frame.packUInt16LE([UInt16](repeating: 30000, count: w * h))
        let flatMask = try stage.computeMask(luma16: flat, width: w, height: h)
        let flatMax = flatMask.withUnsafeBytes { raw -> UInt16 in
            raw.bindMemory(to: UInt16.self).max() ?? 0
        }
        #expect(flatMax == 0)

        // Image with flat left half and sharp anime-like vertical lineart bar on right half.
        var luma = [UInt16](repeating: 20000, count: w * h)
        for y in 20..<108 {
            for x in 90..<94 {
                luma[y * w + x] = 52000
            }
        }
        let maskData = try stage.computeMask(luma16: YUV420Frame.packUInt16LE(luma), width: w, height: h)
        let mask = maskData.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }

        // Far inside flat region must be unprotected (0), while sharp lineart edge must be strongly protected.
        #expect(mask[64 * w + 20] == 0)
        #expect(mask[64 * w + 90] > 40000)
    }

    @Test func `PlaceboDeband smooths shallow banding while preserving high-contrast edges`() throws {
        let context = try GPUContext()
        let stage = PlaceboDebandStage(context: context, configuration: .charlotteDefault)

        let w = 128
        let h = 128
        var ySamples = [UInt16](repeating: 15000, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                if x < 64 {
                    // Shallow 8-bit-like banding staircase (step = 80 in 16-bit, below threshold=2.0 -> 131).
                    ySamples[y * w + x] = UInt16(15000 + (y / 8) * 80)
                } else {
                    // High-contrast hard edge (step = 18000, far above threshold).
                    ySamples[y * w + x] = (y < 64) ? 10000 : 28000
                }
            }
        }

        let uSamples = [UInt16](repeating: 32768, count: (w / 2) * (h / 2))
        let vSamples = [UInt16](repeating: 32768, count: (w / 2) * (h / 2))
        let input = try YUV420Frame(
            width: w,
            height: h,
            format: .yuv420p16,
            yPlane: YUV420Frame.packUInt16LE(ySamples),
            uPlane: YUV420Frame.packUInt16LE(uSamples),
            vPlane: YUV420Frame.packUInt16LE(vSamples)
        )

        let out0 = try stage.process(frame: input, frameIndex: 0)
        let out0Repeat = try stage.process(frame: input, frameIndex: 0)
        let out1 = try stage.process(frame: input, frameIndex: 1)

        // Deterministic for identical frameIndex.
        #expect(out0 == out0Repeat)

        var bandedChanged = 0
        var bandedDiffAcrossFrames = 0
        for y in 16..<112 {
            for x in 8..<48 {
                if out0.ySample(x: x, y: y) != input.ySample(x: x, y: y) {
                    bandedChanged += 1
                }
                if out0.ySample(x: x, y: y) != out1.ySample(x: x, y: y) {
                    bandedDiffAcrossFrames += 1
                }
            }
        }
        #expect(bandedChanged > 500)
        #expect(bandedDiffAcrossFrames > 100)

        // High-contrast hard edge far from x=64 must remain sharp and uncorrupted.
        #expect(out0.ySample(x: 100, y: 63) == 10000)
        #expect(out0.ySample(x: 100, y: 64) == 28000)
    }

    @Test func `Finalize10Bit enforces TV limited range, masked merge, and unbiased RANDOM dithering`() throws {
        let context = try GPUContext()
        let stage = Finalize10BitStage(context: context, configuration: .charlotteDefault)

        // 1. MaskedMerge: mask=0 -> debanded, mask=65535 -> original, U/V always from debanded.
        let debanded = try YUV420Frame.solid(width: 16, height: 16, format: .yuv420p16, y: 10000, u: 20000, v: 40000)
        let original = try YUV420Frame.solid(width: 16, height: 16, format: .yuv420p16, y: 50000, u: 30000, v: 30000)
        var mask = [UInt16](repeating: 0, count: 16 * 16)
        mask[0] = 0
        mask[1] = 65535
        mask[2] = 32768
        let merged = try stage.maskedMerge(
            debanded: debanded,
            original: original,
            lumaMask16: YUV420Frame.packUInt16LE(mask)
        )
        #expect(merged.ySample(x: 0, y: 0) == 10000)
        #expect(merged.ySample(x: 1, y: 0) == 50000)
        #expect(abs(Int(merged.ySample(x: 2, y: 0)) - 30000) <= 1)
        #expect(merged.uSample(x: 0, y: 0) == 20000)
        #expect(merged.vSample(x: 0, y: 0) == 40000)

        // 2. TV limited-range clamping: superblack 0 and superwhite 65535 clamp strictly to [64, 940] Y / [64, 960] UV.
        let w = 64
        let h = 64
        var yVals = [UInt16](repeating: 500 * 64 + 32, count: w * h) // exact midpoint 500.5 for dither test
        yVals[0] = 0
        yVals[1] = 65535
        var uVals = [UInt16](repeating: 32768, count: (w / 2) * (h / 2))
        uVals[0] = 0
        uVals[1] = 65535
        let vVals = uVals

        let input16 = try YUV420Frame(
            width: w,
            height: h,
            format: .yuv420p16,
            yPlane: YUV420Frame.packUInt16LE(yVals),
            uPlane: YUV420Frame.packUInt16LE(uVals),
            vPlane: YUV420Frame.packUInt16LE(vVals)
        )
        let out10 = try stage.finalize(frame: input16, frameIndex: 7)
        #expect(out10.format == .yuv420p10)
        #expect(out10.ySample(x: 0, y: 0) == 64)
        #expect(out10.ySample(x: 1, y: 0) == 940)
        #expect(out10.uSample(x: 0, y: 0) == 64)
        #expect(out10.uSample(x: 1, y: 0) == 960)

        // RANDOM dither on 500.5 splits roughly evenly between 500 and 501 across the interior.
        var count500 = 0
        var count501 = 0
        for y in 1..<h {
            for x in 0..<w {
                let s = out10.ySample(x: x, y: y)
                if s == 500 { count500 += 1 }
                if s == 501 { count501 += 1 }
            }
        }
        #expect(count500 > 1500)
        #expect(count501 > 1500)
        #expect(count500 + count501 == (h - 1) * w)
    }

    @Test func `MetalRestorationPipeline runs full chain end-to-end and respects cancellation`() async throws {
        let context = try GPUContext()
        let pipeline = MetalRestorationPipeline(context: context)

        let w = 160
        let h = 96
        var y8 = [UInt8](repeating: 40, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                // Smooth banded sky + crisp anime lineart rectangle
                var v = 40 + (y / 8) * 3
                if x >= 110 && x <= 113 && y >= 20 && y <= 76 {
                    v = 220
                }
                y8[y * w + x] = UInt8(v)
            }
        }
        let uvCount = (w / 2) * (h / 2)
        let input = try YUV420Frame(
            width: w,
            height: h,
            format: .yuv420p8,
            yPlane: Data(y8),
            uPlane: Data(repeating: 128, count: uvCount),
            vPlane: Data(repeating: 128, count: uvCount)
        )

        let intermediates = try await pipeline.restoreWithIntermediates(frame: input, frameIndex: 0)
        let direct = try await pipeline.restore(frame: input, frameIndex: 0)
        #expect(direct == intermediates.final10)
        #expect(direct.format == .yuv420p10)

        // Lineart center remains bright (protected by detail mask), while all output stays within TV range.
        #expect(direct.ySample(x: 111, y: 48) > 850)
        let ySamples = direct.planeSamples(direct.yPlane)
        #expect((ySamples.min() ?? 0) >= 64)
        #expect((ySamples.max() ?? 1023) <= 940)

        // Verify cancellation propagates cleanly.
        let task = Task {
            try await Task.sleep(for: .milliseconds(5))
            return try await pipeline.restore(frame: input, frameIndex: 1)
        }
        task.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }

    @Test func `ChromaPreservingYUVConverter 8-round loop significantly outperforms 1-pass on fine saturated lines`() async throws {
        let context = try GPUContext()
        let converter = ChromaPreservingYUVConverter(context: context)

        let w = 64
        let h = 64
        // 1. Solid black & white accuracy under SMPTE 170M limited range.
        let blackRGB = try RGBFloatFrame(
            width: 16,
            height: 16,
            red: [Float](repeating: 0, count: 256),
            green: [Float](repeating: 0, count: 256),
            blue: [Float](repeating: 0, count: 256)
        )
        let blackYUV = try await converter.convertRGBToYUV420(blackRGB)
        #expect(blackYUV.ySample(x: 8, y: 8) == 64)
        #expect(blackYUV.uSample(x: 4, y: 4) == 512)
        #expect(blackYUV.vSample(x: 4, y: 4) == 512)

        let whiteRGB = try RGBFloatFrame(
            width: 16,
            height: 16,
            red: [Float](repeating: 1, count: 256),
            green: [Float](repeating: 1, count: 256),
            blue: [Float](repeating: 1, count: 256)
        )
        let whiteYUV = try await converter.convertRGBToYUV420(whiteRGB)
        #expect(whiteYUV.ySample(x: 8, y: 8) == 940)
        #expect(whiteYUV.uSample(x: 4, y: 4) == 512)
        #expect(whiteYUV.vSample(x: 4, y: 4) == 512)

        // 2. Fine 2px saturated red thorn line on dark background (the exact motivation of cards/bake.py:to_video!).
        var r = [Float](repeating: 0.08, count: w * h)
        var g = [Float](repeating: 0.08, count: w * h)
        var b = [Float](repeating: 0.12, count: w * h)
        for y in 12..<52 {
            for x in 12..<52 {
                // Fine saturated crimson diagonal line
                if abs(x - y) <= 1 {
                    r[y * w + x] = 0.92
                    g[y * w + x] = 0.06
                    b[y * w + x] = 0.10
                }
            }
        }
        let thornRGB = try RGBFloatFrame(width: w, height: h, red: r, green: g, blue: b)

        let yuv0Rounds = try await converter.convertRGBToYUV420(
            thornRGB,
            configuration: ChromaPreservingConfiguration(iterations: 0, targetFormat: .yuv420p10)
        )
        let yuv8Rounds = try await converter.convertRGBToYUV420(
            thornRGB,
            configuration: ChromaPreservingConfiguration(iterations: 8, targetFormat: .yuv420p10)
        )

        let recon0 = try await converter.convertYUV420ToRGB(yuv0Rounds)
        let recon8 = try await converter.convertYUV420ToRGB(yuv8Rounds)

        func mse(_ a: RGBFloatFrame, _ b: RGBFloatFrame) -> Double {
            var sum = 0.0
            let n = a.width * a.height
            for i in 0..<n {
                let dr = Double(a.red[i] - b.red[i])
                let dg = Double(a.green[i] - b.green[i])
                let db = Double(a.blue[i] - b.blue[i])
                sum += dr * dr + dg * dg + db * db
            }
            return sum / Double(n * 3)
        }

        let mse0 = mse(thornRGB, recon0)
        let mse8 = mse(thornRGB, recon8)
        // 8-round iterative chroma correction reduces RGB round-trip MSE by >30% even on sub-Nyquist fine red lines.
        #expect(mse8 < mse0 * 0.75)

        // Verify cards/bake.py's core invariant ("after eight rounds the color outside the card is back to what it was"):
        // round-tripping an existing sharp YUV420 frame through RGB -> to_video(8 rounds) recovers original U/V dramatically
        // better than single-pass bicubic (iterations = 0).
        let baseYUV = try await converter.convertRGBToYUV420(
            thornRGB,
            configuration: ChromaPreservingConfiguration(iterations: 0, targetFormat: .yuv420p10)
        )
        let roundTripRGB = try await converter.convertYUV420ToRGB(baseYUV)
        let rt0 = try await converter.convertRGBToYUV420(
            roundTripRGB,
            configuration: ChromaPreservingConfiguration(iterations: 0, targetFormat: .yuv420p10)
        )
        let rt8 = try await converter.convertRGBToYUV420(
            roundTripRGB,
            configuration: ChromaPreservingConfiguration(iterations: 8, targetFormat: .yuv420p10)
        )
        func chromaMSE(_ a: YUV420Frame, _ b: YUV420Frame) -> Double {
            let au = a.planeSamples(a.uPlane), bu = b.planeSamples(b.uPlane)
            let av = a.planeSamples(a.vPlane), bv = b.planeSamples(b.vPlane)
            var sum = 0.0
            for i in 0..<au.count {
                let du = Double(Int(au[i]) - Int(bu[i]))
                let dv = Double(Int(av[i]) - Int(bv[i]))
                sum += du * du + dv * dv
            }
            return sum / Double(au.count * 2)
        }
        let chromaMSE0 = chromaMSE(baseYUV, rt0)
        let chromaMSE8 = chromaMSE(baseYUV, rt8)
        #expect(chromaMSE8 < chromaMSE0 * 0.1)

        // Also confirm 8-bit target format executes cleanly.
        let yuv8Bit = try await converter.convertRGBToYUV420(
            thornRGB,
            configuration: ChromaPreservingConfiguration(iterations: 8, targetFormat: .yuv420p8)
        )
        #expect(yuv8Bit.format == .yuv420p8)
        #expect(yuv8Bit.width == w && yuv8Bit.height == h)
    }

    @Test func `DetailMask handles zero or non-positive sigma safely without NaN`() throws {
        let context = try GPUContext()
        let stage = DetailMaskStage(
            context: context,
            configuration: DetailMaskConfiguration(
                sigma: 0.0,
                rxSigma0: 0.0,
                rxSigma1: 50.0,
                rxSigma2: 200.0,
                prefilterSigma: 0.0
            )
        )
        let w = 64, h = 64
        var luma = [UInt16](repeating: 20000, count: w * h)
        for y in 16..<48 {
            for x in 32..<36 {
                luma[y * w + x] = 52000
            }
        }
        let maskData = try stage.computeMask(luma16: YUV420Frame.packUInt16LE(luma), width: w, height: h)
        let mask = maskData.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
        #expect(mask[32 * w + 32] > 40000)
        #expect(mask[32 * w + 8] == 0)
    }

    @Test func `Sustained multi-frame Metal restoration loop drains autorelease pools with bounded footprint`() async throws {
        func currentFootprintBytes() -> UInt64 {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let kr = withUnsafeMutablePointer(to: &info) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
                }
            }
            return kr == KERN_SUCCESS ? info.phys_footprint : 0
        }

        let context = try GPUContext()
        let pipeline = MetalRestorationPipeline(context: context)
        let frame = try YUV420Frame.solid(width: 256, height: 144, format: .yuv420p8, y: 120, u: 128, v: 128)

        let growthBytes: Int64 = try await Task.detached {
            // Warm up Metal pipeline caches and allocator pools.
            for i in 0..<5 {
                _ = try await pipeline.restore(frame: frame, frameIndex: UInt32(i))
            }
            let before = currentFootprintBytes()
            for i in 5..<65 {
                _ = try await pipeline.restore(frame: frame, frameIndex: UInt32(i))
            }
            let after = currentFootprintBytes()
            return Int64(after) - Int64(before)
        }.value

        // Without autoreleasepool draining, 60 frames of 256x144 leaked >50 MB on the cooperative pool;
        // with deterministic per-frame draining, net growth stays tiny (<25 MB even with concurrent test noise).
        #expect(growthBytes < 25 * 1024 * 1024)
    }

    @Test func `Single-CB GPU-reduction DetailMask matches CPU-reduction reference bit-for-bit`() throws {
        let context = try GPUContext()
        let stage = DetailMaskStage(context: context, configuration: .charlotteDefault)

        for (w, h) in [(160, 96), (129, 97), (32, 32)] {
            var luma = [UInt16](repeating: 0, count: w * h)
            for y in 0..<h {
                for x in 0..<w {
                    var v = 12000 + ((y * 197 + x * 83) % 30000)
                    if x >= w / 2 && x <= w / 2 + 3 && y >= h / 4 && y <= (3 * h) / 4 {
                        v = 56000
                    }
                    luma[y * w + x] = UInt16(v)
                }
            }
            let lumaData = YUV420Frame.packUInt16LE(luma)
            let gpuMask = try stage.computeMask(luma16: lumaData, width: w, height: h)
            let refMask = try stage.computeMaskReferenceCPUStats(luma16: lumaData, width: w, height: h)
            #expect(gpuMask == refMask)
        }

        // Also check near-zero average (q == 0 branch in div_u64_u32_to_f32!) and flat plane.
        var sparse = [UInt16](repeating: 0, count: 64 * 64)
        sparse[17] = 1
        sparse[2000] = 3
        let sparseData = YUV420Frame.packUInt16LE(sparse)
        #expect(try stage.computeMask(luma16: sparseData, width: 64, height: 64)
            == stage.computeMaskReferenceCPUStats(luma16: sparseData, width: 64, height: 64))
    }

    @Test func `Single-CB restoreToGPUBuffers and restoreRawYUV420P8ToGPUBuffers match restoreWithIntermediates bit-for-bit`() async throws {
        let context = try GPUContext()

        let configs: [RestorationConfiguration] = [
            .charlotteDefault,
            RestorationConfiguration(
                deblock: DeblockQEDConfiguration(quant1: 24, quant2: 26, chromaMode: 1),
                detailMask: .charlotteDefault,
                deband: .charlotteDefault,
                finalize: .charlotteDefault
            ),
            RestorationConfiguration(
                deblock: DeblockQEDConfiguration(quant1: 0, quant2: 0, chromaMode: 0),
                detailMask: .charlotteDefault,
                deband: PlaceboDebandConfiguration(passes: []),
                finalize: Finalize10BitConfiguration(enableRandomDither: true, clampToLimitedRange: false)
            ),
        ]

        for config in configs {
            let pipeline = MetalRestorationPipeline(context: context, configuration: config)

            for (w, h) in [(160, 96), (129, 97)] {
                let cw = (w + 1) / 2
                let ch = (h + 1) / 2
                var y8 = [UInt8](repeating: 0, count: w * h)
                for y in 0..<h {
                    for x in 0..<w {
                        var v = 24 + ((y / 8) * 5 + (x / 8) * 3) % 190
                        if x >= w / 2 && x <= w / 2 + 2 && y >= 10 && y < h - 10 {
                            v = 230
                        }
                        y8[y * w + x] = UInt8(v)
                    }
                }
                var u8 = [UInt8](repeating: 0, count: cw * ch)
                var v8 = [UInt8](repeating: 0, count: cw * ch)
                for cy in 0..<ch {
                    for cx in 0..<cw {
                        u8[cy * cw + cx] = UInt8(90 + ((cx / 4 + cy / 4) * 7) % 80)
                        v8[cy * cw + cx] = UInt8(110 + ((cx * 3 + cy * 5) % 70))
                    }
                }

                for range in ColorRange.allCases {
                    let meta = ColorMetadata(primaries: .bt709, transfer: .bt709, matrix: .smpte170m, range: range)
                    let frame = try YUV420Frame(
                        width: w, height: h, format: .yuv420p8, colorMetadata: meta,
                        yPlane: Data(y8), uPlane: Data(u8), vPlane: Data(v8)
                    )
                    let rawContiguous = frame.contiguousData()

                    let ref = try await pipeline.restoreWithIntermediates(frame: frame, frameIndex: 5).final10
                    let viaFrame = try pipeline.restoreToGPUBuffers(frame: frame, frameIndex: 5, waitUntilCompleted: true)
                    let viaRawSync = try pipeline.restoreRawYUV420P8ToGPUBuffers(
                        contiguousData: rawContiguous, width: w, height: h, colorMetadata: meta,
                        frameIndex: 5, waitUntilCompleted: true
                    )
                    let viaRawAsync = try pipeline.restoreRawYUV420P8ToGPUBuffers(
                        contiguousData: rawContiguous, width: w, height: h, colorMetadata: meta,
                        frameIndex: 5, waitUntilCompleted: false
                    )

                    #expect(try viaFrame.toYUV420Frame() == ref)
                    #expect(try viaRawSync.toYUV420Frame() == ref)
                    #expect(try viaRawAsync.toYUV420Frame() == ref)
                    #expect(try viaRawSync.toContiguousYUV420P10() == ref.contiguousData())
                    #expect(try viaRawAsync.toContiguousYUV420P10() == ref.contiguousData())
                }
            }
        }
    }

    @Test func `Single-threadgroup deblock_wavefront_tg_16 matches multi-dispatch deblock_wavefront_16 bit-for-bit`() throws {
        let context = try GPUContext()
        let stage = DeblockQEDStage(context: context, configuration: .charlotteDefault)

        for (w, h) in [(160, 96), (129, 97)] {
            var y16 = [UInt16](repeating: 0, count: w * h)
            for y in 0..<h {
                for x in 0..<w {
                    let blk = ((x / 4) * 3 + (y / 4) * 5) & 3
                    y16[y * w + x] = UInt16(18000 + blk * 750 + ((x + y) & 3) * 120)
                }
            }
            let srcData = YUV420Frame.packUInt16LE(y16)
            let tgOut = try stage.processPlane16(planeData: srcData, width: w, height: h, isChroma: false)
            let waveOut = try stage.processPlane16MultiDispatchReference(planeData: srcData, width: w, height: h)
            #expect(tgOut == waveOut)
        }
    }

    @Test func `DeblockQED multi-dispatch fallback handles tall frames over 4096px bit-for-bit`() throws {
        let context = try GPUContext()
        let stage = DeblockQEDStage(context: context, configuration: .charlotteDefault)

        // 16x4100 has blocksY = 1025 > 1024, exercising the multi-dispatch fallback in both encodePlanes16 and encodePlane16.
        let w = 16
        let h = 4100
        let cw = w / 2
        let ch = h / 2

        var y16 = [UInt16](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let blk = ((x / 4) * 3 + (y / 4) * 5) & 3
                y16[y * w + x] = UInt16(18000 + blk * 750 + ((x + y) & 3) * 120)
            }
        }
        var u16 = [UInt16](repeating: 0, count: cw * ch)
        var v16 = [UInt16](repeating: 0, count: cw * ch)
        for cy in 0..<ch {
            for cx in 0..<cw {
                let blk = ((cx / 4) + (cy / 4)) & 1
                u16[cy * cw + cx] = blk == 0 ? 32000 : 32700
                v16[cy * cw + cx] = blk == 0 ? 33000 : 32300
            }
        }

        let yData = YUV420Frame.packUInt16LE(y16)
        let uData = YUV420Frame.packUInt16LE(u16)
        let vData = YUV420Frame.packUInt16LE(v16)
        let frame16 = try YUV420Frame(
            width: w, height: h, format: .yuv420p16,
            yPlane: yData, uPlane: uData, vPlane: vData
        )

        let processedFrame = try stage.process(frame: frame16)
        let refY = try stage.processPlane16MultiDispatchReference(planeData: yData, width: w, height: h)
        let refU = try stage.processPlane16MultiDispatchReference(planeData: uData, width: cw, height: ch)
        let refV = try stage.processPlane16MultiDispatchReference(planeData: vData, width: cw, height: ch)
        let singlePlaneY = try stage.processPlane16(planeData: yData, width: w, height: h, isChroma: false)

        #expect(processedFrame.yPlane == refY)
        #expect(processedFrame.uPlane == refU)
        #expect(processedFrame.vPlane == refV)
        #expect(singlePlaneY == refY)
    }

    @Test func `MetalRestorationPipeline handles minimum 1x1 dimensions cleanly and bit-exact`() async throws {
        let context = try GPUContext()
        let pipeline = MetalRestorationPipeline(context: context)

        let frame1x1 = try YUV420Frame(
            width: 1, height: 1, format: .yuv420p8,
            yPlane: Data([120]), uPlane: Data([128]), vPlane: Data([128])
        )
        let raw = frame1x1.contiguousData()

        let ref = try await pipeline.restoreWithIntermediates(frame: frame1x1, frameIndex: 0).final10
        let direct = try await pipeline.restore(frame: frame1x1, frameIndex: 0)
        let fromRawAsync = try pipeline.restoreRawYUV420P8ToGPUBuffers(
            contiguousData: raw, width: 1, height: 1, frameIndex: 0, waitUntilCompleted: false
        )
        let buffers = try fromRawAsync.completedBuffers()

        #expect(direct == ref)
        #expect(try fromRawAsync.toYUV420Frame() == ref)
        #expect(try fromRawAsync.toContiguousYUV420P10() == ref.contiguousData())
        #expect(buffers.y10.length >= 2)
    }
}
