// SPDX-License-Identifier: GPL-3.0-only

@testable import CharlotteGPU
import CharlotteMedia
import Darwin
import Foundation
import Testing

@Suite("ArtCNN MPSGraph Upscaler Tests", .serialized)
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

    @Test func `Fast UnsafePointer Floyd-Steinberg dither is bit-exact against scalar reference`() {
        for (w, h) in [(1, 3), (15, 7), (63, 31), (128, 64)] {
            var samples = SyntheticArtCNNFactory.makeHighContrastLuma(width: w, height: h)
            // Inject extreme ringing, NaN, +Inf, -Inf, -0.0
            if samples.count >= 6 {
                samples[0] = .nan
                samples[1] = .infinity
                samples[2] = -.infinity
                samples[3] = 2.35
                samples[4] = -1.25
                samples[5] = -0.0
            }

            for range in ColorRange.allCases {
                let ref = ArtCNNUpscaler.floydSteinbergDitherTo10BitReference(
                    luma: samples, width: w, height: h, range: range
                )
                let fast = ArtCNNUpscaler.floydSteinbergDitherTo10Bit(
                    luma: samples, width: w, height: h, range: range
                )
                #expect(fast == ref)

                // Also test odd-byte-offset (unaligned) destination buffer fallback path.
                var unaligned = Data(count: w * h * 2 + 1)
                samples.withUnsafeBufferPointer { src in
                    unaligned.withUnsafeMutableBytes { raw in
                        ArtCNNUpscaler.floydSteinbergDitherTo10Bit(
                            luma: src.baseAddress!,
                            width: w,
                            height: h,
                            range: range,
                            destinationBytes: raw.baseAddress!.advanced(by: 1)
                        )
                    }
                }
                #expect(Data(unaligned.dropFirst()) == ref)
            }
        }
    }

    @Test func `Zero-copy upscaleGPUPhase and finishDither match reference bit-for-bit across full, tiled, FP32, FP16, limited and full range`() async throws {
        let context = try GPUContext()
        let weights = SyntheticArtCNNFactory.makeCoupled27LayerInitializers()
        let restoration = MetalRestorationPipeline(context: context)

        for (srcW, srcH, targetH) in [(64, 48, 96), (64, 48, 72), (63, 31, 62), (48, 32, 32)] {
            let cw = (srcW + 1) / 2
            let ch = (srcH + 1) / 2
            var y8 = [UInt8](repeating: 0, count: srcW * srcH)
            for y in 0..<srcH {
                for x in 0..<srcW {
                    y8[y * srcW + x] = UInt8(20 + ((x * 7 + y * 11) % 210))
                }
            }
            var u8 = [UInt8](repeating: 0, count: cw * ch)
            var v8 = [UInt8](repeating: 0, count: cw * ch)
            for i in 0..<(cw * ch) {
                u8[i] = UInt8(60 + (i * 5) % 140)
                v8[i] = UInt8(80 + (i * 9) % 120)
            }

            for range in ColorRange.allCases {
                let meta = ColorMetadata(primaries: .bt709, transfer: .bt709, matrix: .smpte170m, range: range)
                let frame8 = try YUV420Frame(
                    width: srcW, height: srcH, format: .yuv420p8, colorMetadata: meta,
                    yPlane: Data(y8), uPlane: Data(u8), vPlane: Data(v8)
                )
                let raw8 = frame8.contiguousData()

                for precision in ArtCNNPrecision.allCases {
                    for tiling in [ArtCNNTilingMode.disabled, ArtCNNTilingMode.tiled2x2(overlap: 32)] {
                        let upscaler = try ArtCNNUpscaler(
                            context: context,
                            initializers: weights,
                            configuration: ArtCNNConfiguration(precision: precision, tiling: tiling)
                        )

                        // 1. Frame vs RawYUV420P8 vs upscale() parity
                        let refUpscaled = try await upscaler.upscale(frame: frame8, targetHeight: targetH)
                        let gpuFromRaw = try upscaler.upscaleGPUPhase(
                            rawYUV420P8: raw8, width: srcW, height: srcH, colorMetadata: meta, targetHeight: targetH
                        )
                        let rawContiguousOut = try upscaler.finishDitherToContiguousYUV420P10(gpuFromRaw)
                        let rawFrameOut = try upscaler.finishDitherToFrame(gpuFromRaw)
                        #expect(rawFrameOut == refUpscaled)
                        #expect(rawContiguousOut == refUpscaled.contiguousData())

                        // 2. Chained RestoredGPUBuffers (waitUntilCompleted: true AND false!) vs restored YUV420Frame
                        let restoredSync = try restoration.restoreRawYUV420P8ToGPUBuffers(
                            contiguousData: raw8, width: srcW, height: srcH, colorMetadata: meta,
                            frameIndex: 3, waitUntilCompleted: true
                        )
                        let restoredFrame = try restoredSync.toYUV420Frame()
                        let refFromRestoredFrame = try await upscaler.upscale(frame: restoredFrame, targetHeight: targetH)

                        let gpuFromRestoredSync = try upscaler.upscaleGPUPhase(from: restoredSync, targetHeight: targetH)
                        let outFromRestoredSync = try upscaler.finishDitherToContiguousYUV420P10(gpuFromRestoredSync)
                        #expect(outFromRestoredSync == refFromRestoredFrame.contiguousData())

                        let restoredAsync = try restoration.restoreRawYUV420P8ToGPUBuffers(
                            contiguousData: raw8, width: srcW, height: srcH, colorMetadata: meta,
                            frameIndex: 3, waitUntilCompleted: false
                        )
                        let gpuFromRestoredAsync = try upscaler.upscaleGPUPhase(from: restoredAsync, targetHeight: targetH)
                        let outFromRestoredAsync = try upscaler.finishDitherToContiguousYUV420P10(gpuFromRestoredAsync)
                        #expect(outFromRestoredAsync == refFromRestoredFrame.contiguousData())

                        // 3. Exact 2x luma cross-check against independent upscaleLumaRaw + scalar reference dither
                        if targetH == srcH * 2 && precision == .fp32 {
                            let invLimited: Float = 1.0 / 876.0
                            let invFull: Float = 1.0 / 1023.0
                            let lumaNorm = restoredFrame.planeSamples(restoredFrame.yPlane).map { sample -> Float in
                                switch range {
                                case .limited: return (Float(sample) - 64.0) * invLimited
                                case .full: return Float(sample) * invFull
                                }
                            }
                            let rawDoubled = try await upscaler.upscaleLumaRaw(lumaNorm, width: srcW, height: srcH)
                            let expectedY10 = ArtCNNUpscaler.floydSteinbergDitherTo10BitReference(
                                luma: rawDoubled, width: srcW * 2, height: srcH * 2, range: range
                            )
                            #expect(refFromRestoredFrame.yPlane == expectedY10)
                        }
                        upscaler.clearExecutableCache()
                    }
                }
            }
        }
    }

    @Test func `Cross-queue upscaleGPUPhase synchronizes async RestoredGPUBuffers from another GPUContext cleanly`() async throws {
        let ctxA = try GPUContext()
        let ctxB = try GPUContext()
        #expect(ctxA.commandQueue !== ctxB.commandQueue)

        let restorationA = MetalRestorationPipeline(context: ctxA)
        let weights = SyntheticArtCNNFactory.makeCoupled27LayerInitializers()
        let upscalerA = try ArtCNNUpscaler(
            context: ctxA,
            initializers: weights,
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .disabled)
        )
        let upscalerB = try ArtCNNUpscaler(
            context: ctxB,
            initializers: weights,
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .disabled)
        )
        defer {
            upscalerA.clearExecutableCache()
            upscalerB.clearExecutableCache()
        }

        let w = 64, h = 48
        let cw = w / 2, ch = h / 2
        var raw = Data(count: w * h + 2 * cw * ch)
        raw.withUnsafeMutableBytes { buf in
            let p = buf.bindMemory(to: UInt8.self)
            for i in 0..<(w * h) { p[i] = UInt8(32 + (i * 13) % 180) }
            for i in (w * h)..<(w * h + 2 * cw * ch) { p[i] = UInt8(96 + (i * 7) % 64) }
        }

        // Produce reference on same context (sync).
        let restoredSync = try restorationA.restoreRawYUV420P8ToGPUBuffers(
            contiguousData: raw, width: w, height: h, frameIndex: 2, waitUntilCompleted: true
        )
        let refOut = try upscalerA.finishDitherToContiguousYUV420P10(
            try upscalerA.upscaleGPUPhase(from: restoredSync, targetHeight: 96)
        )

        // Produce async RestoredGPUBuffers on ctxA, then consume on ctxB's distinct MTLCommandQueue.
        let restoredAsyncA = try restorationA.restoreRawYUV420P8ToGPUBuffers(
            contiguousData: raw, width: w, height: h, frameIndex: 2, waitUntilCompleted: false
        )
        let crossGPUOut = try upscalerB.upscaleGPUPhase(from: restoredAsyncA, targetHeight: 96)
        let chromaBufs = try crossGPUOut.completedChromaBuffers()
        #expect(chromaBufs.u10.length >= crossGPUOut.chromaByteCount)
        #expect(chromaBufs.v10.length >= crossGPUOut.chromaByteCount)

        let crossData = try upscalerB.finishDitherToContiguousYUV420P10(crossGPUOut)
        #expect(crossData == refOut)
    }

    @Test func `ArtCNNUpscaler handles minimum 1x1 dimensions cleanly across 2x and 1x targets`() async throws {
        let context = try GPUContext()
        let restoration = MetalRestorationPipeline(context: context)
        let upscaler = try ArtCNNUpscaler(
            context: context,
            initializers: SyntheticArtCNNFactory.makeIdentityInitializers(),
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .disabled)
        )
        defer { upscaler.clearExecutableCache() }

        let frame1x1 = try YUV420Frame(
            width: 1, height: 1, format: .yuv420p8,
            yPlane: Data([120]), uPlane: Data([90]), vPlane: Data([200])
        )
        let raw = frame1x1.contiguousData()

        for targetH in [2, 1] {
            let expectedW = targetH
            let viaUpscale = try await upscaler.upscale(frame: frame1x1, targetHeight: targetH)
            #expect(viaUpscale.width == expectedW)
            #expect(viaUpscale.height == targetH)
            #expect(viaUpscale.format == .yuv420p10)
            #expect(abs(Int(viaUpscale.ySample(x: 0, y: 0)) - 480) <= 1)
            #expect(abs(Int(viaUpscale.uSample(x: 0, y: 0)) - 360) <= 1)
            #expect(abs(Int(viaUpscale.vSample(x: 0, y: 0)) - 800) <= 1)

            let viaRaw = try upscaler.upscaleGPUPhase(
                rawYUV420P8: raw, width: 1, height: 1, targetHeight: targetH
            )
            #expect(try upscaler.finishDitherToContiguousYUV420P10(viaRaw) == viaUpscale.contiguousData())
            #expect(try upscaler.finishDitherToFrame(viaRaw) == viaUpscale)

            let restored = try restoration.restoreRawYUV420P8ToGPUBuffers(
                contiguousData: raw, width: 1, height: 1, frameIndex: 0, waitUntilCompleted: false
            )
            let fromRestored = try upscaler.upscaleGPUPhase(from: restored, targetHeight: targetH)
            let fromRestoredFrame = try upscaler.finishDitherToFrame(fromRestored)
            #expect(fromRestoredFrame.width == expectedW)
            #expect(fromRestoredFrame.height == targetH)
            #expect(try upscaler.finishDitherToContiguousYUV420P10(fromRestored) == fromRestoredFrame.contiguousData())
        }
    }

    @Test func `51-layer R16F96 topology produces bit-exact zero-seam 2x2 and 3x3 tiling with 64px overlap and memory-aware auto policy`() async throws {
        let context = try GPUContext()
        let weights51 = SyntheticArtCNNFactory.makeCoupledLumaInitializers(blocks: 16, channels: 96)

        let fullUpscaler = try ArtCNNUpscaler(
            context: context,
            initializers: weights51,
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .disabled)
        )
        #expect(fullUpscaler.topology == ArtCNNTopology(
            kind: .lumaDoubler,
            inputChannels: 1,
            outputChannels: 1,
            residualBlocks: 16,
            featureChannels: 96,
            convLayerCount: 51
        ))
        #expect(fullUpscaler.topology.receptiveFieldRadius == 51)
        #expect(fullUpscaler.topology.recommendedTileOverlap == 64)

        let tiled2x2 = try ArtCNNUpscaler(
            context: context,
            initializers: weights51,
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .tiled2x2(overlap: 64))
        )
        let tiled3x3 = try ArtCNNUpscaler(
            context: context,
            initializers: weights51,
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .tiled(columns: 3, rows: 3, overlap: 64))
        )
        let tiledTooSmall = try ArtCNNUpscaler(
            context: context,
            initializers: weights51,
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .tiled2x2(overlap: 32))
        )
        defer {
            fullUpscaler.clearExecutableCache()
            tiled2x2.clearExecutableCache()
            tiled3x3.clearExecutableCache()
            tiledTooSmall.clearExecutableCache()
        }

        // Verify zero-seam across both even (160x120) and odd (129x97) dimensions.
        for (w, h) in [(160, 120), (129, 97)] {
            let input = SyntheticArtCNNFactory.makeHighContrastLuma(width: w, height: h)
            let fullOut = try await fullUpscaler.upscaleLumaRaw(input, width: w, height: h)
            let out2x2 = try await tiled2x2.upscaleLumaRaw(input, width: w, height: h)
            let out3x3 = try await tiled3x3.upscaleLumaRaw(input, width: w, height: h)
            let outSmall = try await tiledTooSmall.upscaleLumaRaw(input, width: w, height: h)

            var maxDiff2x2: Float = 0
            var maxDiff3x3: Float = 0
            var maxDiffSmall: Float = 0
            for i in 0..<fullOut.count {
                maxDiff2x2 = max(maxDiff2x2, abs(out2x2[i] - fullOut[i]))
                maxDiff3x3 = max(maxDiff3x3, abs(out3x3[i] - fullOut[i]))
                maxDiffSmall = max(maxDiffSmall, abs(outSmall[i] - fullOut[i]))
            }
            #expect(maxDiff2x2 < 1e-6)
            #expect(maxDiff3x3 < 1e-6)
            #expect(maxDiffSmall > 1e-4)
        }

        // Verify memory-aware auto tiling plan across 8 / 16 / 24 / 64 GiB unified memory budgets.
        let giB: UInt64 = 1024 * 1024 * 1024
        let ram8FP32 = try ArtCNNUpscaler(
            context: try GPUContext(physicalMemoryBytes: 8 * giB),
            initializers: weights51,
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .auto)
        )
        let ram16FP32 = try ArtCNNUpscaler(
            context: try GPUContext(physicalMemoryBytes: 16 * giB),
            initializers: weights51,
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .auto)
        )
        let ram24FP32 = try ArtCNNUpscaler(
            context: try GPUContext(physicalMemoryBytes: 24 * giB),
            initializers: weights51,
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .auto)
        )
        let ram24FP16 = try ArtCNNUpscaler(
            context: try GPUContext(physicalMemoryBytes: 24 * giB),
            initializers: weights51,
            configuration: ArtCNNConfiguration(precision: .fp16, tiling: .auto)
        )
        let ram64FP32 = try ArtCNNUpscaler(
            context: try GPUContext(physicalMemoryBytes: 64 * giB),
            initializers: weights51,
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .auto)
        )

        #expect(ram8FP32.resolvedTilingPlan(width: 1920, height: 1080) == .tiled(columns: 3, rows: 3, overlap: 64))
        #expect(ram16FP32.resolvedTilingPlan(width: 1920, height: 1080) == .tiled2x2(overlap: 64))
        #expect(ram24FP32.resolvedTilingPlan(width: 1920, height: 1080) == .tiled2x2(overlap: 64))
        #expect(ram24FP16.resolvedTilingPlan(width: 1920, height: 1080) == .fullFrame)
        #expect(ram64FP32.resolvedTilingPlan(width: 1920, height: 1080) == .fullFrame)
    }

    @Test func `Chroma CNN 3-to-2 topology preserves SMPTE 170M colors, neutral gray, and zero-seam tiling across 1440p and 2160p`() async throws {
        let context = try GPUContext()

        // 1. Coupled 3->2 chroma raw inference: full-frame vs 2x2 (overlap 32) zero seam.
        let coupledChromaWeights = SyntheticArtCNNFactory.makeCoupledChromaInitializers(blocks: 8, channels: 64)
        let chromaFull = try ArtCNNUpscaler(
            context: context,
            initializers: coupledChromaWeights,
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .disabled)
        )
        let chromaTiled32 = try ArtCNNUpscaler(
            context: context,
            initializers: coupledChromaWeights,
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .tiled2x2(overlap: 32))
        )
        let chromaTiled4 = try ArtCNNUpscaler(
            context: context,
            initializers: coupledChromaWeights,
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .tiled2x2(overlap: 4))
        )
        defer {
            chromaFull.clearExecutableCache()
            chromaTiled32.clearExecutableCache()
            chromaTiled4.clearExecutableCache()
        }

        #expect(chromaFull.topology == ArtCNNTopology(
            kind: .chromaReconstructor,
            inputChannels: 3,
            outputChannels: 2,
            residualBlocks: 8,
            featureChannels: 64,
            convLayerCount: 27
        ))
        #expect(chromaFull.topology.scaleFactor == 1)
        #expect(chromaFull.topology.recommendedTileOverlap == 32)

        let w = 128, h = 96
        let lumaPattern = SyntheticArtCNNFactory.makeHighContrastLuma(width: w, height: h)
        var ycbcr = [Float](repeating: 0.5, count: w * h * 3)
        for i in 0..<(w * h) {
            ycbcr[i * 3 + 0] = lumaPattern[i]
            ycbcr[i * 3 + 1] = 0.25 + 0.5 * lumaPattern[(i * 7) % (w * h)]
            ycbcr[i * 3 + 2] = 0.75 - 0.5 * lumaPattern[(i * 11) % (w * h)]
        }
        let rawFull = try await chromaFull.reconstructChromaRaw(ycbcr, width: w, height: h)
        let rawTiled32 = try await chromaTiled32.reconstructChromaRaw(ycbcr, width: w, height: h)
        let rawTiled4 = try await chromaTiled4.reconstructChromaRaw(ycbcr, width: w, height: h)

        var maxDiff32: Float = 0
        var maxDiff4: Float = 0
        for i in 0..<rawFull.count {
            maxDiff32 = max(maxDiff32, abs(rawTiled32[i] - rawFull[i]))
            maxDiff4 = max(maxDiff4, abs(rawTiled4[i] - rawFull[i]))
        }
        #expect(maxDiff32 < 1e-6)
        #expect(maxDiff4 > 1e-4)

        // 2. End-to-end paired Luma + Identity Chroma CNN: verify SMPTE 170M <-> BT.709 matrix round-trip,
        //    neutral gray invariance, 8-bit/10-bit limited/full range, 1440p & 2160p, full-frame & tiled!
        let lumaIdWeights = SyntheticArtCNNFactory.makeIdentityInitializers()
        let chromaIdWeights = SyntheticArtCNNFactory.makeIdentityChromaInitializers()

        for tiling in [ArtCNNTilingMode.disabled, ArtCNNTilingMode.tiled2x2(overlap: 32)] {
            for precision in ArtCNNPrecision.allCases {
                let cfg = ArtCNNConfiguration(precision: precision, tiling: tiling)
                let chromaU = try ArtCNNUpscaler(context: context, initializers: chromaIdWeights, configuration: cfg)
                let lumaU = try ArtCNNUpscaler(
                    context: context,
                    initializers: lumaIdWeights,
                    configuration: cfg,
                    chromaUpscaler: chromaU
                )
                defer { lumaU.clearExecutableCache() }

                // Solid saturated SMPTE 170M limited-range color at 1.5x (1440p ratio) and 2x (2160p ratio).
                for targetH in [72, 96] {
                    let frame8 = try YUV420Frame.solid(
                        width: 64, height: 48, format: .yuv420p8,
                        y: 120, u: 90, v: 200, colorMetadata: .genshinDefault
                    )
                    let out = try await lumaU.upscale(frame: frame8, targetHeight: targetH)
                    #expect(out.width == (64 * targetH) / 48)
                    #expect(out.height == targetH)
                    #expect(abs(Int(out.ySample(x: out.width / 2, y: out.height / 2)) - 480) <= 1)
                    #expect(abs(Int(out.uSample(x: out.chromaWidth / 2, y: out.chromaHeight / 2)) - 360) <= 2)
                    #expect(abs(Int(out.vSample(x: out.chromaWidth / 2, y: out.chromaHeight / 2)) - 800) <= 2)

                    // Neutral gray must preserve exact 512 chroma midpoint across SMPTE 170M -> BT.709 -> SMPTE 170M!
                    let grayFrame = try YUV420Frame.solid(
                        width: 64, height: 48, format: .yuv420p10,
                        y: 500, u: 512, v: 512, colorMetadata: .genshinDefault
                    )
                    let grayOut = try await lumaU.upscale(frame: grayFrame, targetHeight: targetH)
                    #expect(grayOut.uSample(x: grayOut.chromaWidth / 2, y: grayOut.chromaHeight / 2) == 512)
                    #expect(grayOut.vSample(x: grayOut.chromaWidth / 2, y: grayOut.chromaHeight / 2) == 512)
                }
            }
        }

        // 3. Invalid role pairings and malformed topologies must throw invalidArtCNNModel.
        #expect(throws: CharlotteGPUError.self) {
            _ = try ArtCNNUpscaler(
                context: context,
                initializers: lumaIdWeights,
                chromaUpscaler: try ArtCNNUpscaler(context: context, initializers: lumaIdWeights)
            )
        }
        await #expect(throws: CharlotteGPUError.self) {
            _ = try await chromaFull.upscaleLumaRaw([Float](repeating: 0.5, count: 16), width: 4, height: 4)
        }
        var badLayerCount = SyntheticArtCNNFactory.makeIdentityInitializers()
        badLayerCount["kernel_oih_27"] = SyntheticArtCNNFactory.makeTensor(
            name: "kernel_oih_27", dims: [64, 64, 3, 3], values: [Float](repeating: 0, count: 64 * 64 * 9)
        )
        #expect(throws: CharlotteGPUError.self) {
            _ = try ArtCNNUpscaler(context: context, initializers: badLayerCount)
        }
    }

    @Test func `Real bundled ArtCNN R8F64, R16F96, and R8F64_Chroma ONNX models infer bit-accurately and zero-seam`() async throws {
        // Locate repository App/Resources/Models relative to this test file.
        var root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        var modelsDir: URL?
        for _ in 0..<8 {
            let candidate = root.appendingPathComponent("App/Resources/Models", isDirectory: true)
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("ArtCNN_R16F96.onnx").path) {
                modelsDir = candidate
                break
            }
            root = root.deletingLastPathComponent()
        }
        let dir = try #require(modelsDir, "App/Resources/Models with bundled ArtCNN v1.6.2 ONNX weights not found")
        let r8URL = dir.appendingPathComponent("ArtCNN_R8F64.onnx")
        let r16URL = dir.appendingPathComponent("ArtCNN_R16F96.onnx")
        let chromaURL = dir.appendingPathComponent("ArtCNN_R8F64_Chroma.onnx")

        let context = try GPUContext()
        let r8 = try ArtCNNUpscaler(context: context, modelURL: r8URL, configuration: ArtCNNConfiguration(precision: .fp32, tiling: .disabled))
        let r16Full = try ArtCNNUpscaler(context: context, modelURL: r16URL, configuration: ArtCNNConfiguration(precision: .fp32, tiling: .disabled))
        let r16Tiled = try ArtCNNUpscaler(context: context, modelURL: r16URL, configuration: ArtCNNConfiguration(precision: .fp32, tiling: .tiled2x2(overlap: 64)))
        let chromaFull = try ArtCNNUpscaler(context: context, modelURL: chromaURL, configuration: ArtCNNConfiguration(precision: .fp32, tiling: .disabled))
        let chromaTiled = try ArtCNNUpscaler(context: context, modelURL: chromaURL, configuration: ArtCNNConfiguration(precision: .fp32, tiling: .tiled2x2(overlap: 32)))
        defer {
            r8.clearExecutableCache()
            r16Full.clearExecutableCache()
            r16Tiled.clearExecutableCache()
            chromaFull.clearExecutableCache()
            chromaTiled.clearExecutableCache()
        }

        #expect(r8.topology == ArtCNNTopology(kind: .lumaDoubler, inputChannels: 1, outputChannels: 1, residualBlocks: 8, featureChannels: 64, convLayerCount: 27))
        #expect(r16Full.topology == ArtCNNTopology(kind: .lumaDoubler, inputChannels: 1, outputChannels: 1, residualBlocks: 16, featureChannels: 96, convLayerCount: 51))
        #expect(chromaFull.topology == ArtCNNTopology(kind: .chromaReconstructor, inputChannels: 3, outputChannels: 2, residualBlocks: 8, featureChannels: 64, convLayerCount: 27))

        // Verify real R16F96 zero-seam full-frame vs 2x2 (overlap 64) on high-contrast pattern.
        let w = 128, h = 96
        let luma = SyntheticArtCNNFactory.makeHighContrastLuma(width: w, height: h)
        let r16FullOut = try await r16Full.upscaleLumaRaw(luma, width: w, height: h)
        let r16TiledOut = try await r16Tiled.upscaleLumaRaw(luma, width: w, height: h)
        var r16MaxDiff: Float = 0
        for i in 0..<r16FullOut.count {
            r16MaxDiff = max(r16MaxDiff, abs(r16FullOut[i] - r16TiledOut[i]))
        }
        #expect(r16MaxDiff < 1e-5)

        // Verify real R8F64_Chroma zero-seam full-frame vs 2x2 (overlap 32).
        var ycbcr = [Float](repeating: 0.5, count: w * h * 3)
        for i in 0..<(w * h) {
            ycbcr[i * 3 + 0] = luma[i]
            ycbcr[i * 3 + 1] = 0.35 + 0.3 * luma[i]
            ycbcr[i * 3 + 2] = 0.65 - 0.3 * luma[i]
        }
        let cFullOut = try await chromaFull.reconstructChromaRaw(ycbcr, width: w, height: h)
        let cTiledOut = try await chromaTiled.reconstructChromaRaw(ycbcr, width: w, height: h)
        var chromaMaxDiff: Float = 0
        for i in 0..<cFullOut.count {
            chromaMaxDiff = max(chromaMaxDiff, abs(cFullOut[i] - cTiledOut[i]))
        }
        #expect(chromaMaxDiff < 1e-5)

        // End-to-end real R16F96 + R8F64_Chroma on solid SMPTE 170M frame -> 1440p & 2160p aspect targets.
        let paired = try ArtCNNUpscaler(
            context: context,
            modelURL: r16URL,
            configuration: ArtCNNConfiguration(precision: .fp32, tiling: .disabled),
            chromaUpscaler: chromaFull
        )
        defer { paired.clearExecutableCache() }

        let solid = try YUV420Frame.solid(width: 64, height: 48, format: .yuv420p8, y: 120, u: 90, v: 200)
        for targetH in [72, 96] {
            let out = try await paired.upscale(frame: solid, targetHeight: targetH)
            #expect(abs(Int(out.ySample(x: out.width / 2, y: out.height / 2)) - 480) <= 3)
            #expect(abs(Int(out.uSample(x: out.chromaWidth / 2, y: out.chromaHeight / 2)) - 360) <= 4)
            #expect(abs(Int(out.vSample(x: out.chromaWidth / 2, y: out.chromaHeight / 2)) - 800) <= 4)
        }
    }
}
