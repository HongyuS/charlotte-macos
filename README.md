# Charlotte for macOS (`charlotte-macos`)

> **Status: Work in Progress** — Early development. Architecture and repository scaffolding are in place; prebuilt releases are not yet available.

A native macOS port of [`The-Steambird/charlotte`](https://github.com/The-Steambird/charlotte) (targeting `v3.0.2` functional parity) and its desktop interface [`The-Steambird/MonsieurVerite`](https://github.com/The-Steambird/MonsieurVerite), built strictly for **macOS 27.0+ on Apple Silicon (`arm64`)** using **Pure Swift 6, AppKit, Metal / `MPSGraph`, and Rust**.

Charlotte losslessly converts Genshin Impact `.usm` cutscene files into playable `.mkv` videos with multi-language audio tracks, game-accurate styled subtitles, animated name cards, and optional restoration and upscaling — redesigned as a lightweight, self-contained macOS application following the macOS 27 Apple Human Interface Guidelines.

## Architecture Highlights

- **macOS 27 Apple Silicon Native**: Targets `macOS 27.0+` (`arm64` only) with zero Intel (`x86_64`) or legacy OS compromises.
- **Pure Swift 6 + AppKit UI**: Native `NSWindow`, `NSSplitViewController`, `NSTableView`, full-height Inspector, collapsible Log pane, and unified `NSToolbar` built for smooth 120 Hz scrolling across large cutscene queues, decoupled Inspector selection and batch checkmarks, and full upstream `v3.0.2` status fidelity (including `Not encoded` fallback reporting).
- **Native GPU Compute (No Python, No VapourSynth, No JIT)**:
  - **Super-resolution**: Runs MIT-licensed `ArtCNN_R8F64.onnx` weights directly on Apple Silicon GPU via **Metal + `MPSGraph`** (`FP32` default with automatic `32px`-overlap 2×2 tiling on lower-RAM Macs, plus optional `FP16`).
  - **Video restoration**: Custom Metal compute shaders verified by Golden-Frame visual parity checks against upstream `charlotte v3.0.2`.
  - **Animated name cards**: Consolidated Rust static library (`libcharlotte_cards.a`) called cleanly over a C ABI.
  - **Encoding & font subsetting**: CI-built minimal static `arm64` `ffmpeg` (with VP9 decoding, CoreText `libass`, 10-bit `libx265` default, runtime `-timestamp_scale` probing, and optional macOS 27 VideoToolbox fast mode) plus FreeType-free `HarfBuzzSubset.xcframework` — zero local C/C++ compilation for contributors and zero Hardened Runtime JIT exemptions.
- **Zero Bundled Game Assets**: Neither this repository nor distributed `.app` bundles embed proprietary game assets, cutscene files, or game fonts. Name-card data, key catalogs, and community subtitles are fetched on demand at runtime into `~/Library/Application Support/Charlotte/` with SHA-256 verification, while game fonts (`ja-jp.ttf`, `zh-cn.ttf`) are discovered strictly from the user's local Genshin Impact installation (`GenshinImpact_Data` / `YuanShen_Data`) and validated via CoreText family names.
- **Headless CLI & Deferred Key Capture**: A companion `charlotte-cli` shares the same Swift engine core; live packet capture is planned as a subsequent milestone via `libpcap` and an optional notarized `SMAppService.daemon` helper.

Read [`docs/architecture.md`](docs/architecture.md) for the full design overview and roadmap.

## Development Prerequisites

- **macOS 27.0+** on **Apple Silicon (`arm64`)**
- **Xcode 27.3+**
- **Rust (`cargo`)** (for building `libcharlotte_cards.a`)
- **XcodeGen** (for generating the Xcode project from `project.yml`)
- **Git**

After cloning, export Xcode's built-in agent skills locally (gitignored to respect Apple's SDK license):

```bash
xcrun agent skills export --output-dir .agents/skills --replace-existing
```

For local Developer ID signing, copy [`Config/LocalSigning.xcconfig.example`](Config/LocalSigning.xcconfig.example) to gitignored `Config/LocalSigning.xcconfig` and fill in your local Team ID and signing identity.

## Documentation

- [`docs/architecture.md`](docs/architecture.md) — System architecture, media/GPU pipeline, compliance model, and roadmap
- [`CONTRIBUTING.md`](CONTRIBUTING.md) — Development setup, style conventions, and pull request guidelines
- [`AGENTS.md`](AGENTS.md) — Engineering standards and contributor guidelines for human and AI workflows
- [`.agents/README.md`](.agents/README.md) — Exporting and refreshing Xcode's official built-in skills
- [`SECURITY.md`](SECURITY.md) — Responsible vulnerability disclosure policy
- [`LICENSE`](LICENSE) — GNU General Public License v3.0

## Attribution & Credits

`charlotte-macos` is an independent macOS port inspired by and building upon the work of:

- [`The-Steambird/charlotte`](https://github.com/The-Steambird/charlotte) — Upstream cutscene decryption, subtitle styling, name-card rendering, and video processing pipeline
- [`The-Steambird/MonsieurVerite`](https://github.com/The-Steambird/MonsieurVerite) — Upstream Windows desktop interface for Charlotte
- Upstream ecosystem projects credited by Charlotte, including [`GI-cutscenes`](https://github.com/ToaHartor/GI-cutscenes), [`Dimbreath/animegamedata2`](https://gitlab.com/Dimbreath/animegamedata2), and [`ArtCNN`](https://github.com/Artoriuz/ArtCNN)

## License

This program is free software: you can redistribute it and/or modify it under the terms of the **GNU General Public License, version 3** as published by the Free Software Foundation (`GPL-3.0-only`). See [`LICENSE`](LICENSE) for the full text.

## Disclaimer

This tool is intended for educational and archival purposes to preserve already released game content that you own or have local access to. It is not affiliated with or endorsed by HoYoverse / miHoYo.
