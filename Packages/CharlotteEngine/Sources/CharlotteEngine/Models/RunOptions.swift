// SPDX-License-Identifier: GPL-3.0-only

import CharlotteResources
import CryptoKit
import Foundation

/// Audio codec options for muxed cutscene audio tracks, matching upstream `stages/hca.py`.
public enum AudioCodec: String, Sendable, Codable, CaseIterable, Hashable {
    case flac
    case opus

    /// Intermediate file extension written by `AudioTranscoder`.
    public var fileExtension: String {
        switch self {
        case .flac: ".flac"
        case .opus: ".mka"
        }
    }

    /// FFmpeg encoder arguments appended after input/filter arguments.
    public var ffmpegEncoderArgs: [String] {
        switch self {
        case .flac:
            ["-sample_fmt", "s16", "-compression_level", "8"]
        case .opus:
            ["-c:a", "libopus", "-b:a", "256k", "-vbr", "on", "-f", "matroska"]
        }
    }
}

/// Luma 2× super-resolution model used when upscaling (`1440p` or `2160p`).
public enum UpscaleModel: String, Sendable, Codable, CaseIterable, Hashable {
    /// Default balanced `ArtCNN_R8F64.onnx` (8 residual blocks, 64 channels, upstream `v3.0.2` parity).
    case r8f64
    /// Optional high-quality `ArtCNN_R16F96.onnx` (16 residual blocks, 96 channels, ~4.4× GPU compute).
    case r16f96

    /// Bundled ONNX filename in `Contents/Resources/Models/`.
    public var fileName: String {
        switch self {
        case .r8f64: "ArtCNN_R8F64.onnx"
        case .r16f96: "ArtCNN_R16F96.onnx"
        }
    }
}

/// Chroma (`U`/`V`) upscaling strategy used when upscaling (`1440p` or `2160p`).
public enum ChromaUpscaleMode: String, Sendable, Codable, CaseIterable, Hashable {
    /// Default MPEG-2 left-sited Metal `Lanczos-3` scaling (fast, overlaps with CPU dithering).
    case lanczos3
    /// Optional 1080p luma-guided `ArtCNN_R8F64_Chroma.onnx` reconstruction with `SMPTE 170M <-> BT.709`
    /// matrix conversion and phase-aligned MPEG-2 left-sited resampling.
    case artcnnR8F64Chroma

    /// Canonical CLI flag value for `--chroma-upscale`.
    public var cliValue: String {
        switch self {
        case .lanczos3: "lanczos3"
        case .artcnnR8F64Chroma: "artcnn"
        }
    }

    /// Bundled ONNX filename when neural chroma reconstruction is enabled, or `nil` for `Lanczos-3`.
    public var modelFileName: String? {
        switch self {
        case .lanczos3: nil
        case .artcnnR8F64Chroma: "ArtCNN_R8F64_Chroma.onnx"
        }
    }
}

/// Floating-point precision mode for Apple Silicon `MPSGraph` ArtCNN upscaling.
public enum UpscalePrecision: String, Sendable, Codable, CaseIterable, Hashable {
    /// Default bit-accurate FP32 GPU execution avoiding 10-bit quantization artifacts.
    case fp32
    /// Opt-in FP16 GPU fast path.
    case fp16
}

/// Video encoder backend used when re-encoding is active.
public enum EncoderMode: String, Sendable, Codable, CaseIterable, Hashable {
    /// Default 10-bit software `libx265` with upstream anime tuning parameters.
    case libx265
    /// Opt-in macOS 27 VideoToolbox hardware HEVC Main10 fast mode.
    case videoToolboxFast
}

/// High-level one-click video quality presets derived directly from ``RunOptions``
/// without storing a redundant persisted field that could drift out of sync.
public enum VideoQualityPreset: String, Sendable, CaseIterable, Hashable {
    /// Source 1080p without Metal restoration (lossless VP9 copy unless hard-sub is active).
    case originalLossless
    /// 2160p + Metal restoration + ArtCNN R8F64 + Lanczos-3 + FP32 + VideoToolbox hardware HEVC.
    case fast4K
    /// Recommended sweet spot: 2160p + Metal restoration + ArtCNN R8F64 + R8F64 Chroma + FP32 + libx265 (CRF 13, medium).
    case balanced4K
    /// Maximum model tier: 2160p + Metal restoration + ArtCNN R16F96 + R8F64 Chroma + FP32 + libx265 (CRF 13, slow).
    case archival4K
    /// Any combination of resolution, filters, models, precision, or encoder settings outside the 4 built-in presets.
    case custom

