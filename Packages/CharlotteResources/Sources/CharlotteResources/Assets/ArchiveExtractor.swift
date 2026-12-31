import Foundation
import zlib

/// A regular file entry safely extracted from a `.zip` or `.tar.gz` archive.
public struct ArchiveEntry: Sendable, Equatable {
    public let path: String
    public let data: Data

    public init(path: String, data: Data) {
        self.path = path
        self.data = data
    }
}

/// Security and format errors thrown by `ArchiveExtractor`.
public enum ArchiveExtractionError: Error, Sendable, Equatable, LocalizedError {
    case corruptArchive(String)
    case unsupportedCompression(UInt16)
    case unsafePath(String)
    case forbiddenLinkEntry(String)
    case forbiddenEntryType(path: String, typeDescription: String)
    case checksumMismatch(path: String, expected: UInt32, actual: UInt32)
    case sizeLimitExceeded(path: String, limitBytes: Int)
    case decompressionFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case .corruptArchive(let detail):
            "Corrupt archive: \(detail)"
        case .unsupportedCompression(let method):
            "Unsupported ZIP compression method: \(method)."
        case .unsafePath(let path):
            "Archive contains an unsafe path: \(path)"
        case .forbiddenLinkEntry(let path):
            "Archive contains a forbidden symlink or hardlink entry: \(path)"
        case .forbiddenEntryType(let path, let typeDescription):
            "Archive contains a forbidden entry type (\(typeDescription)): \(path)"
        case .checksumMismatch(let path, let expected, let actual):
            "CRC32 mismatch for \(path) (expected \(String(format: "%08x", expected)), got \(String(format: "%08x", actual)))."
        case .sizeLimitExceeded(let path, let limitBytes):
            "Archive entry '\(path)' exceeds maximum allowed decompressed size (\(limitBytes) bytes)."
        case .decompressionFailed(let code):
            "zlib decompression failed with status code \(code)."
        }
    }
}

/// Pure-Swift + system `zlib` archive extractor for `.zip` and `.tar.gz` with strict
/// path-traversal, symlink/hardlink, and zip-bomb defenses.
public enum ArchiveExtractor: Sendable {
    public static let defaultMaxFileBytes = 64 * 1024 * 1024        // 64 MiB per file
    public static let defaultMaxTotalBytes = 256 * 1024 * 1024      // 256 MiB total

