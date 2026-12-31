// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Errors thrown by ``CharlotteGPU`` frame codecs, Metal compute stages, and `MPSGraph` upscaling.
public enum CharlotteGPUError: Error, Sendable, Equatable, LocalizedError {
    /// No Metal-capable Apple Silicon GPU device is available.
    case metalDeviceUnavailable
    /// Failed to create a Metal 3 `MTLCommandQueue`.
    case commandQueueCreationFailed
    /// A bundled `.metal` shader resource could not be located in `Bundle.module`.
    case shaderResourceMissing(name: String)
    /// Runtime compilation of a `.metal` shader library failed.
    case shaderCompilationFailed(name: String, underlying: String)
    /// Failed to build an `MTLComputePipelineState` for a shader kernel.
    case pipelineCreationFailed(function: String, underlying: String)
    /// Metal failed to allocate a buffer of the requested byte length.
    case bufferAllocationFailed(byteCount: Int)
    /// Metal failed to allocate a 2D texture with the requested dimensions.
    case textureCreationFailed(width: Int, height: Int, description: String)
    /// Frame dimensions are non-positive or violate format requirements.
    case invalidFrameDimensions(width: Int, height: Int, reason: String)
    /// A plane buffer's byte length disagrees with the declared frame format and dimensions.
    case invalidPlaneSize(plane: String, expected: Int, actual: Int)
    /// A YUV4MPEG2 (`Y4M`) stream header is malformed or uses an unsupported colorspace.
    case invalidY4MHeader(reason: String)
    /// A YUV4MPEG2 (`Y4M`) stream ended mid-frame or with a malformed `FRAME` marker.
    case unexpectedEndOfY4MStream
    /// `ArtCNN_R8F64.onnx` weights are missing required tensors or have unexpected dimensions.
    case invalidArtCNNModel(reason: String)
    /// Requested upscaling target height is invalid (must be positive and produce valid output dimensions).
    case invalidTargetHeight(Int)
    /// A Metal compute or `MPSGraph` execution failed at runtime.
    case executionFailed(stage: String, reason: String)
    /// Processing was cancelled via Swift structured concurrency (`Task.isCancelled`).
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .metalDeviceUnavailable:
            return "No Metal GPU device is available."
        case .commandQueueCreationFailed:
            return "Failed to create Metal command queue."
        case let .shaderResourceMissing(name):
            return "Bundled Metal shader resource '\(name)' is missing."
        case let .shaderCompilationFailed(name, underlying):
            return "Failed to compile Metal shader '\(name)': \(underlying)"
        case let .pipelineCreationFailed(function, underlying):
            return "Failed to create Metal compute pipeline '\(function)': \(underlying)"
        case let .bufferAllocationFailed(byteCount):
            return "Failed to allocate Metal buffer of \(byteCount) bytes."
        case let .textureCreationFailed(width, height, description):
            return "Failed to allocate \(width)x\(height) Metal texture (\(description))."
        case let .invalidFrameDimensions(width, height, reason):
            return "Invalid frame dimensions \(width)x\(height): \(reason)"
        case let .invalidPlaneSize(plane, expected, actual):
            return "Invalid \(plane) plane byte count: expected \(expected), got \(actual)."
        case let .invalidY4MHeader(reason):
            return "Invalid Y4M header: \(reason)"
        case .unexpectedEndOfY4MStream:
            return "Unexpected end of Y4M stream."
        case let .invalidArtCNNModel(reason):
            return "Invalid ArtCNN model weights: \(reason)"
        case let .invalidTargetHeight(height):
            return "Invalid target height \(height)."
        case let .executionFailed(stage, reason):
            return "GPU execution failed in \(stage): \(reason)"
        case .cancelled:
            return "GPU operation was cancelled."
        }
    }
}
