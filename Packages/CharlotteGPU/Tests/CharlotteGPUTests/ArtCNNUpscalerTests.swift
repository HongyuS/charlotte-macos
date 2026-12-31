// SPDX-License-Identifier: GPL-3.0-only

@testable import CharlotteGPU
import CharlotteMedia
import Darwin
import Foundation
import Testing

@Suite("ArtCNN MPSGraph Upscaler Tests")
struct ArtCNNUpscalerTests {
    @Test(arguments: [
        (YUVPixelFormat.yuv420p8, UInt16(120), UInt16(90), UInt16(200)),
        (YUVPixelFormat.yuv420p10, UInt16(480), UInt16(360), UInt16(800)),
    ])
    func `Upscale keeps limited-range colors identically from 8-bit and 10-bit inputs`(
        sourceFormat: YUVPixelFormat,
        y: UInt16,
        u: UInt16,
        v: UInt16
    ) async throws {
        // Mirrors upstream tests/test_encode.py::test_upscale_keeps_the_colors:
        // 64x32 -> targetHeight 48 => 96x48 YUV420P10, center pixel == [480, 360, 800] ± 1.
        let context = try GPUContext()
        let upscaler = try ArtCNNUpscaler(
            context: context,
            initializers: SyntheticArtCNNFactory.makeIdentityInitializers(),
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .disabled)
        )
        let input = try YUV420Frame.solid(width: 64, height: 32, format: sourceFormat, y: y, u: u, v: v)
        let output = try await upscaler.upscale(frame: input, targetHeight: 48)

        #expect(output.width == 96)
        #expect(output.height == 48)
        #expect(output.format == .yuv420p10)

