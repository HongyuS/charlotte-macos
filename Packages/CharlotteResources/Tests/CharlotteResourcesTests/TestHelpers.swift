import Foundation
import Testing
@testable import CharlotteResources

enum TestFixtures {
    static func makeTempDirectory(prefix: String = "CharlotteResourcesTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func removeTempDirectory(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// Creates a minimal valid TrueType (`.ttf`) file in memory with the given OpenType family name
    /// so CoreText (`CTFontManagerCreateFontDescriptorsFromURL`) parses it natively with zero
    /// copyrighted font binaries.
    static func makeSyntheticTrueTypeFont(familyName: String) -> Data {
        func u16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
        func u32(_ v: UInt32) -> [UInt8] {
            [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        }
        func checksum(_ bytes: [UInt8]) -> UInt32 {
            var padded = bytes
            while padded.count % 4 != 0 { padded.append(0) }
            var sum: UInt32 = 0
            var i = 0
            while i < padded.count {
                let word = (UInt32(padded[i]) << 24)
                    | (UInt32(padded[i + 1]) << 16)
                    | (UInt32(padded[i + 2]) << 8)
                    | UInt32(padded[i + 3])
                sum = sum &+ word
                i += 4
            }
            return sum
        }

        // Minimal required TrueType tables: cmap, glyf, head, hhea, hmtx, loca, maxp, name, OS/2, post.
        // 1. head (54 bytes)
        var head = [UInt8](repeating: 0, count: 54)
        head.replaceSubrange(0..<4, with: u32(0x0001_0000))      // version 1.0
        head.replaceSubrange(4..<8, with: u32(0x0001_0000))      // fontRevision
        head.replaceSubrange(12..<16, with: u32(0x5F0F_3CF5))    // magicNumber
        head.replaceSubrange(16..<18, with: u16(0x000B))         // flags
        head.replaceSubrange(18..<20, with: u16(1000))           // unitsPerEm
        head.replaceSubrange(40..<42, with: u16(500))            // xMax
        head.replaceSubrange(42..<44, with: u16(700))            // yMax
        head.replaceSubrange(46..<48, with: u16(8))              // lowestRecPPEM
        head.replaceSubrange(48..<50, with: u16(2))              // fontDirectionHint
        head.replaceSubrange(50..<52, with: u16(0))              // indexToLocFormat = short (16-bit)

        // 2. hhea (36 bytes)
        var hhea = [UInt8](repeating: 0, count: 36)
        hhea.replaceSubrange(0..<4, with: u32(0x0001_0000))
        hhea.replaceSubrange(4..<6, with: u16(800))              // ascent
        hhea.replaceSubrange(6..<8, with: u16(UInt16(bitPattern: -200))) // descent
        hhea.replaceSubrange(10..<12, with: u16(500))            // advanceWidthMax
        hhea.replaceSubrange(34..<36, with: u16(1))              // numOfLongHorMetrics

        // 3. maxp (32 bytes, version 1.0)
        var maxp = [UInt8](repeating: 0, count: 32)
        maxp.replaceSubrange(0..<4, with: u32(0x0001_0000))
        maxp.replaceSubrange(4..<6, with: u16(1))                // numGlyphs = 1 (.notdef)

        // 4. OS/2 (78 bytes, version 1)
        var os2 = [UInt8](repeating: 0, count: 78)
        os2.replaceSubrange(0..<2, with: u16(1))
        os2.replaceSubrange(2..<4, with: u16(500))
        os2.replaceSubrange(4..<6, with: u16(400))               // Regular weight
        os2.replaceSubrange(6..<8, with: u16(5))                 // Medium width
        os2.replaceSubrange(62..<64, with: u16(0x0040))          // fsSelection = REGULAR
        os2.replaceSubrange(64..<66, with: u16(0x0020))
        os2.replaceSubrange(66..<68, with: u16(0x007E))
        os2.replaceSubrange(68..<70, with: u16(800))
        os2.replaceSubrange(70..<72, with: u16(UInt16(bitPattern: -200)))
        os2.replaceSubrange(74..<76, with: u16(800))
        os2.replaceSubrange(76..<78, with: u16(200))

        // 5. hmtx (4 bytes: 1 glyph)
        let hmtx: [UInt8] = u16(500) + u16(0)

        // 6. loca (4 bytes for 1 glyph, short format)
        let loca: [UInt8] = u16(0) + u16(0)

        // 7. glyf (4 zero bytes)
        let glyf: [UInt8] = [0, 0, 0, 0]

        // 8. post (32 bytes, format 3.0)
        var post = [UInt8](repeating: 0, count: 32)
        post.replaceSubrange(0..<4, with: u32(0x0003_0000))

        // 9. cmap (minimal format 4 subtable for Windows Unicode BMP mapping space -> glyph 0)
        var cmap: [UInt8] = []
        cmap += u16(0) + u16(1)                // version 0, 1 table
        cmap += u16(3) + u16(1) + u32(12)      // platform 3 (Windows), encoding 1 (Unicode BMP), offset 12
        var subtable: [UInt8] = []
        subtable += u16(4)                     // format 4
        subtable += u16(32)                    // length
        subtable += u16(0)                     // language
        subtable += u16(4)                     // segCountX2 = 2 * 2
        subtable += u16(2)                     // searchRange
        subtable += u16(1)                     // entrySelector
        subtable += u16(2)                     // rangeShift
        subtable += u16(0x0020) + u16(0xFFFF)  // endCode
        subtable += u16(0)                     // reservedPad
        subtable += u16(0x0020) + u16(0xFFFF)  // startCode
        subtable += u16(UInt16(bitPattern: -0x0020)) + u16(1) // idDelta
        subtable += u16(0) + u16(0)            // idRangeOffset
        cmap += subtable

        // 10. name table (Mac Roman platform 1 + Windows Unicode BMP platform 3)
        let subFamily = "Regular"
        let psName = familyName.replacingOccurrences(of: " ", with: "-")
        let entriesSpec: [(UInt16, String)] = [
            (1, familyName),
            (2, subFamily),
            (4, familyName),
            (6, psName),
        ]

        struct NameRec {
            let platformID: UInt16
            let encodingID: UInt16
            let languageID: UInt16
            let nameID: UInt16
            let bytes: [UInt8]
        }

        var records: [NameRec] = []
        for (nameID, text) in entriesSpec {
            // Platform 1 (Mac), encoding 0 (Roman), language 0 (English)
            records.append(NameRec(platformID: 1, encodingID: 0, languageID: 0, nameID: nameID, bytes: Array(text.utf8)))
        }
        for (nameID, text) in entriesSpec {
            // Platform 3 (Windows), encoding 1 (Unicode BMP), language 0x0409 (en-US)
            var utf16BE: [UInt8] = []
            for unit in text.utf16 {
                utf16BE += u16(unit)
            }
            records.append(NameRec(platformID: 3, encodingID: 1, languageID: 0x0409, nameID: nameID, bytes: utf16BE))
        }

        let stringStorageOffset = UInt16(6 + records.count * 12)
        var nameTable: [UInt8] = u16(0) + u16(UInt16(records.count)) + u16(stringStorageOffset)
        var stringPool: [UInt8] = []
        for rec in records {
            let offset = UInt16(stringPool.count)
            nameTable += u16(rec.platformID)
            nameTable += u16(rec.encodingID)
            nameTable += u16(rec.languageID)
            nameTable += u16(rec.nameID)
            nameTable += u16(UInt16(rec.bytes.count))
            nameTable += u16(offset)
            stringPool += rec.bytes
        }
        nameTable += stringPool

        // Assemble SFNT container with tables sorted alphabetically by tag.
        let tables: [(String, [UInt8])] = [
            ("OS/2", os2),
            ("cmap", cmap),
            ("glyf", glyf),
            ("head", head),
            ("hhea", hhea),
            ("hmtx", hmtx),
            ("loca", loca),
            ("maxp", maxp),
            ("name", nameTable),
            ("post", post),
        ].sorted { $0.0 < $1.0 }

        let numTables = UInt16(tables.count)
        let entrySelector = UInt16(floor(log2(Double(numTables))))
        let searchRange = UInt16(1 << entrySelector) * 16
        let rangeShift = numTables * 16 - searchRange

        var sfnt: [UInt8] = u32(0x0001_0000) + u16(numTables) + u16(searchRange) + u16(entrySelector) + u16(rangeShift)
        var dataOffset = UInt32(12 + Int(numTables) * 16)
        var headOffsetInFile = 0
        var body: [UInt8] = []

        for (tag, tableBytes) in tables {
            if tag == "head" {
                headOffsetInFile = Int(dataOffset)
            }
            sfnt += Array(tag.utf8)
            sfnt += u32(checksum(tableBytes))
            sfnt += u32(dataOffset)
            sfnt += u32(UInt32(tableBytes.count))

            body += tableBytes
            while body.count % 4 != 0 { body.append(0) }
            dataOffset = UInt32(12 + Int(numTables) * 16 + body.count)
        }

        sfnt += body
        // Patch head.checkSumAdjustment at headOffsetInFile + 8
        let wholeChecksum = checksum(sfnt)
        let adjustment = 0xB1B0_AFBA &- wholeChecksum
        sfnt.replaceSubrange((headOffsetInFile + 8)..<(headOffsetInFile + 12), with: u32(adjustment))
        return Data(sfnt)
    }

    /// Creates a minimal valid ZIP archive with optional Unix mode bits (e.g. `0o120777` for symlink tests).
    struct ZipMemberSpec {
        let name: String
        let data: Data
        let unixMode: UInt16?

        init(name: String, data: Data, unixMode: UInt16? = 0o100644) {
            self.name = name
            self.data = data
            self.unixMode = unixMode
        }
    }

    static func makeZip(_ members: [ZipMemberSpec]) -> Data {
        func u16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
        func u32(_ v: UInt32) -> [UInt8] {
            [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
        }

        var localSection = Data()
        var centralSection = Data()

        for member in members {
            let nameBytes = Array(member.name.utf8)
            let crc = ArchiveExtractor.computeCRC32(member.data)
            let localOffset = UInt32(localSection.count)
            let size = UInt32(member.data.count)

            // Local file header
            localSection.append(contentsOf: u32(0x0403_4B50))
            localSection.append(contentsOf: u16(20))
            localSection.append(contentsOf: u16(0))
            localSection.append(contentsOf: u16(0)) // Store
            localSection.append(contentsOf: u16(0))
            localSection.append(contentsOf: u16(0))
            localSection.append(contentsOf: u32(crc))
            localSection.append(contentsOf: u32(size))
            localSection.append(contentsOf: u32(size))
            localSection.append(contentsOf: u16(UInt16(nameBytes.count)))
            localSection.append(contentsOf: u16(0))
            localSection.append(contentsOf: nameBytes)
            localSection.append(member.data)

            // Central directory header
            let versionMadeBy: UInt16 = member.unixMode != nil ? (3 << 8) | 20 : 20
            let externalAttrs: UInt32 = member.unixMode.map { UInt32($0) << 16 } ?? 0

            centralSection.append(contentsOf: u32(0x0201_4B50))
            centralSection.append(contentsOf: u16(versionMadeBy))
            centralSection.append(contentsOf: u16(20))
            centralSection.append(contentsOf: u16(0))
            centralSection.append(contentsOf: u16(0))
            centralSection.append(contentsOf: u16(0))
            centralSection.append(contentsOf: u16(0))
            centralSection.append(contentsOf: u32(crc))
            centralSection.append(contentsOf: u32(size))
            centralSection.append(contentsOf: u32(size))
            centralSection.append(contentsOf: u16(UInt16(nameBytes.count)))
            centralSection.append(contentsOf: u16(0))
            centralSection.append(contentsOf: u16(0))
            centralSection.append(contentsOf: u16(0))
            centralSection.append(contentsOf: u16(0))
            centralSection.append(contentsOf: u32(externalAttrs))
            centralSection.append(contentsOf: u32(localOffset))
            centralSection.append(contentsOf: nameBytes)
        }

        let cdOffset = UInt32(localSection.count)
        let cdSize = UInt32(centralSection.count)
        var zip = Data()
        zip.append(localSection)
        zip.append(centralSection)

        // End of Central Directory
        zip.append(contentsOf: u32(0x0605_4B50))
        zip.append(contentsOf: u16(0))
        zip.append(contentsOf: u16(0))
        zip.append(contentsOf: u16(UInt16(members.count)))
        zip.append(contentsOf: u16(UInt16(members.count)))
        zip.append(contentsOf: u32(cdSize))
        zip.append(contentsOf: u32(cdOffset))
        zip.append(contentsOf: u16(0))
        return zip
    }

    struct TarMemberSpec {
        let name: String
        let data: Data
        let typeFlag: UInt8
        let linkName: String

        init(name: String, data: Data = Data(), typeFlag: UInt8 = UInt8(ascii: "0"), linkName: String = "") {
            self.name = name
            self.data = data
            self.typeFlag = typeFlag
            self.linkName = linkName
        }
    }

    /// Creates a POSIX ustar `.tar.gz` archive (using PAX `x` headers automatically for paths > 100 bytes).
    static func makeTarGz(_ members: [TarMemberSpec]) throws -> Data {
        func makeHeader(name: String, size: Int, typeFlag: UInt8, linkName: String = "") -> [UInt8] {
            var header = [UInt8](repeating: 0, count: 512)
            let nameBytes = Array(name.utf8.prefix(100))
            header.replaceSubrange(0..<nameBytes.count, with: nameBytes)
            let modeBytes = Array("0000644\0".utf8)
            header.replaceSubrange(100..<(100 + modeBytes.count), with: modeBytes)
            let uidBytes = Array("0000000\0".utf8)
            header.replaceSubrange(108..<(108 + uidBytes.count), with: uidBytes)
            header.replaceSubrange(116..<(116 + uidBytes.count), with: uidBytes)
            let sizeStr = String(format: "%011o\0", size)
            let sizeBytes = Array(sizeStr.utf8)
            header.replaceSubrange(124..<(124 + sizeBytes.count), with: sizeBytes)
            let mtimeBytes = Array("00000000000\0".utf8)
            header.replaceSubrange(136..<(136 + mtimeBytes.count), with: mtimeBytes)
            for i in 148..<156 { header[i] = 0x20 }
            header[156] = typeFlag
            if !linkName.isEmpty {
                let linkBytes = Array(linkName.utf8.prefix(100))
                header.replaceSubrange(157..<(157 + linkBytes.count), with: linkBytes)
            }
            let magic = Array("ustar\0".utf8)
            header.replaceSubrange(257..<(257 + magic.count), with: magic)
            header[263] = UInt8(ascii: "0")
            header[264] = UInt8(ascii: "0")

            var sum = 0
            for b in header { sum += Int(b) }
            let csumStr = String(format: "%06o\0 ", sum)
            let csumBytes = Array(csumStr.utf8)
            header.replaceSubrange(148..<(148 + csumBytes.count), with: csumBytes)
            return header
        }

        var tar = Data()
        for member in members {
            if member.name.utf8.count > 99 {
                // Emit PAX extended header for long path.
                let body = "path=\(member.name)\n"
                var len = body.utf8.count + 2
                while true {
                    let candidate = "\(len) \(body)"
                    if candidate.utf8.count == len {
                        let paxData = Data(candidate.utf8)
                        tar.append(contentsOf: makeHeader(name: "pax_header", size: paxData.count, typeFlag: UInt8(ascii: "x")))
                        tar.append(paxData)
                        let pad = (512 - (paxData.count % 512)) % 512
                        if pad > 0 { tar.append(Data(count: pad)) }
                        break
                    }
                    len = candidate.utf8.count
                }
            }

            tar.append(
                contentsOf: makeHeader(
                    name: String(member.name.prefix(99)),
                    size: member.data.count,
                    typeFlag: member.typeFlag,
                    linkName: member.linkName
                )
            )
            if !member.data.isEmpty {
                tar.append(member.data)
                let pad = (512 - (member.data.count % 512)) % 512
                if pad > 0 { tar.append(Data(count: pad)) }
            }
        }
        // Two 512-byte zero blocks terminate tar.
        tar.append(Data(count: 1024))
        return try ArchiveExtractor.compressGzip(tar)
    }
}

actor MockHTTPTransport: HTTPTransport {
    private let handler: @Sendable (URL) async throws -> HTTPResponse
    private(set) var requestedURLs: [URL] = []

    init(handler: @escaping @Sendable (URL) async throws -> HTTPResponse) {
        self.handler = handler
    }

    func get(url: URL, headers: [String: String], timeout: TimeInterval) async throws -> HTTPResponse {
        requestedURLs.append(url)
        return try await handler(url)
    }

    func recordedURLs() -> [URL] {
        requestedURLs
    }
}
