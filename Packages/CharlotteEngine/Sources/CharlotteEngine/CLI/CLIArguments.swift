// SPDX-License-Identifier: GPL-3.0-only

import CharlotteResources
import Foundation

/// Execution mode parsed from `charlotte-cli` arguments.
public enum CLIMode: Sendable, Equatable {
    case version
    case help
    case probe
    case crack
    case process
}

/// Validated invocation produced by ``CLIArgumentParser``.
public struct CLIConfiguration: Sendable, Equatable {
    public let mode: CLIMode
    public let inputPaths: [URL]
    public let outputDirectory: URL
    public let options: RunOptions
    public let manualKey: String?
    public let jsonOutput: Bool
    public let languageOverride: String?

    public init(
        mode: CLIMode,
        inputPaths: [URL],
        outputDirectory: URL,
        options: RunOptions,
        manualKey: String?,
        jsonOutput: Bool,
        languageOverride: String?
    ) {
        self.mode = mode
        self.inputPaths = inputPaths
        self.outputDirectory = outputDirectory
        self.options = options
        self.manualKey = manualKey
        self.jsonOutput = jsonOutput
        self.languageOverride = languageOverride
    }
}

/// Errors thrown while parsing or validating `charlotte-cli` arguments.
public enum CLIParseError: Error, Sendable, Equatable, LocalizedError {
    case unknownFlag(String)
    case missingValue(flag: String)
    case unexpectedValue(flag: String, value: String)
    case invalidChoice(flag: String, value: String, allowed: [String])
    case invalidNumber(flag: String, value: String)
    case outOfRange(flag: String, value: Double, min: Double, max: Double)
    case conflictingFlags(flag: String, other: String)
    case missingInputs
    case notUSMFile(path: String)
    case noUSMInDirectory(path: String)
    case pathNotFound(path: String)
    case keyWithMultipleFiles

    public var errorDescription: String? {
        switch self {
        case .unknownFlag(let flag):
            "Unknown option: \(flag)"
        case .missingValue(let flag):
            "Option \(flag) requires a value."
        case .unexpectedValue(let flag, let value):
            "Boolean option \(flag) does not accept a value ('\(value)')."
        case .invalidChoice(let flag, let value, let allowed):
            "Invalid value '\(value)' for \(flag). Must be one of: \(allowed.joined(separator: ", "))"
        case .invalidNumber(let flag, let value):
            "Invalid numeric value '\(value)' for \(flag)."
        case .outOfRange(let flag, let value, let min, let max):
            "Value \(RunOptions.formatCRF(value)) for \(flag) must be between \(RunOptions.formatCRF(min)) and \(RunOptions.formatCRF(max))."
        case .conflictingFlags(let flag, let other):
            "\(flag) cannot be combined with \(other)."
        case .missingInputs:
            "No .usm input files provided."
        case .notUSMFile(let path):
            "Not a .usm file: \(path)"
        case .noUSMInDirectory(let path):
            "No .usm files found in folder: \(path)"
        case .pathNotFound(let path):
            "Not a valid file or folder: \(path)"
        case .keyWithMultipleFiles:
            "--key is only valid with a single input file."
        }
    }
}

/// Pure Swift CLI argument parser matching upstream `main.py` flags, short aliases, and conflict rules.
public enum CLIArgumentParser {
    /// Usage help text printed for `--help` / `-h`.
    public static let usageText: String = """
    Usage: charlotte-cli [OPTIONS] [USM_PATHS...]

    Decrypts Genshin Impact .usm cutscene files and muxes them into .mkv.

    Options:
      -o,  --output <DIR>              Output folder (default: output)
      -f,  --flat                      Write each .mkv directly into the output folder
      -se, --skip-existing             Skip files whose .mkv already exists
      -nc, --no-cleanup                Keep intermediate .ivf, .hca, and .ass files
      -ac, --audio-codec <flac|opus>   Audio codec for muxed tracks (default: flac)
      -da, --default-audio <LANG>      Default audio language: ja|en|zh|ko (default: ja)
      -ds, --default-sub <LANG>        Default subtitle language (default: EN)
      -k,  --key <KEY>                 Manual key for a single USM (decimal or audioKey:aesKey)
      -vs, --vapoursynth               Apply native Metal video restoration and re-encode
      -hs, --hard-sub                  Burn default subtitle into video and re-encode
      -ec, --effect-cards              Render animated name cards when available
      -up, --upscale <1440|2160>       Upscale video with ArtCNN and re-encode (disabled at 1080p)
      --upscale-model <r8f64|r16f96>   Luma ArtCNN model when upscaling (default: r8f64)
      --chroma-upscale <lanczos3|artcnn>
                                       Chroma upscaling mode when upscaling (default: lanczos3)
      -crf, --crf <0..51>              x265 CRF quality value (default: 13)
      -preset, --preset <PRESET>       x265 preset (default: slow)
      -x265, --x265-params <PARAMS>    Custom colon-separated x265 parameters ("" for bare preset)
      --upscale-precision <fp32|fp16>  ArtCNN GPU precision mode (default: fp32)
      --encoder-mode <libx265|videotoolbox>
                                       Video encoder backend (default: libx265)
      -p,  --probe                     Check key and local subtitle availability without demuxing
      -c,  --crack                     Recover pre-7.1 decryption keys offline without demuxing
      -json, --json                    Emit NDJSON events on stdout
      --lang <LOCALE>                  Override output language (e.g. en-US, zh-CN, ja-JP)
      -v,  --version                   Display Charlotte's current version and exit
      -h,  --help                      Show this help message and exit

    Recommended 4K Combinations:
      Fast 4K:      -vs -up 2160 --encoder-mode videotoolbox
      Balanced 4K:  -vs -up 2160 --chroma-upscale artcnn -preset medium
      Archival 4K:  -vs -up 2160 --upscale-model r16f96 --chroma-upscale artcnn
    """

