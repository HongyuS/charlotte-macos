// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Planar 4:2:0 pixel format supported across the Charlotte GPU pipeline.
public enum YUVPixelFormat: String, Sendable, Equatable, Hashable, CaseIterable {
    /// 8-bit unsigned planar YUV 4:2:0 (`yuv420p`, 1 byte per sample).
    case yuv420p8
    /// 10-bit little-endian unsigned planar YUV 4:2:0 (`yuv420p10le`, 2 bytes per sample, range `0...1023`).
    case yuv420p10
    /// 16-bit little-endian unsigned planar YUV 4:2:0 (`yuv420p16le`, 2 bytes per sample, range `0...65535`).
    case yuv420p16

    /// Nominal bit depth per channel sample (`8`, `10`, or `16`).
    public var bitDepth: Int {
        switch self {
        case .yuv420p8: 8
        case .yuv420p10: 10
        case .yuv420p16: 16
        }
    }

    /// Storage size in bytes for a single sample (`1` for 8-bit, `2` for 10/16-bit).
    public var bytesPerSample: Int {
        switch self {
        case .yuv420p8: 1
        case .yuv420p10, .yuv420p16: 2
        }
    }

    /// Maximum legal integer sample value for this bit depth (`255`, `1023`, or `65535`).
    public var maxSampleValue: UInt16 {
        UInt16((1 << bitDepth) - 1)
    }

    /// Minimum limited-range (TV) luma value (`16`, `64`, or `4096`).
    public var limitedLumaMin: UInt16 {
        UInt16(16 << (bitDepth - 8))
    }

    /// Maximum limited-range (TV) luma value (`235`, `940`, or `60160`).
    public var limitedLumaMax: UInt16 {
        UInt16(235 << (bitDepth - 8))
    }

    /// Minimum limited-range (TV) chroma value (`16`, `64`, or `4096`).
    public var limitedChromaMin: UInt16 {
        UInt16(16 << (bitDepth - 8))
    }

    /// Maximum limited-range (TV) chroma value (`240`, `960`, or `61440`).
    public var limitedChromaMax: UInt16 {
        UInt16(240 << (bitDepth - 8))
    }

    /// Neutral chroma midpoint (`128`, `512`, or `32768`).
    public var neutralChroma: UInt16 {
        UInt16(128 << (bitDepth - 8))
    }
}

/// Color matrix / primaries / transfer standard identifier.
public enum ColorStandard: String, Sendable, Equatable, Hashable, CaseIterable {
    /// ITU-R BT.709 (HD primaries and transfer).
    case bt709
    /// SMPTE 170M / ITU-R BT.601 (Genshin Impact cutscene matrix).
    case smpte170m

    /// `(Kr, Kb)` luma-chroma matrix coefficients.
    public var matrixCoefficients: (kr: Float, kb: Float) {
        switch self {
        case .bt709:
            return (0.2126, 0.0722)
        case .smpte170m:
            return (0.299, 0.114)
        }
    }
}

/// Signal quantization range for YUV samples.
public enum ColorRange: String, Sendable, Equatable, Hashable, CaseIterable {
    /// Studio / TV limited range (`[16, 235]` Y, `[16, 240]` UV at 8-bit).
    case limited
    /// Full / PC range (`[0, 2^b - 1]`).
    case full
}

/// Color metadata attached to a ``YUV420Frame``.
public struct ColorMetadata: Sendable, Equatable, Hashable {
    public var primaries: ColorStandard
    public var transfer: ColorStandard
    public var matrix: ColorStandard
    public var range: ColorRange

    public init(
        primaries: ColorStandard = .bt709,
        transfer: ColorStandard = .bt709,
        matrix: ColorStandard = .smpte170m,
        range: ColorRange = .limited
    ) {
        self.primaries = primaries
        self.transfer = transfer
        self.matrix = matrix
        self.range = range
    }

    /// Default Genshin Impact cutscene color tagging (`bt709` primaries/transfer, `smpte170m` matrix, TV limited range).
    public static let genshinDefault = ColorMetadata(
        primaries: .bt709,
        transfer: .bt709,
        matrix: .smpte170m,
        range: .limited
    )

    /// Standard HD Rec.709 limited-range color metadata.
    public static let bt709Limited = ColorMetadata(
        primaries: .bt709,
        transfer: .bt709,
        matrix: .bt709,
        range: .limited
    )

    /// Standard SMPTE 170M limited-range color metadata.
    public static let smpte170mLimited = ColorMetadata(
        primaries: .smpte170m,
        transfer: .smpte170m,
        matrix: .smpte170m,
        range: .limited
    )
}