    /// Validates that an archive member path is strictly relative with zero traversal segments,
    /// zero leading slashes, zero backslashes, zero NUL bytes, and zero Windows drive prefixes.
    public static func validateArchivePath(_ path: String) -> Bool {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.contains("\0"),
              !path.contains("\\")
        else {
            return false
        }
        // Reject Windows drive prefix like "C:foo"
        let utf8 = Array(path.utf8)
        if utf8.count >= 2, utf8[1] == 0x3A {
            let first = utf8[0]
            if (first >= 0x41 && first <= 0x5A) || (first >= 0x61 && first <= 0x7A) {
                return false
            }
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        for (idx, seg) in segments.enumerated() {
            // Allow trailing slash only for directory markers handled by caller.
            if seg.isEmpty && idx == segments.count - 1 {
                continue
            }
            if seg.isEmpty || seg == "." || seg == ".." {
                return false
            }
        }
        return true
    }

    // MARK: - ZIP Extraction

    /// Extracts all regular file entries from a ZIP archive.
    ///
    /// - Parameters:
    ///   - zipData: Raw ZIP bytes.
    ///   - skipUnsafePaths: When `false` (default, used by `AssetManager`), throws on any
    ///     path-traversal or symlink entry. When `true` (used by `SubtitleSyncManager` to match
    ///     upstream archive filtering), skips traversal paths while still rejecting symlinks.
    public static func extractZipEntries(
        from zipData: Data,
        skipUnsafePaths: Bool = false,
        maxFileBytes: Int = defaultMaxFileBytes,
        maxTotalBytes: Int = defaultMaxTotalBytes
    ) throws -> [ArchiveEntry] {
        let bytes = Array(zipData)
        guard bytes.count >= 22 else {
            throw ArchiveExtractionError.corruptArchive("ZIP data is smaller than minimum EOCD size.")
        }

        // Locate End of Central Directory (signature 0x06054b50) within last 65557 bytes.
        let minOffset = max(0, bytes.count - 65_557)
        var eocdOffset: Int?
        var pos = bytes.count - 22
        while pos >= minOffset {
            if readUInt32LE(bytes, pos) == 0x0605_4B50 {
                let commentLen = Int(readUInt16LE(bytes, pos + 20))
                if pos + 22 + commentLen == bytes.count {
                    eocdOffset = pos
                    break
                }
            }
            pos -= 1
        }
        guard let eocd = eocdOffset else {
            throw ArchiveExtractionError.corruptArchive("ZIP End of Central Directory record not found.")
        }

        let entryCount = Int(readUInt16LE(bytes, eocd + 10))
        let cdSize = Int(readUInt32LE(bytes, eocd + 12))
        let cdOffset = Int(readUInt32LE(bytes, eocd + 16))
        guard cdOffset >= 0, cdSize >= 0, cdOffset <= eocd, cdSize <= eocd - cdOffset else {
            throw ArchiveExtractionError.corruptArchive("ZIP Central Directory bounds are out of range.")
        }
        guard entryCount <= cdSize / 46 else {
            throw ArchiveExtractionError.corruptArchive("ZIP entry count exceeds Central Directory capacity.")
        }

        let cdEnd = cdOffset + cdSize
        var entries: [ArchiveEntry] = []
        entries.reserveCapacity(entryCount)
        var totalDecoded = 0
        var cursor = cdOffset

        for _ in 0..<entryCount {
            guard cursor <= cdEnd - 46 else {
                throw ArchiveExtractionError.corruptArchive("Truncated ZIP Central Directory entry.")
            }
            guard readUInt32LE(bytes, cursor) == 0x0201_4B50 else {
                throw ArchiveExtractionError.corruptArchive("Invalid ZIP Central Directory signature.")
            }

            let versionMadeBy = readUInt16LE(bytes, cursor + 4)
            let method = readUInt16LE(bytes, cursor + 10)
            let expectedCRC = readUInt32LE(bytes, cursor + 16)
            let compressedSize = Int(readUInt32LE(bytes, cursor + 20))
            let uncompressedSize = Int(readUInt32LE(bytes, cursor + 24))
            let nameLen = Int(readUInt16LE(bytes, cursor + 28))
            let extraLen = Int(readUInt16LE(bytes, cursor + 30))
            let commentLen = Int(readUInt16LE(bytes, cursor + 32))
            let externalAttrs = readUInt32LE(bytes, cursor + 38)
            let localHeaderOffset = Int(readUInt32LE(bytes, cursor + 42))

            let variableLen = nameLen + extraLen + commentLen
            guard variableLen <= cdEnd - (cursor + 46) else {
                throw ArchiveExtractionError.corruptArchive("ZIP Central Directory entry extends past CD end.")
            }
            let headerEnd = cursor + 46 + variableLen

            let nameBytes = bytes[(cursor + 46)..<(cursor + 46 + nameLen)]
            guard let name = String(bytes: nameBytes, encoding: .utf8) else {
                throw ArchiveExtractionError.corruptArchive("ZIP member filename is not valid UTF-8.")
            }
            cursor = headerEnd

            // Check Unix file type bits when created by Unix (3) or macOS/Darwin (19).
            let hostOS = versionMadeBy >> 8
            if hostOS == 3 || hostOS == 19 {
                let unixMode = (externalAttrs >> 16) & 0xFFFF
                let fileType = unixMode & 0o170000
                if fileType == 0o120000 {
                    throw ArchiveExtractionError.forbiddenLinkEntry(name)
                }
                if fileType != 0 && fileType != 0o100000 && fileType != 0o040000 {
                    throw ArchiveExtractionError.forbiddenEntryType(
                        path: name,
                        typeDescription: String(format: "0o%o", fileType)
                    )
                }
            }

            if !validateArchivePath(name) {
                if skipUnsafePaths {
                    continue
                }
                throw ArchiveExtractionError.unsafePath(name)
            }

            // Skip directory markers.
            if name.hasSuffix("/") {
                continue
            }

            guard uncompressedSize <= maxFileBytes else {
                throw ArchiveExtractionError.sizeLimitExceeded(path: name, limitBytes: maxFileBytes)
            }
            guard uncompressedSize <= maxTotalBytes - totalDecoded else {
                throw ArchiveExtractionError.sizeLimitExceeded(path: name, limitBytes: maxTotalBytes)
            }
            if method == 0 && compressedSize != uncompressedSize {
                throw ArchiveExtractionError.corruptArchive(
                    "Stored ZIP entry size mismatch for \(name): compressed \(compressedSize) != uncompressed \(uncompressedSize)."
                )
            }

            // Parse Local File Header (0x04034b50).
            guard localHeaderOffset >= 0, localHeaderOffset <= bytes.count - 30,
                  readUInt32LE(bytes, localHeaderOffset) == 0x0403_4B50
            else {
                throw ArchiveExtractionError.corruptArchive("Invalid ZIP Local File Header for \(name).")
            }
            let localNameLen = Int(readUInt16LE(bytes, localHeaderOffset + 26))
            let localExtraLen = Int(readUInt16LE(bytes, localHeaderOffset + 28))
            let localVariableLen = localNameLen + localExtraLen
            guard localVariableLen <= bytes.count - (localHeaderOffset + 30) else {
                throw ArchiveExtractionError.corruptArchive("ZIP Local File Header extends past EOF for \(name).")
            }
            let payloadStart = localHeaderOffset + 30 + localVariableLen
            guard compressedSize >= 0, compressedSize <= bytes.count - payloadStart else {
                throw ArchiveExtractionError.corruptArchive("ZIP payload out of bounds for \(name).")
            }
            let payloadEnd = payloadStart + compressedSize

            let payload = Data(bytes[payloadStart..<payloadEnd])
            let decoded: Data
            switch method {
            case 0:
                decoded = payload
            case 8:
                decoded = try inflate(
                    payload,
                    windowBits: -MAX_WBITS,
                    maxOutputBytes: min(maxFileBytes, maxTotalBytes - totalDecoded)
                )
            default:
                throw ArchiveExtractionError.unsupportedCompression(method)
            }

            guard decoded.count == uncompressedSize else {
                throw ArchiveExtractionError.corruptArchive(
                    "Uncompressed size mismatch for \(name): expected \(uncompressedSize), got \(decoded.count)."
                )
            }

            let actualCRC = computeCRC32(decoded)
            guard actualCRC == expectedCRC else {
                throw ArchiveExtractionError.checksumMismatch(
                    path: name,
                    expected: expectedCRC,
                    actual: actualCRC
                )
            }

            totalDecoded += decoded.count
            entries.append(ArchiveEntry(path: name, data: decoded))
        }

        return entries
    }

    // MARK: - TAR.GZ Extraction

    /// Extracts all regular file entries from a `.tar.gz` archive (POSIX ustar, PAX `x`/`g`, GNU `L`).
    ///
    /// Strictly rejects symlinks (`'2'`), hardlinks (`'1'`), special device/FIFO entries, and any
    /// path-traversal / absolute / backslash / NUL path.
    public static func extractTarGzEntries(
        from tarGzData: Data,
        pathFilter: (@Sendable (String) -> Bool)? = nil,
        maxFileBytes: Int = defaultMaxFileBytes,
        maxTotalBytes: Int = defaultMaxTotalBytes
    ) throws -> [ArchiveEntry] {
        // Bound the raw tar buffer slightly above maxTotalBytes to accommodate 512-byte headers/padding.
        let maxTarBytes = maxTotalBytes + (16 * 1024 * 1024)
        let tarData = try inflate(tarGzData, windowBits: 16 + MAX_WBITS, maxOutputBytes: maxTarBytes)
        return try extractTarEntries(
            from: tarData,
            pathFilter: pathFilter,
            maxFileBytes: maxFileBytes,
            maxTotalBytes: maxTotalBytes
        )
    }

    /// Extracts regular file entries from uncompressed POSIX tar bytes.
    public static func extractTarEntries(
        from tarData: Data,
        pathFilter: (@Sendable (String) -> Bool)? = nil,
        maxFileBytes: Int = defaultMaxFileBytes,
        maxTotalBytes: Int = defaultMaxTotalBytes
    ) throws -> [ArchiveEntry] {
        let bytes = Array(tarData)
        var offset = 0
        var entries: [ArchiveEntry] = []
        var totalDecoded = 0

        var pendingPAXPath: String?
        var pendingPAXSize: Int?
        var pendingGNULongName: String?

        while offset + 512 <= bytes.count {
            let header = bytes[offset..<(offset + 512)]
            if header.allSatisfy({ $0 == 0 }) {
                break
            }

            try verifyTarHeaderChecksum(bytes, offset: offset)

            let rawName = readTarCString(bytes, offset: offset, maxLength: 100)
            let rawPrefix = readTarCString(bytes, offset: offset + 345, maxLength: 155)
            let typeFlag = bytes[offset + 156]
            let parsedSize = try parseTarSize(bytes, offset: offset + 124, length: 12)

            let dataStart = offset + 512
            let availableBytes = bytes.count - dataStart
            let isExtendedHeader = (typeFlag == UInt8(ascii: "x")
                || typeFlag == UInt8(ascii: "g")
                || typeFlag == UInt8(ascii: "L"))

            let effectiveSize: Int
            if isExtendedHeader {
                effectiveSize = parsedSize
            } else {
                effectiveSize = pendingPAXSize ?? parsedSize
            }

            // Overflow-safe bounds check and 512-byte alignment advance.
            guard effectiveSize >= 0, effectiveSize <= availableBytes else {
                throw ArchiveExtractionError.corruptArchive("Truncated or invalid tar member size for '\(rawName)'.")
            }
            let remainder = effectiveSize % 512
            let padding = remainder == 0 ? 0 : (512 - remainder)
            if padding <= availableBytes - effectiveSize {
                offset = dataStart + effectiveSize + padding
            } else {
                offset = bytes.count
            }

            // Handle PAX extended headers (`x` per-file, `g` global) and GNU LongName (`L`).
            if typeFlag == UInt8(ascii: "x") {
                let paxData = Data(bytes[dataStart..<(dataStart + effectiveSize)])
                let records = parsePAXRecords(paxData)
                if let p = records["path"] {
                    pendingPAXPath = p
                }
                if let s = records["size"] {
                    guard let v = Int(s), v >= 0 else {
                        throw ArchiveExtractionError.corruptArchive("Invalid PAX size record '\(s)'.")
                    }
                    pendingPAXSize = v
                }
                continue
            }
            if typeFlag == UInt8(ascii: "g") {
                // GitHub archive tarballs include a global PAX header with `comment=<commit_sha>`.
                continue
            }
            if typeFlag == UInt8(ascii: "L") {
                let longBytes = bytes[dataStart..<(dataStart + effectiveSize)]
                let trimmed = longBytes.prefix(while: { $0 != 0 })
                pendingGNULongName = String(decoding: trimmed, as: UTF8.self)
                continue
            }

            let effectivePath: String
            if let paxPath = pendingPAXPath {
                effectivePath = paxPath
            } else if let gnuName = pendingGNULongName {
                effectivePath = gnuName
            } else if !rawPrefix.isEmpty {
                effectivePath = "\(rawPrefix)/\(rawName)"
            } else {
                effectivePath = rawName
            }
            pendingPAXPath = nil
            pendingPAXSize = nil
            pendingGNULongName = nil

            // Strictly reject symlinks and hardlinks anywhere in the archive!
            if typeFlag == UInt8(ascii: "1") || typeFlag == UInt8(ascii: "2") {
                throw ArchiveExtractionError.forbiddenLinkEntry(effectivePath)
            }

            // Standard tarballs created with `tar -czf out.tar.gz .` emit a root directory entry "." or "./".
            if typeFlag == UInt8(ascii: "5") && (effectivePath == "." || effectivePath == "./") {
                continue
            }

            // Validate path BEFORE filtering so malicious entries can never hide behind filters.
            let normalizedForCheck = effectivePath.hasPrefix("./")
                ? String(effectivePath.dropFirst(2))
                : effectivePath
            if normalizedForCheck.isEmpty {
                continue
            }
            guard validateArchivePath(normalizedForCheck) else {
                throw ArchiveExtractionError.unsafePath(effectivePath)
            }

            // Directory entries are allowed and skipped.
            if typeFlag == UInt8(ascii: "5") || normalizedForCheck.hasSuffix("/") {
                continue
            }

            // Regular file entries ONLY ('0' or '\0').
            guard typeFlag == UInt8(ascii: "0") || typeFlag == 0 else {
                throw ArchiveExtractionError.forbiddenEntryType(
                    path: normalizedForCheck,
                    typeDescription: "tar typeflag 0x\(String(format: "%02x", typeFlag))"
                )
            }

            if let pathFilter, !pathFilter(normalizedForCheck) {
                continue
            }

            guard effectiveSize <= maxFileBytes else {
                throw ArchiveExtractionError.sizeLimitExceeded(path: normalizedForCheck, limitBytes: maxFileBytes)
            }
            guard effectiveSize <= maxTotalBytes - totalDecoded else {
                throw ArchiveExtractionError.sizeLimitExceeded(path: normalizedForCheck, limitBytes: maxTotalBytes)
            }

            let fileData = Data(bytes[dataStart..<(dataStart + effectiveSize)])
            totalDecoded += fileData.count
            entries.append(ArchiveEntry(path: normalizedForCheck, data: fileData))
        }

        return entries
    }

    // MARK: - zlib Compression & CRC32 Helpers (also handy for tests)

    /// Compresses `data` as gzip using system `zlib` (`16 + MAX_WBITS`).
    public static func compressGzip(_ data: Data) throws -> Data {
        var stream = z_stream()
        let initStatus = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            16 + MAX_WBITS,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else {
            throw ArchiveExtractionError.decompressionFailed(initStatus)
        }
        defer { deflateEnd(&stream) }

        var output = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)

        try data.withUnsafeBytes { rawInput in
            stream.next_in = UnsafeMutablePointer<Bytef>(
                mutating: rawInput.bindMemory(to: Bytef.self).baseAddress
            )
            stream.avail_in = uInt(data.count)

            while true {
                let status: Int32 = chunk.withUnsafeMutableBytes { rawOut in
                    stream.next_out = rawOut.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(rawOut.count)
                    return deflate(&stream, Z_FINISH)
                }
                let produced = chunk.count - Int(stream.avail_out)
                if produced > 0 {
                    output.append(contentsOf: chunk[0..<produced])
                }
                if status == Z_STREAM_END {
                    break
                }
                guard status == Z_OK || status == Z_BUF_ERROR else {
                    throw ArchiveExtractionError.decompressionFailed(status)
                }
            }
        }
        return output
    }