    /// The 4 selectable presets in UI display order.
    public static let selectablePresets: [VideoQualityPreset] = [
        .originalLossless,
        .fast4K,
        .balanced4K,
        .archival4K,
    ]
}

/// Supported `libx265` speed/compression presets matching upstream `stages/encode.py`.
public enum X265Preset: String, Sendable, Codable, CaseIterable, Hashable {
    case ultrafast
    case superfast
    case veryfast
    case faster
    case fast
    case medium
    case slow
    case slower
    case veryslow
    case placebo

    /// Whether this preset enables the extended upstream effort parameter block (`RunOptions.x265Effort`).
    public var usesEffortParams: Bool {
        switch self {
        case .slow, .slower, .veryslow, .placebo:
            true
        case .ultrafast, .superfast, .veryfast, .faster, .fast, .medium:
            false
        }
    }
}

/// Conversion and encoding configuration with exact upstream `v3.0.2` semantics.
///
/// Notable invariants preserved from upstream `MonsieurVerite/ViewModels/RunOptions.cs`:
/// - `crf == nil` represents `defaultCRF` (`13.0`); storing the default itself normalizes to `nil`.
/// - `preset == nil` represents `defaultPreset` (`.slow`); storing the default normalizes to `nil`.
/// - `x265Params` is tri-state:
///   - `nil`: auto-follow `defaultX265Params(for: effectivePreset)`
///   - `""`: explicit empty string (bare preset; omits built-in tuning)
///   - non-empty string: custom colon-separated `x265` parameters
/// - `effectCards` alone does NOT set `reencodes` (card-only runs splice keyframe-bounded VP9 segments).
public struct RunOptions: Sendable, Equatable, Codable {
    // MARK: - Upstream v3.0.2 Constants

    public static let x265Tuning =
        "keyint=300:min-keyint=30:no-open-gop=1:aq-mode=3:aq-strength=1.0:qcomp=0.6:cbqpoffs=-2:crqpoffs=-2:no-cutree=1:psy-rd=2.0:psy-rdoq=1.7:no-strong-intra-smoothing=1:deblock=-2,-2:no-sao=1"

    public static let x265Effort =
        "ctu=32:ref=5:bframes=8:b-pyramid=1:no-mcstf=1:lookahead-slices=0:rd=4:max-merge=5:rskip=0:b-intra=1:subme=4:no-limit-modes=1:tu-intra-depth=2:tu-inter-depth=2"

    public static let x265ColorTags =
        "colorprim=bt709:transfer=bt709:colormatrix=smpte170m"

    public static let defaultCRF: Double = 13.0
    public static let minCRF: Double = 0.0
    public static let maxCRF: Double = 51.0
    public static let defaultPreset: X265Preset = .slow

    public static let x265EffortPresets: [X265Preset] = [.slow, .slower, .veryslow, .placebo]
    public static let sourceResolution: Int = 1080
    public static let supportedUpscaleHeights: [Int] = [1440, 2160]
    public static let supportedResolutions: [Int] = [sourceResolution, 1440, 2160]

    /// Returns the built-in `x265` tuning string for `preset`.
    public static func defaultX265Params(for preset: X265Preset) -> String {
        preset.usesEffortParams ? "\(x265Tuning):\(x265Effort)" : x265Tuning
    }

    /// Returns the built-in `x265` tuning string for a raw preset name.
    public static func defaultX265Params(forPresetName presetName: String) -> String {
        guard let preset = X265Preset(rawValue: presetName.lowercased()) else {
            return x265Tuning
        }
        return defaultX265Params(for: preset)
    }