/// Planar 4:2:0 video frame buffer supporting 8-bit (`YUV420P8`), 10-bit (`YUV420P10`), and 16-bit (`YUV420P16`).
///
/// Multi-byte samples (`yuv420p10` and `yuv420p16`) are stored tightly packed in little-endian `UInt16`
/// row-major order matching FFmpeg `yuv420p10le` / `yuv420p16le` and VapourSynth planar buffers.
public struct YUV420Frame: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let format: YUVPixelFormat
    public let colorMetadata: ColorMetadata
    public let yPlane: Data
    public let uPlane: Data
    public let vPlane: Data

    /// Subsampled chroma plane width (`(width + 1) / 2`, matching FFmpeg 4:2:0 convention).
    public var chromaWidth: Int {
        (width + 1) / 2
    }

    /// Subsampled chroma plane height (`(height + 1) / 2`, matching FFmpeg 4:2:0 convention).
    public var chromaHeight: Int {
        (height + 1) / 2
    }

    /// Expected byte length of the luma (`Y`) plane.
    public var lumaByteCount: Int {
        width * height * format.bytesPerSample
    }

    /// Expected byte length of each chroma (`U` or `V`) plane.
    public var chromaByteCount: Int {
        chromaWidth * chromaHeight * format.bytesPerSample
    }

    /// Expected total byte length across all three planes (`Y + U + V`).
    public var totalByteCount: Int {
        lumaByteCount + 2 * chromaByteCount
    }

    /// Computes overflow-checked `(yBytes, uvBytes, totalBytes)` for the given dimensions and format.
    internal static func checkedPlaneByteCounts(
        width: Int,
        height: Int,
        format: YUVPixelFormat
    ) throws -> (yBytes: Int, uvBytes: Int, totalBytes: Int) {
        guard width > 0, height > 0 else {
            throw CharlotteGPUError.invalidFrameDimensions(
                width: width,
                height: height,
                reason: "Width and height must be positive."
            )
        }
        let (lumaPixels, lumaPixOverflow) = width.multipliedReportingOverflow(by: height)
        let (yBytes, yByteOverflow) = lumaPixels.multipliedReportingOverflow(by: format.bytesPerSample)
        guard !lumaPixOverflow, !yByteOverflow else {
            throw CharlotteGPUError.invalidFrameDimensions(
                width: width,
                height: height,
                reason: "Frame dimensions overflow byte count calculation."
            )
        }

        let chromaW = (width >> 1) + (width & 1)
        let chromaH = (height >> 1) + (height & 1)
        let (chromaPixels, chromaPixOverflow) = chromaW.multipliedReportingOverflow(by: chromaH)
        let (uvBytes, uvByteOverflow) = chromaPixels.multipliedReportingOverflow(by: format.bytesPerSample)
        let (twoUV, twoUVOverflow) = uvBytes.multipliedReportingOverflow(by: 2)
        let (totalBytes, totalOverflow) = yBytes.addingReportingOverflow(twoUV)
        guard !chromaPixOverflow, !uvByteOverflow, !twoUVOverflow, !totalOverflow else {
            throw CharlotteGPUError.invalidFrameDimensions(
                width: width,
                height: height,
                reason: "Frame dimensions overflow byte count calculation."
            )
        }

        return (yBytes, uvBytes, totalBytes)
    }

    /// Creates a validated planar ``YUV420Frame`` from individual `Y`, `U`, and `V` plane buffers.
    public init(
        width: Int,
        height: Int,
        format: YUVPixelFormat,
        colorMetadata: ColorMetadata = .genshinDefault,
        yPlane: Data,
        uPlane: Data,
        vPlane: Data
    ) throws {
        let counts = try Self.checkedPlaneByteCounts(width: width, height: height, format: format)

        guard yPlane.count == counts.yBytes else {
            throw CharlotteGPUError.invalidPlaneSize(plane: "Y", expected: counts.yBytes, actual: yPlane.count)
        }
        guard uPlane.count == counts.uvBytes else {
            throw CharlotteGPUError.invalidPlaneSize(plane: "U", expected: counts.uvBytes, actual: uPlane.count)
        }
        guard vPlane.count == counts.uvBytes else {
            throw CharlotteGPUError.invalidPlaneSize(plane: "V", expected: counts.uvBytes, actual: vPlane.count)
        }

        self.width = width
        self.height = height
        self.format = format
        self.colorMetadata = colorMetadata
        self.yPlane = yPlane
        self.uPlane = uPlane
        self.vPlane = vPlane
    }

    /// Creates a validated ``YUV420Frame`` from a contiguous `Y || U || V` raw buffer.
    public init(
        width: Int,
        height: Int,
        format: YUVPixelFormat,
        colorMetadata: ColorMetadata = .genshinDefault,
        contiguousData: Data
    ) throws {
        let counts = try Self.checkedPlaneByteCounts(width: width, height: height, format: format)

        guard contiguousData.count == counts.totalBytes else {
            throw CharlotteGPUError.invalidPlaneSize(
                plane: "YUV420",
                expected: counts.totalBytes,
                actual: contiguousData.count
            )
        }

        let yEnd = contiguousData.startIndex + counts.yBytes
        let uEnd = yEnd + counts.uvBytes
        try self.init(
            width: width,
            height: height,
            format: format,
            colorMetadata: colorMetadata,
            yPlane: Data(contiguousData[contiguousData.startIndex..<yEnd]),
            uPlane: Data(contiguousData[yEnd..<uEnd]),
            vPlane: Data(contiguousData[uEnd..<contiguousData.endIndex])
        )
    }

    /// Creates a solid-color ``YUV420Frame`` filled with constant `(y, u, v)` sample values.
    public static func solid(
        width: Int,
        height: Int,
        format: YUVPixelFormat,
        y: UInt16,
        u: UInt16,
        v: UInt16,
        colorMetadata: ColorMetadata = .genshinDefault
    ) throws -> YUV420Frame {
        let counts = try Self.checkedPlaneByteCounts(width: width, height: height, format: format)
        let lumaCount = counts.yBytes / format.bytesPerSample
        let chromaCount = counts.uvBytes / format.bytesPerSample

        switch format {
        case .yuv420p8:
            let yByte = UInt8(clamping: y)
            let uByte = UInt8(clamping: u)
            let vByte = UInt8(clamping: v)
            return try YUV420Frame(
                width: width,
                height: height,
                format: format,
                colorMetadata: colorMetadata,
                yPlane: Data(repeating: yByte, count: lumaCount),
                uPlane: Data(repeating: uByte, count: chromaCount),
                vPlane: Data(repeating: vByte, count: chromaCount)
            )
        case .yuv420p10, .yuv420p16:
            let maxVal = format.maxSampleValue
            return try YUV420Frame(
                width: width,
                height: height,
                format: format,
                colorMetadata: colorMetadata,
                yPlane: Self.makeRepeatedUInt16LE(min(y, maxVal), count: lumaCount),
                uPlane: Self.makeRepeatedUInt16LE(min(u, maxVal), count: chromaCount),
                vPlane: Self.makeRepeatedUInt16LE(min(v, maxVal), count: chromaCount)
            )
        }
    }

    /// Concatenates `Y`, `U`, and `V` planes into a contiguous raw planar buffer.
    public func contiguousData() -> Data {
        var result = Data(capacity: totalByteCount)
        result.append(yPlane)
        result.append(uPlane)
        result.append(vPlane)
        return result
    }

    /// Reads the luma sample at `(x, y)` as `UInt16`.
    public func ySample(x: Int, y: Int) -> UInt16 {
        precondition(x >= 0 && x < width && y >= 0 && y < height, "Y coordinate out of bounds")
        return readSample(from: yPlane, index: y * width + x)
    }

    /// Reads the `U` chroma sample at chroma coordinates `(cx, cy)` as `UInt16`.
    public func uSample(x cx: Int, y cy: Int) -> UInt16 {
        precondition(cx >= 0 && cx < chromaWidth && cy >= 0 && cy < chromaHeight, "U coordinate out of bounds")
        return readSample(from: uPlane, index: cy * chromaWidth + cx)
    }

    /// Reads the `V` chroma sample at chroma coordinates `(cx, cy)` as `UInt16`.
    public func vSample(x cx: Int, y cy: Int) -> UInt16 {
        precondition(cx >= 0 && cx < chromaWidth && cy >= 0 && cy < chromaHeight, "V coordinate out of bounds")
        return readSample(from: vPlane, index: cy * chromaWidth + cx)
    }

    /// Decodes a plane's packed bytes into host-endian `[UInt16]` values.
    public func planeSamples(_ plane: Data) -> [UInt16] {
        switch format {
        case .yuv420p8:
            return plane.map { UInt16($0) }
        case .yuv420p10, .yuv420p16:
            let count = plane.count / 2
            var out = [UInt16](repeating: 0, count: count)
            plane.withUnsafeBytes { raw in
                let bytes = raw.bindMemory(to: UInt8.self)
                for i in 0..<count {
                    out[i] = UInt16(bytes[2 * i]) | (UInt16(bytes[2 * i + 1]) << 8)
                }
            }
            return out
        }
    }

    /// Promotes this frame to 16-bit `YUV420P16` matching VapourSynth `vstools.initialize_clip(..., bits=16)`.
    ///
    /// For limited-range integer video, promotion is an exact bit-shift (`<< 8` from 8-bit, `<< 6` from 10-bit).
    /// For full-range video, luma scales linearly across `[0, 65535]` and chroma scales around its neutral midpoint
    /// (`128 -> 32768`, `512 -> 32768`) to preserve neutral gray exactly.
    public func promotedTo16Bit() -> YUV420Frame {
        if format == .yuv420p16 {
            return self
        }
        let y16 = Self.promotePlaneTo16Bit(yPlane, from: format, range: colorMetadata.range, isChroma: false)
        let u16 = Self.promotePlaneTo16Bit(uPlane, from: format, range: colorMetadata.range, isChroma: true)
        let v16 = Self.promotePlaneTo16Bit(vPlane, from: format, range: colorMetadata.range, isChroma: true)
        // Dimensions and byte counts are invariant-preserving.
        return try! YUV420Frame(
            width: width,
            height: height,
            format: .yuv420p16,
            colorMetadata: colorMetadata,
            yPlane: y16,
            uPlane: u16,
            vPlane: v16
        )
    }

    /// Encodes `[UInt16]` samples as tightly packed little-endian bytes.
    public static func packUInt16LE(_ samples: [UInt16]) -> Data {
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: UInt8.self)
            for i in 0..<samples.count {
                let v = samples[i]
                dst[2 * i] = UInt8(v & 0xFF)
                dst[2 * i + 1] = UInt8(v >> 8)
            }
        }
        return data
    }

    private func readSample(from plane: Data, index: Int) -> UInt16 {
        switch format {
        case .yuv420p8:
            return UInt16(plane[plane.startIndex + index])
        case .yuv420p10, .yuv420p16:
            let base = plane.startIndex + index * 2
            return UInt16(plane[base]) | (UInt16(plane[base + 1]) << 8)
        }
    }

    private static func makeRepeatedUInt16LE(_ value: UInt16, count: Int) -> Data {
        var data = Data(count: count * 2)
        let lo = UInt8(value & 0xFF)
        let hi = UInt8(value >> 8)
        data.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: UInt8.self)
            for i in 0..<count {
                dst[2 * i] = lo
                dst[2 * i + 1] = hi
            }
        }
        return data
    }

    private static func promotePlaneTo16Bit(
        _ plane: Data,
        from format: YUVPixelFormat,
        range: ColorRange,
        isChroma: Bool
    ) -> Data {
        switch format {
        case .yuv420p16:
            return plane
        case .yuv420p8:
            let count = plane.count
            var out = Data(count: count * 2)
            plane.withUnsafeBytes { srcRaw in
                out.withUnsafeMutableBytes { dstRaw in
                    let src = srcRaw.bindMemory(to: UInt8.self)
                    let dst = dstRaw.bindMemory(to: UInt8.self)
                    switch range {
                    case .limited:
                        for i in 0..<count {
                            dst[2 * i] = 0
                            dst[2 * i + 1] = src[i]
                        }
                    case .full:
                        if isChroma {
                            // Centered around neutral chroma midpoint: 128 -> 32768.
                            let scale = 65535.0 / 255.0
                            for i in 0..<count {
                                let scaled = (Double(src[i]) - 128.0) * scale + 32768.0
                                let p = UInt16(min(max(Int(floor(scaled + 0.5)), 0), 65535))
                                dst[2 * i] = UInt8(p & 0xFF)
                                dst[2 * i + 1] = UInt8(p >> 8)
                            }
                        } else {
                            for i in 0..<count {
                                // 8-bit full luma -> 16-bit full luma: v * 257 = (v << 8) | v
                                dst[2 * i] = src[i]
                                dst[2 * i + 1] = src[i]
                            }
                        }
                    }
                }
            }
            return out
        case .yuv420p10:
            let count = plane.count / 2
            var out = Data(count: count * 2)
            plane.withUnsafeBytes { srcRaw in
                out.withUnsafeMutableBytes { dstRaw in
                    let src = srcRaw.bindMemory(to: UInt8.self)
                    let dst = dstRaw.bindMemory(to: UInt8.self)
                    switch range {
                    case .limited:
                        for i in 0..<count {
                            let v = UInt16(src[2 * i]) | (UInt16(src[2 * i + 1]) << 8)
                            let p = min(v, 1023) << 6
                            dst[2 * i] = UInt8(p & 0xFF)
                            dst[2 * i + 1] = UInt8(p >> 8)
                        }
                    case .full:
                        if isChroma {
                            // Centered around neutral chroma midpoint: 512 -> 32768.
                            let scale = 65535.0 / 1023.0
                            for i in 0..<count {
                                let v = min(UInt16(src[2 * i]) | (UInt16(src[2 * i + 1]) << 8), 1023)
                                let scaled = (Double(v) - 512.0) * scale + 32768.0
                                let p = UInt16(min(max(Int(floor(scaled + 0.5)), 0), 65535))
                                dst[2 * i] = UInt8(p & 0xFF)
                                dst[2 * i + 1] = UInt8(p >> 8)
                            }
                        } else {
                            for i in 0..<count {
                                let v = UInt32(min(UInt16(src[2 * i]) | (UInt16(src[2 * i + 1]) << 8), 1023))
                                let p = UInt16((v * 65535 + 511) / 1023)
                                dst[2 * i] = UInt8(p & 0xFF)
                                dst[2 * i + 1] = UInt8(p >> 8)
                            }
                        }
                    }
                }
            }
            return out
        }
    }
}

