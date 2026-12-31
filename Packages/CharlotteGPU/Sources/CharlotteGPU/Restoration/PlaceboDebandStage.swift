// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Metal

/// Parameters for a single `libplacebo` deband pass.
public struct PlaceboDebandPass: Sendable, Equatable {
    /// Initial sampling radius in pixels (scales linearly with iteration index `1...iterations`).
    public var radius: Float
    /// Cut-off threshold in `libplacebo` 1000ths units (`2.0` -> `0.002` of full normalized signal range).
    public var threshold: Float
    /// Number of 4-tap symmetric bilinear debanding iterations per pixel.
    public var iterations: Int
    /// Optional post-deband grain amount (`0` disables grain).
    public var grain: Float

    public init(radius: Float, threshold: Float, iterations: Int = 4, grain: Float = 0.0) {
        self.radius = radius
        self.threshold = threshold
        self.iterations = iterations
        self.grain = grain
    }
}

/// Multi-pass configuration for ``PlaceboDebandStage``.
public struct PlaceboDebandConfiguration: Sendable, Equatable {
    public var passes: [PlaceboDebandPass]

    public init(passes: [PlaceboDebandPass]) {
        self.passes = passes
    }

    /// Upstream Charlotte `vs/default.py:27-28` dual-pass preset:
    /// Pass 1 `(radius=32, thr=2, grain=0, iterations=4)` -> Pass 2 `(radius=64, thr=1.5, grain=0, iterations=4)`.
    public static let charlotteDefault = PlaceboDebandConfiguration(passes: [
        PlaceboDebandPass(radius: 32.0, threshold: 2.0, iterations: 4, grain: 0.0),
        PlaceboDebandPass(radius: 64.0, threshold: 1.5, iterations: 4, grain: 0.0),
    ])
}

/// Faithful Metal port of `libplacebo`'s `pl_shader_deband` using hardware bilinear `r16Unorm` texture sampling.
public final class PlaceboDebandStage: Sendable {
    private let context: GPUContext
    public let configuration: PlaceboDebandConfiguration

    private struct PlaceboDebandParamsMetal {
        var width: UInt32
        var height: UInt32
        var iterations: UInt32
        var frameIndex: UInt32
        var radius: Float
        var threshold: Float
        var grain: Float
    }

    public init(context: GPUContext, configuration: PlaceboDebandConfiguration = .charlotteDefault) {
        self.context = context
        self.configuration = configuration
    }

    /// Runs all configured debanding passes on all 3 planes (`Y`, `U`, `V`) in 16-bit precision.
    public func process(frame: YUV420Frame, frameIndex: UInt32 = 0) throws -> YUV420Frame {
        try autoreleasepool {
            try Task.checkCancellation()
            let frame16 = frame.promotedTo16Bit()

            let baseSeed = frameIndex &* 3
            let yOut = try processPlane16(
                planeData: frame16.yPlane,
                width: frame16.width,
                height: frame16.height,
                seed: baseSeed
            )
            let uOut = try processPlane16(
                planeData: frame16.uPlane,
                width: frame16.chromaWidth,
                height: frame16.chromaHeight,
                seed: baseSeed &+ 1
            )
            let vOut = try processPlane16(
                planeData: frame16.vPlane,
                width: frame16.chromaWidth,
                height: frame16.chromaHeight,
                seed: baseSeed &+ 2
            )

            return try YUV420Frame(
                width: frame16.width,
                height: frame16.height,
                format: .yuv420p16,
                colorMetadata: frame16.colorMetadata,
                yPlane: yOut,
                uPlane: uOut,
                vPlane: vOut
            )
        }
    }

    internal func processPlane16(
        planeData: Data,
        width: Int,
        height: Int,
        seed: UInt32
    ) throws -> Data {
        try autoreleasepool {
            let srcBuf = try context.makeSharedBuffer(from: planeData)
            let outBuf = try processPlaneBuffer16(srcBuf: srcBuf, width: width, height: height, seed: seed)
            return Data(bytes: outBuf.contents(), count: width * height * 2)
        }
    }

    internal func processPlaneBuffer16(
        srcBuf: any MTLBuffer,
        width: Int,
        height: Int,
        seed: UInt32
    ) throws -> any MTLBuffer {
        let byteCount = width * height * 2
        let activePasses = configuration.passes.filter { $0.iterations > 0 && ($0.threshold > 0 || $0.grain > 0) }
        if activePasses.isEmpty {
            let copy = try context.makeSharedBuffer(length: byteCount)
            copy.contents().copyMemory(from: srcBuf.contents(), byteCount: byteCount)
            return copy
        }

        let texA = try context.makeTexture2D(
            width: width,
            height: height,
            pixelFormat: .r16Unorm,
            usage: [.shaderRead, .shaderWrite],
            storageMode: .shared
        )
        let texB = try context.makeTexture2D(
            width: width,
            height: height,
            pixelFormat: .r16Unorm,
            usage: [.shaderRead, .shaderWrite],
            storageMode: .shared
        )

        let region = MTLRegionMake2D(0, 0, width, height)
        let bytesPerRow = width * 2
        texA.replace(region: region, mipmapLevel: 0, withBytes: srcBuf.contents(), bytesPerRow: bytesPerRow)

        let pipe = try context.computePipeline(library: "PlaceboDeband", function: "placebo_deband_r16unorm")
        var readTex = texA
        var writeTex = texB

        try context.runCommandBuffer(stage: "PlaceboDeband") { cmdBuf in
            guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "PlaceboDeband", reason: "No compute encoder.")
            }
            enc.setComputePipelineState(pipe)
            let tg = GPUContext.threadgroupSize2D(for: pipe, width: width, height: height)
            let grid = MTLSize(width: width, height: height, depth: 1)

            for pass in activePasses {
                var params = PlaceboDebandParamsMetal(
                    width: UInt32(width),
                    height: UInt32(height),
                    iterations: UInt32(pass.iterations),
                    frameIndex: seed,
                    radius: pass.radius,
                    threshold: pass.threshold,
                    grain: pass.grain
                )
                enc.setTexture(readTex, index: 0)
                enc.setTexture(writeTex, index: 1)
                enc.setBytes(&params, length: MemoryLayout<PlaceboDebandParamsMetal>.size, index: 0)
                enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
                enc.memoryBarrier(scope: .textures)
                swap(&readTex, &writeTex)
            }
            enc.endEncoding()
        }

        let outBuf = try context.makeSharedBuffer(length: byteCount)
        readTex.getBytes(outBuf.contents(), bytesPerRow: bytesPerRow, from: region, mipmapLevel: 0)
        return outBuf
    }
}
