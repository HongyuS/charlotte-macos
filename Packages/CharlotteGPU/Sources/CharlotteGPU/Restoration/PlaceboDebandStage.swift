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

    /// Runs all configured debanding passes on all 3 planes (`Y`, `U`, `V`) in 16-bit precision
    /// inside a single Metal command buffer.
    public func process(frame: YUV420Frame, frameIndex: UInt32 = 0) throws -> YUV420Frame {
        try autoreleasepool {
            try Task.checkCancellation()
            let w = frame.width
            let h = frame.height
            let cw = frame.chromaWidth
            let ch = frame.chromaHeight

            let rawY = try context.makeSharedBuffer(from: frame.yPlane)
            let rawU = try context.makeSharedBuffer(from: frame.uPlane)
            let rawV = try context.makeSharedBuffer(from: frame.vPlane)

            let srcY: any MTLBuffer
            let srcU: any MTLBuffer
            let srcV: any MTLBuffer
            if frame.format == .yuv420p16 {
                srcY = rawY
                srcU = rawU
                srcV = rawV
            } else {
                srcY = try context.makePrivateBuffer(length: w * h * 2)
                srcU = try context.makePrivateBuffer(length: cw * ch * 2)
                srcV = try context.makePrivateBuffer(length: cw * ch * 2)
            }

            let outY = try context.makeSharedBuffer(length: w * h * 2)
            let outU = try context.makeSharedBuffer(length: cw * ch * 2)
            let outV = try context.makeSharedBuffer(length: cw * ch * 2)

            try context.runCommandBuffer(stage: "PlaceboDeband.process") { cmdBuf in
                if frame.format != .yuv420p16 {
                    guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                        throw CharlotteGPUError.executionFailed(stage: "PlaceboDeband", reason: "No compute encoder.")
                    }
                    try context.encodePromotePlaneTo16Bit(
                        encoder: enc, srcBuf: rawY, dstBuf: srcY, count: w * h,
                        format: frame.format, range: frame.colorMetadata.range, isChroma: false
                    )
                    try context.encodePromotePlaneTo16Bit(
                        encoder: enc, srcBuf: rawU, dstBuf: srcU, count: cw * ch,
                        format: frame.format, range: frame.colorMetadata.range, isChroma: true
                    )
                    try context.encodePromotePlaneTo16Bit(
                        encoder: enc, srcBuf: rawV, dstBuf: srcV, count: cw * ch,
                        format: frame.format, range: frame.colorMetadata.range, isChroma: true
                    )
                    enc.endEncoding()
                }

                let (dbdY, dbdU, dbdV) = try encodePlanes16(
                    into: cmdBuf,
                    srcY: srcY,
                    srcU: srcU,
                    srcV: srcV,
                    width: w,
                    height: h,
                    chromaWidth: cw,
                    chromaHeight: ch,
                    frameIndex: frameIndex,
                    outputY: outY,
                    outputU: outU,
                    outputV: outV
                )
                if dbdY !== outY || dbdU !== outU || dbdV !== outV {
                    guard let blit = cmdBuf.makeBlitCommandEncoder() else {
                        throw CharlotteGPUError.executionFailed(stage: "PlaceboDeband", reason: "No blit encoder.")
                    }
                    if dbdY !== outY {
                        blit.copy(from: dbdY, sourceOffset: 0, to: outY, destinationOffset: 0, size: w * h * 2)
                    }
                    if dbdU !== outU {
                        blit.copy(from: dbdU, sourceOffset: 0, to: outU, destinationOffset: 0, size: cw * ch * 2)
                    }
                    if dbdV !== outV {
                        blit.copy(from: dbdV, sourceOffset: 0, to: outV, destinationOffset: 0, size: cw * ch * 2)
                    }
                    blit.endEncoding()
                }
            }

            return try YUV420Frame(
                width: w,
                height: h,
                format: .yuv420p16,
                colorMetadata: frame.colorMetadata,
                yPlane: Data(bytes: outY.contents(), count: w * h * 2),
                uPlane: Data(bytes: outU.contents(), count: cw * ch * 2),
                vPlane: Data(bytes: outV.contents(), count: cw * ch * 2)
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
        let outBuf = try context.makeSharedBuffer(length: byteCount)
        try context.runCommandBuffer(stage: "PlaceboDeband") { cmdBuf in
            let res = try encodePlane16(
                into: cmdBuf,
                srcBuf: srcBuf,
                width: width,
                height: height,
                seed: seed,
                outputBuf: outBuf
            )
            if res !== outBuf {
                guard let blit = cmdBuf.makeBlitCommandEncoder() else {
                    throw CharlotteGPUError.executionFailed(stage: "PlaceboDeband", reason: "No blit encoder.")
                }
                blit.copy(from: res, sourceOffset: 0, to: outBuf, destinationOffset: 0, size: byteCount)
                blit.endEncoding()
            }
        }
        return outBuf
    }

    /// Encodes all active deband passes for `Y`, `U`, and `V` planes into an existing `MTLCommandBuffer`
    /// using GPU-private `.r16Unorm` textures and hardware blit copies (zero CPU round-trips).
    internal func encodePlanes16(
        into cmdBuf: any MTLCommandBuffer,
        srcY: any MTLBuffer,
        srcU: any MTLBuffer,
        srcV: any MTLBuffer,
        width: Int,
        height: Int,
        chromaWidth: Int,
        chromaHeight: Int,
        frameIndex: UInt32,
        outputY: (any MTLBuffer)? = nil,
        outputU: (any MTLBuffer)? = nil,
        outputV: (any MTLBuffer)? = nil
    ) throws -> (y: any MTLBuffer, u: any MTLBuffer, v: any MTLBuffer) {
        let activePasses = configuration.passes.filter { $0.iterations > 0 && ($0.threshold > 0 || $0.grain > 0) }
        if activePasses.isEmpty {
            return (srcY, srcU, srcV)
        }

        let texAY = try context.makeTexture2D(
            width: width, height: height, pixelFormat: .r16Unorm,
            usage: [.shaderRead, .shaderWrite], storageMode: .private
        )
        let texBY = try context.makeTexture2D(
            width: width, height: height, pixelFormat: .r16Unorm,
            usage: [.shaderRead, .shaderWrite], storageMode: .private
        )
        let texAU = try context.makeTexture2D(
            width: chromaWidth, height: chromaHeight, pixelFormat: .r16Unorm,
            usage: [.shaderRead, .shaderWrite], storageMode: .private
        )
        let texBU = try context.makeTexture2D(
            width: chromaWidth, height: chromaHeight, pixelFormat: .r16Unorm,
            usage: [.shaderRead, .shaderWrite], storageMode: .private
        )
        let texAV = try context.makeTexture2D(
            width: chromaWidth, height: chromaHeight, pixelFormat: .r16Unorm,
            usage: [.shaderRead, .shaderWrite], storageMode: .private
        )
        let texBV = try context.makeTexture2D(
            width: chromaWidth, height: chromaHeight, pixelFormat: .r16Unorm,
            usage: [.shaderRead, .shaderWrite], storageMode: .private
        )

        let yBytesPerRow = width * 2
        let yBytesPerImage = width * height * 2
        let uvBytesPerRow = chromaWidth * 2
        let uvBytesPerImage = chromaWidth * chromaHeight * 2
        let ySize = MTLSize(width: width, height: height, depth: 1)
        let uvSize = MTLSize(width: chromaWidth, height: chromaHeight, depth: 1)
        let zeroOrigin = MTLOrigin(x: 0, y: 0, z: 0)

        // Blit buffers -> GPU-private r16Unorm textures.
        guard let blitIn = cmdBuf.makeBlitCommandEncoder() else {
            throw CharlotteGPUError.executionFailed(stage: "PlaceboDeband", reason: "No blit encoder.")
        }
        blitIn.copy(
            from: srcY, sourceOffset: 0, sourceBytesPerRow: yBytesPerRow, sourceBytesPerImage: yBytesPerImage,
            sourceSize: ySize, to: texAY, destinationSlice: 0, destinationLevel: 0, destinationOrigin: zeroOrigin
        )
        blitIn.copy(
            from: srcU, sourceOffset: 0, sourceBytesPerRow: uvBytesPerRow, sourceBytesPerImage: uvBytesPerImage,
            sourceSize: uvSize, to: texAU, destinationSlice: 0, destinationLevel: 0, destinationOrigin: zeroOrigin
        )
        blitIn.copy(
            from: srcV, sourceOffset: 0, sourceBytesPerRow: uvBytesPerRow, sourceBytesPerImage: uvBytesPerImage,
            sourceSize: uvSize, to: texAV, destinationSlice: 0, destinationLevel: 0, destinationOrigin: zeroOrigin
        )
        blitIn.endEncoding()

        // Execute deband passes for Y, U, V together in a single compute encoder.
        let pipe = try context.computePipeline(library: "PlaceboDeband", function: "placebo_deband_r16unorm")
        guard let enc = cmdBuf.makeComputeCommandEncoder() else {
            throw CharlotteGPUError.executionFailed(stage: "PlaceboDeband", reason: "No compute encoder.")
        }
        enc.setComputePipelineState(pipe)

        let tgY = GPUContext.threadgroupSize2D(for: pipe, width: width, height: height)
        let tgUV = GPUContext.threadgroupSize2D(for: pipe, width: chromaWidth, height: chromaHeight)
        let baseSeed = frameIndex &* 3

        var readY = texAY, writeY = texBY
        var readU = texAU, writeU = texBU
        var readV = texAV, writeV = texBV

        for (passIdx, pass) in activePasses.enumerated() {
            var paramsY = PlaceboDebandParamsMetal(
                width: UInt32(width), height: UInt32(height),
                iterations: UInt32(pass.iterations), frameIndex: baseSeed,
                radius: pass.radius, threshold: pass.threshold, grain: pass.grain
            )
            enc.setTexture(readY, index: 0)
            enc.setTexture(writeY, index: 1)
            enc.setBytes(&paramsY, length: MemoryLayout<PlaceboDebandParamsMetal>.size, index: 0)
            enc.dispatchThreads(ySize, threadsPerThreadgroup: tgY)

            var paramsU = PlaceboDebandParamsMetal(
                width: UInt32(chromaWidth), height: UInt32(chromaHeight),
                iterations: UInt32(pass.iterations), frameIndex: baseSeed &+ 1,
                radius: pass.radius, threshold: pass.threshold, grain: pass.grain
            )
            enc.setTexture(readU, index: 0)
            enc.setTexture(writeU, index: 1)
            enc.setBytes(&paramsU, length: MemoryLayout<PlaceboDebandParamsMetal>.size, index: 0)
            enc.dispatchThreads(uvSize, threadsPerThreadgroup: tgUV)

            var paramsV = PlaceboDebandParamsMetal(
                width: UInt32(chromaWidth), height: UInt32(chromaHeight),
                iterations: UInt32(pass.iterations), frameIndex: baseSeed &+ 2,
                radius: pass.radius, threshold: pass.threshold, grain: pass.grain
            )
            enc.setTexture(readV, index: 0)
            enc.setTexture(writeV, index: 1)
            enc.setBytes(&paramsV, length: MemoryLayout<PlaceboDebandParamsMetal>.size, index: 0)
            enc.dispatchThreads(uvSize, threadsPerThreadgroup: tgUV)

            if passIdx + 1 < activePasses.count {
                enc.memoryBarrier(scope: .textures)
            }
            swap(&readY, &writeY)
            swap(&readU, &writeU)
            swap(&readV, &writeV)
        }
        enc.endEncoding()

        // Blit final textures back into linear 16-bit buffers.
        let dstY = try outputY ?? context.makePrivateBuffer(length: yBytesPerImage)
        let dstU = try outputU ?? context.makePrivateBuffer(length: uvBytesPerImage)
        let dstV = try outputV ?? context.makePrivateBuffer(length: uvBytesPerImage)

        guard let blitOut = cmdBuf.makeBlitCommandEncoder() else {
            throw CharlotteGPUError.executionFailed(stage: "PlaceboDeband", reason: "No blit encoder.")
        }
        blitOut.copy(
            from: readY, sourceSlice: 0, sourceLevel: 0, sourceOrigin: zeroOrigin, sourceSize: ySize,
            to: dstY, destinationOffset: 0, destinationBytesPerRow: yBytesPerRow, destinationBytesPerImage: yBytesPerImage
        )
        blitOut.copy(
            from: readU, sourceSlice: 0, sourceLevel: 0, sourceOrigin: zeroOrigin, sourceSize: uvSize,
            to: dstU, destinationOffset: 0, destinationBytesPerRow: uvBytesPerRow, destinationBytesPerImage: uvBytesPerImage
        )
        blitOut.copy(
            from: readV, sourceSlice: 0, sourceLevel: 0, sourceOrigin: zeroOrigin, sourceSize: uvSize,
            to: dstV, destinationOffset: 0, destinationBytesPerRow: uvBytesPerRow, destinationBytesPerImage: uvBytesPerImage
        )
        blitOut.endEncoding()

        return (dstY, dstU, dstV)
    }

    /// Encodes all active deband passes for a single plane into an existing `MTLCommandBuffer`.
    internal func encodePlane16(
        into cmdBuf: any MTLCommandBuffer,
        srcBuf: any MTLBuffer,
        width: Int,
        height: Int,
        seed: UInt32,
        outputBuf: (any MTLBuffer)? = nil
    ) throws -> any MTLBuffer {
        let activePasses = configuration.passes.filter { $0.iterations > 0 && ($0.threshold > 0 || $0.grain > 0) }
        if activePasses.isEmpty {
            return srcBuf
        }

        let texA = try context.makeTexture2D(
            width: width, height: height, pixelFormat: .r16Unorm,
            usage: [.shaderRead, .shaderWrite], storageMode: .private
        )
        let texB = try context.makeTexture2D(
            width: width, height: height, pixelFormat: .r16Unorm,
            usage: [.shaderRead, .shaderWrite], storageMode: .private
        )

        let bytesPerRow = width * 2
        let bytesPerImage = width * height * 2
        let size = MTLSize(width: width, height: height, depth: 1)
        let zeroOrigin = MTLOrigin(x: 0, y: 0, z: 0)

        guard let blitIn = cmdBuf.makeBlitCommandEncoder() else {
            throw CharlotteGPUError.executionFailed(stage: "PlaceboDeband", reason: "No blit encoder.")
        }
        blitIn.copy(
            from: srcBuf, sourceOffset: 0, sourceBytesPerRow: bytesPerRow, sourceBytesPerImage: bytesPerImage,
            sourceSize: size, to: texA, destinationSlice: 0, destinationLevel: 0, destinationOrigin: zeroOrigin
        )
        blitIn.endEncoding()

        let pipe = try context.computePipeline(library: "PlaceboDeband", function: "placebo_deband_r16unorm")
        guard let enc = cmdBuf.makeComputeCommandEncoder() else {
            throw CharlotteGPUError.executionFailed(stage: "PlaceboDeband", reason: "No compute encoder.")
        }
        enc.setComputePipelineState(pipe)
        let tg = GPUContext.threadgroupSize2D(for: pipe, width: width, height: height)

        var readTex = texA
        var writeTex = texB
        for (passIdx, pass) in activePasses.enumerated() {
            var params = PlaceboDebandParamsMetal(
                width: UInt32(width), height: UInt32(height),
                iterations: UInt32(pass.iterations), frameIndex: seed,
                radius: pass.radius, threshold: pass.threshold, grain: pass.grain
            )
            enc.setTexture(readTex, index: 0)
            enc.setTexture(writeTex, index: 1)
            enc.setBytes(&params, length: MemoryLayout<PlaceboDebandParamsMetal>.size, index: 0)
            enc.dispatchThreads(size, threadsPerThreadgroup: tg)
            if passIdx + 1 < activePasses.count {
                enc.memoryBarrier(scope: .textures)
            }
            swap(&readTex, &writeTex)
        }
        enc.endEncoding()

        let dstBuf = try outputBuf ?? context.makePrivateBuffer(length: bytesPerImage)
        guard let blitOut = cmdBuf.makeBlitCommandEncoder() else {
            throw CharlotteGPUError.executionFailed(stage: "PlaceboDeband", reason: "No blit encoder.")
        }
        blitOut.copy(
            from: readTex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: zeroOrigin, sourceSize: size,
            to: dstBuf, destinationOffset: 0, destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: bytesPerImage
        )
        blitOut.endEncoding()

        return dstBuf
    }
}
