// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Parsed or serializable YUV4MPEG2 (`Y4M`) stream header.
public struct Y4MStreamHeader: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let fpsNumerator: Int
    public let fpsDenominator: Int
    public let pixelFormat: YUVPixelFormat
    public let aspectNumerator: Int
    public let aspectDenominator: Int
    public let colorMetadata: ColorMetadata

    public init(
        width: Int,
        height: Int,
        fpsNumerator: Int = 30,
        fpsDenominator: Int = 1,
        pixelFormat: YUVPixelFormat = .yuv420p10,
        aspectNumerator: Int = 1,
        aspectDenominator: Int = 1,
        colorMetadata: ColorMetadata = .genshinDefault
    ) throws {
        _ = try YUV420Frame.checkedPlaneByteCounts(width: width, height: height, format: pixelFormat)
        guard fpsNumerator > 0, fpsDenominator > 0 else {
            throw CharlotteGPUError.invalidY4MHeader(reason: "Frame rate must be positive.")
        }
        guard aspectNumerator > 0, aspectDenominator > 0 else {
            throw CharlotteGPUError.invalidY4MHeader(reason: "Pixel aspect ratio must be positive.")
        }
        self.width = width
        self.height = height
        self.fpsNumerator = fpsNumerator
        self.fpsDenominator = fpsDenominator
        self.pixelFormat = pixelFormat
        self.aspectNumerator = aspectNumerator
        self.aspectDenominator = aspectDenominator
        self.colorMetadata = colorMetadata
    }

    /// Serializes this header as a `YUV4MPEG2 ...\n` ASCII header line suitable for piping to `ffmpeg -f yuv4mpegpipe`.
    public func serialize() -> Data {
        let colorspace: String
        switch pixelFormat {
        case .yuv420p8: colorspace = "420mpeg2"
        case .yuv420p10: colorspace = "420p10"
        case .yuv420p16: colorspace = "420p16"
        }
        let rangeTag = colorMetadata.range == .full ? "XCOLORRANGE=FULL" : "XCOLORRANGE=LIMITED"
        let header = "YUV4MPEG2 W\(width) H\(height) F\(fpsNumerator):\(fpsDenominator) Ip A\(aspectNumerator):\(aspectDenominator) C\(colorspace) \(rangeTag)\n"
        return Data(header.utf8)
    }

    /// Parses a `YUV4MPEG2` stream header starting at the beginning of `data`.
    ///
    /// - Returns: The parsed header and the byte offset immediately following the header's newline byte.
    public static func parse(from data: Data) throws -> (header: Y4MStreamHeader, nextOffset: Int) {
        guard let newlineIndex = data.firstIndex(of: 0x0A) else {
            throw CharlotteGPUError.invalidY4MHeader(reason: "Missing header newline terminator.")
        }
        let headerSlice = data[data.startIndex..<newlineIndex]
        guard let line = String(bytes: headerSlice, encoding: .ascii) else {
            throw CharlotteGPUError.invalidY4MHeader(reason: "Header is not valid ASCII.")
        }
        let tokens = line.split(separator: " ", omittingEmptySubsequences: true)
        guard tokens.first == "YUV4MPEG2" else {
            throw CharlotteGPUError.invalidY4MHeader(reason: "Missing YUV4MPEG2 magic prefix.")
        }

        var width: Int?
        var height: Int?
        var fpsNum = 30
        var fpsDen = 1
        var aspectNum = 1
        var aspectDen = 1
        var format: YUVPixelFormat = .yuv420p8
        var range: ColorRange = .limited

        for token in tokens.dropFirst() {
            guard let prefix = token.first else { continue }
            let rest = token.dropFirst()
            switch prefix {
            case "W":
                guard let parsed = Int(rest), parsed > 0 else {
                    throw CharlotteGPUError.invalidY4MHeader(reason: "Invalid width token '\(token)'.")
                }
                width = parsed
            case "H":
                guard let parsed = Int(rest), parsed > 0 else {
                    throw CharlotteGPUError.invalidY4MHeader(reason: "Invalid height token '\(token)'.")
                }
                height = parsed
            case "F":
                let parts = rest.split(separator: ":")
                guard parts.count == 2,
                      let num = Int(parts[0]), let den = Int(parts[1]),
                      num > 0, den > 0
                else {
                    throw CharlotteGPUError.invalidY4MHeader(reason: "Invalid frame rate token '\(token)'.")
                }
                fpsNum = num
                fpsDen = den
            case "A":
                let parts = rest.split(separator: ":")
                if parts.count == 2,
                   let num = Int(parts[0]), let den = Int(parts[1]),
                   num > 0, den > 0
                {
                    aspectNum = num
                    aspectDen = den
                }
            case "C":
                switch String(rest) {
                case "420", "420jpeg", "420mpeg2", "420paldv":
                    format = .yuv420p8
                case "420p10":
                    format = .yuv420p10
                case "420p16":
                    format = .yuv420p16
                default:
                    throw CharlotteGPUError.invalidY4MHeader(reason: "Unsupported Y4M colorspace 'C\(rest)'.")
                }
            case "X":
                if rest == "COLORRANGE=FULL" {
                    range = .full
                } else if rest == "COLORRANGE=LIMITED" {
                    range = .limited
                }
            default:
                // Ignore interlace tag (`Ip`, etc.) and unknown extension tags.
                break
            }
        }

        guard let resolvedWidth = width, let resolvedHeight = height else {
            throw CharlotteGPUError.invalidY4MHeader(reason: "Missing W or H header tags.")
        }

        var metadata = ColorMetadata.genshinDefault
        metadata.range = range

        let header = try Y4MStreamHeader(
            width: resolvedWidth,
            height: resolvedHeight,
            fpsNumerator: fpsNum,
            fpsDenominator: fpsDen,
            pixelFormat: format,
            aspectNumerator: aspectNum,
            aspectDenominator: aspectDen,
            colorMetadata: metadata
        )
        let nextOffset = data.distance(from: data.startIndex, to: newlineIndex) + 1
        return (header, nextOffset)
    }
}

