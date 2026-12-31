// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Metal
import os

/// Reusable Apple Silicon Metal 3 compute context shared across restoration shaders and `MPSGraph` upscaling.
///
/// Uses a Metal 3 `MTLCommandQueue` (empirically 12–19% faster for `MPSGraph` execution on macOS 27 than
/// `MTL4CommandQueue`) and compiles bundled `.metal` shader sources from `Bundle.module` at initialization
/// so CLI `swift test` and Xcode builds behave identically without SwiftPM `.metallib` packaging pitfalls.
public final class GPUContext: @unchecked Sendable {
    /// Underlying Apple Silicon `MTLDevice`.
    public let device: any MTLDevice

    /// Shared Metal 3 `MTLCommandQueue`.
    public let commandQueue: any MTLCommandQueue

    /// Human-readable GPU device name (for diagnostics and logging).
    public let deviceName: String

    /// Total system unified memory in bytes (used for automatic ArtCNN 2×2 tiling decisions).
    public let physicalMemoryBytes: UInt64

    private let compiledLibraries: [String: any MTLLibrary]
    private let pipelineCache = OSAllocatedUnfairLock<[String: any MTLComputePipelineState]>(initialState: [:])

    /// Bundled Metal shader source filenames compiled into this context.
    public static let shaderFiles: [String] = [
        "DeblockQED",
        "DetailMask",
        "PlaceboDeband",
        "Finalize10Bit",
        "Resampling",
        "ChromaPreservingYUV",
    ]

    /// Creates a ``GPUContext`` bound to the given Metal device (defaults to `MTLCreateSystemDefaultDevice()`).
    public init(
        device: (any MTLDevice)? = nil,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) throws {
        guard let resolvedDevice = device ?? MTLCreateSystemDefaultDevice() else {
            throw CharlotteGPUError.metalDeviceUnavailable
        }
        guard let queue = resolvedDevice.makeCommandQueue() else {
            throw CharlotteGPUError.commandQueueCreationFailed
        }

        let compileOptions = MTLCompileOptions()
        compileOptions.mathMode = .safe
        compileOptions.mathFloatingPointFunctions = .precise

        var libraries: [String: any MTLLibrary] = [:]
        libraries.reserveCapacity(Self.shaderFiles.count)

        for shaderName in Self.shaderFiles {
            guard let url = Self.locateShaderURL(named: shaderName) else {
                throw CharlotteGPUError.shaderResourceMissing(name: "\(shaderName).metal")
            }
            let source: String
            do {
                source = try String(contentsOf: url, encoding: .utf8)
            } catch {
                throw CharlotteGPUError.shaderCompilationFailed(
                    name: shaderName,
                    underlying: error.localizedDescription
                )
            }
            do {
                libraries[shaderName] = try resolvedDevice.makeLibrary(source: source, options: compileOptions)
            } catch {
                throw CharlotteGPUError.shaderCompilationFailed(
                    name: shaderName,
                    underlying: error.localizedDescription
                )
            }
        }

        self.device = resolvedDevice
        self.commandQueue = queue
        self.deviceName = resolvedDevice.name
        self.physicalMemoryBytes = physicalMemoryBytes
        self.compiledLibraries = libraries
    }

    /// Returns a cached `MTLComputePipelineState` for `functionName` from shader library `libraryName`.
    public func computePipeline(
        library libraryName: String,
        function functionName: String
    ) throws -> any MTLComputePipelineState {
        let cacheKey = "\(libraryName)::\(functionName)"
        if let existing = pipelineCache.withLock({ $0[cacheKey] }) {
            return existing
        }
        guard let library = compiledLibraries[libraryName] else {
            throw CharlotteGPUError.shaderResourceMissing(name: "\(libraryName).metal")
        }
        guard let fn = library.makeFunction(name: functionName) else {
            throw CharlotteGPUError.pipelineCreationFailed(
                function: cacheKey,
                underlying: "Kernel function '\(functionName)' not found in '\(libraryName).metal'."
            )
        }
        let pipeline: any MTLComputePipelineState
        do {
            pipeline = try device.makeComputePipelineState(function: fn)
        } catch {
            throw CharlotteGPUError.pipelineCreationFailed(
                function: cacheKey,
                underlying: error.localizedDescription
            )
        }
        pipelineCache.withLock { $0[cacheKey] = pipeline }
        return pipeline
    }

