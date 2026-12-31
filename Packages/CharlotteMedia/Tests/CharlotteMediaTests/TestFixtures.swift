// SPDX-License-Identifier: GPL-3.0-only

import CharlotteMedia
import Foundation

/// Deterministic SplitMix64 PRNG for repeatable synthetic media fixtures.
struct SeededRNG: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func nextBytes(count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            bytes[i] = UInt8(truncatingIfNeeded: next())
        }
        return bytes
    }

    mutating func nextKey56() -> UInt64 {
        next() & keyMask56
    }

    mutating func nextUnitDouble() -> Double {
        Double(next() >> 11) / Double(1 << 53)
    }
}

/// Executes `body` with an isolated temporary directory that is always removed afterwards.
func withTemporaryDirectory<T>(_ body: (URL) throws -> T) throws -> T {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("charlotte-media-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    return try body(dir)
}

/// Async variant of ``withTemporaryDirectory(_:)``.
func withTemporaryDirectory<T>(_ body: (URL) async throws -> T) async throws -> T {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("charlotte-media-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    return try await body(dir)
}

// MARK: - Binary Encoding Helpers

extension Data {
    mutating func appendUInt16BE(_ value: UInt16) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    mutating func appendUInt32BE(_ value: UInt32) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    mutating func appendUInt64BE(_ value: UInt64) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    mutating func appendUInt16LE(_ value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendUInt32LE(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendUInt64LE(_ value: UInt64) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}

// MARK: - USM Builders & Reference Implementations

func makeUSMChunk(
    signature: String,
    payload: Data,
    channel: UInt8 = 0,
    dataType: UInt8 = 0,
    frameTime: UInt32 = 0,
    dataOffset: UInt8 = 0x18,
    paddingSize: UInt16 = 0
) -> Data {
    let extraHeader = max(0, Int(dataOffset) - USMFormat.minDataOffset)
    let dataSize = UInt32(Int(dataOffset) + payload.count + Int(paddingSize))
    var out = Data(capacity: 32 + extraHeader + payload.count + Int(paddingSize))
    out.append(contentsOf: signature.utf8)
    out.appendUInt32BE(dataSize)
    out.append(0) // byte 8 skipped
    out.append(dataOffset)
    out.appendUInt16BE(paddingSize)
    out.append(channel)
    out.append(contentsOf: [0, 0])
    out.append(dataType)
    out.appendUInt32BE(frameTime)
    out.append(contentsOf: [UInt8](repeating: 0, count: 12))
    if extraHeader > 0 {
        out.append(contentsOf: [UInt8](repeating: 0, count: extraHeader))
    }
    out.append(payload)
    if paddingSize > 0 {
        out.append(contentsOf: [UInt8](repeating: 0, count: Int(paddingSize)))
    }
    return out
}

func makeBareUSMHeader(
    signature: String = "@SFA",
    dataSize: UInt32,
    dataOffset: UInt8,
    paddingSize: UInt16 = 0
) -> Data {
    var out = Data(capacity: 32)
    out.append(contentsOf: signature.utf8)
    out.appendUInt32BE(dataSize)
    out.append(0)
    out.append(dataOffset)
    out.appendUInt16BE(paddingSize)
    out.append(contentsOf: [UInt8](repeating: 0, count: 20))
    return out
}

func makeUTFTable(columns: [(name: String, flags: UInt8, constantBytes: Data, rowBytes: Data)]) -> Data {
    var strings = Data("VIDEO_HDRINFO\0".utf8)
    var schema = Data()
    var row = Data()

    for col in columns {
        schema.append(col.flags)
        schema.appendUInt32BE(UInt32(strings.count))
        if !col.constantBytes.isEmpty {
            schema.append(col.constantBytes)
        }
        strings.append(contentsOf: col.name.utf8)
        strings.append(0)
        if !col.rowBytes.isEmpty {
            row.append(col.rowBytes)
        }
    }

    let rowsAt = 24 + schema.count
    let stringsAt = rowsAt + row.count
    var table = Data()
    table.appendUInt16BE(1)
    table.appendUInt16BE(UInt16(rowsAt))
    table.appendUInt32BE(UInt32(stringsAt))
    table.appendUInt32BE(UInt32(stringsAt + strings.count))
    table.appendUInt32BE(0)
    table.appendUInt16BE(UInt16(columns.count))
    table.appendUInt16BE(UInt16(row.count))
    table.appendUInt32BE(1)
    table.append(schema)
    table.append(row)
    table.append(strings)

    var payload = Data("@UTF".utf8)
    payload.appendUInt32BE(UInt32(table.count))
    payload.append(table)
    return payload
}

func makeVideoHeaderChunk(nonce: UInt64? = nil) -> Data {
    var widthBytes = Data()
    widthBytes.appendUInt32BE(1920)
    var columns: [(String, UInt8, Data, Data)] = [
        ("width", 0x54, Data(), widthBytes),
    ]
    if let nonce {
        var nonceBytes = Data()
        nonceBytes.appendUInt64BE(nonce)
        columns.append(("nonce", 0x56, Data(), nonceBytes))
    }
    return makeUSMChunk(signature: "@SFV", payload: makeUTFTable(columns: columns), dataType: 1)
}

/// Reference byte-by-byte transcription of the original chained XOR mask algorithm.
func maskVideoReference(cipher: USMVideoCipher, data: inout [UInt8]) {
    let offset = USMFormat.maskStart
    let size = data.count - offset
    guard size >= USMFormat.minMaskedLength else { return }

    var mask = cipher.videoMask2
    for i in 0x100..<size {
        data[i + offset] ^= mask[i & 0x1F]
        mask[i & 0x1F] = data[i + offset] ^ cipher.videoMask2[i & 0x1F]
    }

    mask = cipher.videoMask1
    for i in 0..<0x100 {
        mask[i & 0x1F] ^= data[0x100 + i + offset]
        data[i + offset] ^= mask[i & 0x1F]
    }
}

/// Encrypts plaintext blocks into a pre-7.1 USM chained video payload (inverse of body decryption).
func encryptLegacyUSMBody(plaintext: [UInt8], key: UInt64) -> Data {
    let mask2 = USMVideoCipher.buildMask(for: key).map { $0 ^ 0xFF }
    var payload = Data(count: USMFormat.cipherStart)
    payload.reserveCapacity(USMFormat.cipherStart + plaintext.count)
    var currentMask = mask2
    var index = 0
    while index < plaintext.count {
        let end = min(index + USMFormat.blockSize, plaintext.count)
        let blockLen = end - index
        for j in 0..<blockLen {
            let plainByte = plaintext[index + j]
            payload.append(plainByte ^ currentMask[j])
            currentMask[j] = plainByte ^ mask2[j]
        }
        index = end
    }
    return payload
}

// MARK: - HCA Builders & Reference Implementations

func makeHCA(
    cipherType: UInt16 = 0,
    blockSize: UInt16 = 0x20,
    blockCount: UInt32 = 2,
    body: Data? = nil,
    obfuscateTags: Bool = false,
    useDecChunk: Bool = false,
    includeOptionalChunks: Bool = false
) -> Data {
    func tag(_ s: String) -> [UInt8] {
        let bytes = Array(s.utf8)
        return obfuscateTags ? bytes.map { $0 == 0 ? 0 : ($0 | 0x80) } : bytes
    }

    var header = Data()
    header.append(contentsOf: tag("HCA\0"))
    header.appendUInt16BE(0x0200)
    header.appendUInt16BE(0) // placeholder for data_offset

    // fmt\0 (16 bytes)
    var fmt = Data(repeating: 0, count: 16)
    fmt.replaceSubrange(0..<4, with: tag("fmt\0"))
    fmt[4] = 2 // stereo
    fmt[5] = 0x00; fmt[6] = 0xBB; fmt[7] = 0x80 // 48000 Hz
    var bcBE = blockCount.bigEndian
    Swift.withUnsafeBytes(of: &bcBE) { fmt.replaceSubrange(8..<12, with: $0) }
    header.append(fmt)

    // comp (16 bytes) or dec\0 (12 bytes)
    let compSize = useDecChunk ? 12 : 16
    var comp = Data(repeating: 0, count: compSize)
    comp.replaceSubrange(0..<4, with: tag(useDecChunk ? "dec\0" : "comp"))
    var bsBE = blockSize.bigEndian
    Swift.withUnsafeBytes(of: &bsBE) { comp.replaceSubrange(4..<6, with: $0) }
    header.append(comp)

    if includeOptionalChunks {
        var vbr = Data(repeating: 0, count: 8)
        vbr.replaceSubrange(0..<4, with: tag("vbr\0"))
        header.append(vbr)

        var ath = Data(repeating: 0, count: 6)
        ath.replaceSubrange(0..<4, with: tag("ath\0"))
        header.append(ath)

        var loop = Data(repeating: 0, count: 16)
        loop.replaceSubrange(0..<4, with: tag("loop"))
        header.append(loop)
    }

    // ciph (6 bytes)
    var ciph = Data(repeating: 0, count: 6)
    ciph.replaceSubrange(0..<4, with: tag("ciph"))
    var ctBE = cipherType.bigEndian
    Swift.withUnsafeBytes(of: &ctBE) { ciph.replaceSubrange(4..<6, with: $0) }
    header.append(ciph)

    if includeOptionalChunks {
        var rva = Data(repeating: 0, count: 8)
        rva.replaceSubrange(0..<4, with: tag("rva\0"))
        header.append(rva)

        var comm = Data(tag("comm"))
        let comment = Data("test".utf8)
        comm.append(UInt8(comment.count))
        comm.append(comment)
        header.append(comm)

        header.append(contentsOf: tag("pad\0"))
        header.append(contentsOf: [0, 0])
    }

    // Trailing 2-byte header CRC slot
    header.append(contentsOf: [0, 0])
    var offsetBE = UInt16(header.count).bigEndian
    Swift.withUnsafeBytes(of: &offsetBE) { header.replaceSubrange(6..<8, with: $0) }

    let payload = body ?? Data(count: Int(blockSize) * Int(blockCount))
    return header + payload
}

/// Reference transcription of the original two-word (key1, key2) HCA cipher 0x38 table builder.
func hcaCipherTableReference(key1: [UInt8], key2: [UInt8]) -> [UInt8] {
    func createTable(_ seed: UInt8) -> [UInt8] {
        var table: [UInt8] = []
        let mul = ((seed & 1) << 3) | 5
        let add = (seed & 0x0E) | 1
        var key = seed >> 4
        for _ in 0..<16 {
            key = (key &* mul &+ add) & 0x0F
            table.append(key)
        }
        return table
    }

    var k1 = UInt32(key1[0]) | (UInt32(key1[1]) << 8) | (UInt32(key1[2]) << 16) | (UInt32(key1[3]) << 24)
    var k2 = UInt32(key2[0]) | (UInt32(key2[1]) << 8) | (UInt32(key2[2]) << 16) | (UInt32(key2[3]) << 24)
    if k1 == 0 {
        k2 = k2 &- 1
    }
    k1 = k1 &- 1

    var t1: [UInt8] = []
    for _ in 0..<7 {
        t1.append(UInt8(truncatingIfNeeded: k1))
        k1 = (k1 >> 8) | (k2 << 24)
        k2 >>= 8
    }

    let t2: [UInt8] = [
        t1[1], t1[1] ^ t1[6], t1[2] ^ t1[3], t1[2],
        t1[2] ^ t1[1], t1[3] ^ t1[4], t1[3], t1[3] ^ t1[2],
        t1[4] ^ t1[5], t1[4], t1[4] ^ t1[3], t1[5] ^ t1[6],
        t1[5], t1[5] ^ t1[4], t1[6] ^ t1[1], t1[6],
    ]

    var t3 = [UInt8](repeating: 0, count: 256)
    let t31 = createTable(t1[0])
    for i in 0..<16 {
        let v = t31[i] << 4
        for (index, j) in createTable(t2[i]).enumerated() {
            t3[i * 16 + index] = v | j
        }
    }

    var table = [UInt8](repeating: 0, count: 256)
    var iTable = 1
    var v: UInt8 = 0
    for _ in 0..<256 {
        v = v &+ 0x11
        let a = t3[Int(v)]
        if a != 0 && a != 0xFF {
            table[iTable] = a
            iTable += 1
        }
    }
    table[0] = 0
    table[0xFF] = 0xFF
    return table
}

// MARK: - IVF & VP9 Builders

func makeIVF(
    width: UInt16 = 1920,
    height: UInt16 = 1080,
    packets: [(timestamp: UInt64, payload: Data)]
) -> Data {
    var out = Data("DKIF".utf8)
    out.appendUInt16LE(0)
    out.appendUInt16LE(32)
    out.append(contentsOf: "VP90".utf8)
    out.appendUInt16LE(width)
    out.appendUInt16LE(height)
    out.appendUInt32LE(30)
    out.appendUInt32LE(1)
    out.appendUInt32LE(UInt32(packets.count))
    out.appendUInt32LE(0)

    for packet in packets {
        out.appendUInt32LE(UInt32(packet.payload.count))
        out.appendUInt64LE(packet.timestamp)
        out.append(packet.payload)
    }
    return out
}

func makeVP9Superframe(subframeSizes: [Int], sizeBytes: Int) -> Data {
    precondition((1...8).contains(subframeSizes.count))
    precondition((1...4).contains(sizeBytes))
    let marker = UInt8(0xC0 | ((sizeBytes - 1) << 3) | (subframeSizes.count - 1))
    let totalBody = subframeSizes.reduce(0, +)
    var out = Data(repeating: 0x2A, count: totalBody)
    out.append(marker)
    for size in subframeSizes {
        for byteIdx in 0..<sizeBytes {
            out.append(UInt8((size >> (byteIdx * 8)) & 0xFF))
        }
    }
    out.append(marker)
    return out
}

// MARK: - Protobuf / ONNX Wire Builders

func encodeVarint(_ value: UInt64) -> Data {
    var v = value
    var out = Data()
    while true {
        if v < 0x80 {
            out.append(UInt8(v))
            return out
        }
        out.append(UInt8((v & 0x7F) | 0x80))
        v >>= 7
    }
}

func encodeTag(fieldNumber: UInt64, wireType: UInt8) -> Data {
    encodeVarint((fieldNumber << 3) | UInt64(wireType))
}

func encodeLengthDelimited(fieldNumber: UInt64, payload: Data) -> Data {
    var out = encodeTag(fieldNumber: fieldNumber, wireType: 2)
    out.append(encodeVarint(UInt64(payload.count)))
    out.append(payload)
    return out
}

func encodeFloatLE(_ value: Float) -> Data {
    var bits = value.bitPattern.littleEndian
    return Swift.withUnsafeBytes(of: &bits) { Data($0) }
}

func makeONNXTensorBytes(
    name: String,
    dims: [Int64],
    dataType: Int32 = 1,
    floats: [Float],
    packedDims: Bool = false,
    useFloatDataField: Bool = false,
    packedFloatData: Bool = true
) -> Data {
    var out = Data()
    if packedDims {
        var packed = Data()
        for dim in dims {
            packed.append(encodeVarint(UInt64(bitPattern: dim)))
        }
        out.append(encodeLengthDelimited(fieldNumber: 1, payload: packed))
    } else {
        for dim in dims {
            out.append(encodeTag(fieldNumber: 1, wireType: 0))
            out.append(encodeVarint(UInt64(bitPattern: dim)))
        }
    }

    out.append(encodeTag(fieldNumber: 2, wireType: 0))
    out.append(encodeVarint(UInt64(bitPattern: Int64(dataType))))

    if useFloatDataField {
        if packedFloatData {
            var packed = Data(capacity: floats.count * 4)
            for f in floats { packed.append(encodeFloatLE(f)) }
            out.append(encodeLengthDelimited(fieldNumber: 4, payload: packed))
        } else {
            for f in floats {
                out.append(encodeTag(fieldNumber: 4, wireType: 5))
                out.append(encodeFloatLE(f))
            }
        }
    }

    out.append(encodeLengthDelimited(fieldNumber: 8, payload: Data(name.utf8)))

    if !useFloatDataField {
        var raw = Data(capacity: floats.count * 4)
        for f in floats { raw.append(encodeFloatLE(f)) }
        out.append(encodeLengthDelimited(fieldNumber: 9, payload: raw))
    }
    return out
}

func makeONNXModelBytes(initializerProtos: [Data], includeUnknownFields: Bool = false) -> Data {
    var graph = Data()
    if includeUnknownFields {
        graph.append(encodeLengthDelimited(fieldNumber: 2, payload: Data("test_graph".utf8)))
        graph.append(encodeTag(fieldNumber: 99, wireType: 1))
        graph.append(Data(repeating: 0x11, count: 8))
        graph.append(encodeTag(fieldNumber: 100, wireType: 5))
        graph.append(Data(repeating: 0x22, count: 4))
    }
    for proto in initializerProtos {
        graph.append(encodeLengthDelimited(fieldNumber: 5, payload: proto))
    }

    var model = Data()
    model.append(encodeTag(fieldNumber: 1, wireType: 0))
    model.append(encodeVarint(11))
    model.append(encodeLengthDelimited(fieldNumber: 7, payload: graph))
    return model
}
