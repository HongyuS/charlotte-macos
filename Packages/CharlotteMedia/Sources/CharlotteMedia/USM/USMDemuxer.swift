// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation

/// Output summary produced by ``USMDemuxer/demux(to:onFileCreated:onUnknownSignature:onProgress:)``.
public struct USMDemuxResult: Sendable, Equatable {
    /// Expected path of the demuxed `.ivf` video stream (`<outputDirectory>/<stem>.ivf`).
    public let videoURL: URL
    /// Demuxed per-channel `.hca` audio stream URLs in stream discovery order.
    public let audioURLs: [URL]
    /// Every output file created on disk during demuxing, in creation order.
    public let createdFiles: [URL]
    /// Distinct unknown chunk signatures encountered (each reported once).
    public let unknownSignatures: [Data]

    public init(
        videoURL: URL,
        audioURLs: [URL],
        createdFiles: [URL],
        unknownSignatures: [Data]
    ) {
        self.videoURL = videoURL
        self.audioURLs = audioURLs
        self.createdFiles = createdFiles
        self.unknownSignatures = unknownSignatures
    }
}

/// Memory-mapped CRIWARE `.usm` demuxer supporting pre-7.1 XOR and v7.1+ AES-128-CTR decryption.
public struct USMDemuxer: Sendable {
    public let fileURL: URL
    public let key: DecryptionKey
    public let nonce: UInt64?
    private let legacyCipher: USMVideoCipher

    public init(fileURL: URL, key: DecryptionKey, nonce: UInt64?) {
        self.fileURL = fileURL
        self.key = key
        self.nonce = nonce
        self.legacyCipher = USMVideoCipher(combinedKey: key.combined)
    }

    /// Demuxes the `.usm` container into `<stem>.ivf` and `<stem>_<channel>.hca` files inside `outputDirectory`.
    ///
    /// - Parameters:
    ///   - outputDirectory: Existing destination directory for extracted streams.
    ///   - onFileCreated: Invoked immediately when each output file is created so callers can track intermediates even if demuxing fails or is cancelled.
    ///   - onUnknownSignature: Invoked once per distinct unknown 4-byte chunk signature.
    ///   - onProgress: Invoked with `(bytesProcessed, totalBytes)` as chunks are processed.
    /// - Returns: A ``USMDemuxResult`` summarizing extracted stream paths.
    public func demux(
        to outputDirectory: URL,
        onFileCreated: ((URL) -> Void)? = nil,
        onUnknownSignature: ((Data) -> Void)? = nil,
        onProgress: ((_ bytesProcessed: Int64, _ totalBytes: Int64) -> Void)? = nil
    ) throws -> USMDemuxResult {
        try Task.checkCancellation()

        if nonce != nil {
            guard let aesKey = key.aesKey else {
                throw USMError.missingAESKey
            }
            guard aesKey.count == 16 else {
                throw USMError.invalidAESKeyLength(aesKey.count)
            }
        }

        let reader = try USMChunkReader(contentsOf: fileURL)
        let totalBytes = Int64(reader.data.count)
        let baseName = fileURL.deletingPathExtension().lastPathComponent

        var writers: [String: BufferedFileWriter] = [:]
        var streamOrder: [String] = []
        var createdFiles: [URL] = []
        var seenSignatures = USMFormat.knownSignatures
        var unknownSignatures: [Data] = []
        var scratchVideoBuffer: [UInt8] = []
        var chunkCount = 0
        var bytesProcessed: Int64 = 0

        defer {
            for writer in writers.values {
                writer.closeIgnoringErrors()
            }
        }

        func writer(for fileName: String) throws -> BufferedFileWriter {
            if let existing = writers[fileName] {
                return existing
            }
            let url = outputDirectory.appendingPathComponent(fileName, isDirectory: false)
            let created = try BufferedFileWriter(url: url)
            writers[fileName] = created
            streamOrder.append(fileName)
            createdFiles.append(url)
            onFileCreated?(url)
            return created
        }

        try reader.forEachChunk { slice, payload in
            chunkCount += 1
            let header = slice.header

            if header.signature == USMFormat.signatureSFV && header.isData {
                scratchVideoBuffer.removeAll(keepingCapacity: true)
                scratchVideoBuffer.reserveCapacity(payload.count)
                if let base = payload.baseAddress, payload.count > 0 {
                    scratchVideoBuffer.append(
                        contentsOf: UnsafeBufferPointer(
                            start: base.assumingMemoryBound(to: UInt8.self),
                            count: payload.count
                        )
                    )
                }

                if let activeNonce = nonce, let aesKey = key.aesKey {
                    try USMVideoCipher.decryptStream(
                        &scratchVideoBuffer,
                        aesKey: aesKey,
                        nonce: activeNonce,
                        frameTime: header.frameTime
                    )
                } else {
                    legacyCipher.decryptLegacyVideo(&scratchVideoBuffer)
                }

                let videoWriter = try writer(for: "\(baseName).ivf")
                try scratchVideoBuffer.withUnsafeBytes { bytes in
                    try videoWriter.write(bytes)
                }
            } else if header.signature == USMFormat.signatureSFA && header.isData {
                let audioWriter = try writer(for: "\(baseName)_\(header.channelNumber).hca")
                try audioWriter.write(payload)
            } else if !seenSignatures.contains(header.signature) {
                seenSignatures.insert(header.signature)
                unknownSignatures.append(header.signature)
                onUnknownSignature?(header.signature)
            }

            bytesProcessed += Int64(header.totalSize)
            if chunkCount % 100 == 0 {
                try Task.checkCancellation()
                onProgress?(min(bytesProcessed, totalBytes), totalBytes)
            }
            return true
        }

        try Task.checkCancellation()
        for fileName in streamOrder {
            if let activeWriter = writers[fileName] {
                try activeWriter.flushAndClose()
            }
        }
        onProgress?(totalBytes, totalBytes)

        let audioURLs = streamOrder
            .filter { $0.hasSuffix(".hca") }
            .map { outputDirectory.appendingPathComponent($0, isDirectory: false) }

        return USMDemuxResult(
            videoURL: outputDirectory.appendingPathComponent("\(baseName).ivf", isDirectory: false),
            audioURLs: audioURLs,
            createdFiles: createdFiles,
            unknownSignatures: unknownSignatures
        )
    }
}