    internal struct Promote16ParamsMetal {
        var count: UInt32
        var srcOffset: UInt32
        var isFullRange: UInt32
        var isChroma: UInt32
    }

    internal struct NormalizePlaneParamsMetal {
        var count: UInt32
        var srcOffset: UInt32
        var offset: Float
        var scale: Float
    }

    /// Allocates a shared-memory `MTLBuffer` initialized with `data`, or throws ``CharlotteGPUError/bufferAllocationFailed(byteCount:)``.
    internal func makeSharedBuffer(from data: Data) throws -> any MTLBuffer {
        let length = max(data.count, 4)
        guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else {
            throw CharlotteGPUError.bufferAllocationFailed(byteCount: length)
        }
        if !data.isEmpty {
            // Drain NS_RETURNS_INNER_POINTER autorelease from MTLBuffer.contents() deterministically.
            autoreleasepool {
                data.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        buffer.contents().copyMemory(from: base, byteCount: data.count)
                    }
                }
            }
        }
        return buffer
    }

    /// Allocates an uninitialized shared-memory `MTLBuffer` of `byteCount` bytes.
    internal func makeSharedBuffer(length byteCount: Int) throws -> any MTLBuffer {
        let allocated = max(byteCount, 4)
        guard let buffer = device.makeBuffer(length: allocated, options: .storageModeShared) else {
            throw CharlotteGPUError.bufferAllocationFailed(byteCount: allocated)
        }
        return buffer
    }

    /// Allocates an uninitialized GPU-private `MTLBuffer` of `byteCount` bytes for intermediate device-only passes.
    internal func makePrivateBuffer(length byteCount: Int) throws -> any MTLBuffer {
        let allocated = max(byteCount, 4)
        guard let buffer = device.makeBuffer(length: allocated, options: .storageModePrivate) else {
            throw CharlotteGPUError.bufferAllocationFailed(byteCount: allocated)
        }
        return buffer
    }

    /// Encodes a bit-exact GPU promotion from `yuv420p8` or `yuv420p10` into a 16-bit `UInt16` buffer,
    /// matching ``YUV420Frame/promotedTo16Bit()`` with `maxDiff == 0`.
    internal func encodePromotePlaneTo16Bit(
        encoder: any MTLComputeCommandEncoder,
        srcBuf: any MTLBuffer,
        srcElementOffset: Int = 0,
        dstBuf: any MTLBuffer,
        count: Int,
        format: YUVPixelFormat,
        range: ColorRange,
        isChroma: Bool
    ) throws {
        guard count > 0 else { return }
        switch format {
        case .yuv420p8:
            let pipe = try computePipeline(library: "Resampling", function: "promote_u8_to_u16")
            var params = Promote16ParamsMetal(
                count: UInt32(count),
                srcOffset: UInt32(srcElementOffset),
                isFullRange: range == .full ? 1 : 0,
                isChroma: isChroma ? 1 : 0
            )
            encoder.setComputePipelineState(pipe)
            encoder.setBuffer(srcBuf, offset: 0, index: 0)
            encoder.setBuffer(dstBuf, offset: 0, index: 1)
            encoder.setBytes(&params, length: MemoryLayout<Promote16ParamsMetal>.size, index: 2)
            Self.dispatch1D(encoder: encoder, pipeline: pipe, count: count)
        case .yuv420p10:
            let pipe = try computePipeline(library: "Resampling", function: "promote_u10_to_u16")
            var params = Promote16ParamsMetal(
                count: UInt32(count),
                srcOffset: UInt32(srcElementOffset),
                isFullRange: range == .full ? 1 : 0,
                isChroma: isChroma ? 1 : 0
            )
            encoder.setComputePipelineState(pipe)
            encoder.setBuffer(srcBuf, offset: 0, index: 0)
            encoder.setBuffer(dstBuf, offset: 0, index: 1)
            encoder.setBytes(&params, length: MemoryLayout<Promote16ParamsMetal>.size, index: 2)
            Self.dispatch1D(encoder: encoder, pipeline: pipe, count: count)
        case .yuv420p16:
            let pipe = try computePipeline(library: "Resampling", function: "copy_u16")
            var countU = UInt32(count)
            encoder.setComputePipelineState(pipe)
            encoder.setBuffer(srcBuf, offset: srcElementOffset * 2, index: 0)
            encoder.setBuffer(dstBuf, offset: 0, index: 1)
            encoder.setBytes(&countU, length: MemoryLayout<UInt32>.size, index: 2)
            Self.dispatch1D(encoder: encoder, pipeline: pipe, count: count)
        }
    }

    /// Promotes a single packed plane (`yuv420p8`, `yuv420p10`, or `yuv420p16`) to 16-bit on the GPU.
    internal func promotePlaneTo16Bit(
        _ plane: Data,
        from format: YUVPixelFormat,
        range: ColorRange,
        isChroma: Bool
    ) throws -> Data {
        if format == .yuv420p16 {
            return plane
        }
        return try autoreleasepool {
            let count = plane.count / format.bytesPerSample
            let srcBuf = try makeSharedBuffer(from: plane)
            let dstBuf = try makeSharedBuffer(length: count * 2)
            try runCommandBuffer(stage: "GPUContext.promoteTo16Bit") { cmdBuf in
                guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                    throw CharlotteGPUError.executionFailed(stage: "GPUContext", reason: "No compute encoder.")
                }
                try encodePromotePlaneTo16Bit(
                    encoder: enc,
                    srcBuf: srcBuf,
                    srcElementOffset: 0,
                    dstBuf: dstBuf,
                    count: count,
                    format: format,
                    range: range,
                    isChroma: isChroma
                )
                enc.endEncoding()
            }
            return Data(bytes: dstBuf.contents(), count: count * 2)
        }
    }

    /// Dispatches a 1D compute grid sized cleanly to the pipeline's threadgroup limit.
    internal static func dispatch1D(
        encoder: any MTLComputeCommandEncoder,
        pipeline: any MTLComputePipelineState,
        count: Int
    ) {
        let tgW = min(pipeline.maxTotalThreadsPerThreadgroup, max(1, count))
        encoder.dispatchThreads(
            MTLSize(width: count, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: tgW, height: 1, depth: 1)
        )
    }

    /// Allocates a 2D `MTLTexture` with the requested pixel format and usage flags.
    internal func makeTexture2D(
        width: Int,
        height: Int,
        pixelFormat: MTLPixelFormat,
        usage: MTLTextureUsage = [.shaderRead, .shaderWrite],
        storageMode: MTLStorageMode = .shared
    ) throws -> any MTLTexture {
        try autoreleasepool {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: pixelFormat,
                width: width,
                height: height,
                mipmapped: false
            )
            desc.usage = usage
            desc.storageMode = storageMode
            guard let texture = device.makeTexture(descriptor: desc) else {
                throw CharlotteGPUError.textureCreationFailed(
                    width: width,
                    height: height,
                    description: "pixelFormat=\(pixelFormat.rawValue)"
                )
            }
            return texture
        }
    }

    /// Executes a command buffer synchronously on the Metal 3 queue, checking for cancellation and GPU execution errors.
    internal func runCommandBuffer(
        stage: String,
        encode: (any MTLCommandBuffer) throws -> Void
    ) throws {
        try autoreleasepool {
            try Task.checkCancellation()
            guard let commandBuffer = commandQueue.makeCommandBuffer() else {
                throw CharlotteGPUError.executionFailed(stage: stage, reason: "Failed to create MTLCommandBuffer.")
            }
            try encode(commandBuffer)
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            if let error = commandBuffer.error {
                throw CharlotteGPUError.executionFailed(stage: stage, reason: error.localizedDescription)
            }
            if commandBuffer.status == .error {
                throw CharlotteGPUError.executionFailed(stage: stage, reason: "Command buffer finished with status .error.")
            }
            try Task.checkCancellation()
        }
    }

    /// Computes clean 2D threadgroup sizing for a given pipeline and grid size.
    internal static func threadgroupSize2D(
        for pipeline: any MTLComputePipelineState,
        width: Int,
        height: Int
    ) -> MTLSize {
        let w = min(pipeline.threadExecutionWidth, max(1, width))
        let maxThreads = max(1, pipeline.maxTotalThreadsPerThreadgroup / max(1, w))
        let h = min(maxThreads, min(16, max(1, height)))
        return MTLSize(width: w, height: h, depth: 1)
    }

    private static func locateShaderURL(named name: String) -> URL? {
        if let url = Bundle.module.url(forResource: name, withExtension: "metal", subdirectory: "Shaders") {
            return url
        }
        if let url = Bundle.module.url(forResource: name, withExtension: "metal", subdirectory: "Resources/Shaders") {
            return url
        }
        return Bundle.module.url(forResource: name, withExtension: "metal")
    }
}
