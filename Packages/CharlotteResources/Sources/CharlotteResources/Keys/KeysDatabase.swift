import Foundation

/// Decryption key material for a Genshin Impact `.usm` cutscene.
///
/// - Pre-7.1 cutscenes use `combined` (56-bit `wrapKey(filenameKey + videoKey)`) and `aesKey == nil`.
/// - Version 7.1+ cutscenes use `combined = audioKey` directly (no filename term) and a 16-byte `aesKey`.
public struct CutsceneKeyRecord: Sendable, Equatable, Hashable {
    public let combined: UInt64
    public let aesKey: Data?

    public var isStreamCipher: Bool {
        aesKey != nil
    }

    public init(combined: UInt64, aesKey: Data? = nil) {
        self.combined = combined
        self.aesKey = aesKey
    }
}

/// Errors thrown when parsing or validating explicit manual keys.
public enum KeysError: Error, Sendable, Equatable, LocalizedError {
    case invalidManualVideoKey(stem: String, raw: String)
    case invalidManualStreamKey(stem: String, raw: String)

    public var errorDescription: String? {
        switch self {
        case .invalidManualVideoKey(let stem, _):
            "\(stem) uses the legacy cipher, so --key must be a decimal ASCII videoKey."
        case .invalidManualStreamKey(let stem, _):
            "\(stem) uses the 7.1+ stream cipher, so --key must be audioKey:aesKey (decimal ASCII + 32 ASCII hex chars)."
        }
    }
}

/// Immutable parsed representation of `keys.json` supporting both flat version entries and
/// nested `videoGroups` (pre-7.1 `videoKey` and v7.1+ `audioKey` + `aesKey`).
public struct KeysCatalog: Sendable, Equatable {
    public struct VideoGroup: Sendable, Equatable, Codable {
        public let videoKey: UInt64?
        public let audioKey: UInt64?
        public let aesKey: String?
        public let parentQuestId: String?
        public let videos: [String]

        enum CodingKeys: String, CodingKey {
            case videoKey
            case audioKey
            case aesKey
            case parentQuestId
            case videos
        }

        public init(
            videoKey: UInt64? = nil,
            audioKey: UInt64? = nil,
            aesKey: String? = nil,
            parentQuestId: String? = nil,
            videos: [String] = []
        ) {
            self.videoKey = videoKey
            self.audioKey = audioKey
            self.aesKey = aesKey
            self.parentQuestId = parentQuestId
            self.videos = videos
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.videoKey = Self.decodeNonNegativeUInt64(from: container, forKey: .videoKey)
            self.audioKey = Self.decodeNonNegativeUInt64(from: container, forKey: .audioKey)
            self.aesKey = try? container.decodeIfPresent(String.self, forKey: .aesKey)
            self.parentQuestId = try? container.decodeIfPresent(String.self, forKey: .parentQuestId)
            self.videos = (try? container.decodeIfPresent([String].self, forKey: .videos)) ?? []
        }

        private static func decodeNonNegativeUInt64(
            from container: KeyedDecodingContainer<CodingKeys>,
            forKey key: CodingKeys
        ) -> UInt64? {
            if let value = try? container.decodeIfPresent(UInt64.self, forKey: key) {
                return value
            }
            return nil
        }
    }

    public struct VersionEntry: Sendable, Equatable, Codable {
        public let version: String?
        public let videoKey: UInt64?
        public let audioKey: UInt64?
        public let aesKey: String?
        public let videos: [String]
        public let videoGroups: [VideoGroup]

        enum CodingKeys: String, CodingKey {
            case version
            case videoKey
            case audioKey
            case aesKey
            case videos
            case videoGroups
        }