        let midY = Int(output.ySample(x: 24, y: 12))
        let midU = Int(output.uSample(x: 24, y: 12))
        let midV = Int(output.vSample(x: 24, y: 12))
        #expect(abs(midY - 480) <= 1)
        #expect(abs(midU - 360) <= 1)
        #expect(abs(midV - 800) <= 1)
    }

    @Test(arguments: [
        (63, 31, 62),   // Odd input dimensions, exact 2x
        (80, 45, 90),   // 16:9 odd height, exact 2x
        (128, 72, 108), // 1.5x (ArtCNN 2x followed by Lanczos downscale)
        (64, 32, 64),   // Exact 2x without Lanczos resize
    ])
    func `Upscale handles odd and dynamic resolutions cleanly`(
        srcW: Int,
        srcH: Int,
        targetHeight: Int
    ) async throws {
        let context = try GPUContext()
        let upscaler = try ArtCNNUpscaler(
            context: context,
            initializers: SyntheticArtCNNFactory.makeIdentityInitializers(),
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .disabled)
        )
        let input = try YUV420Frame.solid(width: srcW, height: srcH, format: .yuv420p8, y: 140, u: 110, v: 170)
        let output = try await upscaler.upscale(frame: input, targetHeight: targetHeight)

        let expectedW = (srcW * targetHeight) / srcH
        #expect(output.width == expectedW)
        #expect(output.height == targetHeight)
        #expect(output.format == .yuv420p10)
        #expect(abs(Int(output.ySample(x: expectedW / 2, y: targetHeight / 2)) - 560) <= 1)
        #expect(abs(Int(output.uSample(x: output.chromaWidth / 2, y: output.chromaHeight / 2)) - 440) <= 1)
        #expect(abs(Int(output.vSample(x: output.chromaWidth / 2, y: output.chromaHeight / 2)) - 680) <= 1)
    }

    @Test func `2x2 tiling with 32px overlap produces exact zero-seam match vs full-frame across 27 layers`() async throws {
        let context = try GPUContext()
        let weights = SyntheticArtCNNFactory.makeCoupled27LayerInitializers()

        let fullUpscaler = try ArtCNNUpscaler(
            context: context,
            initializers: weights,
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .disabled)
        )
        let tiled32Upscaler = try ArtCNNUpscaler(
            context: context,
            initializers: weights,
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .tiled2x2(overlap: 32))
        )
        let tiledSmallOverlap = try ArtCNNUpscaler(
            context: context,
            initializers: weights,
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .tiled2x2(overlap: 4))
        )

        // Test both even (160x120) and odd (129x97) frames with high-contrast features crossing the center seams.
        for (w, h) in [(160, 120), (129, 97)] {
            let input = SyntheticArtCNNFactory.makeHighContrastLuma(width: w, height: h)
            let fullOut = try await fullUpscaler.upscaleLumaRaw(input, width: w, height: h)
            let tiled32Out = try await tiled32Upscaler.upscaleLumaRaw(input, width: w, height: h)
            let tiled4Out = try await tiledSmallOverlap.upscaleLumaRaw(input, width: w, height: h)

            try #require(fullOut.count == (w * 2) * (h * 2))
            try #require(tiled32Out.count == fullOut.count)

            var maxDiff32: Float = 0
            var maxDiff4: Float = 0
            for i in 0..<fullOut.count {
                maxDiff32 = max(maxDiff32, abs(tiled32Out[i] - fullOut[i]))
                maxDiff4 = max(maxDiff4, abs(tiled4Out[i] - fullOut[i]))
            }
            // 32px overlap strictly exceeds ArtCNN's 27-layer 3x3 receptive field radius -> exact zero-seam match.
            #expect(maxDiff32 < 1e-6)
            // Conversely, 4px overlap must measurably diverge at tile seams, proving the test exercises real 27-layer coupling.
            #expect(maxDiff4 > 1e-4)
        }
    }

    @Test func `Automatic tiling policy activates 2x2 32px overlap on 16 GiB or smaller Macs`() throws {
        let lowRamContext = try GPUContext(physicalMemoryBytes: 16 * 1024 * 1024 * 1024)
        let highRamContext = try GPUContext(physicalMemoryBytes: 64 * 1024 * 1024 * 1024)
        let weights = SyntheticArtCNNFactory.makeIdentityInitializers()

        let lowRamUpscaler = try ArtCNNUpscaler(
            context: lowRamContext,
            initializers: weights,
            configuration: .charlotteDefault
        )
        let highRamUpscaler = try ArtCNNUpscaler(
            context: highRamContext,
            initializers: weights,
            configuration: .charlotteDefault
        )

        #expect(lowRamUpscaler.resolvedTilingPlan(width: 1920, height: 1080) == .tiled2x2(overlap: 32))
        #expect(lowRamUpscaler.resolvedTilingPlan(width: 64, height: 32) == .fullFrame)
        #expect(highRamUpscaler.resolvedTilingPlan(width: 1920, height: 1080) == .fullFrame)
    }

    @Test func `FP16 fast mode runs cleanly on GPU and stays close to FP32`() async throws {
        let context = try GPUContext()
        let weights = SyntheticArtCNNFactory.makeCoupled27LayerInitializers()
        let fp32Upscaler = try ArtCNNUpscaler(
            context: context,
            initializers: weights,
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .disabled)
        )
        let fp16Upscaler = try ArtCNNUpscaler(
            context: context,
            initializers: weights,
            configuration: ArtCNNConfiguration(precision: .fp16, tiling: .disabled)
        )

        let input = SyntheticArtCNNFactory.makeHighContrastLuma(width: 64, height: 48)
        let out32 = try await fp32Upscaler.upscaleLumaRaw(input, width: 64, height: 48)
        let out16 = try await fp16Upscaler.upscaleLumaRaw(input, width: 64, height: 48)

        var maxDiff: Float = 0
        for i in 0..<out32.count {
            maxDiff = max(maxDiff, abs(out16[i] - out32[i]))
        }
        #expect(maxDiff < 5e-3)
    }

    @Test func `Loads ONNX model bytes via ONNXInitializerReader and upscales cleanly`() async throws {
        let context = try GPUContext()
        let modelBytes = SyntheticArtCNNFactory.encodeONNXModelData(
            initializers: SyntheticArtCNNFactory.makeIdentityInitializers()
        )
        let upscaler = try ArtCNNUpscaler(
            context: context,
            modelData: modelBytes,
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .disabled)
        )
        let input = try YUV420Frame.solid(width: 32, height: 16, format: .yuv420p8, y: 120, u: 90, v: 200)
        let output = try await upscaler.upscale(frame: input, targetHeight: 32)
        #expect(output.width == 64)
        #expect(output.height == 32)
        #expect(abs(Int(output.ySample(x: 32, y: 16)) - 480) <= 1)
    }

    @Test func `Invalid model weights, target height, and task cancellation throw expected errors`() async throws {
        let context = try GPUContext()

        // Missing weight tensor
        var incomplete = SyntheticArtCNNFactory.makeIdentityInitializers()
        incomplete.removeValue(forKey: "kernel_oih_12")
        #expect(throws: CharlotteGPUError.invalidArtCNNModel(reason: "Missing weight initializer 'kernel_oih_12'.")) {
            _ = try ArtCNNUpscaler(context: context, initializers: incomplete)
        }

        // Wrong dimensions
        var badShape = SyntheticArtCNNFactory.makeIdentityInitializers()
        badShape["kernel_oih_0"] = SyntheticArtCNNFactory.makeTensor(
            name: "kernel_oih_0",
            dims: [32, 1, 3, 3],
            values: [Float](repeating: 0, count: 32 * 9)
        )
        #expect(throws: CharlotteGPUError.invalidArtCNNModel(
            reason: "Weight 'kernel_oih_0' has dims [32, 1, 3, 3], expected [64, 1, 3, 3]."
        )) {
            _ = try ArtCNNUpscaler(context: context, initializers: badShape)
        }

        let upscaler = try ArtCNNUpscaler(
            context: context,
            initializers: SyntheticArtCNNFactory.makeIdentityInitializers()
        )
        let frame = try YUV420Frame.solid(width: 32, height: 16, format: .yuv420p8, y: 120, u: 128, v: 128)

        await #expect(throws: CharlotteGPUError.invalidTargetHeight(0)) {
            _ = try await upscaler.upscale(frame: frame, targetHeight: 0)
        }

        // Pre-cancelled task aborts immediately with CancellationError.
        let cancelledTask = Task {
            try await Task.sleep(for: .milliseconds(5))
            return try await upscaler.upscale(frame: frame, targetHeight: 32)
        }
        cancelledTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await cancelledTask.value
        }
    }

    @Test func `Floyd-Steinberg dithering clamps out-of-range ringing and handles NaN/Inf safely`() async throws {
        // 1. Direct NaN / +/-Inf / overshoot safety (must never trap and must never bleed unbounded error).
        let w = 16
        let h = 4
        var samples = [Float](repeating: 0.5, count: w * h)
        samples[0] = .nan
        samples[1] = .infinity
        samples[2] = -.infinity
        samples[3] = 2.5   // strong positive ringing
        samples[4] = -1.5  // strong negative ringing
        let dithered = ArtCNNUpscaler.floydSteinbergDitherTo10Bit(luma: samples, width: w, height: h, range: .limited)
        let values = dithered.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
        #expect(values[0] == 0)
        #expect(values[1] == 1023)
        #expect(values[2] == 0)
        #expect(values[3] == 1023)
        #expect(values[4] == 0)
        // Adjacent normal pixel at x=5 (0.5 -> 502) must NOT suffer tens-of-levels bleed from x=4's -1.5 overshoot!
        #expect(abs(Int(values[5]) - 502) <= 1)

        // 2. Sharp vertical step upscaled by 1.5x (Lanczos-3 rings outside [0, 1]) must not create serpentine zippering.
        let context = try GPUContext()
        let upscaler = try ArtCNNUpscaler(
            context: context,
            initializers: SyntheticArtCNNFactory.makeIdentityInitializers(),
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .disabled)
        )
        let srcW = 64, srcH = 32
        var y8 = [UInt8](repeating: 16, count: srcW * srcH)
        for y in 0..<srcH {
            for x in (srcW / 2)..<srcW {
                y8[y * srcW + x] = 235
            }
        }
        let uvCount = (srcW / 2) * (srcH / 2)
        let stepFrame = try YUV420Frame(
            width: srcW, height: srcH, format: .yuv420p8,
            yPlane: Data(y8),
            uPlane: Data(repeating: 128, count: uvCount),
            vPlane: Data(repeating: 128, count: uvCount)
        )
        let out = try await upscaler.upscale(frame: stepFrame, targetHeight: 48)
        var maxRowZigZag = 0
        for x in 0..<out.width {
            let diff = abs(Int(out.ySample(x: x, y: 24)) - Int(out.ySample(x: x, y: 25)))
            maxRowZigZag = max(maxRowZigZag, diff)
        }
        #expect(maxRowZigZag <= 1)
    }

    @Test(arguments: [
        (YUVPixelFormat.yuv420p8, UInt16(128)),
        (YUVPixelFormat.yuv420p16, UInt16(32768)),
    ])
    func `Full-range upscale preserves neutral chroma midpoint exactly`(
        format: YUVPixelFormat,
        neutralUV: UInt16
    ) async throws {
        let context = try GPUContext()
        let upscaler = try ArtCNNUpscaler(
            context: context,
            initializers: SyntheticArtCNNFactory.makeIdentityInitializers(),
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .disabled)
        )
        let fullMeta = ColorMetadata(primaries: .bt709, transfer: .bt709, matrix: .smpte170m, range: .full)
        let input = try YUV420Frame.solid(
            width: 32, height: 16, format: format, y: neutralUV, u: neutralUV, v: neutralUV, colorMetadata: fullMeta
        )
        let output = try await upscaler.upscale(frame: input, targetHeight: 24)
        #expect(output.uSample(x: output.chromaWidth / 2, y: output.chromaHeight / 2) == 512)
        #expect(output.vSample(x: output.chromaWidth / 2, y: output.chromaHeight / 2) == 512)
    }

    @Test func `Executable cache enforces bounded capacity and supports explicit clearing`() async throws {
        let context = try GPUContext()
        let upscaler = try ArtCNNUpscaler(
            context: context,
            initializers: SyntheticArtCNNFactory.makeIdentityInitializers(),
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .disabled)
        )

        for step in 0..<(ArtCNNUpscaler.maxCachedExecutables + 2) {
            let w = 8 + step * 2
            let h = 8
            let input = [Float](repeating: 0.5, count: w * h)
            _ = try await upscaler.upscaleLumaRaw(input, width: w, height: h)
        }
        #expect(upscaler.cachedExecutableCount == ArtCNNUpscaler.maxCachedExecutables)

        upscaler.clearExecutableCache()
        #expect(upscaler.cachedExecutableCount == 0)
    }
}
