// SPDX-License-Identifier: GPL-3.0-only

import CharlotteMedia
import Foundation
import Metal
import MetalPerformanceShaders
import MetalPerformanceShadersGraph
import os

/// Compute precision for ``ArtCNNUpscaler``.
public enum ArtCNNPrecision: String, Sendable, Equatable, Hashable, CaseIterable {
    /// Default full IEEE-754 FP32 execution (`~7.15e-7` max diff vs CPU FP32 reference).
    case fp32
    /// Optional GPU FP16 fast mode (never routes to Neural Engine).
    case fp16
}

/// Tiling policy for ``ArtCNNUpscaler`` to stay within unified memory limits on 8–16 GiB Macs.
public enum ArtCNNTilingMode: Sendable, Equatable, Hashable {
    /// Automatically enables 2×2 tiling with `32px` overlap when system RAM is `<= lowMemoryThresholdBytes`
    /// (default 16 GiB) and frame dimensions are at least `128x128`.
    case auto
    /// Always runs full-frame inference in a single `MPSGraph` dispatch.
    case disabled
    /// Splits inference into 2×2 tiles with the specified pixel overlap (`32` guarantees bit-exact zero seam).
    case tiled2x2(overlap: Int = 32)
}

/// Configuration for ``ArtCNNUpscaler``.
public struct ArtCNNConfiguration: Sendable, Equatable, Hashable {
    public var precision: ArtCNNPrecision
    public var tiling: ArtCNNTilingMode
    /// Unified memory threshold below or equal to which `.auto` enables 2×2 `32px`-overlap tiling (default 16 GiB).
    public var lowMemoryThresholdBytes: UInt64

    public init(
        precision: ArtCNNPrecision = .fp32,
        tiling: ArtCNNTilingMode = .auto,
        lowMemoryThresholdBytes: UInt64 = 16 * 1024 * 1024 * 1024
    ) {
        self.precision = precision
        self.tiling = tiling
        self.lowMemoryThresholdBytes = lowMemoryThresholdBytes
    }

    /// Default bit-exact FP32 configuration with automatic 16 GiB 2×2 `32px`-overlap tiling.
    public static let charlotteDefault = ArtCNNConfiguration()
}

/// Resolved execution plan describing whether a frame executes full-frame or 2×2 tiled.
public enum ArtCNNResolvedTiling: Sendable, Equatable {
    case fullFrame
    case tiled2x2(overlap: Int)
}

/// Native Apple Silicon `MPSGraph` implementation of `ArtCNN_R8F64` 2× luma super-resolution
/// plus Lanczos-3 scaling, Floyd-Steinberg error-diffusion dithering, and chroma scaling (`vs/upscale.py`).
///
/// Loads the 56 FP32 initializers directly from `ArtCNN_R8F64.onnx` via ``CharlotteMedia/ONNXInitializerReader``
/// (zero Python, zero ONNX Runtime, zero CoreML ANE) and executes in Full NHWC on a Metal 3 `MTLCommandQueue`.
public final class ArtCNNUpscaler: @unchecked Sendable {
    private struct LayerWeights: Sendable {
        let weightShape: [Int]
        let weightDataFP32: Data
        let biasShape: [Int]
        let biasDataFP32: Data
    }

    private struct ExecutableKey: Hashable, Sendable {
        let width: Int
        let height: Int
        let precision: ArtCNNPrecision
    }

    private struct LanczosParamsMetal {
        var srcWidth: UInt32
        var srcHeight: UInt32
        var dstWidth: UInt32
        var dstHeight: UInt32
        var sitingOffset: Float
    }

    private struct NormalizePlaneParamsMetal {
        var count: UInt32
        var offset: Float
        var scale: Float
    }

    private struct ExecutableCacheState {
        var entries: [ExecutableKey: MPSGraphExecutable] = [:]
        var lruOrder: [ExecutableKey] = []
    }

    /// Maximum number of compiled `MPSGraphExecutable` shapes retained simultaneously.
    public static let maxCachedExecutables = 8

    public let context: GPUContext
    public let configuration: ArtCNNConfiguration

    private let layers: [LayerWeights]
    private let clipMin: Double
    private let clipMax: Double
    private let executableCache = OSAllocatedUnfairLock<ExecutableCacheState>(initialState: ExecutableCacheState())

    /// Number of currently cached compiled `MPSGraphExecutable` entries.
    public var cachedExecutableCount: Int {
        executableCache.withLock { $0.entries.count }
    }

    /// Releases all cached compiled `MPSGraphExecutable` objects.
    public func clearExecutableCache() {
        autoreleasepool {
            executableCache.withLock {
                $0.entries.removeAll(keepingCapacity: false)
                $0.lruOrder.removeAll(keepingCapacity: false)
            }
        }
    }