/// Lightweight buffered POSIX file writer used for high-throughput demuxing and zero-copy IVF splicing.
internal final class BufferedFileWriter {
    private static let bufferCapacity = 256 * 1024
    private var fd: Int32
    private var buffer: [UInt8]

    init(url: URL) throws {
        let opened = url.withUnsafeFileSystemRepresentation { pathPtr -> Int32 in
            guard let pathPtr else {
                errno = EINVAL
                return -1
            }
            return Darwin.open(pathPtr, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        }
        guard opened >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        self.fd = opened
        self.buffer = []
        self.buffer.reserveCapacity(Self.bufferCapacity)
    }

    deinit {
        closeIgnoringErrors()
    }

    func write(_ bytes: UnsafeRawBufferPointer) throws {
        guard let base = bytes.baseAddress, bytes.count > 0 else {
            return
        }
        // Bypass the staging buffer for large writes to avoid an extra copy.
        if bytes.count >= Self.bufferCapacity {
            try flush()
            try writeAll(base, count: bytes.count)
            return
        }
        if buffer.count + bytes.count > Self.bufferCapacity {
            try flush()
        }
        buffer.append(
            contentsOf: UnsafeBufferPointer(
                start: base.assumingMemoryBound(to: UInt8.self),
                count: bytes.count
            )
        )
    }

    func flush() throws {
        guard fd >= 0, !buffer.isEmpty else { return }
        try buffer.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                try writeAll(base, count: raw.count)
            }
        }
        buffer.removeAll(keepingCapacity: true)
    }

    func flushAndClose() throws {
        guard fd >= 0 else { return }
        var flushError: Error?
        do {
            try flush()
        } catch {
            flushError = error
        }
        let closeResult = Darwin.close(fd)
        fd = -1
        if let flushError {
            throw flushError
        }
        if closeResult != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    func closeIgnoringErrors() {
        guard fd >= 0 else { return }
        _ = Darwin.close(fd)
        fd = -1
    }

    private func writeAll(_ pointer: UnsafeRawPointer, count: Int) throws {
        var offset = 0
        while offset < count {
            let written = Darwin.write(fd, pointer.advanced(by: offset), count - offset)
            if written < 0 {
                if errno == EINTR {
                    continue
                }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            if written == 0 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            offset += written
        }
    }
}
