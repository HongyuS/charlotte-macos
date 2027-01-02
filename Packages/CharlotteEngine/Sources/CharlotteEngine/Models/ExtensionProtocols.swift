// SPDX-License-Identifier: GPL-3.0-only

import CHarfBuzzBridge
import CharlotteResources
import Foundation

// MARK: - Font Subsetting Extension Point

/// Subsets TrueType/OpenType game fonts to only the Unicode codepoints referenced by `.ass` subtitles.
public protocol FontSubsetting: Sendable {
    func subsetFonts(
        fontURLs: [URL],
        subtitleURLs: [URL],
        outputDirectory: URL
    ) throws -> [URL]
}

/// Collects all Unicode scalar values referenced by `subtitleURLs`, including NFKD decompositions,
/// matching upstream `stages/mux.py:subset_fonts()`.
public enum FontSubsetCodepointCollector {
    public static func collectUnicodeScalars(from subtitleURLs: [URL]) throws -> Set<UInt32> {
        var combined = ""
        for url in subtitleURLs {
            let text = try String(contentsOf: url, encoding: .utf8)
            combined += text
        }
        let nfkd = combined.decomposedStringWithCompatibilityMapping
        var codepoints = Set<UInt32>()
        codepoints.reserveCapacity(combined.unicodeScalars.count)
        for scalar in combined.unicodeScalars {
            codepoints.insert(scalar.value)
        }
        for scalar in nfkd.unicodeScalars {
            codepoints.insert(scalar.value)
        }
        return codepoints
    }
}

/// Fallback font subsetter used when `Vendor/HarfBuzzSubset.xcframework` is not linked yet.
///
/// Copies validated local game font files cleanly into `outputDirectory` so Matroska font attachments
/// still work without requiring HarfBuzz during fresh-checkout development builds.
public struct PassthroughFontSubsetter: FontSubsetting {
    public init() {}

    public func subsetFonts(
        fontURLs: [URL],
        subtitleURLs: [URL],
        outputDirectory: URL
    ) throws -> [URL] {
        guard !fontURLs.isEmpty, !subtitleURLs.isEmpty else {
            return []
        }
        let fm = FileManager.default
        try fm.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        var outputs: [URL] = []
        outputs.reserveCapacity(fontURLs.count)
        for fontURL in fontURLs {
            let destination = outputDirectory.appendingPathComponent(fontURL.lastPathComponent, isDirectory: false)
            try CharlotteFileOps.copyAtomically(from: fontURL, to: destination)
            outputs.append(destination)
        }
        return outputs
    }
}

/// Native `HarfBuzzSubset.xcframework` font subsetter matching upstream `uharfbuzz` behavior.
public struct HarfBuzzFontSubsetter: FontSubsetting {
    public init() {}

    /// Version string reported by linked `HarfBuzzSubset.xcframework` (or `"unavailable"` when not linked).
    public static var libraryVersion: String {
        guard let ptr = charlotte_hb_version_string() else {
            return "unavailable"
        }
        return String(cString: ptr)
    }

    public func subsetFonts(
        fontURLs: [URL],
        subtitleURLs: [URL],
        outputDirectory: URL
    ) throws -> [URL] {
        guard charlotte_hb_is_available() else {
            throw EngineError.fontSubsettingFailed("HarfBuzzSubset.xcframework is not linked in this build.")
        }
        guard !fontURLs.isEmpty, !subtitleURLs.isEmpty else {
            return []
        }
        let codepoints = Array(try FontSubsetCodepointCollector.collectUnicodeScalars(from: subtitleURLs))
        let fm = FileManager.default
        try fm.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        var outputs: [URL] = []
        outputs.reserveCapacity(fontURLs.count)
        for fontURL in fontURLs {
            var outPtr: UnsafeMutablePointer<UInt8>?
            var outLen: Int = 0
            let status: Int32 = fontURL.path.withCString { cPath in
                codepoints.withUnsafeBufferPointer { cpBuf in
                    charlotte_hb_subset_font_file(
                        cPath,
                        cpBuf.baseAddress,
                        cpBuf.count,
                        &outPtr,
                        &outLen
                    )
                }
            }
            defer {
                if let outPtr {
                    charlotte_hb_free_bytes(outPtr)
                }
            }
            guard status == 0, let outPtr, outLen > 0 else {
                throw EngineError.fontSubsettingFailed(
                    "HarfBuzz subsetting failed for \(fontURL.lastPathComponent) (code \(status))."
                )
            }
            let subsetData = Data(bytes: outPtr, count: outLen)
            let destination = outputDirectory.appendingPathComponent(fontURL.lastPathComponent, isDirectory: false)
            try CharlotteFileOps.writeAtomically(subsetData, to: destination)
            outputs.append(destination)
        }

        return outputs
    }
}