    /// Loads `ArtCNN_R8F64.onnx` directly from disk via ``ONNXInitializerReader``.
    public convenience init(
        context: GPUContext,
        modelURL: URL,
        configuration: ArtCNNConfiguration = .charlotteDefault
    ) throws {
        let initializers = try ONNXInitializerReader.readInitializerMap(contentsOf: modelURL)
        try self.init(context: context, initializers: initializers, configuration: configuration)
    }

    /// Loads `ArtCNN_R8F64.onnx` bytes directly from memory via ``ONNXInitializerReader``.
    public convenience init(
        context: GPUContext,
        modelData: Data,
        configuration: ArtCNNConfiguration = .charlotteDefault
    ) throws {
        let list = try ONNXInitializerReader.readInitializers(from: modelData)
        var map: [String: ONNXTensor] = [:]
        map.reserveCapacity(list.count)
        for t in list {
            map[t.name] = t
        }
        try self.init(context: context, initializers: map, configuration: configuration)
    }

    /// Initializes the upscaler from a validated map of the 56 `ArtCNN_R8F64` ONNX FP32 initializers.
    public init(
        context: GPUContext,
        initializers: [String: ONNXTensor],
        configuration: ArtCNNConfiguration = .charlotteDefault
    ) throws {
        var parsedLayers: [LayerWeights] = []
        parsedLayers.reserveCapacity(27)

        for i in 0..<27 {
            let weightName = "kernel_oih_\(i)"
            let biasName = "const_\(2 * i + 1)"

            guard let wTensor = initializers[weightName] else {
                throw CharlotteGPUError.invalidArtCNNModel(reason: "Missing weight initializer '\(weightName)'.")
            }
            guard let bTensor = initializers[biasName] else {
                throw CharlotteGPUError.invalidArtCNNModel(reason: "Missing bias initializer '\(biasName)'.")
            }

            let expectedWDims: [Int]
            let expectedBDims: [Int]
            if i == 0 {
                expectedWDims = [64, 1, 3, 3]
                expectedBDims = [64]
            } else if i == 26 {
                expectedWDims = [4, 64, 3, 3]
                expectedBDims = [4]
            } else {
                expectedWDims = [64, 64, 3, 3]
                expectedBDims = [64]
            }

            guard wTensor.dims == expectedWDims else {
                throw CharlotteGPUError.invalidArtCNNModel(
                    reason: "Weight '\(weightName)' has dims \(wTensor.dims), expected \(expectedWDims)."
                )
            }
            guard bTensor.dims == expectedBDims else {
                throw CharlotteGPUError.invalidArtCNNModel(
                    reason: "Bias '\(biasName)' has dims \(bTensor.dims), expected \(expectedBDims)."
                )
            }

            parsedLayers.append(LayerWeights(
                weightShape: wTensor.dims,
                weightDataFP32: wTensor.rawData,
                biasShape: bTensor.dims,
                biasDataFP32: bTensor.rawData
            ))
        }

        let resolvedMin: Double
        if let minTensor = initializers["const_54"], let val = minTensor.floatValues.first {
            resolvedMin = Double(val)
        } else {
            resolvedMin = 0.0
        }

        let resolvedMax: Double
        if let maxTensor = initializers["const_55"], let val = maxTensor.floatValues.first {
            resolvedMax = Double(val)
        } else {
            resolvedMax = 1.0
        }

        self.context = context
        self.configuration = configuration
        self.layers = parsedLayers
        self.clipMin = resolvedMin
        self.clipMax = resolvedMax
    }

    /// Resolves whether a frame of `(width, height)` will execute full-frame or 2×2 tiled under the current configuration.
    public func resolvedTilingPlan(width: Int, height: Int) -> ArtCNNResolvedTiling {
        switch configuration.tiling {
        case .disabled:
            return .fullFrame
        case let .tiled2x2(overlap):
            let clamped = max(0, overlap)
            if width >= 4 && height >= 4 {
                return .tiled2x2(overlap: clamped)
            }
            return .fullFrame
        case .auto:
            if context.physicalMemoryBytes <= configuration.lowMemoryThresholdBytes && width >= 128 && height >= 128 {
                return .tiled2x2(overlap: 32)
            }
            return .fullFrame
        }
    }

    /// Runs raw 2× `ArtCNN_R8F64` super-resolution on a single-plane FP32 luma image `[0, 1]` of size `(width, height)`.
    ///
    /// - Returns: Row-major FP32 luma output of size `(width * 2) * (height * 2)` clamped to `[clipMin, clipMax]`.
    public func upscaleLumaRaw(
        _ luma: [Float],
        width: Int,
        height: Int
    ) async throws -> [Float] {
        try autoreleasepool {
            try Task.checkCancellation()
            guard width > 0, height > 0 else {
                throw CharlotteGPUError.invalidFrameDimensions(
                    width: width,
                    height: height,
                    reason: "ArtCNN input dimensions must be positive."
                )
            }
            guard luma.count == width * height else {
                throw CharlotteGPUError.invalidPlaneSize(plane: "LumaFP32", expected: width * height, actual: luma.count)
            }

            switch resolvedTilingPlan(width: width, height: height) {
            case .fullFrame:
                return try runSingleTile(luma, width: width, height: height)
            case let .tiled2x2(overlap):
                return try runTiled2x2(luma, width: width, height: height, overlap: overlap)
            }
        }
    }