        public init(
            version: String? = nil,
            videoKey: UInt64? = nil,
            audioKey: UInt64? = nil,
            aesKey: String? = nil,
            videos: [String] = [],
            videoGroups: [VideoGroup] = []
        ) {
            self.version = version
            self.videoKey = videoKey
            self.audioKey = audioKey
            self.aesKey = aesKey
            self.videos = videos
            self.videoGroups = videoGroups
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.version = try? container.decodeIfPresent(String.self, forKey: .version)
            self.videoKey = try? container.decodeIfPresent(UInt64.self, forKey: .videoKey)
            self.audioKey = try? container.decodeIfPresent(UInt64.self, forKey: .audioKey)
            self.aesKey = try? container.decodeIfPresent(String.self, forKey: .aesKey)
            self.videos = (try? container.decodeIfPresent([String].self, forKey: .videos)) ?? []
            self.videoGroups = (try? container.decodeIfPresent([VideoGroup].self, forKey: .videoGroups)) ?? []
        }

        /// Mirrors upstream `groups(data)`: yields the version entry itself followed by each nested group.
        public var flattenedGroups: [VideoGroup] {
            var all: [VideoGroup] = [
                VideoGroup(
                    videoKey: videoKey,
                    audioKey: audioKey,
                    aesKey: aesKey,
                    parentQuestId: nil,
                    videos: videos
                ),
            ]
            all.append(contentsOf: videoGroups)
            return all
        }
    }

    private struct RawRoot: Decodable {
        let list: [VersionEntry]?
    }

    /// 56-bit CRI USM key mask (`(1 << 56) - 1`).
    public static let keyMask: UInt64 = (1 << 56) - 1

    /// Upstream opening-cutscene filenames remapped to `"MDAQ001_OP"` before hashing.
    public static let remappedOPFilenames: Set<String> = [
        "MDAQ001_OPNew_Part1",
        "MDAQ001_OPNew_Part2_PlayerBoy",
        "MDAQ001_OPNew_Part2_PlayerGirl",
    ]

    public let entries: [VersionEntry]

    public static let empty = KeysCatalog(entries: [])

    public init(entries: [VersionEntry]) {
        self.entries = entries
    }

