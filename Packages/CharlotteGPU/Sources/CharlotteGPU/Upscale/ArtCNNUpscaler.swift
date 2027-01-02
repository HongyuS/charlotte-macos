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

/// Architectural role of a loaded ArtCNN R-series ONNX model.
public enum ArtCNNModelKind: String, Sendable, Equatable, Hashable {
    /// 1-channel input -> 4-channel head + `DepthToSpace(2, DCR)` -> 2× luma super-resolution.
    case lumaDoubler
    /// 3-channel input `[Y, Cb, Cr]` -> 2-channel head `[Cb, Cr]` (no `DepthToSpace`) -> 1× chroma reconstruction.
    case chromaReconstructor
}

/// Validated network topology inferred dynamically from an ArtCNN R-series ONNX model's initializers.
public struct ArtCNNTopology: Sendable, Equatable, Hashable {
    public let kind: ArtCNNModelKind
    public let inputChannels: Int
    public let outputChannels: Int
    public let residualBlocks: Int
    public let featureChannels: Int
    public let convLayerCount: Int

    /// Spatial upscaling factor (`2` for luma doublers, `1` for chroma reconstructors).
    public var scaleFactor: Int {
        kind == .lumaDoubler ? 2 : 1
    }

    /// Exact receptive field radius in pixels (`convLayerCount` 3×3 stride-1 conv layers).
    public var receptiveFieldRadius: Int {
        convLayerCount
    }

    /// Minimum 16-aligned tile overlap strictly exceeding `receptiveFieldRadius` for bit-exact zero-seam tiling
    /// (`32` for 27-layer `R8F64` / `R8F64_Chroma`, `64` for 51-layer `R16F96`).
    public var recommendedTileOverlap: Int {
        ((receptiveFieldRadius + 16) / 16) * 16
    }

    public init(
        kind: ArtCNNModelKind,
        inputChannels: Int,
        outputChannels: Int,
        residualBlocks: Int,
        featureChannels: Int,
        convLayerCount: Int
    ) {
        self.kind = kind
        self.inputChannels = inputChannels
        self.outputChannels = outputChannels
        self.residualBlocks = residualBlocks
        self.featureChannels = featureChannels
        self.convLayerCount = convLayerCount
    }
}

/// Tiling policy for ``ArtCNNUpscaler`` to stay within unified memory limits across Apple Silicon Macs.
public enum ArtCNNTilingMode: Sendable, Equatable, Hashable {
    /// Automatically selects full-frame, 2×2, or 3×3 tiling with receptive-field-safe overlap
    /// (`32px` for 27-layer models, `64px` for 51-layer `R16F96`) based on system RAM, model size, and precision.
    case auto
    /// Always runs full-frame inference in a single `MPSGraph` dispatch.
    case disabled
    /// Splits inference into 2×2 tiles with the specified pixel overlap (`32` for R8F64, `64` for R16F96).
    case tiled2x2(overlap: Int = 32)
    /// Splits inference into `columns × rows` tiles with the specified pixel overlap.
    case tiled(columns: Int, rows: Int, overlap: Int)
}

/// Configuration for ``ArtCNNUpscaler``.
public struct ArtCNNConfiguration: Sendable, Equatable, Hashable {
    public var precision: ArtCNNPrecision
    public var tiling: ArtCNNTilingMode
    /// Unified memory threshold below or equal to which `.auto` enables tiling for standard 27-layer models (default 16 GiB).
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

    /// Default bit-exact FP32 configuration with automatic memory- and receptive-field-aware tiling.
    public static let charlotteDefault = ArtCNNConfiguration()
}

/// Resolved execution plan describing whether a frame executes full-frame or on a tiled grid.
public enum ArtCNNResolvedTiling: Sendable, Equatable {
    case fullFrame
    case tiled2x2(overlap: Int)
    case tiled(columns: Int, rows: Int, overlap: Int)

    internal var gridParameters: (columns: Int, rows: Int, overlap: Int)? {
        switch self {
        case .fullFrame:
            return nil
        case let .tiled2x2(overlap):
            return (2, 2, overlap)
        case let .tiled(columns, rows, overlap):
            return (columns, rows, overlap)
        }
    }
}

/// Pending asynchronous GPU work producing coherent 10-bit `U` and `V` buffers.
internal enum ChromaPendingWork {
    case none
    case commandBuffer(any MTLCommandBuffer)
    case mpsExecution(
        mpsCommandBuffer: MPSCommandBuffer,
        initialRootCB: any MTLCommandBuffer,
        capturedError: OSAllocatedUnfairLock<String?>
    )

    func waitUntilCompleted() throws {
        try autoreleasepool {
            switch self {
            case .none:
                return
            case let .commandBuffer(cb):
                cb.waitUntilCompleted()
                if let error = cb.error {
                    throw CharlotteGPUError.executionFailed(stage: "ArtCNN.chromaScale", reason: error.localizedDescription)
                }
                if cb.status == .error {
                    throw CharlotteGPUError.executionFailed(
                        stage: "ArtCNN.chromaScale",
                        reason: "Chroma scaling command buffer finished with status .error."
                    )
                }
            case let .mpsExecution(mpsCommandBuffer, initialRootCB, capturedError):
                mpsCommandBuffer.waitUntilCompleted()
                let finalRootCB = mpsCommandBuffer.rootCommandBuffer
                if initialRootCB !== finalRootCB {
                    initialRootCB.waitUntilCompleted()
                    if let initError = initialRootCB.error {
                        throw CharlotteGPUError.executionFailed(stage: "ArtCNN.chromaCNN", reason: initError.localizedDescription)
                    }
                    if initialRootCB.status == .error {
                        throw CharlotteGPUError.executionFailed(
                            stage: "ArtCNN.chromaCNN",
                            reason: "Initial chroma MPSCommandBuffer root finished with status .error."
                        )
                    }
                }
                if let errMsg = capturedError.withLock({ $0 }) {
                    throw CharlotteGPUError.executionFailed(stage: "ArtCNN.chromaCNN", reason: errMsg)
                }
                if let cbError = finalRootCB.error {
                    throw CharlotteGPUError.executionFailed(stage: "ArtCNN.chromaCNN", reason: cbError.localizedDescription)
                }
                if finalRootCB.status == .error {
                    throw CharlotteGPUError.executionFailed(
                        stage: "ArtCNN.chromaCNN",
                        reason: "Chroma MPSCommandBuffer finished with status .error."
                    )
                }
            }
        }
    }

    func waitIgnoringErrors() {
        autoreleasepool {
            switch self {
            case .none:
                return
            case let .commandBuffer(cb):
                cb.waitUntilCompleted()
            case let .mpsExecution(mpsCommandBuffer, initialRootCB, _):
                mpsCommandBuffer.waitUntilCompleted()
                if initialRootCB !== mpsCommandBuffer.rootCommandBuffer {
                    initialRootCB.waitUntilCompleted()
                }
            }
        }
    }
}

/// GPU-phase output from ``ArtCNNUpscaler/upscaleGPUPhase(from:targetHeight:)`` or
/// ``ArtCNNUpscaler/upscaleGPUPhase(frame:targetHeight:)``.
///
/// `lumaFP32Buf` is already completed and coherent for immediate CPU Floyd-Steinberg dithering via
/// ``ArtCNNUpscaler/finishDitherToContiguousYUV420P10(_:)`` or ``ArtCNNUpscaler/finishDitherToFrame(_:)``,
/// while `u10Buf` and `v10Buf` may still be completing asynchronously on the GPU so chroma processing
/// overlaps with CPU luma dithering (and next-frame GPU work). Access coherent chroma buffers safely
/// via ``completedChromaBuffers()`` (or after ``waitForChroma()``).
public struct ArtCNNGPUOutput: @unchecked Sendable {
    public let lumaFP32Buf: any MTLBuffer
    internal let u10Buf: any MTLBuffer
    internal let v10Buf: any MTLBuffer
    public let width: Int
    public let height: Int
    public let chromaWidth: Int
    public let chromaHeight: Int
    public let colorMetadata: ColorMetadata

    internal let chromaPendingWork: ChromaPendingWork

    /// Expected byte length of the 10-bit luma (`Y`) plane (`width * height * 2`).
    public var lumaByteCount: Int { width * height * 2 }

    /// Expected byte length of each 10-bit chroma (`U` or `V`) plane (`chromaWidth * chromaHeight * 2`).
    public var chromaByteCount: Int { chromaWidth * chromaHeight * 2 }

    /// Expected total contiguous `YUV420P10` byte length (`Y + U + V`).
    public var totalByteCount: Int { lumaByteCount + 2 * chromaByteCount }

    /// Waits for the asynchronous GPU chroma command buffer (if still in flight) and throws on GPU error.
    public func waitForChroma() throws {
        try chromaPendingWork.waitUntilCompleted()
    }

    /// Waits for asynchronous GPU chroma processing to complete and returns coherent 10-bit `U` and `V` buffers.
    public func completedChromaBuffers() throws -> (u10: any MTLBuffer, v10: any MTLBuffer) {
        try waitForChroma()
        return (u10Buf, v10Buf)
    }
}