    /// Upscales a ``YUV420Frame`` to `targetHeight`, matching `vs/upscale.py` verbatim:
    ///
    /// 1. Computes `targetWidth = frame.width * targetHeight / frame.height`.
    /// 2. Normalizes luma (`YUV420P8`, `YUV420P10`, or `YUV420P16`) in limited/full range to FP32 `[0, 1]`.
    /// 3. Runs `ArtCNN_R8F64` 2× luma super-resolution (full-frame or 2×2 `32px`-overlap tiled).
    /// 4. Resizes 2× luma to `(targetWidth, targetHeight)` via Metal Lanczos-3 and applies Floyd-Steinberg
    ///    error-diffusion dithering to 10-bit `GRAY10` limited range.
    /// 5. Scales `U` and `V` chroma planes via Metal Lanczos-3 (MPEG-2 left horizontal siting) to `YUV420P10`.
    public func upscale(frame: YUV420Frame, targetHeight: Int) async throws -> YUV420Frame {
        try autoreleasepool {
            try upscaleSync(frame: frame, targetHeight: targetHeight)
        }
    }

    private func upscaleSync(frame: YUV420Frame, targetHeight: Int) throws -> YUV420Frame {
        try Task.checkCancellation()
        guard targetHeight > 0 else {
            throw CharlotteGPUError.invalidTargetHeight(targetHeight)
        }
        let (scaledNumerator, numOverflow) = frame.width.multipliedReportingOverflow(by: targetHeight)
        guard !numOverflow else {
            throw CharlotteGPUError.invalidTargetHeight(targetHeight)
        }
        let targetWidth = scaledNumerator / frame.height
        guard targetWidth > 0 else {
            throw CharlotteGPUError.invalidTargetHeight(targetHeight)
        }

        // 1. Convert input luma plane to normalized FP32 [0, 1] on GPU.
        let lumaFP32 = try normalizeInputLuma(frame: frame)
        try Task.checkCancellation()

        // 2. Run 2x ArtCNN super-resolution on luma -> (2*W x 2*H) FP32.
        let doubledW = frame.width * 2
        let doubledH = frame.height * 2
        let doubledLuma: [Float]
        switch resolvedTilingPlan(width: frame.width, height: frame.height) {
        case .fullFrame:
            doubledLuma = try runSingleTile(lumaFP32, width: frame.width, height: frame.height)
        case let .tiled2x2(overlap):
            doubledLuma = try runTiled2x2(lumaFP32, width: frame.width, height: frame.height, overlap: overlap)
        }
        try Task.checkCancellation()

        // 3. Lanczos-3 resize luma (2*W x 2*H) -> (targetWidth x targetHeight) if dimensions differ.
        let resizedLuma: [Float]
        if doubledW == targetWidth && doubledH == targetHeight {
            resizedLuma = doubledLuma
        } else {
            resizedLuma = try runLanczos3F32(
                src: doubledLuma,
                srcWidth: doubledW,
                srcHeight: doubledH,
                dstWidth: targetWidth,
                dstHeight: targetHeight,
                horizontalSitingOffset: 0.5,
                verticalSitingOffset: 0.5
            )
        }
        try Task.checkCancellation()

        // 4. Floyd-Steinberg error-diffusion dither to 10-bit GRAY10 (limited or full range).
        let yPlane10 = Self.floydSteinbergDitherTo10Bit(
            luma: resizedLuma,
            width: targetWidth,
            height: targetHeight,
            range: frame.colorMetadata.range
        )
        try Task.checkCancellation()

        // 5. Lanczos-3 resize U and V chroma planes to target 4:2:0 10-bit dimensions.
        let dstChromaW = (targetWidth + 1) / 2
        let dstChromaH = (targetHeight + 1) / 2
        let uPlane10 = try scaleChromaPlaneTo10Bit(
            planeData: frame.uPlane,
            format: frame.format,
            range: frame.colorMetadata.range,
            srcWidth: frame.chromaWidth,
            srcHeight: frame.chromaHeight,
            dstWidth: dstChromaW,
            dstHeight: dstChromaH
        )
        try Task.checkCancellation()
        let vPlane10 = try scaleChromaPlaneTo10Bit(
            planeData: frame.vPlane,
            format: frame.format,
            range: frame.colorMetadata.range,
            srcWidth: frame.chromaWidth,
            srcHeight: frame.chromaHeight,
            dstWidth: dstChromaW,
            dstHeight: dstChromaH
        )

        return try YUV420Frame(
            width: targetWidth,
            height: targetHeight,
            format: .yuv420p10,
            colorMetadata: frame.colorMetadata,
            yPlane: yPlane10,
            uPlane: uPlane10,
            vPlane: vPlane10
        )
    }