    /// Parses raw command-line arguments (excluding argv[0]).
    public static func parse(
        arguments: [String],
        currentDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
        resolveInputsOnDisk: Bool = true
    ) throws -> CLIConfiguration {
        var rawInputs: [String] = []
        var outputPath = "output"
        var flat = false
        var skipExisting = false
        var noCleanup = false
        var audioCodec: AudioCodec = .flac
        var defaultAudio: AudioLanguage = .ja
        var defaultSubtitle: SubtitleLanguage = .en
        var manualKey: String?
        var vapoursynth = false
        var hardSub = false
        var effectCards = false
        var upscaleHeight: Int?
        var upscaleModel: UpscaleModel = .r8f64
        var chromaUpscaleMode: ChromaUpscaleMode = .lanczos3
        var upscalePrecision: UpscalePrecision = .fp32
        var encoderMode: EncoderMode = .libx265
        var crf: Double?
        var preset: X265Preset?
        var x265Params: String?
        var probe = false
        var crack = false
        var jsonOutput = false
        var languageOverride: String?
        var showVersion = false
        var showHelp = false

        var index = 0
        var literalOnly = false

        func takeValue(for flag: String, inlineValue: String?) throws -> String {
            if let inlineValue {
                return inlineValue
            }
            guard index + 1 < arguments.count else {
                throw CLIParseError.missingValue(flag: flag)
            }
            index += 1
            return arguments[index]
        }

        func rejectInlineValue(for flag: String, inlineValue: String?) throws {
            if let inlineValue {
                throw CLIParseError.unexpectedValue(flag: flag, value: inlineValue)
            }
        }

        while index < arguments.count {
            let arg = arguments[index]
            if literalOnly {
                rawInputs.append(arg)
                index += 1
                continue
            }
            if arg == "--" {
                literalOnly = true
                index += 1
                continue
            }

            if arg.hasPrefix("-") && arg != "-" {
                let flag: String
                let inlineValue: String?
                if let eq = arg.firstIndex(of: "=") {
                    flag = String(arg[..<eq])
                    inlineValue = String(arg[arg.index(after: eq)...])
                } else {
                    flag = arg
                    inlineValue = nil
                }

                switch flag {
                case "-v", "--version":
                    try rejectInlineValue(for: flag, inlineValue: inlineValue)
                    showVersion = true
                case "-h", "--help":
                    try rejectInlineValue(for: flag, inlineValue: inlineValue)
                    showHelp = true
                case "-p", "--probe":
                    try rejectInlineValue(for: flag, inlineValue: inlineValue)
                    probe = true
                case "-c", "--crack":
                    try rejectInlineValue(for: flag, inlineValue: inlineValue)
                    crack = true
                case "-f", "--flat":
                    try rejectInlineValue(for: flag, inlineValue: inlineValue)
                    flat = true
                case "-se", "--skip-existing":
                    try rejectInlineValue(for: flag, inlineValue: inlineValue)
                    skipExisting = true
                case "-nc", "--no-cleanup":
                    try rejectInlineValue(for: flag, inlineValue: inlineValue)
                    noCleanup = true
                case "-vs", "--vapoursynth":
                    try rejectInlineValue(for: flag, inlineValue: inlineValue)
                    vapoursynth = true
                case "-hs", "--hard-sub":
                    try rejectInlineValue(for: flag, inlineValue: inlineValue)
                    hardSub = true
                case "-ec", "--effect-cards":
                    try rejectInlineValue(for: flag, inlineValue: inlineValue)
                    effectCards = true
                case "-json", "--json":
                    try rejectInlineValue(for: flag, inlineValue: inlineValue)
                    jsonOutput = true
                case "-o", "--output":
                    outputPath = try takeValue(for: flag, inlineValue: inlineValue)
                case "-k", "--key":
                    manualKey = try takeValue(for: flag, inlineValue: inlineValue)
                case "--lang":
                    languageOverride = try takeValue(for: flag, inlineValue: inlineValue)
                case "-ac", "--audio-codec":
                    let raw = try takeValue(for: flag, inlineValue: inlineValue).lowercased()
                    guard let parsed = AudioCodec(rawValue: raw) else {
                        throw CLIParseError.invalidChoice(
                            flag: flag,
                            value: raw,
                            allowed: AudioCodec.allCases.map(\.rawValue)
                        )
                    }
                    audioCodec = parsed
                case "-da", "--default-audio":
                    let raw = try takeValue(for: flag, inlineValue: inlineValue).lowercased()
                    guard let parsed = AudioLanguage(rawValue: raw) else {
                        throw CLIParseError.invalidChoice(
                            flag: flag,
                            value: raw,
                            allowed: AudioLanguage.allCases.map(\.rawValue)
                        )
                    }
                    defaultAudio = parsed
                case "-ds", "--default-sub":
                    let raw = try takeValue(for: flag, inlineValue: inlineValue).uppercased()
                    guard let parsed = SubtitleLanguage(rawValue: raw) else {
                        throw CLIParseError.invalidChoice(
                            flag: flag,
                            value: raw,
                            allowed: SubtitleLanguage.allCases.map { $0.rawValue.lowercased() }
                        )
                    }
                    defaultSubtitle = parsed
                case "-up", "--upscale":
                    let raw = try takeValue(for: flag, inlineValue: inlineValue)
                    guard let h = Int(raw), RunOptions.supportedUpscaleHeights.contains(h) else {
                        throw CLIParseError.invalidChoice(flag: flag, value: raw, allowed: ["1440", "2160"])
                    }
                    upscaleHeight = h
                case "--upscale-model":
                    let raw = try takeValue(for: flag, inlineValue: inlineValue).lowercased()
                    guard let parsed = UpscaleModel(rawValue: raw) else {
                        throw CLIParseError.invalidChoice(
                            flag: flag,
                            value: raw,
                            allowed: UpscaleModel.allCases.map(\.rawValue)
                        )
                    }
                    upscaleModel = parsed
                case "--chroma-upscale":
                    let raw = try takeValue(for: flag, inlineValue: inlineValue).lowercased()
                    switch raw {
                    case "lanczos3", "lanczos":
                        chromaUpscaleMode = .lanczos3
                    case "artcnn", "artcnnr8f64chroma", "r8f64_chroma", "r8f64-chroma":
                        chromaUpscaleMode = .artcnnR8F64Chroma
                    default:
                        throw CLIParseError.invalidChoice(
                            flag: flag,
                            value: raw,
                            allowed: ["lanczos3", "artcnn"]
                        )
                    }
                case "--upscale-precision":
                    let raw = try takeValue(for: flag, inlineValue: inlineValue).lowercased()
                    guard let parsed = UpscalePrecision(rawValue: raw) else {
                        throw CLIParseError.invalidChoice(
                            flag: flag,
                            value: raw,
                            allowed: UpscalePrecision.allCases.map(\.rawValue)
                        )
                    }
                    upscalePrecision = parsed
                case "--encoder-mode":
                    let raw = try takeValue(for: flag, inlineValue: inlineValue).lowercased()
                    switch raw {
                    case "libx265":
                        encoderMode = .libx265
                    case "videotoolbox", "videotoolboxfast":
                        encoderMode = .videoToolboxFast
                    default:
                        throw CLIParseError.invalidChoice(
                            flag: flag,
                            value: raw,
                            allowed: ["libx265", "videotoolbox"]
                        )
                    }
                case "-crf", "--crf":
                    let raw = try takeValue(for: flag, inlineValue: inlineValue)
                    guard let value = Double(raw), value.isFinite else {
                        throw CLIParseError.invalidNumber(flag: flag, value: raw)
                    }
                    guard value >= RunOptions.minCRF && value <= RunOptions.maxCRF else {
                        throw CLIParseError.outOfRange(
                            flag: flag,
                            value: value,
                            min: RunOptions.minCRF,
                            max: RunOptions.maxCRF
                        )
                    }
                    crf = value
                case "-preset", "--preset":
                    let raw = try takeValue(for: flag, inlineValue: inlineValue).lowercased()
                    guard let parsed = X265Preset(rawValue: raw) else {
                        throw CLIParseError.invalidChoice(
                            flag: flag,
                            value: raw,
                            allowed: X265Preset.allCases.map(\.rawValue)
                        )
                    }
                    preset = parsed
                case "-x265", "--x265-params":
                    x265Params = try takeValue(for: flag, inlineValue: inlineValue)
                default:
                    throw CLIParseError.unknownFlag(flag)
                }
            } else {
                rawInputs.append(arg)
            }

            index += 1
        }

        let resolvedOutput = URL(
            fileURLWithPath: (outputPath as NSString).expandingTildeInPath,
            isDirectory: true,
            relativeTo: currentDirectory
        ).standardizedFileURL

        let options = RunOptions(
            defaultAudio: defaultAudio,
            defaultSubtitle: defaultSubtitle,
            audioCodec: audioCodec,
            skipExisting: skipExisting,
            flatOutput: flat,
            keepIntermediates: noCleanup,
            applyRestoration: vapoursynth,
            hardSub: hardSub,
            effectCards: effectCards,
            upscaleHeight: upscaleHeight,
            upscaleModel: upscaleModel,
            chromaUpscaleMode: chromaUpscaleMode,
            upscalePrecision: upscalePrecision,
            encoderMode: encoderMode,
            crf: crf,
            preset: preset,
            x265Params: x265Params
        )

        if showHelp {
            return CLIConfiguration(
                mode: .help,
                inputPaths: [],
                outputDirectory: resolvedOutput,
                options: options,
                manualKey: nil,
                jsonOutput: jsonOutput,
                languageOverride: languageOverride
            )
        }

        if showVersion {
            return CLIConfiguration(
                mode: .version,
                inputPaths: [],
                outputDirectory: resolvedOutput,
                options: options,
                manualKey: nil,
                jsonOutput: jsonOutput,
                languageOverride: languageOverride
            )
        }

        if crack && (probe || manualKey != nil) {
            throw CLIParseError.conflictingFlags(flag: "--crack", other: probe ? "--probe" : "--key")
        }
        if probe && manualKey != nil {
            throw CLIParseError.conflictingFlags(flag: "--probe", other: "--key")
        }

        let resolvedInputs: [URL]
        if resolveInputsOnDisk {
            resolvedInputs = try collectUSMFiles(from: rawInputs, relativeTo: currentDirectory)
        } else {
            guard !rawInputs.isEmpty else {
                throw CLIParseError.missingInputs
            }
            resolvedInputs = rawInputs.map {
                URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, relativeTo: currentDirectory)
                    .standardizedFileURL
            }
        }