    /// Decodes a `keys.json` payload strictly per RFC 8259 (rejecting trailing commas and non-object roots).
    public init(jsonData: Data) throws {
        guard Self.hasNoRFC8259TrailingComma(in: jsonData) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: [], debugDescription: "keys.json contains a trailing comma (invalid RFC 8259 JSON)")
            )
        }
        let jsonObj = try JSONSerialization.jsonObject(with: jsonData, options: [])
        guard jsonObj is [String: Any] else {
            throw DecodingError.typeMismatch(
                [String: Any].self,
                DecodingError.Context(codingPath: [], debugDescription: "keys.json root must be a JSON object")
            )
        }
        let decoded = try JSONDecoder().decode(RawRoot.self, from: jsonData)
        self.entries = decoded.list ?? []
    }

    /// Scans UTF-8 JSON bytes outside string literals and rejects RFC 8259 trailing commas (`,]` or `,}`),
    /// matching upstream `orjson.loads` strictness on hand-edited `keys.json` files.
    private static func hasNoRFC8259TrailingComma(in data: Data) -> Bool {
        var inString = false
        var escaped = false
        var sawComma = false

        for byte in data {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C { // '\'
                    escaped = true
                } else if byte == 0x22 { // '"'
                    inString = false
                }
                continue
            }

            switch byte {
            case 0x20, 0x09, 0x0A, 0x0D:
                continue
            case 0x22: // '"'
                inString = true
                sawComma = false
            case 0x2C: // ','
                if sawComma {
                    return false
                }
                sawComma = true
            case 0x5D, 0x7D: // ']', '}'
                if sawComma {
                    return false
                }
            default:
                sawComma = false
            }
        }
        return true
    }

    // MARK: - Key Math (Bit-Exact Parity with upstream `resources/keys.py`)

    public static func wrapKey(_ value: UInt64) -> UInt64 {
        let masked = value & keyMask
        return masked != 0 ? masked : (1 << 56)
    }

    /// Computes the 56-bit filename key term matching upstream `calculate_key_from_filename`.
    public static func calculateKeyFromFilename(_ filename: String) -> UInt64 {
        let effective = remappedOPFilenames.contains(filename) ? "MDAQ001_OP" : filename
        var sum: UInt64 = 0
        for scalar in effective.unicodeScalars {
            // Modulo 2^56 is preserved exactly under UInt64 wrapping arithmetic because 2^56 | 2^64.
            sum = sum &* 3 &+ UInt64(scalar.value)
        }
        return wrapKey(sum)
    }

    /// Recovers `videoKey` from a combined 56-bit key and cutscene stem.
    public static func videoKey(fromCombined combined: UInt64, stem: String) -> UInt64 {
        (combined &- calculateKeyFromFilename(stem)) & keyMask
    }

    /// Combines a pre-7.1 `videoKey` with the cutscene filename key term.
    public static func combinedKey(videoKey: UInt64, stem: String) -> UInt64 {
        wrapKey(calculateKeyFromFilename(stem) &+ videoKey)
    }

    // MARK: - Strict ASCII Parsing & Validation

    /// Parses a strictly ASCII decimal `UInt64` (rejecting Unicode fullwidth digits, signs, and non-ASCII chars).
    public static func parseStrictASCIIDecimal(_ text: String) -> UInt64? {
        let bytes = trimASCIIWhitespace(Array(text.utf8))
        guard !bytes.isEmpty else { return nil }
        var value: UInt64 = 0
        for byte in bytes {
            guard byte >= 0x30 && byte <= 0x39 else { return nil }
            let digit = UInt64(byte - 0x30)
            let (mul, mulOverflow) = value.multipliedReportingOverflow(by: 10)
            if mulOverflow { return nil }
            let (add, addOverflow) = mul.addingReportingOverflow(digit)
            if addOverflow { return nil }
            value = add
        }
        return value
    }

    /// Parses a 32-character strictly ASCII hexadecimal AES-128 key into 16 raw bytes.
    ///
    /// Strictly accepts `[0-9A-Fa-f]` only (never Swift `Character.isHexDigit`).
    public static func parseStrictASCIIAESKey(_ text: String) -> Data? {
        let bytes = trimASCIIWhitespace(Array(text.utf8))
        guard bytes.count == 32 else { return nil }
        var out = Data(capacity: 16)
        var i = 0
        while i < 32 {
            guard let hi = asciiHexNibble(bytes[i]),
                  let lo = asciiHexNibble(bytes[i + 1])
            else {
                return nil
            }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    /// Validates and builds a v7.1+ stream cipher `CutsceneKeyRecord` (`audioKey` in `0...keyMask` + 32 ASCII hex chars).
    public static func parseStreamKeys(audioKey: UInt64?, aesKey: String?) -> CutsceneKeyRecord? {
        guard let audioKey, audioKey <= keyMask,
              let aesKey,
              let keyBytes = parseStrictASCIIAESKey(aesKey)
        else {
            return nil
        }
        // audioKey is used as-is because 7.1+ keys have no filename term.
        return CutsceneKeyRecord(combined: audioKey, aesKey: keyBytes)
    }

    /// Parses a manual pre-7.1 `--key` value (strict ASCII decimal `UInt64`).
    public static func parseManualVideoKey(_ raw: String, stem: String = "") throws -> UInt64 {
        guard let value = parseStrictASCIIDecimal(raw) else {
            throw KeysError.invalidManualVideoKey(stem: stem, raw: raw)
        }
        return value
    }

    /// Parses a manual v7.1+ `--key` value (`<decimal audioKey>:<32 ASCII hex aesKey>`).
    public static func parseManualStreamKeys(_ raw: String, stem: String = "") throws -> CutsceneKeyRecord {
        guard let colonIdx = raw.firstIndex(of: ":") else {
            throw KeysError.invalidManualStreamKey(stem: stem, raw: raw)
        }
        let audioPart = String(raw[..<colonIdx])
        let aesPart = String(raw[raw.index(after: colonIdx)...])
        guard let audioKey = parseStrictASCIIDecimal(audioPart),
              let parsed = parseStreamKeys(audioKey: audioKey, aesKey: aesPart)
        else {
            throw KeysError.invalidManualStreamKey(stem: stem, raw: raw)
        }
        return parsed
    }

    // MARK: - Catalog Lookups

    /// Finds the `(VersionEntry, VideoGroup)` containing `stem`, matching upstream `find_video`.
    public func findEntry(forStem stem: String) -> (VersionEntry, VideoGroup)? {
        for entry in entries {
            for group in entry.flattenedGroups {
                if group.videos.contains(stem) {
                    return (entry, group)
                }
            }
        }
        return nil
    }

    /// Returns the raw pre-7.1 `videoKey` for `stem`, if present.
    public func findVideoKey(forStem stem: String) -> UInt64? {
        findEntry(forStem: stem)?.1.videoKey
    }

    /// Returns the v7.1+ `CutsceneKeyRecord` (`audioKey` + 16-byte `aesKey`) for `stem`, if both fields are valid.
    public func findStreamKeys(forStem stem: String) -> CutsceneKeyRecord? {
        guard let (_, group) = findEntry(forStem: stem) else {
            return nil
        }
        return Self.parseStreamKeys(audioKey: group.audioKey, aesKey: group.aesKey)
    }

    /// Returns the game version string (e.g. `"2.0"`, `"5.3"`, `"7.3"`) from the parent entry.
    public func findVersion(forStem stem: String) -> String? {
        findEntry(forStem: stem)?.0.version
    }

    /// Returns the pre-7.1 combined `CutsceneKeyRecord` (`wrapKey(filenameKey + videoKey)`) for `stem`.
    public func decryptionKey(forStem stem: String) -> CutsceneKeyRecord? {
        guard let videoKey = findVideoKey(forStem: stem) else {
            return nil
        }
        return CutsceneKeyRecord(combined: Self.combinedKey(videoKey: videoKey, stem: stem), aesKey: nil)
    }

    /// Returns all cutscene stems listed anywhere in this catalog.
    public var allListedStems: Set<String> {
        var stems = Set<String>()
        for entry in entries {
            for group in entry.flattenedGroups {
                stems.formUnion(group.videos)
            }
        }
        return stems
    }

    // MARK: - Private ASCII Helpers

    private static func trimASCIIWhitespace(_ bytes: [UInt8]) -> [UInt8] {
        var start = 0
        var end = bytes.count
        while start < end && isASCIIWhitespace(bytes[start]) {
            start += 1
        }
        while end > start && isASCIIWhitespace(bytes[end - 1]) {
            end -= 1
        }
        return Array(bytes[start..<end])
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0B || byte == 0x0C
    }

    private static func asciiHexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        case 0x61...0x66: byte - 0x61 + 10
        default: nil
        }
    }
}

