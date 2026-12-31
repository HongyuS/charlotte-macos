// SPDX-License-Identifier: GPL-3.0-only

import CharlotteMedia
import Foundation

/// Parallel HCA audio decryptor and FFmpeg FLAC/Opus transcoder with optional name-card SFX mixing,
/// matching upstream `stages/hca.py` and `pipeline.py:process_audio()`.
public struct AudioTranscoder: Sendable {
    public let ffmpegRunner: FFmpegRunner

    public init(ffmpegRunner: FFmpegRunner) {
        self.ffmpegRunner = ffmpegRunner
    }

    /// Builds the FFmpeg `-filter_complex` graph that overlays a name card's sound effect onto a 48 kHz dub.
    ///
    /// Matches upstream `stages/hca.py:sound_mix()`:
    /// `[1:a]aresample=48000,adelay=<ms>:all=1[sound];[0:a][sound]amix=duration=first:normalize=0:weights=1 <gain>`
    public static func soundMixFilter(for sound: CardSoundDescriptor) -> String {
        let delayMs = Int((sound.startSeconds * 1000.0).rounded(.toNearestOrEven))
        let gainText = RunOptions.formatCRF(sound.gain)
        return "[1:a]aresample=48000,adelay=\(delayMs):all=1[sound];[0:a][sound]amix=duration=first:normalize=0:weights=1 \(gainText)"
    }

    /// Builds the FFmpeg argument vector for converting a piped HCA stream into `outputURL`.
    public static func buildConversionArguments(
        outputURL: URL,
        codec: AudioCodec,
        sound: CardSoundDescriptor?
    ) -> [String] {
        var args = ["-f", "hca", "-i", "pipe:0"]
        if let sound {
            args += ["-i", sound.fileURL.path, "-filter_complex", soundMixFilter(for: sound)]
        }
        args += codec.ffmpegEncoderArgs
        args.append(outputURL.path)
        return args
    }

    /// Decrypts and transcodes all demuxed `.hca` channels in parallel.
    public func convertAll(
        hcaURLs: [URL],
        audioURLs: [URL],
        key: DecryptionKey,
        keepDecryptedHCA: Bool,
        codec: AudioCodec,
        sound: CardSoundDescriptor?,
        ffmpegURL: URL? = nil
    ) async throws {
        guard hcaURLs.count == audioURLs.count else {
            throw EngineError.audioEncodingFailed(
                "HCA input count (\(hcaURLs.count)) does not match audio output count (\(audioURLs.count))."
            )
        }
        guard !hcaURLs.isEmpty else { return }

        let resolvedFFmpeg = try ffmpegURL ?? ffmpegRunner.resolveFFmpegURL()
        let runner = ffmpegRunner

        try await withThrowingTaskGroup(of: Void.self) { group in
            for (hcaURL, audioURL) in zip(hcaURLs, audioURLs) {
                group.addTask {
                    try Task.checkCancellation()
                    var hca = try HCAFile(contentsOf: hcaURL)
                    hca.decrypt(key: key)
                    if keepDecryptedHCA {
                        try hca.save(to: hcaURL)
                    }
                    let payload = hca.serializedData()
                    try Task.checkCancellation()
                    let args = Self.buildConversionArguments(
                        outputURL: audioURL,
                        codec: codec,
                        sound: sound
                    )
                    try await runner.runFFmpeg(
                        arguments: args,
                        errorContext: "Audio encoding failed",
                        stdinData: payload,
                        ffmpegURL: resolvedFFmpeg
                    )
                }
            }
            try await group.waitForAll()
        }
    }
}
