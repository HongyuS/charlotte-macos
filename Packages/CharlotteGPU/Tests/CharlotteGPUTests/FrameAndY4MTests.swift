// SPDX-License-Identifier: GPL-3.0-only

import CharlotteGPU
import Foundation
import Testing

@Suite("Frame & Y4M Codec Tests")
struct FrameAndY4MTests {
    @Test func `Solid frame creation and bit-depth promotion preserve exact limited-range values`() throws {
        let frame8 = try YUV420Frame.solid(width: 16, height: 8, format: .yuv420p8, y: 120, u: 90, v: 200)
        #expect(frame8.chromaWidth == 8)
        #expect(frame8.chromaHeight == 4)
        #expect(frame8.ySample(x: 7, y: 3) == 120)
        #expect(frame8.uSample(x: 3, y: 1) == 90)
        #expect(frame8.vSample(x: 3, y: 1) == 200)

        let promoted8 = frame8.promotedTo16Bit()
        #expect(promoted8.format == .yuv420p16)
        #expect(promoted8.ySample(x: 7, y: 3) == 120 << 8)
        #expect(promoted8.uSample(x: 3, y: 1) == 90 << 8)
        #expect(promoted8.vSample(x: 3, y: 1) == 200 << 8)

        let frame10 = try YUV420Frame.solid(width: 16, height: 8, format: .yuv420p10, y: 480, u: 360, v: 800)
        let promoted10 = frame10.promotedTo16Bit()
        #expect(promoted10.ySample(x: 7, y: 3) == 480 << 6)
        #expect(promoted10.uSample(x: 3, y: 1) == 360 << 6)
        #expect(promoted10.vSample(x: 3, y: 1) == 800 << 6)
        #expect(promoted8 == promoted10)
    }

    @Test func `Odd dimensions compute ceiling chroma dimensions and round-trip contiguously`() throws {
        let frame = try YUV420Frame.solid(width: 63, height: 31, format: .yuv420p10, y: 500, u: 400, v: 600)
        #expect(frame.chromaWidth == 32)
        #expect(frame.chromaHeight == 16)
        #expect(frame.lumaByteCount == 63 * 31 * 2)
        #expect(frame.chromaByteCount == 32 * 16 * 2)

        let raw = frame.contiguousData()
        let parsed = try YUV420Frame(width: 63, height: 31, format: .yuv420p10, contiguousData: raw)
        #expect(parsed == frame)
    }

    @Test func `Invalid dimensions and mismatched plane sizes throw descriptive errors`() {
        #expect(throws: CharlotteGPUError.invalidFrameDimensions(
            width: 0,
            height: 16,
            reason: "Width and height must be positive."
        )) {
            _ = try YUV420Frame.solid(width: 0, height: 16, format: .yuv420p8, y: 16, u: 128, v: 128)
        }

        #expect(throws: CharlotteGPUError.invalidPlaneSize(plane: "Y", expected: 64, actual: 10)) {
            _ = try YUV420Frame(
                width: 8,
                height: 8,
                format: .yuv420p8,
                yPlane: Data(repeating: 0, count: 10),
                uPlane: Data(repeating: 0, count: 16),
                vPlane: Data(repeating: 0, count: 16)
            )
        }
    }

    @Test(arguments: [YUVPixelFormat.yuv420p8, .yuv420p10, .yuv420p16])
    func `Y4M multi-frame stream serialization and parsing round-trips losslessly`(format: YUVPixelFormat) throws {
        let f0 = try YUV420Frame.solid(width: 24, height: 16, format: format, y: 100, u: 120, v: 140)
        let f1 = try YUV420Frame.solid(width: 24, height: 16, format: format, y: 200, u: 80, v: 180)
        let header = try Y4MStreamHeader(
            width: 24,
            height: 16,
            fpsNumerator: 30000,
            fpsDenominator: 1001,
            pixelFormat: format
        )

        let bytes = try Y4MCodec.serializeStream(header: header, frames: [f0, f1])
        let (parsedHeader, parsedFrames) = try Y4MCodec.parseStream(bytes)
        #expect(parsedHeader == header)
        #expect(parsedFrames == [f0, f1])
    }

    @Test func `Y4M parser rejects malformed headers and truncated frame payloads`() throws {
        #expect(throws: CharlotteGPUError.invalidY4MHeader(reason: "Missing YUV4MPEG2 magic prefix.")) {
            _ = try Y4MStreamHeader.parse(from: Data("NOTY4M W16 H16\n".utf8))
        }

        let header = try Y4MStreamHeader(width: 8, height: 8, pixelFormat: .yuv420p8)
        let f0 = try YUV420Frame.solid(width: 8, height: 8, format: .yuv420p8, y: 64, u: 128, v: 128)
        var stream = try Y4MCodec.serializeStream(header: header, frames: [f0])
        stream.removeLast(5)

        #expect(throws: CharlotteGPUError.unexpectedEndOfY4MStream) {
            _ = try Y4MCodec.parseStream(stream)
        }
    }

    @Test func `Full-range chroma promotion preserves neutral midpoint across 8-bit and 10-bit inputs`() throws {
        let fullMeta = ColorMetadata(primaries: .bt709, transfer: .bt709, matrix: .smpte170m, range: .full)

        let frame8 = try YUV420Frame.solid(
            width: 8, height: 8, format: .yuv420p8, y: 0, u: 128, v: 128, colorMetadata: fullMeta
        )
        let promo8 = frame8.promotedTo16Bit()
        #expect(promo8.ySample(x: 0, y: 0) == 0)
        #expect(promo8.uSample(x: 0, y: 0) == 32768)
        #expect(promo8.vSample(x: 0, y: 0) == 32768)

        let frame10 = try YUV420Frame.solid(
            width: 8, height: 8, format: .yuv420p10, y: 1023, u: 512, v: 512, colorMetadata: fullMeta
        )
        let promo10 = frame10.promotedTo16Bit()
        #expect(promo10.ySample(x: 0, y: 0) == 65535)
        #expect(promo10.uSample(x: 0, y: 0) == 32768)
        #expect(promo10.vSample(x: 0, y: 0) == 32768)
    }

    @Test func `Huge overflowing dimensions throw invalidFrameDimensions instead of trapping`() {
        let huge = Int.max / 2
        #expect(throws: CharlotteGPUError.self) {
            _ = try YUV420Frame.solid(width: huge, height: huge, format: .yuv420p10, y: 64, u: 512, v: 512)
        }
        #expect(throws: CharlotteGPUError.self) {
            _ = try Y4MStreamHeader.parse(from: Data("YUV4MPEG2 W4000000000 H4000000000 F30:1 Ip A1:1 C420p10\n".utf8))
        }
        #expect(throws: CharlotteGPUError.self) {
            _ = try RGBFloatFrame(width: huge, height: huge, red: [], green: [], blue: [])
        }
    }

    @Test func `RGBFloatFrame interleaved and planar representations round-trip exactly`() throws {
        let interleaved: [Float] = [0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 1.0, 0.0, 0.5]
        let frame = try RGBFloatFrame(width: 2, height: 2, interleavedRGB: interleaved)
        #expect(frame.red == [0.1, 0.4, 0.7, 1.0])
        #expect(frame.green == [0.2, 0.5, 0.8, 0.0])
        #expect(frame.blue == [0.3, 0.6, 0.9, 0.5])
        #expect(frame.interleavedRGB() == interleaved)
    }
}
