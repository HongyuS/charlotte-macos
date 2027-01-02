#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
#
# Builds, stages, and inside-out Hardened-Runtime signs Charlotte.app (arm64, macOS 27.0+).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIGURATION="${1:-${CONFIGURATION:-Debug}}"

# Resolve signing identity:
# 1. Explicit CODE_SIGN_IDENTITY environment variable
# 2. Local gitignored Config/LocalSigning.xcconfig or root LocalSigning.xcconfig (if non-placeholder)
# 3. Ad-hoc "-" fallback for zero-account contributor builds
resolve_signing_identity() {
    if [[ -n "${CODE_SIGN_IDENTITY+x}" && -n "${CODE_SIGN_IDENTITY}" ]]; then
        printf '%s' "${CODE_SIGN_IDENTITY}"
        return 0
    fi
    local cfg parsed
    for cfg in "${ROOT_DIR}/Config/LocalSigning.xcconfig" "${ROOT_DIR}/LocalSigning.xcconfig"; do
        if [[ -f "${cfg}" ]]; then
            parsed="$(awk -v config="${CONFIGURATION}" '
                {
                    line = $0
                    sub(/\/\/.*$/, "", line)
                    if (line ~ "^[[:space:]]*CODE_SIGN_IDENTITY\\[config=" config "\\][[:space:]]*=") {
                        sub("^[[:space:]]*CODE_SIGN_IDENTITY\\[config=" config "\\][[:space:]]*=[[:space:]]*", "", line)
                        sub(/[[:space:]]+$/, "", line)
                        gsub(/^"|"$/, "", line)
                        matched = line
                        next
                    }
                    if (line ~ "^[[:space:]]*CODE_SIGN_IDENTITY[[:space:]]*=") {
                        sub(/^[[:space:]]*CODE_SIGN_IDENTITY[[:space:]]*=[[:space:]]*/, "", line)
                        sub(/[[:space:]]+$/, "", line)
                        gsub(/^"|"$/, "", line)
                        fallback = line
                    }
                }
                END {
                    if (matched != "") print matched;
                    else if (fallback != "") print fallback;
                }
            ' "${cfg}")"
            if [[ -n "${parsed}" && "${parsed}" != *"YOUR_APPLE_TEAM_ID"* ]]; then
                printf '%s' "${parsed}"
                return 0
            fi
        fi
    done
    printf '%s' "-"
}

SIGN_IDENTITY="$(resolve_signing_identity)"
SIGN_TIMESTAMP_FLAG="--timestamp=none"
if [[ "${SIGN_IDENTITY}" != "-" ]]; then
    SIGN_TIMESTAMP_FLAG="--timestamp"
fi

DERIVED_DATA="${ROOT_DIR}/.build/DerivedData"
APP_OUT_DIR="${ROOT_DIR}/.build/app"
APP_OUT="${APP_OUT_DIR}/Charlotte.app"
RUST_DIR="${ROOT_DIR}/Rust/charlotte-cards"
RUST_LIB="${RUST_DIR}/target/release/libcharlotte_cards.a"
FFMPEG_BIN="${ROOT_DIR}/.build/tools/ffmpeg"

require_cmd() {
    if ! command -v "$1" >/dev/null 2>&1; then
        echo "ERROR[build-app]: Required tool '$1' not found in PATH." >&2
        exit 1
    fi
}

require_cmd swift
require_cmd cargo
require_cmd xcodegen
require_cmd xcodebuild
require_cmd codesign
require_cmd ditto

cd "${ROOT_DIR}"

echo "==> Step 1/5: Ensuring prebuilt native dependencies & Rust static library"
if [[ ! -x "${FFMPEG_BIN}" || ! -d "${ROOT_DIR}/Vendor/HarfBuzzSubset.xcframework" || ! -d "${ROOT_DIR}/.build/tools/licenses" ]]; then
    "${ROOT_DIR}/Scripts/fetch-native-deps.sh"
fi
if [[ ! -f "${RUST_LIB}" ]]; then
    (cd "${RUST_DIR}" && cargo build --release)
fi

echo "==> Step 2/5: Building headless charlotte-cli (${CONFIGURATION}, arm64)"
SWIFT_CONFIG="debug"
if [[ "${CONFIGURATION}" == "Release" ]]; then
    SWIFT_CONFIG="release"
fi
swift build --package-path "${ROOT_DIR}/Packages/CharlotteEngine" -c "${SWIFT_CONFIG}" --product charlotte-cli --arch arm64
CLI_BIN_DIR="$(swift build --package-path "${ROOT_DIR}/Packages/CharlotteEngine" -c "${SWIFT_CONFIG}" --arch arm64 --show-bin-path)"
CLI_BIN="${CLI_BIN_DIR}/charlotte-cli"
if [[ ! -x "${CLI_BIN}" ]]; then
    echo "ERROR[build-app]: Built charlotte-cli not found at ${CLI_BIN}" >&2
    exit 1
fi