    // MARK: - MPSGraph Execution & 2x2 Tiling

    private func runTiled2x2(
        _ luma: [Float],
        width: Int,
        height: Int,
        overlap: Int
    ) throws -> [Float] {
        let midX = width / 2
        let midY = height / 2
        let outW = width * 2
        let outH = height * 2
        var output = [Float](repeating: 0, count: outW * outH)

        let regions: [(x0: Int, x1: Int, y0: Int, y1: Int)] = [
            (0, midX, 0, midY),
            (midX, width, 0, midY),
            (0, midX, midY, height),
            (midX, width, midY, height),
        ]

        for region in regions {
            try Task.checkCancellation()
            guard region.x1 > region.x0, region.y1 > region.y0 else { continue }

            let srcX0 = max(0, region.x0 - overlap)
            let srcX1 = min(width, region.x1 + overlap)
            let srcY0 = max(0, region.y0 - overlap)
            let srcY1 = min(height, region.y1 + overlap)

            let tileW = srcX1 - srcX0
            let tileH = srcY1 - srcY0

            var tileInput = [Float](repeating: 0, count: tileW * tileH)
            for ty in 0..<tileH {
                let srcRowStart = (srcY0 + ty) * width + srcX0
                let dstRowStart = ty * tileW
                for tx in 0..<tileW {
                    tileInput[dstRowStart + tx] = luma[srcRowStart + tx]
                }
            }

            let tileOutput = try runSingleTile(tileInput, width: tileW, height: tileH)
            let tileOutW = tileW * 2

            let validLocalX0 = (region.x0 - srcX0) * 2
            let validLocalY0 = (region.y0 - srcY0) * 2
            let validW = (region.x1 - region.x0) * 2
            let validH = (region.y1 - region.y0) * 2
            let dstBaseX = region.x0 * 2
            let dstBaseY = region.y0 * 2

            for dy in 0..<validH {
                let srcOff = (validLocalY0 + dy) * tileOutW + validLocalX0
                let dstOff = (dstBaseY + dy) * outW + dstBaseX
                for dx in 0..<validW {
                    output[dstOff + dx] = tileOutput[srcOff + dx]
                }
            }
        }

        return output
    }