    /// Computes standard IEEE CRC32 using system `zlib`.
    public static func computeCRC32(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: Bytef.self).baseAddress else {
                return UInt32(zlib.crc32(0, nil, 0))
            }
            return UInt32(zlib.crc32(0, ptr, uInt(data.count)))
        }
    }

    private static func inflate(_ data: Data, windowBits: Int32, maxOutputBytes: Int) throws -> Data {
        var stream = z_stream()
        let initStatus = inflateInit2_(
            &stream,
            windowBits,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else {
            throw ArchiveExtractionError.decompressionFailed(initStatus)
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)

        try data.withUnsafeBytes { rawInput in
            stream.next_in = UnsafeMutablePointer<Bytef>(
                mutating: rawInput.bindMemory(to: Bytef.self).baseAddress
            )
            stream.avail_in = uInt(data.count)

            while true {
                let status: Int32 = chunk.withUnsafeMutableBytes { rawOut in
                    stream.next_out = rawOut.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(rawOut.count)
                    return zlib.inflate(&stream, Z_NO_FLUSH)
                }
                let produced = chunk.count - Int(stream.avail_out)
                if produced > 0 {
                    if output.count + produced > maxOutputBytes {
                        throw ArchiveExtractionError.sizeLimitExceeded(
                            path: "<compressed-stream>",
                            limitBytes: maxOutputBytes
                        )
                    }
                    output.append(contentsOf: chunk[0..<produced])
                }
                if status == Z_STREAM_END {
                    break
                }
                guard status == Z_OK else {
                    throw ArchiveExtractionError.decompressionFailed(status)
                }
            }
        }
        return output
    }

    // MARK: - Binary Readers & Tar Helpers

    private static func readUInt16LE(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func readTarCString(_ bytes: [UInt8], offset: Int, maxLength: Int) -> String {
        let slice = bytes[offset..<(offset + maxLength)]
        let trimmed = slice.prefix(while: { $0 != 0 })
        return String(decoding: trimmed, as: UTF8.self)
    }

    private static func parseTarSize(_ bytes: [UInt8], offset: Int, length: Int) throws -> Int {
        // GNU base-256 extension when high bit is set.
        if (bytes[offset] & 0x80) != 0 {
            var value: UInt64 = UInt64(bytes[offset] & 0x7F)
            for i in 1..<length {
                value = (value << 8) | UInt64(bytes[offset + i])
            }
            guard value <= UInt64(Int.max) else {
                throw ArchiveExtractionError.corruptArchive("Tar base-256 size overflow.")
            }
            return Int(value)
        }

        let str = readTarCString(bytes, offset: offset, maxLength: length)
            .trimmingCharacters(in: .whitespaces)
        if str.isEmpty {
            return 0
        }
        guard let value = Int(str, radix: 8), value >= 0 else {
            throw ArchiveExtractionError.corruptArchive("Invalid tar octal size '\(str)'.")
        }
        return value
    }

    private static func verifyTarHeaderChecksum(_ bytes: [UInt8], offset: Int) throws {
        let storedStr = readTarCString(bytes, offset: offset + 148, maxLength: 8)
            .trimmingCharacters(in: .whitespaces)
        guard let stored = Int(storedStr, radix: 8) else {
            throw ArchiveExtractionError.corruptArchive("Invalid tar header checksum field.")
        }
        var unsignedSum = 0
        var signedSum = 0
        for i in 0..<512 {
            let b: UInt8 = (i >= 148 && i < 156) ? 0x20 : bytes[offset + i]
            unsignedSum += Int(b)
            signedSum += Int(Int8(bitPattern: b))
        }
        guard stored == unsignedSum || stored == signedSum else {
            throw ArchiveExtractionError.corruptArchive("Tar header checksum mismatch.")
        }
    }

    private static func parsePAXRecords(_ data: Data) -> [String: String] {
        var result: [String: String] = [:]
        let bytes = Array(data)
        var cursor = 0
        while cursor < bytes.count {
            var spaceIdx = cursor
            while spaceIdx < bytes.count && bytes[spaceIdx] != 0x20 {
                spaceIdx += 1
            }
            guard spaceIdx < bytes.count,
                  let lenStr = String(bytes: bytes[cursor..<spaceIdx], encoding: .utf8),
                  let recordLen = Int(lenStr),
                  recordLen > 0,
                  cursor + recordLen <= bytes.count
            else {
                break
            }
            let bodyStart = spaceIdx + 1
            let bodyEnd = cursor + recordLen - 1 // strip trailing '\n'
            if bodyStart < bodyEnd,
               let line = String(bytes: bytes[bodyStart..<bodyEnd], encoding: .utf8),
               let eq = line.firstIndex(of: "=")
            {
                let key = String(line[..<eq])
                let val = String(line[line.index(after: eq)...])
                result[key] = val
            }
            cursor += recordLen
        }
        return result
    }
}