/// Serialization and parsing helpers for YUV4MPEG2 (`Y4M`) streams piped to and from `ffmpeg`.
public enum Y4MCodec {
    private static let frameMagic = Data("FRAME".utf8)

    /// Serializes a single frame prefixed by `"FRAME\n"`.
    public static func serializeFrame(_ frame: YUV420Frame) -> Data {
        var out = Data(capacity: 6 + frame.totalByteCount)
        out.append(contentsOf: "FRAME\n".utf8)
        out.append(frame.yPlane)
        out.append(frame.uPlane)
        out.append(frame.vPlane)
        return out
    }

    /// Serializes a complete Y4M stream containing `header` followed by all `frames`.
    public static func serializeStream(header: Y4MStreamHeader, frames: [YUV420Frame]) throws -> Data {
        for frame in frames {
            guard frame.width == header.width, frame.height == header.height else {
                throw CharlotteGPUError.invalidFrameDimensions(
                    width: frame.width,
                    height: frame.height,
                    reason: "Frame dimensions do not match Y4M header \(header.width)x\(header.height)."
                )
            }
            guard frame.format == header.pixelFormat else {
                throw CharlotteGPUError.invalidY4MHeader(
                    reason: "Frame format \(frame.format) does not match Y4M header \(header.pixelFormat)."
                )
            }
        }
        var out = header.serialize()
        for frame in frames {
            out.append(serializeFrame(frame))
        }
        return out
    }

    /// Parses the next frame from `data` starting at `offset` (relative to `data.startIndex`).
    ///
    /// Returns `nil` cleanly when `offset == data.count` (end of stream).
    public static func parseNextFrame(
        from data: Data,
        offset: inout Int,
        header: Y4MStreamHeader
    ) throws -> YUV420Frame? {
        if offset >= data.count {
            return nil
        }
        let startIdx = data.index(data.startIndex, offsetBy: offset)
        guard let newlineIdx = data[startIdx...].firstIndex(of: 0x0A) else {
            throw CharlotteGPUError.unexpectedEndOfY4MStream
        }
        let markerSlice = data[startIdx..<newlineIdx]
        guard markerSlice.count >= frameMagic.count,
              markerSlice.prefix(frameMagic.count) == frameMagic
        else {
            throw CharlotteGPUError.unexpectedEndOfY4MStream
        }

        let payloadStart = data.index(after: newlineIdx)
        let counts = try YUV420Frame.checkedPlaneByteCounts(
            width: header.width,
            height: header.height,
            format: header.pixelFormat
        )
        let yBytes = counts.yBytes
        let uvBytes = counts.uvBytes
        let frameBytes = counts.totalBytes

        let available = data.distance(from: payloadStart, to: data.endIndex)
        guard available >= frameBytes else {
            throw CharlotteGPUError.unexpectedEndOfY4MStream
        }

        let yEnd = data.index(payloadStart, offsetBy: yBytes)
        let uEnd = data.index(yEnd, offsetBy: uvBytes)
        let vEnd = data.index(uEnd, offsetBy: uvBytes)

        let frame = try YUV420Frame(
            width: header.width,
            height: header.height,
            format: header.pixelFormat,
            colorMetadata: header.colorMetadata,
            yPlane: Data(data[payloadStart..<yEnd]),
            uPlane: Data(data[yEnd..<uEnd]),
            vPlane: Data(data[uEnd..<vEnd])
        )
        offset = data.distance(from: data.startIndex, to: vEnd)
        return frame
    }

    /// Parses an entire in-memory Y4M stream into its header and frames.
    public static func parseStream(_ data: Data) throws -> (header: Y4MStreamHeader, frames: [YUV420Frame]) {
        let (header, startOffset) = try Y4MStreamHeader.parse(from: data)
        var offset = startOffset
        var frames: [YUV420Frame] = []
        while let frame = try parseNextFrame(from: data, offset: &offset, header: header) {
            frames.append(frame)
        }
        return (header, frames)
    }
}