/// Linear FP32 RGB image buffer in `[0, 1]` used for animated name-card compositing and chroma-preserving conversion.
public struct RGBFloatFrame: Sendable, Equatable {
    public let width: Int
    public let height: Int
    /// Planar red channel (`width * height` elements, typically in `[0, 1]`).
    public let red: [Float]
    /// Planar green channel (`width * height` elements, typically in `[0, 1]`).
    public let green: [Float]
    /// Planar blue channel (`width * height` elements, typically in `[0, 1]`).
    public let blue: [Float]

    /// Creates a planar ``RGBFloatFrame`` from separate R, G, B float arrays.
    public init(width: Int, height: Int, red: [Float], green: [Float], blue: [Float]) throws {
        guard width > 0, height > 0 else {
            throw CharlotteGPUError.invalidFrameDimensions(
                width: width,
                height: height,
                reason: "Width and height must be positive."
            )
        }
        let (expected, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow else {
            throw CharlotteGPUError.invalidFrameDimensions(
                width: width,
                height: height,
                reason: "Frame dimensions overflow pixel count calculation."
            )
        }
        guard red.count == expected else {
            throw CharlotteGPUError.invalidPlaneSize(plane: "R", expected: expected, actual: red.count)
        }
        guard green.count == expected else {
            throw CharlotteGPUError.invalidPlaneSize(plane: "G", expected: expected, actual: green.count)
        }
        guard blue.count == expected else {
            throw CharlotteGPUError.invalidPlaneSize(plane: "B", expected: expected, actual: blue.count)
        }
        self.width = width
        self.height = height
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// Creates an ``RGBFloatFrame`` from tightly packed interleaved `RGBRGB...` FP32 pixels (`width * height * 3` floats).
    public init(width: Int, height: Int, interleavedRGB: [Float]) throws {
        guard width > 0, height > 0 else {
            throw CharlotteGPUError.invalidFrameDimensions(
                width: width,
                height: height,
                reason: "Width and height must be positive."
            )
        }
        let (count, pixOverflow) = width.multipliedReportingOverflow(by: height)
        let (expectedFloats, floatOverflow) = count.multipliedReportingOverflow(by: 3)
        guard !pixOverflow, !floatOverflow else {
            throw CharlotteGPUError.invalidFrameDimensions(
                width: width,
                height: height,
                reason: "Frame dimensions overflow pixel count calculation."
            )
        }
        guard interleavedRGB.count == expectedFloats else {
            throw CharlotteGPUError.invalidPlaneSize(
                plane: "RGB",
                expected: expectedFloats,
                actual: interleavedRGB.count
            )
        }
        var r = [Float](repeating: 0, count: count)
        var g = [Float](repeating: 0, count: count)
        var b = [Float](repeating: 0, count: count)
        for i in 0..<count {
            r[i] = interleavedRGB[3 * i]
            g[i] = interleavedRGB[3 * i + 1]
            b[i] = interleavedRGB[3 * i + 2]
        }
        self.width = width
        self.height = height
        self.red = r
        self.green = g
        self.blue = b
    }

    /// Exports tightly packed interleaved `RGBRGB...` FP32 pixels (`width * height * 3` floats).
    public func interleavedRGB() -> [Float] {
        let count = width * height
        var out = [Float](repeating: 0, count: count * 3)
        for i in 0..<count {
            out[3 * i] = red[i]
            out[3 * i + 1] = green[i]
            out[3 * i + 2] = blue[i]
        }
        return out
    }
}