/// Factory selecting `HarfBuzzFontSubsetter` when linked, or `PassthroughFontSubsetter` otherwise.
public enum DefaultFontSubsetter {
    public static var isHarfBuzzLinked: Bool {
        charlotte_hb_is_available()
    }

    public static func makeDefault() -> any FontSubsetting {
        if charlotte_hb_is_available() {
            return HarfBuzzFontSubsetter()
        }
        return PassthroughFontSubsetter()
    }
}

// MARK: - Video Frame Processing Extension Point (`CharlotteGPU` integration)

/// Pixel layout of planar raw frames exchanged between GPU restoration/upscaling and FFmpeg Y4M piping.
public enum VideoPixelFormat: String, Sendable, Equatable, Codable {
    case yuv420p8 = "420"
    case yuv420p10le = "420p10"

    /// Y4M colorspace tag (`C420` or `C420p10`).
    public var y4mChromaTag: String {
        "C\(rawValue)"
    }

    /// Bytes per planar frame for `(width, height)`.
    public func frameByteCount(width: Int, height: Int) -> Int {
        let lumaPixels = width * height
        let chromaPixels = (width / 2) * (height / 2) * 2
        let bytesPerSample = self == .yuv420p10le ? 2 : 1
        return (lumaPixels + chromaPixels) * bytesPerSample
    }
}

/// Stream geometry emitted before raw frames in a `yuv4mpegpipe` stream.
public struct VideoStreamInfo: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let fpsNumerator: Int
    public let fpsDenominator: Int
    public let frameCount: Int
    public let pixelFormat: VideoPixelFormat

    public init(
        width: Int,
        height: Int,
        fpsNumerator: Int = 30,
        fpsDenominator: Int = 1,
        frameCount: Int,
        pixelFormat: VideoPixelFormat = .yuv420p10le
    ) {
        self.width = width
        self.height = height
        self.fpsNumerator = fpsNumerator
        self.fpsDenominator = fpsDenominator
        self.frameCount = frameCount
        self.pixelFormat = pixelFormat
    }

    /// YUV4MPEG2 header line terminated by `\n`.
    public var y4mHeader: Data {
        Data("YUV4MPEG2 W\(width) H\(height) F\(fpsNumerator):\(fpsDenominator) Ip A1:1 \(pixelFormat.y4mChromaTag)\n".utf8)
    }
}

/// Optional animated name card compositing specification passed to a video processor.
public struct CardOverlayJob: Sendable, Equatable {
    public let stem: String
    public let language: SubtitleLanguage
    public let cardsDataDirectory: URL
    public let fontsDirectory: URL
    public let scriptsDirectory: URL
    public let frameRange: Range<Int>
    public let sound: CardSoundDescriptor?

    public init(
        stem: String,
        language: SubtitleLanguage,
        cardsDataDirectory: URL,
        fontsDirectory: URL,
        scriptsDirectory: URL,
        frameRange: Range<Int>,
        sound: CardSoundDescriptor?
    ) {
        self.stem = stem
        self.language = language
        self.cardsDataDirectory = cardsDataDirectory
        self.fontsDirectory = fontsDirectory
        self.scriptsDirectory = scriptsDirectory
        self.frameRange = frameRange
        self.sound = sound
    }
}