    private func runSingleTile(_ luma: [Float], width: Int, height: Int) throws -> [Float] {
        try autoreleasepool {
            try Task.checkCancellation()
            let executable = try compiledExecutable(width: width, height: height, precision: configuration.precision)

            let useFP16 = (configuration.precision == .fp16)
            let dataType: MPSDataType = useFP16 ? .float16 : .float32
            let inShape: [NSNumber] = [1, NSNumber(value: height), NSNumber(value: width), 1]
            let outW = width * 2
            let outH = height * 2
            let outShape: [NSNumber] = [1, NSNumber(value: outH), NSNumber(value: outW), 1]

            let inBuf: any MTLBuffer
            if useFP16 {
                let f16 = luma.map { Float16($0) }
                let byteCount = f16.count * MemoryLayout<Float16>.size
                inBuf = try context.makeSharedBuffer(length: byteCount)
                f16.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        inBuf.contents().copyMemory(from: base, byteCount: byteCount)
                    }
                }
            } else {
                let byteCount = luma.count * MemoryLayout<Float>.size
                inBuf = try context.makeSharedBuffer(length: byteCount)
                luma.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        inBuf.contents().copyMemory(from: base, byteCount: byteCount)
                    }
                }
            }

            let elemSize = useFP16 ? MemoryLayout<Float16>.size : MemoryLayout<Float>.size
            let outCount = outW * outH
            let outBuf = try context.makeSharedBuffer(length: outCount * elemSize)

            let inTD = MPSGraphTensorData(inBuf, shape: inShape, dataType: dataType)
            let outTD = MPSGraphTensorData(outBuf, shape: outShape, dataType: dataType)

            let capturedError = OSAllocatedUnfairLock<String?>(initialState: nil)
            let execDesc = MPSGraphExecutableExecutionDescriptor()
            execDesc.completionHandler = { _, error in
                if let error {
                    capturedError.withLock { $0 = error.localizedDescription }
                }
            }

            let mpsCommandBuffer = MPSCommandBuffer(from: context.commandQueue)
            _ = executable.encode(
                to: mpsCommandBuffer,
                inputs: [inTD],
                results: [outTD],
                executionDescriptor: execDesc
            )
            mpsCommandBuffer.commit()
            mpsCommandBuffer.waitUntilCompleted()

            if let errMsg = capturedError.withLock({ $0 }) {
                throw CharlotteGPUError.executionFailed(stage: "ArtCNN.run", reason: errMsg)
            }
            if let cbError = mpsCommandBuffer.rootCommandBuffer.error {
                throw CharlotteGPUError.executionFailed(stage: "ArtCNN.run", reason: cbError.localizedDescription)
            }
            if mpsCommandBuffer.rootCommandBuffer.status == .error {
                throw CharlotteGPUError.executionFailed(
                    stage: "ArtCNN.run",
                    reason: "MPSCommandBuffer finished with status .error."
                )
            }
            try Task.checkCancellation()

            var outFP32 = [Float](repeating: 0, count: outCount)
            if useFP16 {
                let ptr = outBuf.contents().assumingMemoryBound(to: Float16.self)
                for i in 0..<outCount {
                    outFP32[i] = Float(ptr[i])
                }
            } else {
                let ptr = outBuf.contents().assumingMemoryBound(to: Float.self)
                outFP32.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress?.update(from: ptr, count: outCount)
                }
            }
            return outFP32
        }
    }

    private func compiledExecutable(
        width: Int,
        height: Int,
        precision: ArtCNNPrecision
    ) throws -> MPSGraphExecutable {
        let key = ExecutableKey(width: width, height: height, precision: precision)
        if let cached = executableCache.withLock({ state -> MPSGraphExecutable? in
            guard let existing = state.entries[key] else { return nil }
            if let idx = state.lruOrder.firstIndex(of: key) {
                state.lruOrder.remove(at: idx)
                state.lruOrder.append(key)
            }
            return existing
        }) {
            return cached
        }

        let executable: MPSGraphExecutable = try autoreleasepool {
            let useFP16 = (precision == .fp16)
            let dataType: MPSDataType = useFP16 ? .float16 : .float32
            let graph = MPSGraph()
            let mpsDevice = MPSGraphDevice(mtlDevice: context.device)

            let inShape: [NSNumber] = [1, NSNumber(value: height), NSNumber(value: width), 1]
            let inputPlaceholder = graph.placeholder(shape: inShape, dataType: dataType, name: "input")

            func makeConstant(_ fp32Data: Data, shape: [NSNumber]) -> MPSGraphTensor {
                if useFP16 {
                    let count = fp32Data.count / MemoryLayout<Float>.size
                    var f16 = [Float16](repeating: 0, count: count)
                    fp32Data.withUnsafeBytes { raw in
                        let src = raw.bindMemory(to: Float.self)
                        for i in 0..<count {
                            f16[i] = Float16(src[i])
                        }
                    }
                    let data16 = f16.withUnsafeBytes { Data($0) }
                    return graph.constant(data16, shape: shape, dataType: .float16)
                } else {
                    return graph.constant(fp32Data, shape: shape, dataType: .float32)
                }
            }

            guard let convDesc = MPSGraphConvolution2DOpDescriptor(
                strideInX: 1,
                strideInY: 1,
                dilationRateInX: 1,
                dilationRateInY: 1,
                groups: 1,
                paddingLeft: 1,
                paddingRight: 1,
                paddingTop: 1,
                paddingBottom: 1,
                paddingStyle: .explicit,
                dataLayout: .NHWC,
                weightsLayout: .OIHW
            ) else {
                throw CharlotteGPUError.executionFailed(
                    stage: "ArtCNN.compile",
                    reason: "Failed to construct MPSGraphConvolution2DOpDescriptor."
                )
            }

            func conv2d(_ x: MPSGraphTensor, layerIdx: Int) -> MPSGraphTensor {
                let layer = layers[layerIdx]
                let wTensor = makeConstant(layer.weightDataFP32, shape: layer.weightShape.map { NSNumber(value: $0) })
                let bTensor = makeConstant(layer.biasDataFP32, shape: [1, 1, 1, NSNumber(value: layer.biasShape[0])])
                let conv = graph.convolution2D(x, weights: wTensor, descriptor: convDesc, name: "conv_\(layerIdx)")
                return graph.addition(conv, bTensor, name: "bias_\(layerIdx)")
            }

            func silu(_ x: MPSGraphTensor, name: String) -> MPSGraphTensor {
                let sig = graph.sigmoid(with: x, name: "\(name)_sig")
                return graph.multiplication(x, sig, name: "\(name)_mul")
            }

            // Exact 70-node ArtCNN_R8F64 architecture:
            // Stem (Conv_0) -> 8 Residual Blocks (3 convs + 2 SiLUs + Add) -> Global Skip (Conv_25 + Add)
            // -> Head (Conv_26 -> DepthToSpace(2, DCR) -> Clip[0, 1])
            let c0 = conv2d(inputPlaceholder, layerIdx: 0)
            var h = c0
            for b in 0..<8 {
                let r1 = silu(conv2d(h, layerIdx: 1 + 3 * b), name: "b\(b)_1")
                let r2 = silu(conv2d(r1, layerIdx: 2 + 3 * b), name: "b\(b)_2")
                let r3 = conv2d(r2, layerIdx: 3 + 3 * b)
                h = graph.addition(r3, h, name: "b\(b)_add")
            }
            let c25 = conv2d(h, layerIdx: 25)
            let gRes = graph.addition(c25, c0, name: "global_add")
            let c26 = conv2d(gRes, layerIdx: 26)

            // ONNX DepthToSpace(blocksize=2, mode="DCR") == MPSGraph usePixelShuffleOrder: false.
            let dts = graph.depth(
                toSpace2DTensor: c26,
                widthAxis: 2,
                heightAxis: 1,
                depthAxis: 3,
                blockSize: 2,
                usePixelShuffleOrder: false,
                name: "d2s"
            )
            let minConst = graph.constant(clipMin, dataType: dataType)
            let maxConst = graph.constant(clipMax, dataType: dataType)
            let outTensor = graph.clamp(dts, min: minConst, max: maxConst, name: "output")

            let compDesc = MPSGraphCompilationDescriptor()
            compDesc.optimizationLevel = .level1

            return graph.compile(
                with: mpsDevice,
                feeds: [inputPlaceholder: MPSGraphShapedType(shape: inShape, dataType: dataType)],
                targetTensors: [outTensor],
                targetOperations: nil,
                compilationDescriptor: compDesc
            )
        }

        executableCache.withLock { state in
            if let idx = state.lruOrder.firstIndex(of: key) {
                state.lruOrder.remove(at: idx)
            }
            state.entries[key] = executable
            state.lruOrder.append(key)
            while state.lruOrder.count > Self.maxCachedExecutables {
                let evicted = state.lruOrder.removeFirst()
                state.entries.removeValue(forKey: evicted)
            }
        }
        return executable
    }

    // MARK: - Luma Normalization, Lanczos-3 Resampling & Floyd-Steinberg Dithering

    private func normalizeInputLuma(frame: YUV420Frame) throws -> [Float] {
        let count = frame.width * frame.height
        let srcBuf = try context.makeSharedBuffer(from: frame.yPlane)
        let dstBuf = try context.makeSharedBuffer(length: count * 4)

        let pipe = try context.computePipeline(
            library: "Resampling",
            function: frame.format == .yuv420p8 ? "normalize_u8_to_f32" : "normalize_u16_to_f32_scaled"
        )

        let offset: Float
        let scale: Float
        switch frame.colorMetadata.range {
        case .limited:
            let lo = Float(frame.format.limitedLumaMin)
            let hi = Float(frame.format.limitedLumaMax)
            offset = lo
            scale = 1.0 / (hi - lo)
        case .full:
            offset = 0.0
            scale = 1.0 / Float(frame.format.maxSampleValue)
        }

        var params = NormalizePlaneParamsMetal(count: UInt32(count), offset: offset, scale: scale)
        try context.runCommandBuffer(stage: "ArtCNN.normalizeLuma") { cmdBuf in
            guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "ArtCNN", reason: "No compute encoder.")
            }
            enc.setComputePipelineState(pipe)
            enc.setBuffer(srcBuf, offset: 0, index: 0)
            enc.setBuffer(dstBuf, offset: 0, index: 1)
            enc.setBytes(&params, length: MemoryLayout<NormalizePlaneParamsMetal>.size, index: 2)
            let tgW = min(pipe.maxTotalThreadsPerThreadgroup, max(1, count))
            enc.dispatchThreads(
                MTLSize(width: count, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: tgW, height: 1, depth: 1)
            )
            enc.endEncoding()
        }

        var out = [Float](repeating: 0, count: count)
        let ptr = dstBuf.contents().assumingMemoryBound(to: Float.self)
        out.withUnsafeMutableBufferPointer { dst in
            dst.baseAddress?.update(from: ptr, count: count)
        }
        return out
    }

    private func runLanczos3F32(
        src: [Float],
        srcWidth: Int,
        srcHeight: Int,
        dstWidth: Int,
        dstHeight: Int,
        horizontalSitingOffset: Float,
        verticalSitingOffset: Float
    ) throws -> [Float] {
        let srcBuf = try context.makeSharedBuffer(length: src.count * 4)
        src.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                srcBuf.contents().copyMemory(from: base, byteCount: src.count * 4)
            }
        }
        let outBuf = try runLanczos3Buffer(
            srcBuf: srcBuf,
            srcWidth: srcWidth,
            srcHeight: srcHeight,
            dstWidth: dstWidth,
            dstHeight: dstHeight,
            horizontalSitingOffset: horizontalSitingOffset,
            verticalSitingOffset: verticalSitingOffset
        )
        let dstCount = dstWidth * dstHeight
        var out = [Float](repeating: 0, count: dstCount)
        let ptr = outBuf.contents().assumingMemoryBound(to: Float.self)
        out.withUnsafeMutableBufferPointer { dst in
            dst.baseAddress?.update(from: ptr, count: dstCount)
        }
        return out
    }

    private func runLanczos3Buffer(
        srcBuf: any MTLBuffer,
        srcWidth: Int,
        srcHeight: Int,
        dstWidth: Int,
        dstHeight: Int,
        horizontalSitingOffset: Float,
        verticalSitingOffset: Float
    ) throws -> any MTLBuffer {
        let tmpBuf = try context.makeSharedBuffer(length: dstWidth * srcHeight * 4)
        let dstBuf = try context.makeSharedBuffer(length: dstWidth * dstHeight * 4)

        let hPipe = try context.computePipeline(library: "Resampling", function: "lanczos3_f32_h")
        let vPipe = try context.computePipeline(library: "Resampling", function: "lanczos3_f32_v")

        var hParams = LanczosParamsMetal(
            srcWidth: UInt32(srcWidth),
            srcHeight: UInt32(srcHeight),
            dstWidth: UInt32(dstWidth),
            dstHeight: UInt32(srcHeight),
            sitingOffset: horizontalSitingOffset
        )
        var vParams = LanczosParamsMetal(
            srcWidth: UInt32(dstWidth),
            srcHeight: UInt32(srcHeight),
            dstWidth: UInt32(dstWidth),
            dstHeight: UInt32(dstHeight),
            sitingOffset: verticalSitingOffset
        )

        try context.runCommandBuffer(stage: "ArtCNN.lanczos3") { cmdBuf in
            guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "ArtCNN", reason: "No compute encoder.")
            }

            enc.setComputePipelineState(hPipe)
            enc.setBuffer(srcBuf, offset: 0, index: 0)
            enc.setBuffer(tmpBuf, offset: 0, index: 1)
            enc.setBytes(&hParams, length: MemoryLayout<LanczosParamsMetal>.size, index: 2)
            enc.dispatchThreads(
                MTLSize(width: dstWidth, height: srcHeight, depth: 1),
                threadsPerThreadgroup: GPUContext.threadgroupSize2D(for: hPipe, width: dstWidth, height: srcHeight)
            )
            enc.memoryBarrier(scope: .buffers)

            enc.setComputePipelineState(vPipe)
            enc.setBuffer(tmpBuf, offset: 0, index: 0)
            enc.setBuffer(dstBuf, offset: 0, index: 1)
            enc.setBytes(&vParams, length: MemoryLayout<LanczosParamsMetal>.size, index: 2)
            enc.dispatchThreads(
                MTLSize(width: dstWidth, height: dstHeight, depth: 1),
                threadsPerThreadgroup: GPUContext.threadgroupSize2D(for: vPipe, width: dstWidth, height: dstHeight)
            )
            enc.endEncoding()
        }

        return dstBuf
    }

    private func scaleChromaPlaneTo10Bit(
        planeData: Data,
        format: YUVPixelFormat,
        range: ColorRange,
        srcWidth: Int,
        srcHeight: Int,
        dstWidth: Int,
        dstHeight: Int
    ) throws -> Data {
        let srcCount = srcWidth * srcHeight
        let dstCount = dstWidth * dstHeight
        let srcBuf = try context.makeSharedBuffer(from: planeData)
        let srcF32 = try context.makeSharedBuffer(length: srcCount * 4)

        let normPipe = try context.computePipeline(
            library: "Resampling",
            function: format == .yuv420p8 ? "normalize_u8_to_f32" : "normalize_u16_to_f32_scaled"
        )
        let quantPipe = try context.computePipeline(library: "Resampling", function: "quantize_f32_to_u10_round")

        // Exact bit-depth scale to 10-bit units. For full-range chroma, scale around neutral midpoint
        // (`128 -> 512`, `32768 -> 512`) via `(src - offset) * scale` so neutral gray never shifts.
        let offsetTo10: Float
        let scaleTo10: Float
        switch (format, range) {
        case (.yuv420p8, .limited):
            offsetTo10 = 0.0
            scaleTo10 = 4.0
        case (.yuv420p8, .full):
            scaleTo10 = 1023.0 / 255.0
            offsetTo10 = 128.0 - 512.0 / scaleTo10
        case (.yuv420p10, _):
            offsetTo10 = 0.0
            scaleTo10 = 1.0
        case (.yuv420p16, .limited):
            offsetTo10 = 0.0
            scaleTo10 = 1.0 / 64.0
        case (.yuv420p16, .full):
            scaleTo10 = 1023.0 / 65535.0
            offsetTo10 = 32768.0 - 512.0 / scaleTo10
        }

        var normP = NormalizePlaneParamsMetal(count: UInt32(srcCount), offset: offsetTo10, scale: scaleTo10)
        try context.runCommandBuffer(stage: "ArtCNN.chromaNormalize") { cmdBuf in
            guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "ArtCNN", reason: "No compute encoder.")
            }
            enc.setComputePipelineState(normPipe)
            enc.setBuffer(srcBuf, offset: 0, index: 0)
            enc.setBuffer(srcF32, offset: 0, index: 1)
            enc.setBytes(&normP, length: MemoryLayout<NormalizePlaneParamsMetal>.size, index: 2)
            let tgW = min(normPipe.maxTotalThreadsPerThreadgroup, max(1, srcCount))
            enc.dispatchThreads(
                MTLSize(width: srcCount, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: tgW, height: 1, depth: 1)
            )
            enc.endEncoding()
        }

        let scaledF32: any MTLBuffer
        if srcWidth == dstWidth && srcHeight == dstHeight {
            scaledF32 = srcF32
        } else {
            // MPEG-2 4:2:0 left-sited chroma uses 0.25 horizontal offset and 0.5 vertical offset.
            scaledF32 = try runLanczos3Buffer(
                srcBuf: srcF32,
                srcWidth: srcWidth,
                srcHeight: srcHeight,
                dstWidth: dstWidth,
                dstHeight: dstHeight,
                horizontalSitingOffset: 0.25,
                verticalSitingOffset: 0.5
            )
        }

        let outBuf = try context.makeSharedBuffer(length: dstCount * 2)
        try context.runCommandBuffer(stage: "ArtCNN.chromaQuantize") { cmdBuf in
            guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "ArtCNN", reason: "No compute encoder.")
            }
            var countU = UInt32(dstCount)
            enc.setComputePipelineState(quantPipe)
            enc.setBuffer(scaledF32, offset: 0, index: 0)
            enc.setBuffer(outBuf, offset: 0, index: 1)
            enc.setBytes(&countU, length: 4, index: 2)
            let tgW = min(quantPipe.maxTotalThreadsPerThreadgroup, max(1, dstCount))
            enc.dispatchThreads(
                MTLSize(width: dstCount, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: tgW, height: 1, depth: 1)
            )
            enc.endEncoding()
        }

        return Data(bytes: outBuf.contents(), count: dstCount * 2)
    }

    /// Standard serpentine Floyd-Steinberg error-diffusion dithering from normalized FP32 `[0, 1]`
    /// to 10-bit `GRAY10` (`[64, 940]` limited or `[0, 1023]` full), matching `zimg` `dither_type="error_diffusion"`.
    internal static func floydSteinbergDitherTo10Bit(
        luma: [Float],
        width: Int,
        height: Int,
        range: ColorRange
    ) -> Data {
        let scale: Float = (range == .limited) ? 876.0 : 1023.0
        let offset: Float = (range == .limited) ? 64.0 : 0.0

        var currErr = [Float](repeating: 0, count: width + 2)
        var nextErr = [Float](repeating: 0, count: width + 2)
        var out = Data(count: width * height * 2)

        @inline(__always)
        func clampedBase(_ rawSample: Float) -> Float {
            if rawSample.isNaN { return 0.0 }
            if rawSample.isInfinite { return rawSample.sign == .plus ? 1023.0 : 0.0 }
            return min(max(rawSample * scale + offset, 0.0), 1023.0)
        }

        out.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: UInt8.self)
            for y in 0..<height {
                let rowBase = y * width
                for i in 0..<(width + 2) {
                    nextErr[i] = 0
                }

                // Serpentine scan eliminates directional error-diffusion artifacts.
                let forward = (y & 1) == 0
                if forward {
                    for x in 0..<width {
                        let idx = rowBase + x
                        let base = clampedBase(luma[idx])
                        let target = min(max(base + currErr[x + 1], 0.0), 1023.0)
                        let q = Int(floor(target + 0.5))
                        let err = target - Float(q)

                        currErr[x + 2] += err * (7.0 / 16.0)
                        nextErr[x]     += err * (3.0 / 16.0)
                        nextErr[x + 1] += err * (5.0 / 16.0)
                        nextErr[x + 2] += err * (1.0 / 16.0)

                        let u = UInt16(q)
                        dst[2 * idx] = UInt8(u & 0xFF)
                        dst[2 * idx + 1] = UInt8(u >> 8)
                    }
                } else {
                    for x in stride(from: width - 1, through: 0, by: -1) {
                        let idx = rowBase + x
                        let base = clampedBase(luma[idx])
                        let target = min(max(base + currErr[x + 1], 0.0), 1023.0)
                        let q = Int(floor(target + 0.5))
                        let err = target - Float(q)

                        currErr[x]     += err * (7.0 / 16.0)
                        nextErr[x + 2] += err * (3.0 / 16.0)
                        nextErr[x + 1] += err * (5.0 / 16.0)
                        nextErr[x]     += err * (1.0 / 16.0)

                        let u = UInt16(q)
                        dst[2 * idx] = UInt8(u & 0xFF)
                        dst[2 * idx + 1] = UInt8(u >> 8)
                    }
                }
                swap(&currErr, &nextErr)
            }
        }
        return out
    }
}