        if manualKey != nil && resolvedInputs.count > 1 {
            throw CLIParseError.keyWithMultipleFiles
        }

        let mode: CLIMode = crack ? .crack : (probe ? .probe : .process)
        return CLIConfiguration(
            mode: mode,
            inputPaths: resolvedInputs,
            outputDirectory: resolvedOutput,
            options: options,
            manualKey: manualKey,
            jsonOutput: jsonOutput,
            languageOverride: languageOverride
        )
    }

    /// Resolves input paths (files or directories) into an ordered, deduplicated list of `.usm` URLs,
    /// matching upstream `main.py:collect_files()`.
    public static func collectUSMFiles(
        from rawPaths: [String],
        relativeTo baseDirectory: URL
    ) throws -> [URL] {
        guard !rawPaths.isEmpty else {
            throw CLIParseError.missingInputs
        }

        let fm = FileManager.default
        var collected: [URL] = []
        var seen = Set<URL>()

        for raw in rawPaths {
            let expanded = (raw as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded, relativeTo: baseDirectory).standardizedFileURL
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
                throw CLIParseError.pathNotFound(path: raw)
            }

            if !isDir.boolValue {
                guard url.pathExtension.lowercased() == "usm" else {
                    throw CLIParseError.notUSMFile(path: raw)
                }
                if seen.insert(url).inserted {
                    collected.append(url)
                }
            } else {
                let entries = (try? fm.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                )) ?? []
                let usms = entries
                    .filter { $0.pathExtension.lowercased() == "usm" }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                guard !usms.isEmpty else {
                    throw CLIParseError.noUSMInDirectory(path: raw)
                }
                for file in usms {
                    let standardized = file.standardizedFileURL
                    if seen.insert(standardized).inserted {
                        collected.append(standardized)
                    }
                }
            }
        }

        return collected
    }
}