/// Native Apple Silicon `MPSGraph` implementation of ArtCNN R-series super-resolution (`ArtCNN_R8F64`,
/// `ArtCNN_R16F96`, and luma-guided `ArtCNN_R8F64_Chroma`) plus Lanczos-3 scaling, Floyd-Steinberg
/// error-diffusion dithering, and MPEG-2 left-sited chroma scaling (`vs/upscale.py`).
///
/// Loads FP32 initializers directly from `.onnx` via ``CharlotteMedia/ONNXInitializerReader``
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
        var srcOffset: Float
        var dstOffset: Float
    }

    private struct TileCopyParamsMetal {
        var srcWidth: UInt32
        var dstWidth: UInt32
        var srcX0: UInt32
        var srcY0: UInt32
        var dstX0: UInt32
        var dstY0: UInt32
        var copyWidth: UInt32
        var copyHeight: UInt32
        var channels: UInt32
    }

    private struct ChromaCNNInputParamsMetal {
        var lumaWidth: UInt32
        var lumaHeight: UInt32
        var chromaWidth: UInt32
        var chromaHeight: UInt32
        var ySrcOffset: UInt32
        var uSrcOffset: UInt32
        var vSrcOffset: UInt32
        var yOffset: Float
        var yScale: Float
        var uvMidpoint: Float
        var uvScale: Float
        var convert601To709: UInt32
    }

    private struct ChromaCNNOutputParamsMetal {
        var count: UInt32
        var uvOutScale: Float
        var convert709To601: UInt32
    }

    private struct ExecutableCacheState {
        var entries: [ExecutableKey: MPSGraphExecutable] = [:]
        var lruOrder: [ExecutableKey] = []
    }

    /// Maximum number of compiled `MPSGraphExecutable` shapes retained simultaneously.
    public static let maxCachedExecutables = 8

    public let context: GPUContext
    public let configuration: ArtCNNConfiguration
    /// Validated network topology inferred from the loaded ONNX initializers.
    public let topology: ArtCNNTopology
    /// Optional luma-guided chroma reconstructor (e.g. `ArtCNN_R8F64_Chroma`) paired with a luma doubler.
    public let chromaUpscaler: ArtCNNUpscaler?

    private let layers: [LayerWeights]
    private let clipMin: Double
    private let clipMax: Double
    private let executableCache = OSAllocatedUnfairLock<ExecutableCacheState>(initialState: ExecutableCacheState())

    /// Number of currently cached compiled `MPSGraphExecutable` entries.
    public var cachedExecutableCount: Int {
        executableCache.withLock { $0.entries.count }
    }

    /// Releases all cached compiled `MPSGraphExecutable` objects (including any attached chroma upscaler).
    public func clearExecutableCache() {
        autoreleasepool {
            executableCache.withLock {
                $0.entries.removeAll(keepingCapacity: false)
                $0.lruOrder.removeAll(keepingCapacity: false)
            }
            chromaUpscaler?.clearExecutableCache()
        }
    }

    /// Loads an ArtCNN R-series `.onnx` model directly from disk via ``ONNXInitializerReader``.
    public convenience init(
        context: GPUContext,
        modelURL: URL,
        configuration: ArtCNNConfiguration = .charlotteDefault,
        chromaUpscaler: ArtCNNUpscaler? = nil
    ) throws {
        let initializers = try ONNXInitializerReader.readInitializerMap(contentsOf: modelURL)
        try self.init(
            context: context,
            initializers: initializers,
            configuration: configuration,
            chromaUpscaler: chromaUpscaler
        )
    }

    /// Loads an ArtCNN R-series `.onnx` model directly from memory via ``ONNXInitializerReader``.
    public convenience init(
        context: GPUContext,
        modelData: Data,
        configuration: ArtCNNConfiguration = .charlotteDefault,
        chromaUpscaler: ArtCNNUpscaler? = nil
    ) throws {
        let list = try ONNXInitializerReader.readInitializers(from: modelData)
        var map: [String: ONNXTensor] = [:]
        map.reserveCapacity(list.count)
        for t in list {
            map[t.name] = t
        }
        try self.init(
            context: context,
            initializers: map,
            configuration: configuration,
            chromaUpscaler: chromaUpscaler
        )
    }

    /// Initializes the upscaler from a validated map of ArtCNN R-series ONNX FP32 initializers
    /// (supports `R8F64`, `R16F96`, `R8F64_Chroma`, and any valid `R{B}F{F}` luma/chroma variant).
    public init(
        context: GPUContext,
        initializers: [String: ONNXTensor],
        configuration: ArtCNNConfiguration = .charlotteDefault,
        chromaUpscaler: ArtCNNUpscaler? = nil
    ) throws {
        let prefix = "kernel_oih_"
        var kernelIndices: [Int] = []
        for key in initializers.keys where key.hasPrefix(prefix) {
            let suffix = key.dropFirst(prefix.count)
            guard let idx = Int(suffix), idx >= 0, String(idx) == suffix else {
                throw CharlotteGPUError.invalidArtCNNModel(
                    reason: "Malformed kernel initializer name '\(key)'."
                )
            }
            kernelIndices.append(idx)
        }

        guard let maxKernelIdx = kernelIndices.max() else {
            throw CharlotteGPUError.invalidArtCNNModel(reason: "Missing weight initializer 'kernel_oih_0'.")
        }
        let convLayerCount = maxKernelIdx + 1
        guard convLayerCount >= 6, (convLayerCount - 3) % 3 == 0 else {
            throw CharlotteGPUError.invalidArtCNNModel(
                reason: "Unsupported ArtCNN layer count \(convLayerCount); expected 3*B + 3 (>= 6)."
            )
        }
        let residualBlocks = (convLayerCount - 3) / 3
        guard (1...64).contains(residualBlocks) else {
            throw CharlotteGPUError.invalidArtCNNModel(
                reason: "Unsupported ArtCNN residual block count \(residualBlocks)."
            )
        }

        guard let w0 = initializers["kernel_oih_0"] else {
            throw CharlotteGPUError.invalidArtCNNModel(reason: "Missing weight initializer 'kernel_oih_0'.")
        }
        guard w0.dims.count == 4 else {
            throw CharlotteGPUError.invalidArtCNNModel(
                reason: "Weight 'kernel_oih_0' has rank \(w0.dims.count), expected 4."
            )
        }
        let inputChannels = w0.dims[1]
        let kind: ArtCNNModelKind
        let headOutChannels: Int
        let outputChannels: Int
        switch inputChannels {
        case 1:
            kind = .lumaDoubler
            headOutChannels = 4
            outputChannels = 1
        case 3:
            kind = .chromaReconstructor
            headOutChannels = 2
            outputChannels = 2
        default:
            throw CharlotteGPUError.invalidArtCNNModel(
                reason: "Unsupported ArtCNN input channel count \(inputChannels); expected 1 (luma) or 3 (chroma)."
            )
        }

        guard let w1 = initializers["kernel_oih_1"] else {
            throw CharlotteGPUError.invalidArtCNNModel(reason: "Missing weight initializer 'kernel_oih_1'.")
        }
        guard w1.dims.count == 4,
              w1.dims[0] == w1.dims[1],
              w1.dims[2] == 3,
              w1.dims[3] == 3,
              (8...256).contains(w1.dims[0]) else {
            throw CharlotteGPUError.invalidArtCNNModel(
                reason: "Weight 'kernel_oih_1' has invalid residual body dims \(w1.dims)."
            )
        }
        let featureChannels = w1.dims[0]

        var parsedLayers: [LayerWeights] = []
        parsedLayers.reserveCapacity(convLayerCount)

        for i in 0..<convLayerCount {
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
                expectedWDims = [featureChannels, inputChannels, 3, 3]
                expectedBDims = [featureChannels]
            } else if i == convLayerCount - 1 {
                expectedWDims = [headOutChannels, featureChannels, 3, 3]
                expectedBDims = [headOutChannels]
            } else {
                expectedWDims = [featureChannels, featureChannels, 3, 3]
                expectedBDims = [featureChannels]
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

        let clipMinName = "const_\(2 * convLayerCount)"
        let clipMaxName = "const_\(2 * convLayerCount + 1)"

        let resolvedMin: Double
        if let minTensor = initializers[clipMinName] {
            guard minTensor.dims.isEmpty, let val = minTensor.floatValues.first else {
                throw CharlotteGPUError.invalidArtCNNModel(
                    reason: "Clip min initializer '\(clipMinName)' must be a scalar float."
                )
            }
            resolvedMin = Double(val)
        } else {
            resolvedMin = 0.0
        }

        let resolvedMax: Double
        if let maxTensor = initializers[clipMaxName] {
            guard maxTensor.dims.isEmpty, let val = maxTensor.floatValues.first else {
                throw CharlotteGPUError.invalidArtCNNModel(
                    reason: "Clip max initializer '\(clipMaxName)' must be a scalar float."
                )
            }
            resolvedMax = Double(val)
        } else {
            resolvedMax = 1.0
        }

        guard resolvedMin < resolvedMax else {
            throw CharlotteGPUError.invalidArtCNNModel(
                reason: "Invalid clip bounds [\(resolvedMin), \(resolvedMax)]."
            )
        }

        if let chromaUpscaler {
            guard kind == .lumaDoubler else {
                throw CharlotteGPUError.invalidArtCNNModel(
                    reason: "Only a luma doubler ArtCNN model may attach a chromaUpscaler."
                )
            }
            guard chromaUpscaler.topology.kind == .chromaReconstructor else {
                throw CharlotteGPUError.invalidArtCNNModel(
                    reason: "Attached chromaUpscaler must be a 3->2 chroma reconstructor model."
                )
            }
            guard chromaUpscaler.context.device === context.device else {
                throw CharlotteGPUError.invalidArtCNNModel(
                    reason: "Attached chromaUpscaler belongs to a different MTLDevice."
                )
            }
        }

        self.context = context
        self.configuration = configuration
        self.topology = ArtCNNTopology(
            kind: kind,
            inputChannels: inputChannels,
            outputChannels: outputChannels,
            residualBlocks: residualBlocks,
            featureChannels: featureChannels,
            convLayerCount: convLayerCount
        )
        self.chromaUpscaler = chromaUpscaler
        self.layers = parsedLayers
        self.clipMin = resolvedMin
        self.clipMax = resolvedMax
    }

    /// Resolves whether a frame of `(width, height)` will execute full-frame or on a tiled grid
    /// under the current configuration and model topology.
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
        case let .tiled(columns, rows, overlap):
            let c = max(1, columns)
            let r = max(1, rows)
            let clamped = max(0, overlap)
            if (c == 1 && r == 1) || width < c * 2 || height < r * 2 {
                return .fullFrame
            }
            if c == 2 && r == 2 {
                return .tiled2x2(overlap: clamped)
            }
            return .tiled(columns: c, rows: r, overlap: clamped)
        case .auto:
            guard width >= 128 && height >= 128 else {
                return .fullFrame
            }
            let overlap = topology.recommendedTileOverlap
            let isHeavyModel = (topology.featureChannels > 64 || topology.convLayerCount > 30)
            if !isHeavyModel {
                if context.physicalMemoryBytes <= configuration.lowMemoryThresholdBytes {
                    return .tiled2x2(overlap: overlap)
                }
                return .fullFrame
            }

            // Heavy deep/wide models (e.g. R16F96: 51 layers, 96 channels -> ~759 MiB per FP32 featmap at 1080p)
            // use stricter unified memory thresholds to stay comfortably clear of Jetsam / libx265 frame pools.
            let ultraLowThreshold: UInt64 = min(configuration.lowMemoryThresholdBytes, 12 * 1024 * 1024 * 1024)
            let heavyFP32Threshold: UInt64 = max(configuration.lowMemoryThresholdBytes, 24 * 1024 * 1024 * 1024)
            if context.physicalMemoryBytes <= ultraLowThreshold {
                return .tiled(columns: 3, rows: 3, overlap: overlap)
            }
            if configuration.precision == .fp32 && context.physicalMemoryBytes <= heavyFP32Threshold {
                return .tiled2x2(overlap: overlap)
            }
            if configuration.precision == .fp16 && context.physicalMemoryBytes <= configuration.lowMemoryThresholdBytes {
                return .tiled2x2(overlap: overlap)
            }
            return .fullFrame
        }
    }

    /// Runs raw 2× luma super-resolution on a single-plane FP32 luma image `[0, 1]` of size `(width, height)`.
    ///
    /// - Returns: Row-major FP32 luma output of size `(width * 2) * (height * 2)` clamped to `[clipMin, clipMax]`.
    public func upscaleLumaRaw(
        _ luma: [Float],
        width: Int,
        height: Int
    ) async throws -> [Float] {
        try autoreleasepool {
            try Task.checkCancellation()
            guard topology.kind == .lumaDoubler else {
                throw CharlotteGPUError.invalidArtCNNModel(
                    reason: "upscaleLumaRaw requires a 1->4 luma doubler ArtCNN model."
                )
            }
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

            let inF32Bytes = luma.count * MemoryLayout<Float>.size
            let inF32Buf = try context.makeSharedBuffer(length: inF32Bytes)
            luma.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    inF32Buf.contents().copyMemory(from: base, byteCount: inF32Bytes)
                }
            }

            let outBuf = try runArtCNNLumaPipeline(
                inputSource: .rawFP32Buffer(inF32Buf),
                srcWidth: width,
                srcHeight: height,
                targetWidth: width * 2,
                targetHeight: height * 2,
                priorRestored: nil,
                chromaSubmission: nil
            )

            let outCount = (width * 2) * (height * 2)
            var outFP32 = [Float](repeating: 0, count: outCount)
            let ptr = outBuf.contents().assumingMemoryBound(to: Float.self)
            outFP32.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress?.update(from: ptr, count: outCount)
            }
            return outFP32
        }
    }

    /// Runs raw 1× luma-guided chroma reconstruction on an interleaved NHWC FP32 `[Y, Cb, Cr]` image `[0, 1]`
    /// of size `(width, height)` (`width * height * 3` floats).
    ///
    /// - Returns: Interleaved NHWC FP32 `[Cb, Cr]` output of size `width * height * 2` clamped to `[clipMin, clipMax]`.
    public func reconstructChromaRaw(
        _ ycbcrInterleaved: [Float],
        width: Int,
        height: Int
    ) async throws -> [Float] {
        try autoreleasepool {
            try Task.checkCancellation()
            guard topology.kind == .chromaReconstructor else {
                throw CharlotteGPUError.invalidArtCNNModel(
                    reason: "reconstructChromaRaw requires a 3->2 chroma reconstructor ArtCNN model."
                )
            }
            guard width > 0, height > 0 else {
                throw CharlotteGPUError.invalidFrameDimensions(
                    width: width,
                    height: height,
                    reason: "ArtCNN chroma input dimensions must be positive."
                )
            }
            let expectedIn = width * height * 3
            guard ycbcrInterleaved.count == expectedIn else {
                throw CharlotteGPUError.invalidPlaneSize(
                    plane: "ChromaYCbCrFP32",
                    expected: expectedIn,
                    actual: ycbcrInterleaved.count
                )
            }

            let inBytes = expectedIn * MemoryLayout<Float>.size
            let inF32Buf = try context.makeSharedBuffer(length: inBytes)
            ycbcrInterleaved.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    inF32Buf.contents().copyMemory(from: base, byteCount: inBytes)
                }
            }

            let outBuf = try runRawChromaPipeline(inF32Buf: inF32Buf, width: width, height: height)
            let outCount = width * height * 2
            var outFP32 = [Float](repeating: 0, count: outCount)
            let ptr = outBuf.contents().assumingMemoryBound(to: Float.self)
            outFP32.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress?.update(from: ptr, count: outCount)
            }
            return outFP32
        }
    }

    /// Runs the GPU phase of `ArtCNN_R8F64` upscaling directly from GPU-resident ``RestoredGPUBuffers``
    /// with **zero intermediate CPU readbacks or copies**.
    ///
    /// Returns ``ArtCNNGPUOutput`` as soon as luma (`ArtCNN` + optional `Lanczos-3`) finishes on GPU while
    /// chroma scaling (`U` and `V` in a single command buffer) completes asynchronously in the background.
    /// Feed the result to ``finishDitherToContiguousYUV420P10(_:)`` or ``finishDitherToFrame(_:)`` (optionally
    /// on a concurrent worker thread while the GPU processes frame `N+1`).
    public func upscaleGPUPhase(from restored: RestoredGPUBuffers, targetHeight: Int) throws -> ArtCNNGPUOutput {
        try autoreleasepool {
            try Task.checkCancellation()
            guard restored.y10Buf.device === context.device,
                  restored.u10Buf.device === context.device,
                  restored.v10Buf.device === context.device else {
                throw CharlotteGPUError.executionFailed(
                    stage: "ArtCNN.upscaleGPUPhase",
                    reason: "RestoredGPUBuffers belong to a different MTLDevice than ArtCNNUpscaler."
                )
            }
            if restored.pendingCommandBuffer != nil && restored.commandQueue !== context.commandQueue {
                try restored.waitUntilCompleted()
            }
            return try upscaleGPUPhaseCore(
                ySrcBuf: restored.y10Buf,
                yElemOffset: 0,
                uSrcBuf: restored.u10Buf,
                uElemOffset: 0,
                vSrcBuf: restored.v10Buf,
                vElemOffset: 0,
                srcWidth: restored.width,
                srcHeight: restored.height,
                srcFormat: .yuv420p10,
                colorMetadata: restored.colorMetadata,
                targetHeight: targetHeight,
                priorRestored: restored
            )
        }
    }

    /// Runs the GPU phase of `ArtCNN_R8F64` upscaling from a ``YUV420Frame`` with zero intermediate `[Float]` CPU copies.
    public func upscaleGPUPhase(frame: YUV420Frame, targetHeight: Int) throws -> ArtCNNGPUOutput {
        try autoreleasepool {
            try Task.checkCancellation()
            let ySrc = try context.makeSharedBuffer(from: frame.yPlane)
            let uSrc = try context.makeSharedBuffer(from: frame.uPlane)
            let vSrc = try context.makeSharedBuffer(from: frame.vPlane)
            return try upscaleGPUPhaseCore(
                ySrcBuf: ySrc,
                yElemOffset: 0,
                uSrcBuf: uSrc,
                uElemOffset: 0,
                vSrcBuf: vSrc,
                vElemOffset: 0,
                srcWidth: frame.width,
                srcHeight: frame.height,
                srcFormat: frame.format,
                colorMetadata: frame.colorMetadata,
                targetHeight: targetHeight,
                priorRestored: nil
            )
        }
    }

    /// Runs the GPU phase of `ArtCNN_R8F64` upscaling directly from raw contiguous 8-bit `YUV420P8` (`Y || U || V`)
    /// data without constructing intermediate per-plane `Data` slices.
    public func upscaleGPUPhase(
        rawYUV420P8 contiguousData: Data,
        width: Int,
        height: Int,
        colorMetadata: ColorMetadata = .genshinDefault,
        targetHeight: Int
    ) throws -> ArtCNNGPUOutput {
        try autoreleasepool {
            try Task.checkCancellation()
            let counts = try YUV420Frame.checkedPlaneByteCounts(width: width, height: height, format: .yuv420p8)
            guard contiguousData.count == counts.totalBytes else {
                throw CharlotteGPUError.invalidPlaneSize(
                    plane: "YUV420",
                    expected: counts.totalBytes,
                    actual: contiguousData.count
                )
            }
            let rawBuf = try context.makeSharedBuffer(from: contiguousData)
            return try upscaleGPUPhaseCore(
                ySrcBuf: rawBuf,
                yElemOffset: 0,
                uSrcBuf: rawBuf,
                uElemOffset: counts.yBytes,
                vSrcBuf: rawBuf,
                vElemOffset: counts.yBytes + counts.uvBytes,
                srcWidth: width,
                srcHeight: height,
                srcFormat: .yuv420p8,
                colorMetadata: colorMetadata,
                targetHeight: targetHeight,
                priorRestored: nil
            )
        }
    }

    /// Runs CPU serpentine Floyd-Steinberg error-diffusion dithering directly from ``ArtCNNGPUOutput/lumaFP32Buf``
    /// into a single pre-allocated contiguous `YUV420P10` (`Y || U || V`) `Data` buffer while overlapping with
    /// asynchronous GPU chroma scaling.
    public func finishDitherToContiguousYUV420P10(_ gpuOutput: ArtCNNGPUOutput) throws -> Data {
        try autoreleasepool {
            try Task.checkCancellation()
            let yBytes = gpuOutput.lumaByteCount
            let uvBytes = gpuOutput.chromaByteCount
            var contiguous = Data(count: yBytes + 2 * uvBytes)

            let lumaPtr = gpuOutput.lumaFP32Buf.contents().assumingMemoryBound(to: Float.self)
            contiguous.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                Self.floydSteinbergDitherTo10Bit(
                    luma: lumaPtr,
                    width: gpuOutput.width,
                    height: gpuOutput.height,
                    range: gpuOutput.colorMetadata.range,
                    destinationBytes: base
                )
            }

            try gpuOutput.waitForChroma()
            try Task.checkCancellation()

            contiguous.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                memcpy(base.advanced(by: yBytes), gpuOutput.u10Buf.contents(), uvBytes)
                memcpy(base.advanced(by: yBytes + uvBytes), gpuOutput.v10Buf.contents(), uvBytes)
            }
            return contiguous
        }
    }

    /// Runs CPU serpentine Floyd-Steinberg error-diffusion dithering directly from ``ArtCNNGPUOutput/lumaFP32Buf``
    /// and returns a standalone 10-bit ``YUV420Frame``, overlapping CPU luma dithering with async GPU chroma scaling.
    public func finishDitherToFrame(_ gpuOutput: ArtCNNGPUOutput) throws -> YUV420Frame {
        try autoreleasepool {
            try Task.checkCancellation()
            let yBytes = gpuOutput.lumaByteCount
            let uvBytes = gpuOutput.chromaByteCount
            var yPlane = Data(count: yBytes)

            let lumaPtr = gpuOutput.lumaFP32Buf.contents().assumingMemoryBound(to: Float.self)
            yPlane.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                Self.floydSteinbergDitherTo10Bit(
                    luma: lumaPtr,
                    width: gpuOutput.width,
                    height: gpuOutput.height,
                    range: gpuOutput.colorMetadata.range,
                    destinationBytes: base
                )
            }

            try gpuOutput.waitForChroma()
            try Task.checkCancellation()

            let uPlane = Data(bytes: gpuOutput.u10Buf.contents(), count: uvBytes)
            let vPlane = Data(bytes: gpuOutput.v10Buf.contents(), count: uvBytes)
            return try YUV420Frame(
                width: gpuOutput.width,
                height: gpuOutput.height,
                format: .yuv420p10,
                colorMetadata: gpuOutput.colorMetadata,
                yPlane: yPlane,
                uPlane: uPlane,
                vPlane: vPlane
            )
        }
    }

    /// Upscales a ``YUV420Frame`` to `targetHeight`, matching `vs/upscale.py` verbatim:
    ///
    /// 1. Computes `targetWidth = frame.width * targetHeight / frame.height`.
    /// 2. Normalizes luma (`YUV420P8`, `YUV420P10`, or `YUV420P16`) in limited/full range directly on GPU.
    /// 3. Runs `ArtCNN_R8F64` 2× luma super-resolution (full-frame or 2×2 `32px`-overlap tiled).
    /// 4. Resizes 2× luma to `(targetWidth, targetHeight)` via Metal Lanczos-3 and applies Floyd-Steinberg
    ///    error-diffusion dithering to 10-bit `GRAY10` limited range.
    /// 5. Scales `U` and `V` chroma planes via Metal Lanczos-3 (MPEG-2 left horizontal siting) to `YUV420P10`.
    public func upscale(frame: YUV420Frame, targetHeight: Int) async throws -> YUV420Frame {
        try autoreleasepool {
            let gpuOutput = try upscaleGPUPhase(frame: frame, targetHeight: targetHeight)
            return try finishDitherToFrame(gpuOutput)
        }
    }

    // MARK: - Zero-Copy GPU Execution, Grid Tiling & Async Chroma Scaling / Reconstruction

    private enum LumaInputSource {
        case integerPlane(buffer: any MTLBuffer, elemOffset: Int, format: YUVPixelFormat, range: ColorRange)
        case rawFP32Buffer(any MTLBuffer)
    }

    private struct ChromaSubmissionPlan {
        let ySrcBuf: any MTLBuffer
        let yElemOffset: Int
        let uSrcBuf: any MTLBuffer
        let uElemOffset: Int
        let vSrcBuf: any MTLBuffer
        let vElemOffset: Int
        let format: YUVPixelFormat
        let colorMetadata: ColorMetadata
        let srcWidth: Int
        let srcHeight: Int
        let srcChromaW: Int
        let srcChromaH: Int
        let dstChromaW: Int
        let dstChromaH: Int
    }

    private struct ChromaSubmittedState {
        let u10Buf: any MTLBuffer
        let v10Buf: any MTLBuffer
        let pendingWork: ChromaPendingWork
    }

    private func upscaleGPUPhaseCore(
        ySrcBuf: any MTLBuffer,
        yElemOffset: Int,
        uSrcBuf: any MTLBuffer,
        uElemOffset: Int,
        vSrcBuf: any MTLBuffer,
        vElemOffset: Int,
        srcWidth: Int,
        srcHeight: Int,
        srcFormat: YUVPixelFormat,
        colorMetadata: ColorMetadata,
        targetHeight: Int,
        priorRestored: RestoredGPUBuffers?
    ) throws -> ArtCNNGPUOutput {
        try Task.checkCancellation()
        guard topology.kind == .lumaDoubler else {
            throw CharlotteGPUError.invalidArtCNNModel(
                reason: "upscaleGPUPhase requires a 1->4 luma doubler ArtCNN model."
            )
        }
        guard targetHeight > 0 else {
            throw CharlotteGPUError.invalidTargetHeight(targetHeight)
        }
        let (scaledNumerator, numOverflow) = srcWidth.multipliedReportingOverflow(by: targetHeight)
        guard !numOverflow else {
            throw CharlotteGPUError.invalidTargetHeight(targetHeight)
        }
        let targetWidth = scaledNumerator / srcHeight
        guard targetWidth > 0 else {
            throw CharlotteGPUError.invalidTargetHeight(targetHeight)
        }

        let srcChromaW = (srcWidth + 1) / 2
        let srcChromaH = (srcHeight + 1) / 2
        let dstChromaW = (targetWidth + 1) / 2
        let dstChromaH = (targetHeight + 1) / 2

        let chromaPlan = ChromaSubmissionPlan(
            ySrcBuf: ySrcBuf,
            yElemOffset: yElemOffset,
            uSrcBuf: uSrcBuf,
            uElemOffset: uElemOffset,
            vSrcBuf: vSrcBuf,
            vElemOffset: vElemOffset,
            format: srcFormat,
            colorMetadata: colorMetadata,
            srcWidth: srcWidth,
            srcHeight: srcHeight,
            srcChromaW: srcChromaW,
            srcChromaH: srcChromaH,
            dstChromaW: dstChromaW,
            dstChromaH: dstChromaH
        )

        var chromaState: ChromaSubmittedState?
        let useChromaCNN = (chromaUpscaler != nil)
        let chromaUsesTiledCNN: Bool
        if let chromaUpscaler {
            chromaUsesTiledCNN = (chromaUpscaler.resolvedTilingPlan(width: srcWidth, height: srcHeight) != .fullFrame)
        } else {
            chromaUsesTiledCNN = false
        }

        // For lightweight Lanczos-3 chroma, enqueue immediately after Luma commits on the same queue.
        // For heavy MPSGraph Chroma CNN:
        // - Full-frame: wait for Luma first so Metal does not coalesce both MPSGraph dispatches before
        //   unblocking luma readback, then commit Chroma CNN asynchronously so CPU Floyd-Steinberg
        //   dithering overlaps cleanly with GPU Chroma CNN.
        // - Tiled (low-RAM Macs): run synchronously tile-by-tile after Luma frees its private intermediates.
        let lumaFP32Buf = try runArtCNNLumaPipeline(
            inputSource: .integerPlane(
                buffer: ySrcBuf,
                elemOffset: yElemOffset,
                format: srcFormat,
                range: colorMetadata.range
            ),
            srcWidth: srcWidth,
            srcHeight: srcHeight,
            targetWidth: targetWidth,
            targetHeight: targetHeight,
            priorRestored: priorRestored,
            chromaSubmission: useChromaCNN ? nil : {
                let submitted = try self.submitChromaScaleTo10Bit(plan: chromaPlan)
                chromaState = submitted
                return submitted.pendingWork
            }
        )

        if let chromaUpscaler {
            if chromaUsesTiledCNN {
                chromaState = try chromaUpscaler.runTiledChromaCNNSync(plan: chromaPlan)
            } else {
                chromaState = try chromaUpscaler.submitFullFrameChromaCNNAsync(plan: chromaPlan)
            }
        }

        guard let submittedChroma = chromaState else {
            throw CharlotteGPUError.executionFailed(stage: "ArtCNN.chromaScale", reason: "Chroma scaling was not submitted.")
        }

        return ArtCNNGPUOutput(
            lumaFP32Buf: lumaFP32Buf,
            u10Buf: submittedChroma.u10Buf,
            v10Buf: submittedChroma.v10Buf,
            width: targetWidth,
            height: targetHeight,
            chromaWidth: dstChromaW,
            chromaHeight: dstChromaH,
            colorMetadata: colorMetadata,
            chromaPendingWork: submittedChroma.pendingWork
        )
    }

    private func runArtCNNLumaPipeline(
        inputSource: LumaInputSource,
        srcWidth: Int,
        srcHeight: Int,
        targetWidth: Int,
        targetHeight: Int,
        priorRestored: RestoredGPUBuffers?,
        chromaSubmission: (() throws -> ChromaPendingWork)?
    ) throws -> any MTLBuffer {
        if let grid = resolvedTilingPlan(width: srcWidth, height: srcHeight).gridParameters {
            return try runTiledGridGPU(
                inputSource: inputSource,
                srcWidth: srcWidth,
                srcHeight: srcHeight,
                targetWidth: targetWidth,
                targetHeight: targetHeight,
                columns: grid.columns,
                rows: grid.rows,
                overlap: grid.overlap,
                priorRestored: priorRestored,
                chromaSubmission: chromaSubmission
            )
        }
        return try runFullFrameGPU(
            inputSource: inputSource,
            srcWidth: srcWidth,
            srcHeight: srcHeight,
            targetWidth: targetWidth,
            targetHeight: targetHeight,
            priorRestored: priorRestored,
            chromaSubmission: chromaSubmission
        )
    }

    private static func makeTileRegions(
        width: Int,
        height: Int,
        columns: Int,
        rows: Int
    ) -> [(x0: Int, x1: Int, y0: Int, y1: Int)] {
        var regions: [(x0: Int, x1: Int, y0: Int, y1: Int)] = []
        regions.reserveCapacity(columns * rows)
        for row in 0..<rows {
            let y0 = (height * row) / rows
            let y1 = (height * (row + 1)) / rows
            guard y1 > y0 else { continue }
            for col in 0..<columns {
                let x0 = (width * col) / columns
                let x1 = (width * (col + 1)) / columns
                guard x1 > x0 else { continue }
                regions.append((x0, x1, y0, y1))
            }
        }
        return regions
    }

    private func encodePrepareLumaInput(
        into enc: any MTLComputeCommandEncoder,
        inputSource: LumaInputSource,
        dstBuf: any MTLBuffer,
        pixelCount: Int,
        useFP16: Bool
    ) throws {
        switch inputSource {
        case let .integerPlane(buffer, elemOffset, format, range):
            let fnName: String
            switch (format == .yuv420p8, useFP16) {
            case (true, false): fnName = "normalize_u8_to_f32"
            case (true, true): fnName = "normalize_u8_to_f16"
            case (false, false): fnName = "normalize_u16_to_f32_scaled"
            case (false, true): fnName = "normalize_u16_to_f16_scaled"
            }
            let pipe = try context.computePipeline(library: "Resampling", function: fnName)
            let offset: Float
            let scale: Float
            switch range {
            case .limited:
                let lo = Float(format.limitedLumaMin)
                let hi = Float(format.limitedLumaMax)
                offset = lo
                scale = 1.0 / (hi - lo)
            case .full:
                offset = 0.0
                scale = 1.0 / Float(format.maxSampleValue)
            }
            var params = GPUContext.NormalizePlaneParamsMetal(
                count: UInt32(pixelCount),
                srcOffset: UInt32(elemOffset),
                offset: offset,
                scale: scale
            )
            enc.setComputePipelineState(pipe)
            enc.setBuffer(buffer, offset: 0, index: 0)
            enc.setBuffer(dstBuf, offset: 0, index: 1)
            enc.setBytes(&params, length: MemoryLayout<GPUContext.NormalizePlaneParamsMetal>.size, index: 2)
            GPUContext.dispatch1D(encoder: enc, pipeline: pipe, count: pixelCount)

        case let .rawFP32Buffer(srcF32Buf):
            if useFP16 {
                let pipe = try context.computePipeline(library: "Resampling", function: "convert_f32_to_f16")
                var countU = UInt32(pixelCount)
                enc.setComputePipelineState(pipe)
                enc.setBuffer(srcF32Buf, offset: 0, index: 0)
                enc.setBuffer(dstBuf, offset: 0, index: 1)
                enc.setBytes(&countU, length: 4, index: 2)
                GPUContext.dispatch1D(encoder: enc, pipeline: pipe, count: pixelCount)
            }
        }
    }

    private func encodeLanczos3F32(
        into enc: any MTLComputeCommandEncoder,
        srcBuf: any MTLBuffer,
        dstBuf: any MTLBuffer,
        srcWidth: Int,
        srcHeight: Int,
        dstWidth: Int,
        dstHeight: Int,
        horizontalSrcOffset: Float,
        horizontalDstOffset: Float,
        verticalSrcOffset: Float,
        verticalDstOffset: Float
    ) throws {
        let tmpBuf = try context.makePrivateBuffer(length: dstWidth * srcHeight * 4)
        let hPipe = try context.computePipeline(library: "Resampling", function: "lanczos3_f32_h")
        let vPipe = try context.computePipeline(library: "Resampling", function: "lanczos3_f32_v")

        var hParams = LanczosParamsMetal(
            srcWidth: UInt32(srcWidth),
            srcHeight: UInt32(srcHeight),
            dstWidth: UInt32(dstWidth),
            dstHeight: UInt32(srcHeight),
            srcOffset: horizontalSrcOffset,
            dstOffset: horizontalDstOffset
        )
        var vParams = LanczosParamsMetal(
            srcWidth: UInt32(dstWidth),
            srcHeight: UInt32(srcHeight),
            dstWidth: UInt32(dstWidth),
            dstHeight: UInt32(dstHeight),
            srcOffset: verticalSrcOffset,
            dstOffset: verticalDstOffset
        )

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
    }

    private func runFullFrameGPU(
        inputSource: LumaInputSource,
        srcWidth: Int,
        srcHeight: Int,
        targetWidth: Int,
        targetHeight: Int,
        priorRestored: RestoredGPUBuffers?,
        chromaSubmission: (() throws -> ChromaPendingWork)?
    ) throws -> any MTLBuffer {
        try autoreleasepool {
            try Task.checkCancellation()
            let executable = try compiledExecutable(
                width: srcWidth,
                height: srcHeight,
                precision: configuration.precision
            )

            let useFP16 = (configuration.precision == .fp16)
            let dataType: MPSDataType = useFP16 ? .float16 : .float32
            let elemSize = useFP16 ? MemoryLayout<Float16>.size : MemoryLayout<Float>.size
            let srcCount = srcWidth * srcHeight
            let doubledW = srcWidth * 2
            let doubledH = srcHeight * 2
            let doubledCount = doubledW * doubledH
            let needsLanczos = (doubledW != targetWidth || doubledH != targetHeight)

            // Resolve or prepare MPSGraph input buffer directly on GPU (zero CPU float/f16 arrays).
            let inBuf: any MTLBuffer
            let needsPreEncode: Bool
            if case let .rawFP32Buffer(rawF32) = inputSource, !useFP16 {
                inBuf = rawF32
                needsPreEncode = false
            } else {
                inBuf = try context.makePrivateBuffer(length: srcCount * elemSize)
                needsPreEncode = true
            }

            let mpsOutIsFinalShared = (!useFP16 && !needsLanczos)
            let mpsOutBuf: any MTLBuffer = mpsOutIsFinalShared
                ? try context.makeSharedBuffer(length: doubledCount * elemSize)
                : try context.makePrivateBuffer(length: doubledCount * elemSize)

            let finalLumaFP32Buf: any MTLBuffer = mpsOutIsFinalShared
                ? mpsOutBuf
                : try context.makeSharedBuffer(length: targetWidth * targetHeight * MemoryLayout<Float>.size)

            let inShape: [NSNumber] = [1, NSNumber(value: srcHeight), NSNumber(value: srcWidth), 1]
            let outShape: [NSNumber] = [1, NSNumber(value: doubledH), NSNumber(value: doubledW), 1]
            let inTD = MPSGraphTensorData(inBuf, shape: inShape, dataType: dataType)
            let outTD = MPSGraphTensorData(mpsOutBuf, shape: outShape, dataType: dataType)

            let capturedError = OSAllocatedUnfairLock<String?>(initialState: nil)
            let execDesc = MPSGraphExecutableExecutionDescriptor()
            execDesc.completionHandler = { _, error in
                if let error {
                    capturedError.withLock { $0 = error.localizedDescription }
                }
            }

            let mpsCommandBuffer = MPSCommandBuffer(from: context.commandQueue)
            let initialRootCB = mpsCommandBuffer.rootCommandBuffer

            // 1. Pre-ArtCNN GPU normalization (integer -> FP32/FP16, or FP32 -> FP16).
            if needsPreEncode {
                guard let preEnc = mpsCommandBuffer.makeComputeCommandEncoder() else {
                    throw CharlotteGPUError.executionFailed(stage: "ArtCNN.normalize", reason: "No compute encoder.")
                }
                try encodePrepareLumaInput(
                    into: preEnc,
                    inputSource: inputSource,
                    dstBuf: inBuf,
                    pixelCount: srcCount,
                    useFP16: useFP16
                )
                preEnc.endEncoding()
            }

            // 2. ArtCNN 2x super-resolution via compiled MPSGraphExecutable.
            _ = executable.encode(
                to: mpsCommandBuffer,
                inputs: [inTD],
                results: [outTD],
                executionDescriptor: execDesc
            )

            // 3. Post-ArtCNN FP16->FP32 conversion and/or Lanczos-3 resize on GPU before readback.
            if useFP16 || needsLanczos {
                guard let postEnc = mpsCommandBuffer.makeComputeCommandEncoder() else {
                    throw CharlotteGPUError.executionFailed(stage: "ArtCNN.post", reason: "No compute encoder.")
                }
                let doubledFP32Buf: any MTLBuffer
                if useFP16 {
                    let targetForConvert: any MTLBuffer = needsLanczos
                        ? try context.makePrivateBuffer(length: doubledCount * 4)
                        : finalLumaFP32Buf
                    let convPipe = try context.computePipeline(library: "Resampling", function: "convert_f16_to_f32")
                    var countU = UInt32(doubledCount)
                    postEnc.setComputePipelineState(convPipe)
                    postEnc.setBuffer(mpsOutBuf, offset: 0, index: 0)
                    postEnc.setBuffer(targetForConvert, offset: 0, index: 1)
                    postEnc.setBytes(&countU, length: 4, index: 2)
                    GPUContext.dispatch1D(encoder: postEnc, pipeline: convPipe, count: doubledCount)
                    if needsLanczos {
                        postEnc.memoryBarrier(scope: .buffers)
                    }
                    doubledFP32Buf = targetForConvert
                } else {
                    doubledFP32Buf = mpsOutBuf
                }

                if needsLanczos {
                    try encodeLanczos3F32(
                        into: postEnc,
                        srcBuf: doubledFP32Buf,
                        dstBuf: finalLumaFP32Buf,
                        srcWidth: doubledW,
                        srcHeight: doubledH,
                        dstWidth: targetWidth,
                        dstHeight: targetHeight,
                        horizontalSrcOffset: 0.5,
                        horizontalDstOffset: 0.5,
                        verticalSrcOffset: 0.5,
                        verticalDstOffset: 0.5
                    )
                }
                postEnc.endEncoding()
            }

            // Commit luma pipeline, then immediately enqueue async chroma pipeline BEFORE waiting on luma
            // so the GPU starts chroma immediately with zero idle bubble while CPU runs Floyd-Steinberg!
            mpsCommandBuffer.commit()

            var submittedChromaWork: ChromaPendingWork?
            do {
                if let chromaSubmission {
                    submittedChromaWork = try chromaSubmission()
                }
            } catch {
                mpsCommandBuffer.waitUntilCompleted()
                if initialRootCB !== mpsCommandBuffer.rootCommandBuffer {
                    initialRootCB.waitUntilCompleted()
                }
                throw error
            }

            mpsCommandBuffer.waitUntilCompleted()

            do {
                let finalRootCB = mpsCommandBuffer.rootCommandBuffer
                if initialRootCB !== finalRootCB {
                    initialRootCB.waitUntilCompleted()
                    if let initError = initialRootCB.error {
                        throw CharlotteGPUError.executionFailed(stage: "ArtCNN.run", reason: initError.localizedDescription)
                    }
                    if initialRootCB.status == .error {
                        throw CharlotteGPUError.executionFailed(
                            stage: "ArtCNN.run",
                            reason: "Initial MPSCommandBuffer root finished with status .error."
                        )
                    }
                }
                if let errMsg = capturedError.withLock({ $0 }) {
                    throw CharlotteGPUError.executionFailed(stage: "ArtCNN.run", reason: errMsg)
                }
                if let cbError = finalRootCB.error {
                    throw CharlotteGPUError.executionFailed(stage: "ArtCNN.run", reason: cbError.localizedDescription)
                }
                if finalRootCB.status == .error {
                    throw CharlotteGPUError.executionFailed(
                        stage: "ArtCNN.run",
                        reason: "MPSCommandBuffer finished with status .error."
                    )
                }
                if let priorRestored {
                    try priorRestored.waitUntilCompleted()
                }
                try Task.checkCancellation()
            } catch {
                submittedChromaWork?.waitIgnoringErrors()
                throw error
            }

            return finalLumaFP32Buf
        }
    }

    private func runTiledGridGPU(
        inputSource: LumaInputSource,
        srcWidth: Int,
        srcHeight: Int,
        targetWidth: Int,
        targetHeight: Int,
        columns: Int,
        rows: Int,
        overlap: Int,
        priorRestored: RestoredGPUBuffers?,
        chromaSubmission: (() throws -> ChromaPendingWork)?
    ) throws -> any MTLBuffer {
        try Task.checkCancellation()
        let useFP16 = (configuration.precision == .fp16)
        let dataType: MPSDataType = useFP16 ? .float16 : .float32
        let elemSize = useFP16 ? MemoryLayout<Float16>.size : MemoryLayout<Float>.size
        let srcCount = srcWidth * srcHeight
        let doubledW = srcWidth * 2
        let doubledH = srcHeight * 2
        let needsLanczos = (doubledW != targetWidth || doubledH != targetHeight)

        let inFullBuf: any MTLBuffer
        let needsPreNormalize: Bool
        if case let .rawFP32Buffer(rawF32) = inputSource, !useFP16 {
            inFullBuf = rawF32
            needsPreNormalize = false
        } else {
            inFullBuf = try context.makePrivateBuffer(length: srcCount * elemSize)
            needsPreNormalize = true
        }

        let doubledFP32Buf: any MTLBuffer = needsLanczos
            ? try context.makePrivateBuffer(length: doubledW * doubledH * 4)
            : try context.makeSharedBuffer(length: doubledW * doubledH * 4)
        let finalLumaFP32Buf: any MTLBuffer = needsLanczos
            ? try context.makeSharedBuffer(length: targetWidth * targetHeight * 4)
            : doubledFP32Buf

        let extractPipe = try context.computePipeline(
            library: "Resampling",
            function: useFP16 ? "copy_tile_f16" : "copy_tile_f32"
        )
        let stitchPipe = try context.computePipeline(
            library: "Resampling",
            function: useFP16 ? "stitch_tile_f16_to_f32" : "copy_tile_f32"
        )

        let regions = Self.makeTileRegions(width: srcWidth, height: srcHeight, columns: columns, rows: rows)
        guard !regions.isEmpty else {
            throw CharlotteGPUError.invalidFrameDimensions(
                width: srcWidth,
                height: srcHeight,
                reason: "ArtCNN \(columns)x\(rows) tiling produced zero non-empty tiles."
            )
        }

        // Execute one tile per MPSCommandBuffer so peak activation memory stays bounded to a single tile
        // while eliminating all CPU tile extraction/stitching loops.
        for (tileIndex, region) in regions.enumerated() {
            let isFirstTile = (tileIndex == 0)
            let isLastTile = (tileIndex == regions.count - 1)

            try autoreleasepool {
                try Task.checkCancellation()
                let srcX0 = max(0, region.x0 - overlap)
                let srcX1 = min(srcWidth, region.x1 + overlap)
                let srcY0 = max(0, region.y0 - overlap)
                let srcY1 = min(srcHeight, region.y1 + overlap)
                let tileW = srcX1 - srcX0
                let tileH = srcY1 - srcY0
                let tileOutW = tileW * 2
                let tileOutH = tileH * 2

                let executable = try compiledExecutable(width: tileW, height: tileH, precision: configuration.precision)
                let tileInBuf = try context.makePrivateBuffer(length: tileW * tileH * elemSize)
                let tileOutBuf = try context.makePrivateBuffer(length: tileOutW * tileOutH * elemSize)

                let inTD = MPSGraphTensorData(
                    tileInBuf,
                    shape: [1, NSNumber(value: tileH), NSNumber(value: tileW), 1],
                    dataType: dataType
                )
                let outTD = MPSGraphTensorData(
                    tileOutBuf,
                    shape: [1, NSNumber(value: tileOutH), NSNumber(value: tileOutW), 1],
                    dataType: dataType
                )

                let capturedError = OSAllocatedUnfairLock<String?>(initialState: nil)
                let execDesc = MPSGraphExecutableExecutionDescriptor()
                execDesc.completionHandler = { _, error in
                    if let error {
                        capturedError.withLock { $0 = error.localizedDescription }
                    }
                }

                let mpsCommandBuffer = MPSCommandBuffer(from: context.commandQueue)
                let initialRootCB = mpsCommandBuffer.rootCommandBuffer

                guard let preEnc = mpsCommandBuffer.makeComputeCommandEncoder() else {
                    throw CharlotteGPUError.executionFailed(stage: "ArtCNN.tileExtract", reason: "No compute encoder.")
                }
                if isFirstTile && needsPreNormalize {
                    try encodePrepareLumaInput(
                        into: preEnc,
                        inputSource: inputSource,
                        dstBuf: inFullBuf,
                        pixelCount: srcCount,
                        useFP16: useFP16
                    )
                    preEnc.memoryBarrier(scope: .buffers)
                }
                var extractParams = TileCopyParamsMetal(
                    srcWidth: UInt32(srcWidth),
                    dstWidth: UInt32(tileW),
                    srcX0: UInt32(srcX0),
                    srcY0: UInt32(srcY0),
                    dstX0: 0,
                    dstY0: 0,
                    copyWidth: UInt32(tileW),
                    copyHeight: UInt32(tileH),
                    channels: 1
                )
                preEnc.setComputePipelineState(extractPipe)
                preEnc.setBuffer(inFullBuf, offset: 0, index: 0)
                preEnc.setBuffer(tileInBuf, offset: 0, index: 1)
                preEnc.setBytes(&extractParams, length: MemoryLayout<TileCopyParamsMetal>.size, index: 2)
                preEnc.dispatchThreads(
                    MTLSize(width: tileW, height: tileH, depth: 1),
                    threadsPerThreadgroup: GPUContext.threadgroupSize2D(for: extractPipe, width: tileW, height: tileH)
                )
                preEnc.endEncoding()

                _ = executable.encode(
                    to: mpsCommandBuffer,
                    inputs: [inTD],
                    results: [outTD],
                    executionDescriptor: execDesc
                )

                guard let postEnc = mpsCommandBuffer.makeComputeCommandEncoder() else {
                    throw CharlotteGPUError.executionFailed(stage: "ArtCNN.tileStitch", reason: "No compute encoder.")
                }
                let validLocalX0 = (region.x0 - srcX0) * 2
                let validLocalY0 = (region.y0 - srcY0) * 2
                let validW = (region.x1 - region.x0) * 2
                let validH = (region.y1 - region.y0) * 2
                let dstBaseX = region.x0 * 2
                let dstBaseY = region.y0 * 2

                var stitchParams = TileCopyParamsMetal(
                    srcWidth: UInt32(tileOutW),
                    dstWidth: UInt32(doubledW),
                    srcX0: UInt32(validLocalX0),
                    srcY0: UInt32(validLocalY0),
                    dstX0: UInt32(dstBaseX),
                    dstY0: UInt32(dstBaseY),
                    copyWidth: UInt32(validW),
                    copyHeight: UInt32(validH),
                    channels: 1
                )
                postEnc.setComputePipelineState(stitchPipe)
                postEnc.setBuffer(tileOutBuf, offset: 0, index: 0)
                postEnc.setBuffer(doubledFP32Buf, offset: 0, index: 1)
                postEnc.setBytes(&stitchParams, length: MemoryLayout<TileCopyParamsMetal>.size, index: 2)
                postEnc.dispatchThreads(
                    MTLSize(width: validW, height: validH, depth: 1),
                    threadsPerThreadgroup: GPUContext.threadgroupSize2D(for: stitchPipe, width: validW, height: validH)
                )

                if isLastTile && needsLanczos {
                    postEnc.memoryBarrier(scope: .buffers)
                    try encodeLanczos3F32(
                        into: postEnc,
                        srcBuf: doubledFP32Buf,
                        dstBuf: finalLumaFP32Buf,
                        srcWidth: doubledW,
                        srcHeight: doubledH,
                        dstWidth: targetWidth,
                        dstHeight: targetHeight,
                        horizontalSrcOffset: 0.5,
                        horizontalDstOffset: 0.5,
                        verticalSrcOffset: 0.5,
                        verticalDstOffset: 0.5
                    )
                }
                postEnc.endEncoding()

                mpsCommandBuffer.commit()

                var submittedChromaWork: ChromaPendingWork?
                if isLastTile, let chromaSubmission {
                    do {
                        submittedChromaWork = try chromaSubmission()
                    } catch {
                        mpsCommandBuffer.waitUntilCompleted()
                        if initialRootCB !== mpsCommandBuffer.rootCommandBuffer {
                            initialRootCB.waitUntilCompleted()
                        }
                        throw error
                    }
                }

                mpsCommandBuffer.waitUntilCompleted()

                do {
                    let finalRootCB = mpsCommandBuffer.rootCommandBuffer
                    if initialRootCB !== finalRootCB {
                        initialRootCB.waitUntilCompleted()
                        if let initError = initialRootCB.error {
                            throw CharlotteGPUError.executionFailed(stage: "ArtCNN.run", reason: initError.localizedDescription)
                        }
                        if initialRootCB.status == .error {
                            throw CharlotteGPUError.executionFailed(
                                stage: "ArtCNN.run",
                                reason: "Initial MPSCommandBuffer root finished with status .error."
                            )
                        }
                    }
                    if let errMsg = capturedError.withLock({ $0 }) {
                        throw CharlotteGPUError.executionFailed(stage: "ArtCNN.run", reason: errMsg)
                    }
                    if let cbError = finalRootCB.error {
                        throw CharlotteGPUError.executionFailed(stage: "ArtCNN.run", reason: cbError.localizedDescription)
                    }
                    if finalRootCB.status == .error {
                        throw CharlotteGPUError.executionFailed(
                            stage: "ArtCNN.run",
                            reason: "MPSCommandBuffer finished with status .error."
                        )
                    }
                    if isFirstTile, let priorRestored {
                        try priorRestored.waitUntilCompleted()
                    }
                    try Task.checkCancellation()
                } catch {
                    submittedChromaWork?.waitIgnoringErrors()
                    throw error
                }
            }
        }

        return finalLumaFP32Buf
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

            let inShape: [NSNumber] = [
                1,
                NSNumber(value: height),
                NSNumber(value: width),
                NSNumber(value: topology.inputChannels),
            ]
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

            // Dynamic ArtCNN R-series topology:
            // Stem (Conv_0) -> B Residual Blocks (3 convs + 2 SiLUs + Add) -> Global Skip (Conv_{3B+1} + Add)
            // -> Head (Conv_{3B+2}) -> [DepthToSpace(2, DCR) for luma doubler] -> Clip[clipMin, clipMax]
            let c0 = conv2d(inputPlaceholder, layerIdx: 0)
            var h = c0
            for b in 0..<topology.residualBlocks {
                let r1 = silu(conv2d(h, layerIdx: 1 + 3 * b), name: "b\(b)_1")
                let r2 = silu(conv2d(r1, layerIdx: 2 + 3 * b), name: "b\(b)_2")
                let r3 = conv2d(r2, layerIdx: 3 + 3 * b)
                h = graph.addition(r3, h, name: "b\(b)_add")
            }
            let globalConvIdx = 3 * topology.residualBlocks + 1
            let headConvIdx = globalConvIdx + 1
            let cGlobal = conv2d(h, layerIdx: globalConvIdx)
            let gRes = graph.addition(cGlobal, c0, name: "global_add")
            let cHead = conv2d(gRes, layerIdx: headConvIdx)

            let preClamp: MPSGraphTensor
            switch topology.kind {
            case .lumaDoubler:
                // ONNX DepthToSpace(blocksize=2, mode="DCR") == MPSGraph usePixelShuffleOrder: false.
                preClamp = graph.depth(
                    toSpace2DTensor: cHead,
                    widthAxis: 2,
                    heightAxis: 1,
                    depthAxis: 3,
                    blockSize: 2,
                    usePixelShuffleOrder: false,
                    name: "d2s"
                )
            case .chromaReconstructor:
                preClamp = cHead
            }

            let minConst = graph.constant(clipMin, dataType: dataType)
            let maxConst = graph.constant(clipMax, dataType: dataType)
            let outTensor = graph.clamp(preClamp, min: minConst, max: maxConst, name: "output")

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

    // MARK: - Luma-Guided Chroma CNN Pipeline (`ArtCNN_R8F64_Chroma` at Source Resolution)

    private static func makeChromaCNNInputParams(plan: ChromaSubmissionPlan) -> ChromaCNNInputParamsMetal {
        let yOffset: Float
        let yScale: Float
        let uvMidpoint: Float
        let uvScale: Float
        switch plan.colorMetadata.range {
        case .limited:
            let yLo = Float(plan.format.limitedLumaMin)
            let yHi = Float(plan.format.limitedLumaMax)
            yOffset = yLo
            yScale = 1.0 / (yHi - yLo)
            uvMidpoint = Float(plan.format.neutralChroma)
            uvScale = 1.0 / Float(plan.format.limitedChromaMax - plan.format.limitedChromaMin)
        case .full:
            yOffset = 0.0
            yScale = 1.0 / Float(plan.format.maxSampleValue)
            uvMidpoint = Float(plan.format.neutralChroma)
            uvScale = 1.0 / Float(plan.format.maxSampleValue)
        }
        return ChromaCNNInputParamsMetal(
            lumaWidth: UInt32(plan.srcWidth),
            lumaHeight: UInt32(plan.srcHeight),
            chromaWidth: UInt32(plan.srcChromaW),
            chromaHeight: UInt32(plan.srcChromaH),
            ySrcOffset: UInt32(plan.yElemOffset),
            uSrcOffset: UInt32(plan.uElemOffset),
            vSrcOffset: UInt32(plan.vElemOffset),
            yOffset: yOffset,
            yScale: yScale,
            uvMidpoint: uvMidpoint,
            uvScale: uvScale,
            convert601To709: plan.colorMetadata.matrix == .smpte170m ? 1 : 0
        )
    }

    private func encodePrepareChromaCNNInput(
        into enc: any MTLComputeCommandEncoder,
        plan: ChromaSubmissionPlan,
        dstBuf: any MTLBuffer,
        useFP16: Bool
    ) throws {
        let fnName: String
        switch (plan.format == .yuv420p8, useFP16) {
        case (true, false): fnName = "prepare_chroma_cnn_input_u8_f32"
        case (true, true): fnName = "prepare_chroma_cnn_input_u8_f16"
        case (false, false): fnName = "prepare_chroma_cnn_input_u16_f32"
        case (false, true): fnName = "prepare_chroma_cnn_input_u16_f16"
        }
        let pipe = try context.computePipeline(library: "Resampling", function: fnName)
        var params = Self.makeChromaCNNInputParams(plan: plan)
        enc.setComputePipelineState(pipe)
        enc.setBuffer(plan.ySrcBuf, offset: 0, index: 0)
        enc.setBuffer(plan.uSrcBuf, offset: 0, index: 1)
        enc.setBuffer(plan.vSrcBuf, offset: 0, index: 2)
        enc.setBuffer(dstBuf, offset: 0, index: 3)
        enc.setBytes(&params, length: MemoryLayout<ChromaCNNInputParamsMetal>.size, index: 4)
        enc.dispatchThreads(
            MTLSize(width: plan.srcWidth, height: plan.srcHeight, depth: 1),
            threadsPerThreadgroup: GPUContext.threadgroupSize2D(for: pipe, width: plan.srcWidth, height: plan.srcHeight)
        )
    }

    /// Unpacks NHWC `[1, srcH, srcW, 2]` Chroma CNN output (`BT.709 [0, 1]`), rotates back to `SMPTE 170M`
    /// via the exact Y-independent 2x2 matrix when needed, applies phase-aligned MPEG-2 left-sited
    /// Lanczos-3 (`srcOffset: 0.5 -> dstOffset: 0.25` in H; vertical pass skipped when `srcH == dstChromaH`),
    /// and quantizes U and V to 10-bit `UInt16`.
    private func encodeChromaCNNPostprocess(
        into enc: any MTLComputeCommandEncoder,
        nhwc2Buf: any MTLBuffer,
        nhwcIsFP16: Bool,
        plan: ChromaSubmissionPlan,
        u10Out: any MTLBuffer,
        v10Out: any MTLBuffer
    ) throws {
        let srcCount = plan.srcWidth * plan.srcHeight
        let dstCount = plan.dstChromaW * plan.dstChromaH
        let uFull = try context.makePrivateBuffer(length: srcCount * 4)
        let vFull = try context.makePrivateBuffer(length: srcCount * 4)

        let unpackPipe = try context.computePipeline(
            library: "Resampling",
            function: nhwcIsFP16 ? "unpack_chroma_nhwc2_f16_to_planar" : "unpack_chroma_nhwc2_f32_to_planar"
        )
        let uvOutScale: Float = (plan.colorMetadata.range == .limited) ? 896.0 : 1023.0
        var outParams = ChromaCNNOutputParamsMetal(
            count: UInt32(srcCount),
            uvOutScale: uvOutScale,
            convert709To601: plan.colorMetadata.matrix == .smpte170m ? 1 : 0
        )
        enc.setComputePipelineState(unpackPipe)
        enc.setBuffer(nhwc2Buf, offset: 0, index: 0)
        enc.setBuffer(uFull, offset: 0, index: 1)
        enc.setBuffer(vFull, offset: 0, index: 2)
        enc.setBytes(&outParams, length: MemoryLayout<ChromaCNNOutputParamsMetal>.size, index: 3)
        GPUContext.dispatch1D(encoder: enc, pipeline: unpackPipe, count: srcCount)
        enc.memoryBarrier(scope: .buffers)

        // Co-sited 4:4:4 (srcOffset = 0.5) -> MPEG-2 left-sited 4:2:0 (dstOffset = 0.25) horizontal pass always runs.
        let hPipe = try context.computePipeline(library: "Resampling", function: "lanczos3_f32_h")
        let uHoriz = try context.makePrivateBuffer(length: plan.dstChromaW * plan.srcHeight * 4)
        let vHoriz = try context.makePrivateBuffer(length: plan.dstChromaW * plan.srcHeight * 4)
        var hParams = LanczosParamsMetal(
            srcWidth: UInt32(plan.srcWidth),
            srcHeight: UInt32(plan.srcHeight),
            dstWidth: UInt32(plan.dstChromaW),
            dstHeight: UInt32(plan.srcHeight),
            srcOffset: 0.5,
            dstOffset: 0.25
        )
        let hGrid = MTLSize(width: plan.dstChromaW, height: plan.srcHeight, depth: 1)
        let hTG = GPUContext.threadgroupSize2D(for: hPipe, width: plan.dstChromaW, height: plan.srcHeight)
        enc.setComputePipelineState(hPipe)
        enc.setBytes(&hParams, length: MemoryLayout<LanczosParamsMetal>.size, index: 2)
        enc.setBuffer(uFull, offset: 0, index: 0)
        enc.setBuffer(uHoriz, offset: 0, index: 1)
        enc.dispatchThreads(hGrid, threadsPerThreadgroup: hTG)
        enc.setBuffer(vFull, offset: 0, index: 0)
        enc.setBuffer(vHoriz, offset: 0, index: 1)
        enc.dispatchThreads(hGrid, threadsPerThreadgroup: hTG)
        enc.memoryBarrier(scope: .buffers)

        let uFinalF32: any MTLBuffer
        let vFinalF32: any MTLBuffer
        if plan.srcHeight != plan.dstChromaH {
            let vPipe = try context.computePipeline(library: "Resampling", function: "lanczos3_f32_v")
            uFinalF32 = try context.makePrivateBuffer(length: dstCount * 4)
            vFinalF32 = try context.makePrivateBuffer(length: dstCount * 4)
            var vParams = LanczosParamsMetal(
                srcWidth: UInt32(plan.dstChromaW),
                srcHeight: UInt32(plan.srcHeight),
                dstWidth: UInt32(plan.dstChromaW),
                dstHeight: UInt32(plan.dstChromaH),
                srcOffset: 0.5,
                dstOffset: 0.5
            )
            let vGrid = MTLSize(width: plan.dstChromaW, height: plan.dstChromaH, depth: 1)
            let vTG = GPUContext.threadgroupSize2D(for: vPipe, width: plan.dstChromaW, height: plan.dstChromaH)
            enc.setComputePipelineState(vPipe)
            enc.setBytes(&vParams, length: MemoryLayout<LanczosParamsMetal>.size, index: 2)
            enc.setBuffer(uHoriz, offset: 0, index: 0)
            enc.setBuffer(uFinalF32, offset: 0, index: 1)
            enc.dispatchThreads(vGrid, threadsPerThreadgroup: vTG)
            enc.setBuffer(vHoriz, offset: 0, index: 0)
            enc.setBuffer(vFinalF32, offset: 0, index: 1)
            enc.dispatchThreads(vGrid, threadsPerThreadgroup: vTG)
            enc.memoryBarrier(scope: .buffers)
        } else {
            // 2160p output: srcHeight == dstChromaH (e.g. 1080) with centered vertical alignment (0.5 -> 0.5) is identity.
            uFinalF32 = uHoriz
            vFinalF32 = vHoriz
        }

        let quantPipe = try context.computePipeline(library: "Resampling", function: "quantize_f32_to_u10_round")
        var dstCountU = UInt32(dstCount)
        enc.setComputePipelineState(quantPipe)
        enc.setBytes(&dstCountU, length: 4, index: 2)
        enc.setBuffer(uFinalF32, offset: 0, index: 0)
        enc.setBuffer(u10Out, offset: 0, index: 1)
        GPUContext.dispatch1D(encoder: enc, pipeline: quantPipe, count: dstCount)
        enc.setBuffer(vFinalF32, offset: 0, index: 0)
        enc.setBuffer(v10Out, offset: 0, index: 1)
        GPUContext.dispatch1D(encoder: enc, pipeline: quantPipe, count: dstCount)
    }

    private func submitFullFrameChromaCNNAsync(plan: ChromaSubmissionPlan) throws -> ChromaSubmittedState {
        let executable = try compiledExecutable(
            width: plan.srcWidth,
            height: plan.srcHeight,
            precision: configuration.precision
        )
        let useFP16 = (configuration.precision == .fp16)
        let dataType: MPSDataType = useFP16 ? .float16 : .float32
        let elemSize = useFP16 ? MemoryLayout<Float16>.size : MemoryLayout<Float>.size
        let srcCount = plan.srcWidth * plan.srcHeight
        let dstCount = plan.dstChromaW * plan.dstChromaH

        let inBuf = try context.makePrivateBuffer(length: srcCount * 3 * elemSize)
        let outBuf = try context.makePrivateBuffer(length: srcCount * 2 * elemSize)
        let u10Out = try context.makeSharedBuffer(length: dstCount * 2)
        let v10Out = try context.makeSharedBuffer(length: dstCount * 2)

        let inTD = MPSGraphTensorData(
            inBuf,
            shape: [1, NSNumber(value: plan.srcHeight), NSNumber(value: plan.srcWidth), 3],
            dataType: dataType
        )
        let outTD = MPSGraphTensorData(
            outBuf,
            shape: [1, NSNumber(value: plan.srcHeight), NSNumber(value: plan.srcWidth), 2],
            dataType: dataType
        )

        let capturedError = OSAllocatedUnfairLock<String?>(initialState: nil)
        let execDesc = MPSGraphExecutableExecutionDescriptor()
        execDesc.completionHandler = { _, error in
            if let error {
                capturedError.withLock { $0 = error.localizedDescription }
            }
        }

        let mpsCommandBuffer = MPSCommandBuffer(from: context.commandQueue)
        let initialRootCB = mpsCommandBuffer.rootCommandBuffer

        guard let preEnc = mpsCommandBuffer.makeComputeCommandEncoder() else {
            throw CharlotteGPUError.executionFailed(stage: "ArtCNN.chromaPrep", reason: "No compute encoder.")
        }
        try encodePrepareChromaCNNInput(into: preEnc, plan: plan, dstBuf: inBuf, useFP16: useFP16)
        preEnc.endEncoding()

        _ = executable.encode(
            to: mpsCommandBuffer,
            inputs: [inTD],
            results: [outTD],
            executionDescriptor: execDesc
        )

        guard let postEnc = mpsCommandBuffer.makeComputeCommandEncoder() else {
            throw CharlotteGPUError.executionFailed(stage: "ArtCNN.chromaPost", reason: "No compute encoder.")
        }
        try encodeChromaCNNPostprocess(
            into: postEnc,
            nhwc2Buf: outBuf,
            nhwcIsFP16: useFP16,
            plan: plan,
            u10Out: u10Out,
            v10Out: v10Out
        )
        postEnc.endEncoding()

        mpsCommandBuffer.commit()

        return ChromaSubmittedState(
            u10Buf: u10Out,
            v10Buf: v10Out,
            pendingWork: .mpsExecution(
                mpsCommandBuffer: mpsCommandBuffer,
                initialRootCB: initialRootCB,
                capturedError: capturedError
            )
        )
    }

    private func runTiledChromaCNNSync(plan: ChromaSubmissionPlan) throws -> ChromaSubmittedState {
        try Task.checkCancellation()
        guard let grid = resolvedTilingPlan(width: plan.srcWidth, height: plan.srcHeight).gridParameters else {
            let asyncState = try submitFullFrameChromaCNNAsync(plan: plan)
            try asyncState.pendingWork.waitUntilCompleted()
            return ChromaSubmittedState(u10Buf: asyncState.u10Buf, v10Buf: asyncState.v10Buf, pendingWork: .none)
        }

        let useFP16 = (configuration.precision == .fp16)
        let dataType: MPSDataType = useFP16 ? .float16 : .float32
        let elemSize = useFP16 ? MemoryLayout<Float16>.size : MemoryLayout<Float>.size
        let srcCount = plan.srcWidth * plan.srcHeight
        let dstCount = plan.dstChromaW * plan.dstChromaH

        let inFullBuf = try context.makePrivateBuffer(length: srcCount * 3 * elemSize)
        let stitchedNHWC2F32 = try context.makePrivateBuffer(length: srcCount * 2 * 4)
        let u10Out = try context.makeSharedBuffer(length: dstCount * 2)
        let v10Out = try context.makeSharedBuffer(length: dstCount * 2)

        let extractPipe = try context.computePipeline(
            library: "Resampling",
            function: useFP16 ? "copy_tile_f16" : "copy_tile_f32"
        )
        let stitchPipe = try context.computePipeline(
            library: "Resampling",
            function: useFP16 ? "stitch_tile_f16_to_f32" : "copy_tile_f32"
        )

        let regions = Self.makeTileRegions(
            width: plan.srcWidth,
            height: plan.srcHeight,
            columns: grid.columns,
            rows: grid.rows
        )
        guard !regions.isEmpty else {
            throw CharlotteGPUError.invalidFrameDimensions(
                width: plan.srcWidth,
                height: plan.srcHeight,
                reason: "ArtCNN chroma tiling produced zero non-empty tiles."
            )
        }

        for (tileIndex, region) in regions.enumerated() {
            let isFirstTile = (tileIndex == 0)
            let isLastTile = (tileIndex == regions.count - 1)
            try autoreleasepool {
                try Task.checkCancellation()
                let srcX0 = max(0, region.x0 - grid.overlap)
                let srcX1 = min(plan.srcWidth, region.x1 + grid.overlap)
                let srcY0 = max(0, region.y0 - grid.overlap)
                let srcY1 = min(plan.srcHeight, region.y1 + grid.overlap)
                let tileW = srcX1 - srcX0
                let tileH = srcY1 - srcY0

                let executable = try compiledExecutable(width: tileW, height: tileH, precision: configuration.precision)
                let tileInBuf = try context.makePrivateBuffer(length: tileW * tileH * 3 * elemSize)
                let tileOutBuf = try context.makePrivateBuffer(length: tileW * tileH * 2 * elemSize)

                let inTD = MPSGraphTensorData(
                    tileInBuf,
                    shape: [1, NSNumber(value: tileH), NSNumber(value: tileW), 3],
                    dataType: dataType
                )
                let outTD = MPSGraphTensorData(
                    tileOutBuf,
                    shape: [1, NSNumber(value: tileH), NSNumber(value: tileW), 2],
                    dataType: dataType
                )

                let capturedError = OSAllocatedUnfairLock<String?>(initialState: nil)
                let execDesc = MPSGraphExecutableExecutionDescriptor()
                execDesc.completionHandler = { _, error in
                    if let error {
                        capturedError.withLock { $0 = error.localizedDescription }
                    }
                }

                let mpsCommandBuffer = MPSCommandBuffer(from: context.commandQueue)
                let initialRootCB = mpsCommandBuffer.rootCommandBuffer

                guard let preEnc = mpsCommandBuffer.makeComputeCommandEncoder() else {
                    throw CharlotteGPUError.executionFailed(stage: "ArtCNN.chromaTileExtract", reason: "No compute encoder.")
                }
                if isFirstTile {
                    try encodePrepareChromaCNNInput(into: preEnc, plan: plan, dstBuf: inFullBuf, useFP16: useFP16)
                    preEnc.memoryBarrier(scope: .buffers)
                }
                var extractParams = TileCopyParamsMetal(
                    srcWidth: UInt32(plan.srcWidth),
                    dstWidth: UInt32(tileW),
                    srcX0: UInt32(srcX0),
                    srcY0: UInt32(srcY0),
                    dstX0: 0,
                    dstY0: 0,
                    copyWidth: UInt32(tileW),
                    copyHeight: UInt32(tileH),
                    channels: 3
                )
                preEnc.setComputePipelineState(extractPipe)
                preEnc.setBuffer(inFullBuf, offset: 0, index: 0)
                preEnc.setBuffer(tileInBuf, offset: 0, index: 1)
                preEnc.setBytes(&extractParams, length: MemoryLayout<TileCopyParamsMetal>.size, index: 2)
                preEnc.dispatchThreads(
                    MTLSize(width: tileW, height: tileH, depth: 1),
                    threadsPerThreadgroup: GPUContext.threadgroupSize2D(for: extractPipe, width: tileW, height: tileH)
                )
                preEnc.endEncoding()

                _ = executable.encode(
                    to: mpsCommandBuffer,
                    inputs: [inTD],
                    results: [outTD],
                    executionDescriptor: execDesc
                )

                guard let postEnc = mpsCommandBuffer.makeComputeCommandEncoder() else {
                    throw CharlotteGPUError.executionFailed(stage: "ArtCNN.chromaTileStitch", reason: "No compute encoder.")
                }
                let validW = region.x1 - region.x0
                let validH = region.y1 - region.y0
                var stitchParams = TileCopyParamsMetal(
                    srcWidth: UInt32(tileW),
                    dstWidth: UInt32(plan.srcWidth),
                    srcX0: UInt32(region.x0 - srcX0),
                    srcY0: UInt32(region.y0 - srcY0),
                    dstX0: UInt32(region.x0),
                    dstY0: UInt32(region.y0),
                    copyWidth: UInt32(validW),
                    copyHeight: UInt32(validH),
                    channels: 2
                )
                postEnc.setComputePipelineState(stitchPipe)
                postEnc.setBuffer(tileOutBuf, offset: 0, index: 0)
                postEnc.setBuffer(stitchedNHWC2F32, offset: 0, index: 1)
                postEnc.setBytes(&stitchParams, length: MemoryLayout<TileCopyParamsMetal>.size, index: 2)
                postEnc.dispatchThreads(
                    MTLSize(width: validW, height: validH, depth: 1),
                    threadsPerThreadgroup: GPUContext.threadgroupSize2D(for: stitchPipe, width: validW, height: validH)
                )

                if isLastTile {
                    postEnc.memoryBarrier(scope: .buffers)
                    try encodeChromaCNNPostprocess(
                        into: postEnc,
                        nhwc2Buf: stitchedNHWC2F32,
                        nhwcIsFP16: false,
                        plan: plan,
                        u10Out: u10Out,
                        v10Out: v10Out
                    )
                }
                postEnc.endEncoding()

                mpsCommandBuffer.commit()
                try ChromaPendingWork.mpsExecution(
                    mpsCommandBuffer: mpsCommandBuffer,
                    initialRootCB: initialRootCB,
                    capturedError: capturedError
                ).waitUntilCompleted()
                try Task.checkCancellation()
            }
        }

        return ChromaSubmittedState(u10Buf: u10Out, v10Buf: v10Out, pendingWork: .none)
    }

    private func runRawChromaPipeline(
        inF32Buf: any MTLBuffer,
        width: Int,
        height: Int
    ) throws -> any MTLBuffer {
        let useFP16 = (configuration.precision == .fp16)
        let dataType: MPSDataType = useFP16 ? .float16 : .float32
        let elemSize = useFP16 ? MemoryLayout<Float16>.size : MemoryLayout<Float>.size
        let pixelCount = width * height

        if let grid = resolvedTilingPlan(width: width, height: height).gridParameters {
            let inFullBuf: any MTLBuffer
            if useFP16 {
                inFullBuf = try context.makePrivateBuffer(length: pixelCount * 3 * elemSize)
            } else {
                inFullBuf = inF32Buf
            }
            let outFullF32 = try context.makeSharedBuffer(length: pixelCount * 2 * 4)
            let extractPipe = try context.computePipeline(
                library: "Resampling",
                function: useFP16 ? "copy_tile_f16" : "copy_tile_f32"
            )
            let stitchPipe = try context.computePipeline(
                library: "Resampling",
                function: useFP16 ? "stitch_tile_f16_to_f32" : "copy_tile_f32"
            )
            let regions = Self.makeTileRegions(width: width, height: height, columns: grid.columns, rows: grid.rows)

            for (tileIndex, region) in regions.enumerated() {
                try autoreleasepool {
                    try Task.checkCancellation()
                    let srcX0 = max(0, region.x0 - grid.overlap)
                    let srcX1 = min(width, region.x1 + grid.overlap)
                    let srcY0 = max(0, region.y0 - grid.overlap)
                    let srcY1 = min(height, region.y1 + grid.overlap)
                    let tileW = srcX1 - srcX0
                    let tileH = srcY1 - srcY0

                    let executable = try compiledExecutable(width: tileW, height: tileH, precision: configuration.precision)
                    let tileInBuf = try context.makePrivateBuffer(length: tileW * tileH * 3 * elemSize)
                    let tileOutBuf = try context.makePrivateBuffer(length: tileW * tileH * 2 * elemSize)

                    let inTD = MPSGraphTensorData(
                        tileInBuf,
                        shape: [1, NSNumber(value: tileH), NSNumber(value: tileW), 3],
                        dataType: dataType
                    )
                    let outTD = MPSGraphTensorData(
                        tileOutBuf,
                        shape: [1, NSNumber(value: tileH), NSNumber(value: tileW), 2],
                        dataType: dataType
                    )

                    let capturedError = OSAllocatedUnfairLock<String?>(initialState: nil)
                    let execDesc = MPSGraphExecutableExecutionDescriptor()
                    execDesc.completionHandler = { _, error in
                        if let error {
                            capturedError.withLock { $0 = error.localizedDescription }
                        }
                    }

                    let mpsCommandBuffer = MPSCommandBuffer(from: context.commandQueue)
                    let initialRootCB = mpsCommandBuffer.rootCommandBuffer

                    guard let preEnc = mpsCommandBuffer.makeComputeCommandEncoder() else {
                        throw CharlotteGPUError.executionFailed(stage: "ArtCNN.chromaRawExtract", reason: "No compute encoder.")
                    }
                    if tileIndex == 0 && useFP16 {
                        let convPipe = try context.computePipeline(library: "Resampling", function: "convert_f32_to_f16")
                        var countU = UInt32(pixelCount * 3)
                        preEnc.setComputePipelineState(convPipe)
                        preEnc.setBuffer(inF32Buf, offset: 0, index: 0)
                        preEnc.setBuffer(inFullBuf, offset: 0, index: 1)
                        preEnc.setBytes(&countU, length: 4, index: 2)
                        GPUContext.dispatch1D(encoder: preEnc, pipeline: convPipe, count: pixelCount * 3)
                        preEnc.memoryBarrier(scope: .buffers)
                    }
                    var extractParams = TileCopyParamsMetal(
                        srcWidth: UInt32(width),
                        dstWidth: UInt32(tileW),
                        srcX0: UInt32(srcX0),
                        srcY0: UInt32(srcY0),
                        dstX0: 0,
                        dstY0: 0,
                        copyWidth: UInt32(tileW),
                        copyHeight: UInt32(tileH),
                        channels: 3
                    )
                    preEnc.setComputePipelineState(extractPipe)
                    preEnc.setBuffer(inFullBuf, offset: 0, index: 0)
                    preEnc.setBuffer(tileInBuf, offset: 0, index: 1)
                    preEnc.setBytes(&extractParams, length: MemoryLayout<TileCopyParamsMetal>.size, index: 2)
                    preEnc.dispatchThreads(
                        MTLSize(width: tileW, height: tileH, depth: 1),
                        threadsPerThreadgroup: GPUContext.threadgroupSize2D(for: extractPipe, width: tileW, height: tileH)
                    )
                    preEnc.endEncoding()

                    _ = executable.encode(
                        to: mpsCommandBuffer,
                        inputs: [inTD],
                        results: [outTD],
                        executionDescriptor: execDesc
                    )

                    guard let postEnc = mpsCommandBuffer.makeComputeCommandEncoder() else {
                        throw CharlotteGPUError.executionFailed(stage: "ArtCNN.chromaRawStitch", reason: "No compute encoder.")
                    }
                    let validW = region.x1 - region.x0
                    let validH = region.y1 - region.y0
                    var stitchParams = TileCopyParamsMetal(
                        srcWidth: UInt32(tileW),
                        dstWidth: UInt32(width),
                        srcX0: UInt32(region.x0 - srcX0),
                        srcY0: UInt32(region.y0 - srcY0),
                        dstX0: UInt32(region.x0),
                        dstY0: UInt32(region.y0),
                        copyWidth: UInt32(validW),
                        copyHeight: UInt32(validH),
                        channels: 2
                    )
                    postEnc.setComputePipelineState(stitchPipe)
                    postEnc.setBuffer(tileOutBuf, offset: 0, index: 0)
                    postEnc.setBuffer(outFullF32, offset: 0, index: 1)
                    postEnc.setBytes(&stitchParams, length: MemoryLayout<TileCopyParamsMetal>.size, index: 2)
                    postEnc.dispatchThreads(
                        MTLSize(width: validW, height: validH, depth: 1),
                        threadsPerThreadgroup: GPUContext.threadgroupSize2D(for: stitchPipe, width: validW, height: validH)
                    )
                    postEnc.endEncoding()

                    mpsCommandBuffer.commit()
                    try ChromaPendingWork.mpsExecution(
                        mpsCommandBuffer: mpsCommandBuffer,
                        initialRootCB: initialRootCB,
                        capturedError: capturedError
                    ).waitUntilCompleted()
                }
            }
            return outFullF32
        }

        // Full-frame raw chroma inference.
        let executable = try compiledExecutable(width: width, height: height, precision: configuration.precision)
        let inBuf: any MTLBuffer = useFP16
            ? try context.makePrivateBuffer(length: pixelCount * 3 * elemSize)
            : inF32Buf
        let mpsOutBuf: any MTLBuffer = useFP16
            ? try context.makePrivateBuffer(length: pixelCount * 2 * elemSize)
            : try context.makeSharedBuffer(length: pixelCount * 2 * elemSize)
        let finalOutF32: any MTLBuffer = useFP16
            ? try context.makeSharedBuffer(length: pixelCount * 2 * 4)
            : mpsOutBuf

        let inTD = MPSGraphTensorData(
            inBuf,
            shape: [1, NSNumber(value: height), NSNumber(value: width), 3],
            dataType: dataType
        )
        let outTD = MPSGraphTensorData(
            mpsOutBuf,
            shape: [1, NSNumber(value: height), NSNumber(value: width), 2],
            dataType: dataType
        )

        let capturedError = OSAllocatedUnfairLock<String?>(initialState: nil)
        let execDesc = MPSGraphExecutableExecutionDescriptor()
        execDesc.completionHandler = { _, error in
            if let error {
                capturedError.withLock { $0 = error.localizedDescription }
            }
        }

        let mpsCommandBuffer = MPSCommandBuffer(from: context.commandQueue)
        let initialRootCB = mpsCommandBuffer.rootCommandBuffer

        if useFP16 {
            guard let preEnc = mpsCommandBuffer.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "ArtCNN.chromaRawPrep", reason: "No compute encoder.")
            }
            let convPipe = try context.computePipeline(library: "Resampling", function: "convert_f32_to_f16")
            var countU = UInt32(pixelCount * 3)
            preEnc.setComputePipelineState(convPipe)
            preEnc.setBuffer(inF32Buf, offset: 0, index: 0)
            preEnc.setBuffer(inBuf, offset: 0, index: 1)
            preEnc.setBytes(&countU, length: 4, index: 2)
            GPUContext.dispatch1D(encoder: preEnc, pipeline: convPipe, count: pixelCount * 3)
            preEnc.endEncoding()
        }

        _ = executable.encode(
            to: mpsCommandBuffer,
            inputs: [inTD],
            results: [outTD],
            executionDescriptor: execDesc
        )

        if useFP16 {
            guard let postEnc = mpsCommandBuffer.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "ArtCNN.chromaRawPost", reason: "No compute encoder.")
            }
            let convPipe = try context.computePipeline(library: "Resampling", function: "convert_f16_to_f32")
            var countU = UInt32(pixelCount * 2)
            postEnc.setComputePipelineState(convPipe)
            postEnc.setBuffer(mpsOutBuf, offset: 0, index: 0)
            postEnc.setBuffer(finalOutF32, offset: 0, index: 1)
            postEnc.setBytes(&countU, length: 4, index: 2)
            GPUContext.dispatch1D(encoder: postEnc, pipeline: convPipe, count: pixelCount * 2)
            postEnc.endEncoding()
        }

        mpsCommandBuffer.commit()
        try ChromaPendingWork.mpsExecution(
            mpsCommandBuffer: mpsCommandBuffer,
            initialRootCB: initialRootCB,
            capturedError: capturedError
        ).waitUntilCompleted()
        return finalOutF32
    }

    // MARK: - Single-Command-Buffer Chroma Scaling & Fast UnsafePointer Floyd-Steinberg Dithering

    /// Encodes BOTH `U` and `V` chroma normalize + optional MPEG-2 left-sited Lanczos-3 + 10-bit quantization
    /// into ONE single asynchronously committed `MTLCommandBuffer` so chroma scaling overlaps with CPU dithering.
    private func submitChromaScaleTo10Bit(plan: ChromaSubmissionPlan) throws -> ChromaSubmittedState {
        let srcCount = plan.srcChromaW * plan.srcChromaH
        let dstCount = plan.dstChromaW * plan.dstChromaH
        let needsScale = (plan.srcChromaW != plan.dstChromaW || plan.srcChromaH != plan.dstChromaH)

        let uF32 = try context.makePrivateBuffer(length: srcCount * 4)
        let vF32 = try context.makePrivateBuffer(length: srcCount * 4)
        let u10Out = try context.makeSharedBuffer(length: dstCount * 2)
        let v10Out = try context.makeSharedBuffer(length: dstCount * 2)

        let normPipe = try context.computePipeline(
            library: "Resampling",
            function: plan.format == .yuv420p8 ? "normalize_u8_to_f32" : "normalize_u16_to_f32_scaled"
        )
        let quantPipe = try context.computePipeline(library: "Resampling", function: "quantize_f32_to_u10_round")

        // Exact bit-depth scale to 10-bit units. For full-range chroma, scale around neutral midpoint
        // (`128 -> 512`, `32768 -> 512`) via `(src - offset) * scale` so neutral gray never shifts.
        let offsetTo10: Float
        let scaleTo10: Float
        switch (plan.format, plan.colorMetadata.range) {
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

        guard let cmdBuf = context.commandQueue.makeCommandBuffer() else {
            throw CharlotteGPUError.executionFailed(stage: "ArtCNN.chromaScale", reason: "Failed to create MTLCommandBuffer.")
        }
        guard let enc = cmdBuf.makeComputeCommandEncoder() else {
            throw CharlotteGPUError.executionFailed(stage: "ArtCNN.chromaScale", reason: "No compute encoder.")
        }

        // 1. Normalize U and V concurrently.
        var uNormP = GPUContext.NormalizePlaneParamsMetal(
            count: UInt32(srcCount),
            srcOffset: UInt32(plan.uElemOffset),
            offset: offsetTo10,
            scale: scaleTo10
        )
        var vNormP = GPUContext.NormalizePlaneParamsMetal(
            count: UInt32(srcCount),
            srcOffset: UInt32(plan.vElemOffset),
            offset: offsetTo10,
            scale: scaleTo10
        )
        enc.setComputePipelineState(normPipe)
        enc.setBuffer(plan.uSrcBuf, offset: 0, index: 0)
        enc.setBuffer(uF32, offset: 0, index: 1)
        enc.setBytes(&uNormP, length: MemoryLayout<GPUContext.NormalizePlaneParamsMetal>.size, index: 2)
        GPUContext.dispatch1D(encoder: enc, pipeline: normPipe, count: srcCount)

        enc.setBuffer(plan.vSrcBuf, offset: 0, index: 0)
        enc.setBuffer(vF32, offset: 0, index: 1)
        enc.setBytes(&vNormP, length: MemoryLayout<GPUContext.NormalizePlaneParamsMetal>.size, index: 2)
        GPUContext.dispatch1D(encoder: enc, pipeline: normPipe, count: srcCount)
        enc.memoryBarrier(scope: .buffers)

        // 2. Optional MPEG-2 left-sited Lanczos-3 on both U and V in parallel.
        let uScaled: any MTLBuffer
        let vScaled: any MTLBuffer
        if needsScale {
            let uTmp = try context.makePrivateBuffer(length: plan.dstChromaW * plan.srcChromaH * 4)
            let vTmp = try context.makePrivateBuffer(length: plan.dstChromaW * plan.srcChromaH * 4)
            uScaled = try context.makePrivateBuffer(length: dstCount * 4)
            vScaled = try context.makePrivateBuffer(length: dstCount * 4)

            let hPipe = try context.computePipeline(library: "Resampling", function: "lanczos3_f32_h")
            let vPipe = try context.computePipeline(library: "Resampling", function: "lanczos3_f32_v")

            var hParams = LanczosParamsMetal(
                srcWidth: UInt32(plan.srcChromaW),
                srcHeight: UInt32(plan.srcChromaH),
                dstWidth: UInt32(plan.dstChromaW),
                dstHeight: UInt32(plan.srcChromaH),
                srcOffset: 0.25,
                dstOffset: 0.25
            )
            var vParams = LanczosParamsMetal(
                srcWidth: UInt32(plan.dstChromaW),
                srcHeight: UInt32(plan.srcChromaH),
                dstWidth: UInt32(plan.dstChromaW),
                dstHeight: UInt32(plan.dstChromaH),
                srcOffset: 0.5,
                dstOffset: 0.5
            )

            let hGrid = MTLSize(width: plan.dstChromaW, height: plan.srcChromaH, depth: 1)
            let hTG = GPUContext.threadgroupSize2D(for: hPipe, width: plan.dstChromaW, height: plan.srcChromaH)
            enc.setComputePipelineState(hPipe)
            enc.setBytes(&hParams, length: MemoryLayout<LanczosParamsMetal>.size, index: 2)
            enc.setBuffer(uF32, offset: 0, index: 0)
            enc.setBuffer(uTmp, offset: 0, index: 1)
            enc.dispatchThreads(hGrid, threadsPerThreadgroup: hTG)
            enc.setBuffer(vF32, offset: 0, index: 0)
            enc.setBuffer(vTmp, offset: 0, index: 1)
            enc.dispatchThreads(hGrid, threadsPerThreadgroup: hTG)
            enc.memoryBarrier(scope: .buffers)

            let vGrid = MTLSize(width: plan.dstChromaW, height: plan.dstChromaH, depth: 1)
            let vTG = GPUContext.threadgroupSize2D(for: vPipe, width: plan.dstChromaW, height: plan.dstChromaH)
            enc.setComputePipelineState(vPipe)
            enc.setBytes(&vParams, length: MemoryLayout<LanczosParamsMetal>.size, index: 2)
            enc.setBuffer(uTmp, offset: 0, index: 0)
            enc.setBuffer(uScaled, offset: 0, index: 1)
            enc.dispatchThreads(vGrid, threadsPerThreadgroup: vTG)
            enc.setBuffer(vTmp, offset: 0, index: 0)
            enc.setBuffer(vScaled, offset: 0, index: 1)
            enc.dispatchThreads(vGrid, threadsPerThreadgroup: vTG)
            enc.memoryBarrier(scope: .buffers)
        } else {
            uScaled = uF32
            vScaled = vF32
        }

        // 3. Quantize both U and V to 10-bit UInt16.
        var dstCountU = UInt32(dstCount)
        enc.setComputePipelineState(quantPipe)
        enc.setBytes(&dstCountU, length: 4, index: 2)
        enc.setBuffer(uScaled, offset: 0, index: 0)
        enc.setBuffer(u10Out, offset: 0, index: 1)
        GPUContext.dispatch1D(encoder: enc, pipeline: quantPipe, count: dstCount)
        enc.setBuffer(vScaled, offset: 0, index: 0)
        enc.setBuffer(v10Out, offset: 0, index: 1)
        GPUContext.dispatch1D(encoder: enc, pipeline: quantPipe, count: dstCount)

        enc.endEncoding()
        cmdBuf.commit()

        return ChromaSubmittedState(u10Buf: u10Out, v10Buf: v10Out, pendingWork: .commandBuffer(cmdBuf))
    }

    /// Standard serpentine Floyd-Steinberg error-diffusion dithering from normalized FP32 `[0, 1]`
    /// to 10-bit `GRAY10` (`[64, 940]` limited or `[0, 1023]` full), matching `zimg` `dither_type="error_diffusion"`.
    internal static func floydSteinbergDitherTo10Bit(
        luma: [Float],
        width: Int,
        height: Int,
        range: ColorRange
    ) -> Data {
        var out = Data(count: width * height * 2)
        luma.withUnsafeBufferPointer { src in
            guard let srcBase = src.baseAddress else { return }
            out.withUnsafeMutableBytes { raw in
                guard let dstBase = raw.baseAddress else { return }
                floydSteinbergDitherTo10Bit(
                    luma: srcBase,
                    width: width,
                    height: height,
                    range: range,
                    destinationBytes: dstBase
                )
            }
        }
        return out
    }

    /// Zero-copy, bounds-check-free serpentine Floyd-Steinberg dithering reading directly from an `UnsafePointer<Float>`
    /// (such as `lumaFP32Buf.contents()`) and writing packed little-endian 10-bit `UInt16` samples directly into
    /// `destinationBytes`, preserving **bit-exact (`maxDiff == 0`)** parity with the reference scalar implementation.
    internal static func floydSteinbergDitherTo10Bit(
        luma: UnsafePointer<Float>,
        width: Int,
        height: Int,
        range: ColorRange,
        destinationBytes: UnsafeMutableRawPointer
    ) {
        guard width > 0, height > 0 else { return }
        let scale: Float = (range == .limited) ? 876.0 : 1023.0
        let offset: Float = (range == .limited) ? 64.0 : 0.0
        let w7: Float = 7.0 / 16.0
        let w3: Float = 3.0 / 16.0
        let w5: Float = 5.0 / 16.0
        let w1: Float = 1.0 / 16.0

        let lineLen = width + 2
        let storage = UnsafeMutablePointer<Float>.allocate(capacity: lineLen * 2)
        defer { storage.deallocate() }
        storage.initialize(repeating: 0.0, count: lineLen * 2)

        var currErr = storage
        var nextErr = storage.advanced(by: lineLen)

        let isU16Aligned = (Int(bitPattern: destinationBytes) & 1) == 0

        if isU16Aligned {
            let dst = destinationBytes.assumingMemoryBound(to: UInt16.self)
            for y in 0..<height {
                let rowSrc = luma.advanced(by: y * width)
                let rowDst = dst.advanced(by: y * width)
                var carry: Float = 0.0
                var nCurr: Float = 0.0
                var nNext: Float = 0.0

                if (y & 1) == 0 {
                    // Forward serpentine scan: exact addition order matches reference `nextErr` and `currErr`.
                    for x in 0..<width {
                        let rawScaled = rowSrc[x] * scale + offset
                        let base: Float = rawScaled > 0.0 ? (rawScaled < 1023.0 ? rawScaled : 1023.0) : 0.0
                        let curE = currErr[x + 1] + carry
                        let sum = base + curE
                        let target: Float = sum > 0.0 ? (sum < 1023.0 ? sum : 1023.0) : 0.0
                        let qf = (target + 0.5).rounded(.down)
                        let err = target - qf

                        carry = err * w7
                        nextErr[x] = nCurr + err * w3
                        nCurr = nNext + err * w5
                        nNext = err * w1

                        rowDst[x] = UInt16(qf).littleEndian
                    }
                    nextErr[width] = nCurr
                    nextErr[width + 1] = nNext
                } else {
                    // Backward serpentine scan.
                    var x = width - 1
                    while x >= 0 {
                        let rawScaled = rowSrc[x] * scale + offset
                        let base: Float = rawScaled > 0.0 ? (rawScaled < 1023.0 ? rawScaled : 1023.0) : 0.0
                        let curE = currErr[x + 1] + carry
                        let sum = base + curE
                        let target: Float = sum > 0.0 ? (sum < 1023.0 ? sum : 1023.0) : 0.0
                        let qf = (target + 0.5).rounded(.down)
                        let err = target - qf

                        carry = err * w7
                        nextErr[x + 2] = nCurr + err * w3
                        nCurr = nNext + err * w5
                        nNext = err * w1

                        rowDst[x] = UInt16(qf).littleEndian
                        x &-= 1
                    }
                    nextErr[1] = nCurr
                    nextErr[0] = nNext
                }
                swap(&currErr, &nextErr)
            }
        } else {
            let dst = destinationBytes.assumingMemoryBound(to: UInt8.self)
            for y in 0..<height {
                let rowBase = y * width
                let rowSrc = luma.advanced(by: rowBase)
                var carry: Float = 0.0
                var nCurr: Float = 0.0
                var nNext: Float = 0.0

                if (y & 1) == 0 {
                    for x in 0..<width {
                        let rawScaled = rowSrc[x] * scale + offset
                        let base: Float = rawScaled > 0.0 ? (rawScaled < 1023.0 ? rawScaled : 1023.0) : 0.0
                        let curE = currErr[x + 1] + carry
                        let sum = base + curE
                        let target: Float = sum > 0.0 ? (sum < 1023.0 ? sum : 1023.0) : 0.0
                        let qf = (target + 0.5).rounded(.down)
                        let err = target - qf

                        carry = err * w7
                        nextErr[x] = nCurr + err * w3
                        nCurr = nNext + err * w5
                        nNext = err * w1

                        let u = UInt16(qf)
                        let byteIdx = (rowBase + x) * 2
                        dst[byteIdx] = UInt8(u & 0xFF)
                        dst[byteIdx + 1] = UInt8(u >> 8)
                    }
                    nextErr[width] = nCurr
                    nextErr[width + 1] = nNext
                } else {
                    var x = width - 1
                    while x >= 0 {
                        let rawScaled = rowSrc[x] * scale + offset
                        let base: Float = rawScaled > 0.0 ? (rawScaled < 1023.0 ? rawScaled : 1023.0) : 0.0
                        let curE = currErr[x + 1] + carry
                        let sum = base + curE
                        let target: Float = sum > 0.0 ? (sum < 1023.0 ? sum : 1023.0) : 0.0
                        let qf = (target + 0.5).rounded(.down)
                        let err = target - qf

                        carry = err * w7
                        nextErr[x + 2] = nCurr + err * w3
                        nCurr = nNext + err * w5
                        nNext = err * w1

                        let u = UInt16(qf)
                        let byteIdx = (rowBase + x) * 2
                        dst[byteIdx] = UInt8(u & 0xFF)
                        dst[byteIdx + 1] = UInt8(u >> 8)
                        x &-= 1
                    }
                    nextErr[1] = nCurr
                    nextErr[0] = nNext
                }
                swap(&currErr, &nextErr)
            }
        }
    }

    /// Reference scalar `Array<Float>` Floyd-Steinberg implementation retained strictly for bit-exact parity testing.
    internal static func floydSteinbergDitherTo10BitReference(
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
