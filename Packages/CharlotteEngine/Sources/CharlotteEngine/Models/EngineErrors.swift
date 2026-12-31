// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Structured errors surfaced by ``CharlotteEngine`` stages and orchestration.
public enum EngineError: Error, Sendable, Equatable, LocalizedError {
    case ffmpegNotFound
    case ffmpegFailed(context: String, exitCode: Int32, stderr: String)
    case processSpawnFailed(executable: String, errnoCode: Int32)
    case outputFolderCreationFailed(path: String, underlyingMessage: String)
    case outputSaveFailed(fileName: String, underlyingMessage: String, preservedPartialPath: String)
    case audioEncodingFailed(String)
    case muxingFailed(String)
    case fontSubsettingFailed(String)
    case gpuProcessorUnavailable(reason: String)
    case encoderUnavailable(encoder: String, reason: String)
    case videoToolboxFailed(String)
    case cardError(String)
    case invalidInput(String)
    case skippedOnRequest

    public var errorDescription: String? {
        switch self {
        case .ffmpegNotFound:
            "FFmpeg not found. Ensure the bundled ffmpeg binary is present or install ffmpeg in PATH and try again."
        case .ffmpegFailed(let context, let exitCode, let stderr):
            if stderr.isEmpty {
                "\(context): FFmpeg exited with code \(exitCode)"
            } else {
                "\(context): FFmpeg exited with code \(exitCode): \(stderr)"
            }
        case .processSpawnFailed(let executable, let errnoCode):
            "Failed to launch \(executable): \(String(cString: strerror(errnoCode))) (errno \(errnoCode))"
        case .outputFolderCreationFailed(_, let underlyingMessage):
            "Failed to create the output folder: \(underlyingMessage)"
        case .outputSaveFailed(let fileName, let underlyingMessage, let preservedPartialPath):
            "Failed to save \(fileName), which may be open in another program: \(underlyingMessage). The finished video is in \(preservedPartialPath). Rename it to .mkv to use it."
        case .audioEncodingFailed(let detail):
            "Audio encoding failed: \(detail)"
        case .muxingFailed(let detail):
            "Muxing failed: \(detail)"
        case .fontSubsettingFailed(let detail):
            "Font subsetting failed: \(detail)"
        case .gpuProcessorUnavailable(let reason):
            "Video processing pipeline unavailable: \(reason)"
        case .encoderUnavailable(let encoder, let reason):
            "Encoder '\(encoder)' is unavailable: \(reason)"
        case .videoToolboxFailed(let detail):
            "VideoToolbox hardware encoding failed: \(detail)"
        case .cardError(let detail):
            "Animated name card failed: \(detail)"
        case .invalidInput(let detail):
            detail
        case .skippedOnRequest:
            "Skipped on request."
        }
    }
}