/// Request describing a full-clip or section video processing pass (Metal restoration, ArtCNN upscaling,
/// and/or animated name-card compositing).
public struct VideoProcessingRequest: Sendable, Equatable {
    public let sourceVideoURL: URL
    public let applyRestoration: Bool
    public let upscaleHeight: Int?
    public let upscaleModel: UpscaleModel
    public let chromaUpscaleMode: ChromaUpscaleMode
    public let upscalePrecision: UpscalePrecision
    public let frameRange: Range<Int>?
    public let cardOverlay: CardOverlayJob?

    public init(
        sourceVideoURL: URL,
        applyRestoration: Bool,
        upscaleHeight: Int?,
        upscaleModel: UpscaleModel = .r8f64,
        chromaUpscaleMode: ChromaUpscaleMode = .lanczos3,
        upscalePrecision: UpscalePrecision = .fp32,
        frameRange: Range<Int>? = nil,
        cardOverlay: CardOverlayJob? = nil
    ) {
        self.sourceVideoURL = sourceVideoURL
        self.applyRestoration = applyRestoration
        self.upscaleHeight = upscaleHeight
        self.upscaleModel = upscaleModel
        self.chromaUpscaleMode = chromaUpscaleMode
        self.upscalePrecision = upscalePrecision
        self.frameRange = frameRange
        self.cardOverlay = cardOverlay
    }
}

/// Clean `Sendable` async protocol implemented by `CharlotteGPU` (Metal restoration + `MPSGraph` ArtCNN)
/// without creating a circular dependency with `CharlotteEngine`.
public protocol VideoFrameProcessing: Sendable {
    /// Processes frames from `request.sourceVideoURL`, invoking `onHeader` once with the output stream
    /// geometry and `onFrame` sequentially with each planar YUV frame's raw bytes.
    func processVideo(
        request: VideoProcessingRequest,
        ffmpegURL: URL,
        onHeader: @escaping @Sendable (VideoStreamInfo) async throws -> Void,
        onFrame: @escaping @Sendable (_ frameIndex: Int, _ planarYUV: Data) async throws -> Void
    ) async throws
}

// MARK: - Deferred Live Packet Capture Extension Point

/// Live-captured key group matching upstream `MonsieurVerite`'s `CaptureKeyEvent`.
public struct CapturedKeyGroup: Sendable, Equatable, Codable {
    public let videoKey: UInt64?
    public let audioKey: UInt64?
    public let aesKey: String?
    public let parentQuestId: String?
    public let known: Bool
    public let videos: [String]

    public init(
        videoKey: UInt64? = nil,
        audioKey: UInt64? = nil,
        aesKey: String? = nil,
        parentQuestId: String? = nil,
        known: Bool = false,
        videos: [String] = []
    ) {
        self.videoKey = videoKey
        self.audioKey = audioKey
        self.aesKey = aesKey
        self.parentQuestId = parentQuestId
        self.known = known
        self.videos = videos
    }
}

/// Runtime readiness of an optional packet-capture provider.
public enum CaptureAvailability: Sendable, Equatable {
    case unavailable(reason: String)
    case requiresPrivilege(instructions: String)
    case ready
}

/// Deferred extension point for future macOS live packet capture (`libpcap` + optional `SMAppService.daemon`).
public protocol CaptureFeatureProviding: Sendable {
    var availability: CaptureAvailability { get async }
    func startCapture(
        knownCatalog: KeysCatalog,
        legacy: Bool
    ) -> AsyncThrowingStream<CapturedKeyGroup, any Error>
}

/// Audio cue descriptor for an animated name card.
public struct CardSoundDescriptor: Sendable, Equatable, Codable {
    public let fileURL: URL
    public let startSeconds: Double
    public let gain: Double

    public init(fileURL: URL, startSeconds: Double, gain: Double) {
        self.fileURL = fileURL
        self.startSeconds = startSeconds
        self.gain = gain
    }
}