    /// Formats a floating-point CRF value with invariant ASCII decimal separator `.`,
    /// matching C# `double.ToString(CultureInfo.InvariantCulture)` (e.g., `13.0` -> `"13"`, `13.5` -> `"13.5"`).
    public static func formatCRF(_ value: Double) -> String {
        let normalized = value == 0 ? 0.0 : value
        if normalized.isFinite && normalized.rounded(.towardZero) == normalized {
            return String(Int64(normalized))
        }
        var text = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), normalized)
        while text.last == "0" {
            text.removeLast()
        }
        if text.last == "." {
            text.removeLast()
        }
        return text
    }

    /// 16-character uppercase SHA-256 fingerprint of the built-in encode defaults.
    ///
    /// Matches upstream `MonsieurVerite/ViewModels/RunOptions.cs:FingerprintDefaults()` bit-for-bit:
    /// `SHA256("<defaultPreset>|<defaultCRF>|<x265Tuning>|<x265Effort>|<effortPresetsCSV>")[..<16]`
    public static let encodeDefaultsFingerprint: String = {
        let crf = formatCRF(defaultCRF)
        let presets = x265EffortPresets.map(\.rawValue).joined(separator: ",")
        let payload = [defaultPreset.rawValue, crf, x265Tuning, x265Effort, presets].joined(separator: "|")
        let digest = SHA256.hash(data: Data(payload.utf8))
        let hex = digest.map { String(format: "%02X", $0) }.joined()
        return String(hex.prefix(16))
    }()

    // MARK: - Stored Properties

    public var defaultAudio: AudioLanguage
    public var defaultSubtitle: SubtitleLanguage
    public var audioCodec: AudioCodec
    public var skipExisting: Bool
    public var flatOutput: Bool
    public var keepIntermediates: Bool
    /// Maps to upstream `--vapoursynth` (native Metal restoration pipeline on macOS).
    public var applyRestoration: Bool
    public var hardSub: Bool
    public var effectCards: Bool
    /// Target upscale height (`nil` = source 1080p, `1440`, or `2160`).
    public var upscaleHeight: Int? {
        didSet {
            upscaleHeight = Self.normalizeUpscaleHeight(upscaleHeight)
        }
    }
    /// Luma ArtCNN model used strictly when `upscales == true` (`1440p` or `2160p`).
    public var upscaleModel: UpscaleModel
    /// Chroma upscaling mode used strictly when `upscales == true` (`1440p` or `2160p`).
    public var chromaUpscaleMode: ChromaUpscaleMode
    public var upscalePrecision: UpscalePrecision
    public var encoderMode: EncoderMode

    /// Explicit CRF departure from `defaultCRF` (`nil` means default `13.0`, clamped to `0...51`).
    public var crf: Double? {
        didSet {
            crf = Self.normalizeCRF(crf)
        }
    }

    /// Explicit preset departure from `defaultPreset` (`nil` means default `.slow`).
    public var preset: X265Preset? {
        didSet {
            preset = Self.normalizePreset(preset)
        }
    }

    /// Tri-state `x265` parameters: `nil` follows preset default, `""` clears tuning to bare preset,
    /// non-empty string supplies custom colon-separated parameters.
    public var x265Params: String?

    // MARK: - Initialization

    public init(
        defaultAudio: AudioLanguage = .ja,
        defaultSubtitle: SubtitleLanguage = .en,
        audioCodec: AudioCodec = .flac,
        skipExisting: Bool = true,
        flatOutput: Bool = false,
        keepIntermediates: Bool = false,
        applyRestoration: Bool = false,
        hardSub: Bool = false,
        effectCards: Bool = true,
        upscaleHeight: Int? = nil,
        upscaleModel: UpscaleModel = .r8f64,
        chromaUpscaleMode: ChromaUpscaleMode = .lanczos3,
        upscalePrecision: UpscalePrecision = .fp32,
        encoderMode: EncoderMode = .libx265,
        crf: Double? = nil,
        preset: X265Preset? = nil,
        x265Params: String? = nil
    ) {
        self.defaultAudio = defaultAudio
        self.defaultSubtitle = defaultSubtitle
        self.audioCodec = audioCodec
        self.skipExisting = skipExisting
        self.flatOutput = flatOutput
        self.keepIntermediates = keepIntermediates
        self.applyRestoration = applyRestoration
        self.hardSub = hardSub
        self.effectCards = effectCards
        self.upscaleHeight = Self.normalizeUpscaleHeight(upscaleHeight)
        self.upscaleModel = upscaleModel
        self.chromaUpscaleMode = chromaUpscaleMode
        self.upscalePrecision = upscalePrecision
        self.encoderMode = encoderMode
        self.crf = Self.normalizeCRF(crf)
        self.preset = Self.normalizePreset(preset)
        self.x265Params = x265Params
    }

    // MARK: - Computed Properties

    /// Target output height (`1080`, `1440`, or `2160`).
    public var resolution: Int {
        get { upscaleHeight ?? Self.sourceResolution }
        set { upscaleHeight = newValue == Self.sourceResolution ? nil : Self.normalizeUpscaleHeight(newValue) }
    }

    public var upscales: Bool {
        upscaleHeight != nil
    }

    /// Whether full video re-encoding is active.
    ///
    /// Name cards are intentionally excluded because card-only runs splice only the card's
    /// keyframe-bounded VP9 segment without running `libx265`.
    public var reencodes: Bool {
        applyRestoration || hardSub || upscales
    }

    /// Effective CRF (`crf ?? defaultCRF`), clamping writes to `0...51` and storing `nil` on default.
    public var effectiveCRF: Double {
        get { crf ?? Self.defaultCRF }
        set { crf = Self.normalizeCRF(newValue) }
    }

    /// Effective `x265` preset (`preset ?? defaultPreset`), storing `nil` when set to the default.
    public var effectivePreset: X265Preset {
        get { preset ?? Self.defaultPreset }
        set { preset = Self.normalizePreset(newValue) }
    }

    /// Multiline editor representation of `x265Params` (one option per line), matching `MonsieurVerite`.
    ///
    /// - Reading when `x265Params == nil` returns the default tuning for `effectivePreset`.
    /// - Writing trims whitespace/CR/LF per line, removes empty lines, joins with `:`, and stores
    ///   `nil` if the result matches `defaultX265Params(for: effectivePreset)` (or `""` if cleared).
    public var x265ParamLines: String {
        get {
            (x265Params ?? Self.defaultX265Params(for: effectivePreset))
                .replacingOccurrences(of: ":", with: "\n")
        }
        set {
            // Normalize CRLF/CR before splitting because Swift treats "\r\n" as a single grapheme cluster.
            let normalized = newValue
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            let lines = normalized
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let joined = lines.joined(separator: ":")
            let defaultForPreset = Self.defaultX265Params(for: effectivePreset)
            x265Params = joined == defaultForPreset ? nil : joined
        }
    }

    /// Effective `x265` parameters passed before color tags (`""` for bare preset).
    public var effectiveX265Params: String {
        x265Params ?? Self.defaultX265Params(for: effectivePreset)
    }

    /// Derived one-click video quality preset matching the current video/encoding parameters.
    ///
    /// Orthogonal content overlay flags (`hardSub`, `effectCards`) and audio/subtitle settings
    /// do not affect preset classification.
    public var videoQualityPreset: VideoQualityPreset {
        if !applyRestoration && upscaleHeight == nil {
            return .originalLossless
        }
        guard applyRestoration, upscaleHeight == 2160, upscalePrecision == .fp32, crf == nil else {
            return .custom
        }
        switch (upscaleModel, chromaUpscaleMode, encoderMode) {
        case (.r8f64, .lanczos3, .videoToolboxFast):
            return .fast4K
        case (.r8f64, .artcnnR8F64Chroma, .libx265) where preset == .medium && x265Params == nil:
            return .balanced4K
        case (.r16f96, .artcnnR8F64Chroma, .libx265) where preset == nil && x265Params == nil:
            return .archival4K
        default:
            return .custom
        }
    }

    /// Applies one of the 4 built-in video quality presets while preserving orthogonal content
    /// overlay flags (`hardSub`, `effectCards`) and audio/subtitle/output preferences.
    public mutating func apply(_ qualityPreset: VideoQualityPreset) {
        switch qualityPreset {
        case .originalLossless:
            applyRestoration = false
            upscaleHeight = nil
        case .fast4K:
            applyRestoration = true
            upscaleHeight = 2160
            upscaleModel = .r8f64
            chromaUpscaleMode = .lanczos3
            upscalePrecision = .fp32
            encoderMode = .videoToolboxFast
            crf = nil
            preset = nil
            x265Params = nil
        case .balanced4K:
            applyRestoration = true
            upscaleHeight = 2160
            upscaleModel = .r8f64
            chromaUpscaleMode = .artcnnR8F64Chroma
            upscalePrecision = .fp32
            encoderMode = .libx265
            crf = nil
            preset = .medium
            x265Params = nil
        case .archival4K:
            applyRestoration = true
            upscaleHeight = 2160
            upscaleModel = .r16f96
            chromaUpscaleMode = .artcnnR8F64Chroma
            upscalePrecision = .fp32
            encoderMode = .libx265
            crf = nil
            preset = nil
            x265Params = nil
        case .custom:
            break
        }
    }

    /// Formats `RunOptions` into `charlotte-cli` arguments with exact upstream parity.
    public func toCLIArguments() -> [String] {
        var args: [String] = [
            "--default-audio", defaultAudio.rawValue,
            "--default-sub", defaultSubtitle.rawValue,
            "--audio-codec", audioCodec.rawValue,
        ]

        if keepIntermediates {
            args.append("--no-cleanup")
        }
        if skipExisting {
            args.append("--skip-existing")
        }
        if flatOutput {
            args.append("--flat")
        }
        if applyRestoration {
            args.append("--vapoursynth")
        }
        if hardSub {
            args.append("--hard-sub")
        }
        if effectCards {
            args.append("--effect-cards")
        }
        if let height = upscaleHeight {
            args.append("--upscale")
            args.append(String(height))
            if upscaleModel != .r8f64 {
                args.append("--upscale-model")
                args.append(upscaleModel.rawValue)
            }
            if chromaUpscaleMode != .lanczos3 {
                args.append("--chroma-upscale")
                args.append(chromaUpscaleMode.cliValue)
            }
        }
        if reencodes {
            args.append("--crf")
            args.append(Self.formatCRF(effectiveCRF))
            args.append("--preset")
            args.append(effectivePreset.rawValue)
            if let x265Params {
                args.append("--x265-params")
                args.append(x265Params)
            }
        }
        return args
    }

    // MARK: - Codable

    private enum CodingKeys: String, CodingKey {
        case defaultAudio
        case defaultSubtitle
        case audioCodec
        case skipExisting
        case flatOutput
        case keepIntermediates
        case applyRestoration
        case hardSub
        case effectCards
        case upscaleHeight
        case upscaleModel
        case chromaUpscaleMode
        case upscalePrecision
        case encoderMode
        case crf
        case preset
        case x265Params
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaultAudio = (try? container.decodeIfPresent(AudioLanguage.self, forKey: .defaultAudio)) ?? .ja
        let defaultSubtitle = (try? container.decodeIfPresent(SubtitleLanguage.self, forKey: .defaultSubtitle)) ?? .en
        let audioCodec = (try? container.decodeIfPresent(AudioCodec.self, forKey: .audioCodec)) ?? .flac
        let skipExisting = (try? container.decodeIfPresent(Bool.self, forKey: .skipExisting)) ?? true
        let flatOutput = (try? container.decodeIfPresent(Bool.self, forKey: .flatOutput)) ?? false
        let keepIntermediates = (try? container.decodeIfPresent(Bool.self, forKey: .keepIntermediates)) ?? false
        let applyRestoration = (try? container.decodeIfPresent(Bool.self, forKey: .applyRestoration)) ?? false
        let hardSub = (try? container.decodeIfPresent(Bool.self, forKey: .hardSub)) ?? false
        let effectCards = (try? container.decodeIfPresent(Bool.self, forKey: .effectCards)) ?? true
        let rawHeight = try? container.decodeIfPresent(Int.self, forKey: .upscaleHeight)
        let upscaleModel = (try? container.decodeIfPresent(UpscaleModel.self, forKey: .upscaleModel)) ?? .r8f64
        let chromaUpscaleMode = (try? container.decodeIfPresent(ChromaUpscaleMode.self, forKey: .chromaUpscaleMode)) ?? .lanczos3
        let upscalePrecision = (try? container.decodeIfPresent(UpscalePrecision.self, forKey: .upscalePrecision)) ?? .fp32
        let encoderMode = (try? container.decodeIfPresent(EncoderMode.self, forKey: .encoderMode)) ?? .libx265
        let rawCRF = try? container.decodeIfPresent(Double.self, forKey: .crf)
        let rawPreset: X265Preset?
        if let decodedPreset = try? container.decodeIfPresent(X265Preset.self, forKey: .preset) {
            rawPreset = decodedPreset
        } else if let rawPresetString = try? container.decodeIfPresent(String.self, forKey: .preset),
                  !rawPresetString.isEmpty {
            rawPreset = X265Preset(rawValue: rawPresetString.lowercased())
        } else {
            rawPreset = nil
        }
        let x265Params = try? container.decodeIfPresent(String.self, forKey: .x265Params)

        self.init(
            defaultAudio: defaultAudio,
            defaultSubtitle: defaultSubtitle,
            audioCodec: audioCodec,
            skipExisting: skipExisting,
            flatOutput: flatOutput,
            keepIntermediates: keepIntermediates,
            applyRestoration: applyRestoration,
            hardSub: hardSub,
            effectCards: effectCards,
            upscaleHeight: rawHeight,
            upscaleModel: upscaleModel,
            chromaUpscaleMode: chromaUpscaleMode,
            upscalePrecision: upscalePrecision,
            encoderMode: encoderMode,
            crf: rawCRF,
            preset: rawPreset,
            x265Params: x265Params
        )
    }

    // MARK: - Private Normalization

    private static func normalizeCRF(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        let clamped = min(max(value, minCRF), maxCRF)
        return clamped == defaultCRF ? nil : clamped
    }

    private static func normalizePreset(_ value: X265Preset?) -> X265Preset? {
        guard let value, value != defaultPreset else { return nil }
        return value
    }

    private static func normalizeUpscaleHeight(_ value: Int?) -> Int? {
        guard let value, supportedUpscaleHeights.contains(value) else { return nil }
        return value
    }
}