echo "==> Step 3/5: Generating Charlotte.xcodeproj via XcodeGen"
xcodegen generate --spec "${ROOT_DIR}/project.yml"

echo "==> Step 4/5: Building Charlotte.app (${CONFIGURATION}, arm64, macOS 27.0, identity=${SIGN_IDENTITY})"
XCODEBUILD_ARGS=(
    -project "${ROOT_DIR}/Charlotte.xcodeproj"
    -scheme Charlotte
    -configuration "${CONFIGURATION}"
    -destination "platform=macOS,arch=arm64"
    -derivedDataPath "${DERIVED_DATA}"
    "ARCHS=arm64"
    "ONLY_ACTIVE_ARCH=YES"
)

if [[ -n "${CODE_SIGN_IDENTITY+x}" && -n "${CODE_SIGN_IDENTITY}" ]]; then
    if [[ "${SIGN_IDENTITY}" == "-" ]]; then
        XCODEBUILD_ARGS+=(
            "CODE_SIGN_STYLE=Manual"
            "CODE_SIGN_IDENTITY=-"
            "AD_HOC_CODE_SIGNING_ALLOWED=YES"
        )
    else
        XCODEBUILD_ARGS+=(
            "CODE_SIGN_STYLE=Manual"
            "CODE_SIGN_IDENTITY=${SIGN_IDENTITY}"
            "AD_HOC_CODE_SIGNING_ALLOWED=NO"
        )
    fi
fi

xcodebuild "${XCODEBUILD_ARGS[@]}" build

BUILT_APP="${DERIVED_DATA}/Build/Products/${CONFIGURATION}/Charlotte.app"
if [[ ! -d "${BUILT_APP}" ]]; then
    echo "ERROR[build-app]: Built app bundle not found at ${BUILT_APP}" >&2
    exit 1
fi

echo "==> Step 5/5: Staging helpers & inside-out Hardened Runtime signing -> ${APP_OUT}"
mkdir -p "${APP_OUT_DIR}"
rm -rf "${APP_OUT}"
ditto "${BUILT_APP}" "${APP_OUT}"

# Embed per-library native-deps licenses (GPL-3.0 §6 / MIT / BSD / WebM PATENTS).
if [[ -d "${ROOT_DIR}/.build/tools/licenses" ]]; then
    mkdir -p "${APP_OUT}/Contents/Resources/Licenses"
    rm -rf "${APP_OUT}/Contents/Resources/Licenses/native-deps"
    cp -R "${ROOT_DIR}/.build/tools/licenses" "${APP_OUT}/Contents/Resources/Licenses/native-deps"
fi

# Embed minimal static arm64 ffmpeg in CharlotteEngine canonical path.
if [[ -x "${FFMPEG_BIN}" ]]; then
    mkdir -p "${APP_OUT}/Contents/Frameworks/CharlotteEngine/bin"
    cp -f "${FFMPEG_BIN}" "${APP_OUT}/Contents/Frameworks/CharlotteEngine/bin/ffmpeg"
    chmod 0755 "${APP_OUT}/Contents/Frameworks/CharlotteEngine/bin/ffmpeg"
fi

# Embed headless charlotte-cli helper.
mkdir -p "${APP_OUT}/Contents/Helpers"
cp -f "${CLI_BIN}" "${APP_OUT}/Contents/Helpers/charlotte-cli"
chmod 0755 "${APP_OUT}/Contents/Helpers/charlotte-cli"

# Inside-out Hardened Runtime signing (ZERO JIT exemptions):
# 1. Embedded dylibs / frameworks
while IFS= read -r -d '' dylib; do
    codesign \
        --force \
        --options runtime \
        "${SIGN_TIMESTAMP_FLAG}" \
        --sign "${SIGN_IDENTITY}" \
        "${dylib}"
done < <(find "${APP_OUT}/Contents" -type f -name '*.dylib' -print0)

# 2. Embedded helper executables (ffmpeg, charlotte-cli)
for helper in \
    "${APP_OUT}/Contents/Frameworks/CharlotteEngine/bin/ffmpeg" \
    "${APP_OUT}/Contents/Helpers/charlotte-cli"; do
    if [[ -x "${helper}" ]]; then
        codesign \
            --force \
            --options runtime \
            "${SIGN_TIMESTAMP_FLAG}" \
            --sign "${SIGN_IDENTITY}" \
            "${helper}"
    fi
done

# 3. Outer Charlotte.app bundle with clean entitlements
codesign \
    --force \
    --options runtime \
    --entitlements "${ROOT_DIR}/App/Charlotte.entitlements" \
    "${SIGN_TIMESTAMP_FLAG}" \
    --sign "${SIGN_IDENTITY}" \
    "${APP_OUT}"

codesign --verify --deep --strict --verbose=2 "${APP_OUT}"

touch "${APP_OUT}"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "${LSREGISTER}" ]]; then
    "${LSREGISTER}" -f "${APP_OUT}" >/dev/null 2>&1 || true
fi

echo "OK[build-app]: ${APP_OUT} (${CONFIGURATION})"
