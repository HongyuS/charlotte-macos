# Third-Party Licenses & Attribution

**Charlotte for macOS (`charlotte-macos`)** is free software licensed under the **GNU General Public License, version 3 (`GPL-3.0-only`)**. See [`../LICENSE`](../LICENSE) for the full license text.

This document records upstream attributions, GPL-3.0 compatibility elections, third-party component licenses, and Corresponding Source fulfillment rules for distributed binaries.

> **Disclaimer:** Charlotte for macOS is an independent open-source project intended for educational and archival use with locally owned or accessible media. It is not affiliated with, sponsored by, or endorsed by HoYoverse / miHoYo. Neither this repository nor distributed `.app` bundles embed proprietary game cutscenes, textures, audio, decryption key tables, subtitles, or game fonts.

---

## Upstream Origins (GPL-3.0 §5(a) Attribution)

`charlotte-macos` is a native macOS port derived from and inspired by the following GNU GPL v3.0 projects:

| Project | Upstream Repository | License | Scope |
|---|---|---|---|
| **Charlotte** | [`The-Steambird/charlotte`](https://github.com/The-Steambird/charlotte) | `GPL-3.0-only` | Cutscene demux/decryption, HCA audio handling, subtitle styling, animated name-card rendering, video restoration pipeline, localization strings, and Monsieur Verite app icon artwork (`lunarmint`) |
| **MonsieurVerite** | [`The-Steambird/MonsieurVerite`](https://github.com/The-Steambird/MonsieurVerite) | `GPL-3.0-only` | Desktop queue workflow, run options semantics, and UI localization strings |

All files ported or adapted from upstream preserve upstream attributions and record modifications under GPL-3.0.

---

## Third-Party Components

Every dependency linked into or distributed alongside `charlotte-macos` has been audited for **GPL-3.0-only** compatibility.

### Application & Model Components

| Component | License | Usage in `charlotte-macos` | Required Notices & Notes |
|---|---|---|---|
| **Monsieur Verite Icon Artwork (`App/Resources/AppIcon.icon/`)** | `GPL-3.0-only` | Native macOS 27 Liquid Glass app icon adapted from upstream `docs/imgs/logo.png` | Original stylized illustration by `lunarmint` in [`The-Steambird/charlotte`](https://github.com/The-Steambird/charlotte) (`a0be002`). Not an extracted game asset; preserved under `GPL-3.0-only` with upstream attribution. |
| **ArtCNN (`ArtCNN_R8F64.onnx`, `ArtCNN_R16F96.onnx`, `ArtCNN_R8F64_Chroma.onnx`)** | `MIT` | Built-in default and optional high-quality 2× luma / 1× chroma super-resolution weights (`v1.6.2`) loaded natively via Metal + `MPSGraph` | Copyright © 2024 João Chrisóstomo ([`Artoriuz/ArtCNN`](https://github.com/Artoriuz/ArtCNN)). Contains zero game IP; retain verbatim MIT license notice when bundled. |
| **Sparkle 2** | `MIT` (+ bundled external notices) | AppKit software update framework (direct Developer ID distribution) | Retain full Sparkle `LICENSE`, including embedded notices for `bsdiff` (`BSD-2-Clause`), `sais-lite` (`MIT`), and `ed25519` (`Zlib` / Public Domain). |
| **swift-markdown** | `Apache-2.0` (+ `cmark-gfm` notices) | Release history & changelog Markdown rendering | Retain `Apache-2.0` license text, propagate `NOTICE`, and preserve `cmark-gfm` (`BSD-2-Clause` / `MIT`) notices. |
| **Rust crates (`Rust/charlotte-cards`)** | `MIT` / `Apache-2.0` / `BSD-2-Clause` | Pure-Rust static library (`libcharlotte_cards.a`) for animated name-card rasterization | Zero Python / PyO3 / NumPy dependencies; all transitive crates must remain GPL-3.0 compatible and have their notices packaged into release bundles. |
| **Apple macOS System Frameworks** | Apple System Libraries | `AppKit`, `Metal`, `MPSGraph`, `VideoToolbox`, `CoreText`, `CommonCrypto`, `Accelerate`, `libSystem`, `libc++`, `libiconv`, `libz` | Exempt from Corresponding Source requirements as OS "System Libraries" under GPL-3.0 Section 1. |

### Prebuilt Native Media Toolchain (CI-Built Static `arm64`)

Contributors do not compile FFmpeg or HarfBuzz locally. The workflow [`.github/workflows/build-native-deps.yml`](../.github/workflows/build-native-deps.yml) builds and publishes two minimal `arm64` artifacts on immutable GitHub Releases:

1. **Minimal Static `arm64` `ffmpeg`** (`--enable-gpl`, zero `--enable-nonfree`, zero Fontconfig, CoreText-only `libass`, zero Homebrew dynamic links)
2. **Standalone FreeType-free `HarfBuzzSubset.xcframework`** (built separately with `-Dfreetype=disabled` and verified to contain zero `_FT_*` undefined symbols)

| Component | License | Linked Into | Required Notices & Elections |
|---|---|---|---|
| **FFmpeg** | `GPL-2.0-or-later` | `ffmpeg` (`--enable-gpl`) | Built from pinned upstream commit (`>= 9ced9e345c`) without `--enable-nonfree`. Retain `LICENSE.md` and GPL texts. |
| **libx265** | `GPL-2.0-or-later` | `ffmpeg` (8-bit + 10-bit multi-lib static) | Retain `COPYING`. Covered in `corresponding-source.tar.gz`. |
| **libvpx** | `BSD-3-Clause` + WebM `PATENTS` | `ffmpeg` (8-bit VP9 encoder) | Retain **both** `LICENSE` and `PATENTS` (Google WebM patent grant). |
| **Opus (`libopus`)** | `BSD-3-Clause` | `ffmpeg` | Retain `COPYING`. |
| **FreeType** | **`GPL-2.0-or-later` (explicitly elected)** | `ffmpeg` (for `libass` glyph rasterization) | **Explicit License Election:** FreeType is dual-licensed under the FreeType License (`FTL`) and `GPL-2.0-or-later`. Because `FTL`'s advertising clause is incompatible with GPLv2+ FFmpeg, `charlotte-macos` **explicitly elects `GPL-2.0-or-later`** (`docs/GPLv2.TXT`) and does **not** use `FTL`. |
| **HarfBuzz** | `MIT` (Old MIT) | `ffmpeg` (shaping) & `HarfBuzzSubset.xcframework` (subsetting) | Retain `COPYING`. |
| **libass** | `ISC` | `ffmpeg` (CoreText font provider only; Fontconfig disabled) | Retain `COPYING`. |
| **FriBidi** | `LGPL-2.1-or-later` | `ffmpeg` (via `libass`) | Retain `COPYING`. Covered in `corresponding-source.tar.gz`. |
| **libunibreak** | `Zlib` | `ffmpeg` (via `libass` Unicode line breaking) | Retain `LICENCE`. |

---

## GPL-3.0 Section 6(d) Corresponding Source & Release Compliance

Every immutable `native-deps-*` GitHub Release produced by `.github/workflows/build-native-deps.yml` publishes:

- `ffmpeg-macos-arm64.tar.xz` — Minimal static `arm64` `ffmpeg` binary
- `HarfBuzzSubset.xcframework.tar.xz` — FreeType-free `arm64` `HarfBuzzSubset.xcframework`
- `corresponding-source.tar.gz` — Exact pinned upstream source tarballs for FFmpeg and all 8 static libraries, `SOURCE_SHA256SUMS.txt`, the exact workflow build recipe, and `BUILD_MANIFEST.json`
- `licenses.tar.gz` — Verbatim upstream `LICENSE`, `COPYING`, and `PATENTS` files plus `freetype/LICENSE_ELECTION.txt`
- `SHA256SUMS.txt` — SHA-256 digests for all published archives

### Mandatory Release Rules

1. **In-App Legal Notices (GPL-3.0 §5(d)):** Release builds of `Charlotte.app` must embed `LICENSE`, `THIRD_PARTY_LICENSES/`, and the extracted contents of `licenses.tar.gz` inside `Charlotte.app/Contents/Resources/Licenses/` and surface them from the **About Charlotte** window.
2. **Corresponding Source Archival (GPL-3.0 §6(d)):** Every public `Charlotte.app` release note must link directly to both the `charlotte-macos` source tag and the exact `native-deps-*` release containing `corresponding-source.tar.gz`. Never delete a `native-deps-*` release while any `Charlotte.app` release referencing its binaries remains publicly downloadable.
3. **Zero Proprietary Game Assets:** Runtime-fetched data (`cards/data/*`, `keys.json`, community `Subtitle/` files) and locally discovered user game fonts (`ja-jp.ttf`, `zh-cn.ttf`) are never bundled in Git, GitHub Releases, or `.app` archives.