/// Result of checking upstream `keys.json` for updates.
public enum KeysUpdateCheckResult: Sendable, Equatable {
    case upToDate
    case updateAvailable(remoteBytesCount: Int, listedStemCount: Int)
    case localFileCorrupt
    case unreachable(String)
    case invalidUpstreamJSON
}

/// Actor managing local `keys.json` persistence, manual key overrides, and upstream sync
/// from `The-Steambird/charlotte/master/keys.json`.
public actor KeysDatabase {
    public static let defaultUpstreamURL = URL(
        string: "https://raw.githubusercontent.com/The-Steambird/charlotte/refs/heads/master/keys.json"
    )!

    public let paths: CharlottePaths
    public let manualKey: String?
    public let upstreamURL: URL

    private let http: any HTTPTransport
    private let confirmUpdate: (@Sendable (String) async -> Bool)?

    private var catalog: KeysCatalog = .empty
    private var rawLocalData: Data = Data()
    private var bootstrapped: Bool = false
    private var declinedUpdate: Bool = false
    private var nothingUpstream: Bool = false
    private var localFileIsCorrupt: Bool = false
    private var cachedUpstreamBytes: Data?
    private var didFetchUpstream: Bool = false

    public init(
        paths: CharlottePaths = .resolve(),
        manualKey: String? = nil,
        upstreamURL: URL = KeysDatabase.defaultUpstreamURL,
        http: any HTTPTransport = URLSessionHTTPTransport(),
        confirmUpdate: (@Sendable (String) async -> Bool)? = nil
    ) {
        self.paths = paths
        self.manualKey = manualKey
        self.upstreamURL = upstreamURL
        self.http = http
        self.confirmUpdate = confirmUpdate
    }

    /// True if a pre-existing local `keys.json` failed JSON parsing and was preserved untouched.
    public var isLocalFileCorrupt: Bool {
        localFileIsCorrupt
    }

    /// Ensures the local `keys.json` is loaded (or fetched on first run if absent).
    ///
    /// Hand-edited malformed local `keys.json` files are left completely untouched and disable
    /// automatic upstream replacement so user edits are never overwritten.
    public func bootstrap() async {
        guard !bootstrapped else { return }
        bootstrapped = true
        guard manualKey == nil else { return }

        let keysURL = paths.keysFileURL
        if FileManager.default.fileExists(atPath: keysURL.path) {
            do {
                let data = try Data(contentsOf: keysURL)
                rawLocalData = data
                catalog = try KeysCatalog(jsonData: data)
            } catch {
                // Preserve hand-edited malformed or unreadable local keys.json without overwriting it.
                localFileIsCorrupt = true
                nothingUpstream = true
                catalog = .empty
            }
            return
        }

        // First run without local keys.json: attempt upstream fetch (non-fatal if offline).
        guard let fetched = await fetchUpstreamBytesOnce() else {
            return
        }
        do {
            let parsed = try KeysCatalog(jsonData: fetched)
            rawLocalData = fetched
            catalog = parsed
            try? CharlotteFileOps.writeAtomically(fetched, to: keysURL)
        } catch {
            // Malformed upstream JSON is non-fatal; leave catalog empty so crack fallback works.
            nothingUpstream = true
        }
    }

    /// Returns the loaded `KeysCatalog` snapshot (bootstrapping if needed).
    public func currentCatalog() async -> KeysCatalog {
        await bootstrap()
        return catalog
    }

    /// Looks up the pre-7.1 `videoKey` for `stem`, checking upstream if missing locally.
    public func videoKey(forStem stem: String) async throws -> UInt64? {
        if let manualKey {
            return try KeysCatalog.parseManualVideoKey(manualKey, stem: stem)
        }
        await bootstrap()
        return await findWithUpstreamFallback(stem: stem) { $0.findVideoKey(forStem: $1) }
    }

    /// Looks up the pre-7.1 combined `CutsceneKeyRecord` (`wrapKey(filenameKey + videoKey)`) for `stem`.
    public func decryptionKey(forStem stem: String) async throws -> CutsceneKeyRecord? {
        guard let vKey = try await videoKey(forStem: stem) else {
            return nil
        }
        return CutsceneKeyRecord(
            combined: KeysCatalog.combinedKey(videoKey: vKey, stem: stem),
            aesKey: nil
        )
    }

    /// Looks up the v7.1+ stream cipher `CutsceneKeyRecord` (`audioKey` + 16-byte `aesKey`) for `stem`.
    public func streamKeys(forStem stem: String) async throws -> CutsceneKeyRecord? {
        if let manualKey {
            return try KeysCatalog.parseManualStreamKeys(manualKey, stem: stem)
        }
        await bootstrap()
        return await findWithUpstreamFallback(stem: stem) { $0.findStreamKeys(forStem: $1) }
    }

    /// Returns the version string for `stem` from the local catalog without triggering a network fetch.
    public func version(forStem stem: String) async -> String? {
        await bootstrap()
        return catalog.findVersion(forStem: stem)
    }

    /// Explicitly checks upstream `keys.json` without overwriting a hand-edited corrupt local file.
    public func checkForUpdate() async -> KeysUpdateCheckResult {
        await bootstrap()
        if localFileIsCorrupt {
            return .localFileCorrupt
        }
        do {
            let response = try await http.get(url: upstreamURL, headers: [:], timeout: 10.0)
            guard response.statusCode == 200 else {
                return .unreachable("HTTP \(response.statusCode)")
            }
            if response.data == rawLocalData {
                return .upToDate
            }
            let parsed = try KeysCatalog(jsonData: response.data)
            return .updateAvailable(
                remoteBytesCount: response.data.count,
                listedStemCount: parsed.allListedStems.count
            )
        } catch is DecodingError {
            return .invalidUpstreamJSON
        } catch let error as NSError where error.domain == NSCocoaErrorDomain {
            return .invalidUpstreamJSON
        } catch {
            return .unreachable(error.localizedDescription)
        }
    }

    /// Explicitly downloads and atomically installs the latest upstream `keys.json`.
    ///
    /// By default refuses to overwrite a hand-edited malformed local `keys.json` unless `forceOverwriteCorrupt` is `true`.
    @discardableResult
    public func refreshFromUpstream(forceOverwriteCorrupt: Bool = false) async throws -> KeysCatalog {
        await bootstrap()
        if localFileIsCorrupt && !forceOverwriteCorrupt {
            throw NSError(
                domain: "CharlotteResources.KeysDatabase",
                code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: "Local keys.json is invalid JSON and was left untouched.",
                ]
            )
        }
        let response = try await http.get(url: upstreamURL, headers: [:], timeout: 10.0)
        guard response.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        let parsed = try KeysCatalog(jsonData: response.data)
        try CharlotteFileOps.writeAtomically(response.data, to: paths.keysFileURL)
        rawLocalData = response.data
        catalog = parsed
        localFileIsCorrupt = false
        nothingUpstream = false
        declinedUpdate = false
        cachedUpstreamBytes = response.data
        didFetchUpstream = true
        return parsed
    }

    // MARK: - Private Upstream Fallback

    private func findWithUpstreamFallback<T>(
        stem: String,
        lookup: (KeysCatalog, String) -> T?
    ) async -> T? {
        if let local = lookup(catalog, stem) {
            return local
        }
        if declinedUpdate || nothingUpstream {
            return nil
        }

        guard let upstreamBytes = await fetchUpstreamBytesOnce() else {
            nothingUpstream = true
            return nil
        }

        if upstreamBytes == rawLocalData {
            nothingUpstream = true
            return nil
        }

        let upstreamCatalog: KeysCatalog
        do {
            upstreamCatalog = try KeysCatalog(jsonData: upstreamBytes)
        } catch {
            nothingUpstream = true
            return nil
        }

        guard let found = lookup(upstreamCatalog, stem) else {
            return nil
        }

        let accepted: Bool
        if let confirmUpdate {
            accepted = await confirmUpdate(stem)
        } else {
            accepted = false
        }

        guard accepted else {
            declinedUpdate = true
            return nil
        }

        try? CharlotteFileOps.writeAtomically(upstreamBytes, to: paths.keysFileURL)
        catalog = upstreamCatalog
        rawLocalData = upstreamBytes
        return found
    }

    private func fetchUpstreamBytesOnce() async -> Data? {
        if didFetchUpstream {
            return cachedUpstreamBytes
        }
        didFetchUpstream = true
        do {
            let response = try await http.get(url: upstreamURL, headers: [:], timeout: 10.0)
            guard response.statusCode == 200 else {
                cachedUpstreamBytes = nil
                return nil
            }
            cachedUpstreamBytes = response.data
            return response.data
        } catch {
            cachedUpstreamBytes = nil
            return nil
        }
    }
}
