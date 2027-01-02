#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
#
# Strict bundle self-containment, Hardened Runtime, license, and version parity gate for Charlotte.app.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_PATH="${1:-${ROOT_DIR}/.build/app/Charlotte.app}"

fail() {
    echo "FAIL[verify-bundle]: $1" >&2
    exit 1
}

pass() {
    echo "PASS[verify-bundle]: $1"
}

check_macho() {
    local bin="$1"
    local label="$2"

    local archs
    archs="$(lipo -archs "${bin}" 2>/dev/null || true)"
    [[ "${archs}" == "arm64" ]] || fail "${label} must be arm64-only Mach-O (got: '${archs}')"

    local bad_deps
    bad_deps="$(otool -L "${bin}" | tail -n +2 | grep -E '/opt/homebrew/|/usr/local/' || true)"
    if [[ -n "${bad_deps}" ]]; then
        fail "${label} links forbidden local dynamic library: ${bad_deps}"
    fi
    pass "${label}: arm64-only, zero /opt/homebrew or /usr/local dynamic links"
}

check_hardened_runtime_and_entitlements() {
    local target="$1"
    local label="$2"

    local sig_info
    sig_info="$(codesign -dv --verbose=4 "${target}" 2>&1 || true)"
    local flags_line
    flags_line="$(grep '^CodeDirectory ' <<< "${sig_info}" || true)"
    if [[ "${flags_line}" != *"runtime"* ]]; then
        fail "${label} is NOT signed with Hardened Runtime (--options runtime): ${flags_line}"
    fi

    local ent_xml
    ent_xml="$(codesign -d --entitlements - --xml "${target}" 2>/dev/null || true)"
    if [[ -n "${ent_xml}" ]]; then
        python3 - "${ent_xml}" "${label}" <<'PY' || fail "${label} contains forbidden Hardened Runtime entitlement"
import plistlib, sys

raw = sys.argv[1].encode("utf-8")
label = sys.argv[2]
start = raw.find(b"<?xml")
if start == -1:
    sys.exit(0)
plist = plistlib.loads(raw[start:])
forbidden = (
    "com.apple.security.cs.allow-jit",
    "com.apple.security.cs.allow-unsigned-executable-memory",
    "com.apple.security.cs.disable-library-validation",
)
for key in forbidden:
    if key in plist:
        sys.stderr.write(f"{label}: forbidden entitlement key present: {key}={plist[key]!r}\n")
        sys.exit(1)
PY
    fi
    pass "${label}: Hardened Runtime enabled, zero JIT/library-validation exemptions"
}

[[ -d "${APP_PATH}" ]] || fail "App bundle not found: ${APP_PATH}"

# 1. Verify main executable and every embedded Mach-O binary inside Charlotte.app.
MAIN_BIN="${APP_PATH}/Contents/MacOS/Charlotte"
[[ -x "${MAIN_BIN}" ]] || fail "Main binary missing or not executable: ${MAIN_BIN}"
check_macho "${MAIN_BIN}" "Contents/MacOS/Charlotte"

while IFS= read -r -d '' candidate; do
    if [[ "${candidate}" == "${MAIN_BIN}" ]]; then
        continue
    fi
    file_desc="$(file -b "${candidate}" 2>/dev/null || true)"
    if [[ "${file_desc}" == *"Mach-O"* ]]; then
        rel="${candidate#"${APP_PATH}/"}"
        check_macho "${candidate}" "${rel}"
    fi
done < <(find "${APP_PATH}/Contents" -type f -print0)

# 2. Verify Info.plist metadata & macOS 27.0 minimum OS.
INFO_PLIST="${APP_PATH}/Contents/Info.plist"
[[ -f "${INFO_PLIST}" ]] || fail "Info.plist missing: ${INFO_PLIST}"

MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "${INFO_PLIST}" 2>/dev/null || true)"
[[ "${MIN_OS}" == "27.0" ]] || fail "LSMinimumSystemVersion expected '27.0', got '${MIN_OS}'"
pass "LSMinimumSystemVersion == 27.0"

BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${INFO_PLIST}" 2>/dev/null || true)"
[[ "${BUNDLE_ID}" == "com.charlotte.macos" ]] || fail "CFBundleIdentifier expected 'com.charlotte.macos', got '${BUNDLE_ID}'"
pass "CFBundleIdentifier == com.charlotte.macos"

SHORT_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${INFO_PLIST}" 2>/dev/null || true)"
[[ -n "${SHORT_VER}" ]] || fail "CFBundleShortVersionString is empty"
pass "CFBundleShortVersionString == ${SHORT_VER}"

ICON_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconName' "${INFO_PLIST}" 2>/dev/null || true)"
[[ "${ICON_NAME}" == "AppIcon" ]] || fail "CFBundleIconName expected 'AppIcon', got '${ICON_NAME}'"
pass "CFBundleIconName == AppIcon"

# 3. Verify compiled Assets.car (including macOS 27 Liquid Glass IconGroup), AppIcon.icns, bundled MIT ArtCNN model, and GPL-3.0 notices.
ASSETS_CAR="${APP_PATH}/Contents/Resources/Assets.car"
[[ -s "${ASSETS_CAR}" ]] || fail "Contents/Resources/Assets.car missing or empty"
pass "Contents/Resources/Assets.car exists ($(stat -f%z "${ASSETS_CAR}") bytes)"

ASSETUTIL_INFO="$(xcrun assetutil --info "${ASSETS_CAR}" 2>/dev/null || true)"
[[ -n "${ASSETUTIL_INFO}" ]] || fail "xcrun assetutil --info failed on ${ASSETS_CAR}"
python3 - "${ASSETUTIL_INFO}" <<'PY' || fail "Contents/Resources/Assets.car missing macOS 27 Liquid Glass IconGroup (AppIcon.icon not compiled?)"
import json, sys

entries = json.loads(sys.argv[1])
has_icon_group = any(
    isinstance(item, dict) and item.get("AssetType") == "IconGroup"
    for item in entries
)
if not has_icon_group:
    sys.stderr.write("Assets.car does not contain any AssetType == 'IconGroup' entries\n")
    sys.exit(1)
PY
pass "Contents/Resources/Assets.car contains compiled macOS 27 Liquid Glass IconGroup"

APP_ICNS="${APP_PATH}/Contents/Resources/AppIcon.icns"
[[ -s "${APP_ICNS}" ]] || fail "Contents/Resources/AppIcon.icns missing or empty"
pass "Contents/Resources/AppIcon.icns exists ($(stat -f%z "${APP_ICNS}") bytes)"

for MODEL_NAME in ArtCNN_R8F64.onnx ArtCNN_R16F96.onnx ArtCNN_R8F64_Chroma.onnx; do
    ARTCNN_MODEL="${APP_PATH}/Contents/Resources/Models/${MODEL_NAME}"
    [[ -s "${ARTCNN_MODEL}" ]] || fail "Bundled MIT ${MODEL_NAME} missing at ${ARTCNN_MODEL}"
    pass "Contents/Resources/Models/${MODEL_NAME} exists ($(stat -f%z "${ARTCNN_MODEL}") bytes)"
done

GPU_BUNDLE="${APP_PATH}/Contents/Resources/CharlotteGPU_CharlotteGPU.bundle"
[[ -d "${GPU_BUNDLE}" ]] || fail "CharlotteGPU_CharlotteGPU.bundle (Metal shaders) missing from Contents/Resources"
RES_BUNDLE="${APP_PATH}/Contents/Resources/CharlotteResources_CharlotteResources.bundle"
[[ -d "${RES_BUNDLE}" ]] || fail "CharlotteResources_CharlotteResources.bundle (locales/manifests) missing from Contents/Resources"
pass "CharlotteGPU and CharlotteResources resource bundles embedded in Contents/Resources"

[[ -s "${APP_PATH}/Contents/Resources/Licenses/LICENSE" ]] || fail "GPL-3.0 LICENSE notice missing from bundle"
[[ -s "${APP_PATH}/Contents/Resources/Licenses/ArtCNN_LICENSE.txt" ]] || fail "ArtCNN MIT license notice missing from bundle"
if [[ -d "${ROOT_DIR}/.build/tools/licenses" ]]; then
    [[ -d "${APP_PATH}/Contents/Resources/Licenses/native-deps" ]] || fail "Per-library native-deps licenses missing from Contents/Resources/Licenses/native-deps"
    [[ -s "${APP_PATH}/Contents/Resources/Licenses/native-deps/freetype/LICENSE_ELECTION.txt" ]] || fail "FreeType GPLv2+ license election notice missing from bundle"
    [[ -s "${APP_PATH}/Contents/Resources/Licenses/native-deps/libvpx/PATENTS" ]] || fail "libvpx WebM PATENTS notice missing from bundle"
fi
pass "GPL-3.0, ArtCNN MIT, and native-deps third-party license notices embedded"

# 4. Verify bundled FFmpeg (when present) and version parity with charlotte-cli.
BUNDLED_FFMPEG="${APP_PATH}/Contents/Frameworks/CharlotteEngine/bin/ffmpeg"
if [[ -x "${BUNDLED_FFMPEG}" ]]; then
    "${BUNDLED_FFMPEG}" -version >/dev/null || fail "Bundled ffmpeg failed -version smoke check"
    pass "Bundled minimal static ffmpeg passes -version check"
else
    echo "WARN[verify-bundle]: Bundled ffmpeg not present at ${BUNDLED_FFMPEG}"
fi

CLI_CANDIDATE=""
for path in \
    "${APP_PATH}/Contents/Helpers/charlotte-cli" \
    "${ROOT_DIR}/Packages/CharlotteEngine/.build/arm64-apple-macosx/release/charlotte-cli" \
    "${ROOT_DIR}/Packages/CharlotteEngine/.build/arm64-apple-macosx/debug/charlotte-cli" \
    "${ROOT_DIR}/Packages/CharlotteEngine/.build/out/Products/Release/charlotte-cli" \
    "${ROOT_DIR}/Packages/CharlotteEngine/.build/out/Products/Debug/charlotte-cli"; do
    if [[ -x "${path}" ]]; then
        CLI_CANDIDATE="${path}"
        break
    fi
done

if [[ -n "${CLI_CANDIDATE}" ]]; then
    CLI_VERSION_RAW="$("${CLI_CANDIDATE}" --version | tr -d '\r\n')"
    CLI_VERSION_NUM="$(printf '%s' "${CLI_VERSION_RAW}" | sed -E 's/^Charlotte[[:space:]]+([0-9]+(\.[0-9]+)+)\.?$/\1/')"
    [[ "${CLI_VERSION_NUM}" == "${SHORT_VER}" ]] \
        || fail "Version mismatch: CFBundleShortVersionString='${SHORT_VER}' vs charlotte-cli --version='${CLI_VERSION_RAW}'"
    pass "CFBundleShortVersionString (${SHORT_VER}) matches charlotte-cli --version ('${CLI_VERSION_RAW}')"
else
    fail "charlotte-cli binary not found in bundle or Packages/CharlotteEngine/.build (build with Scripts/build-app.sh or make build)"
fi

# 5. Verify ZERO proprietary game assets, keys, subtitles, or game fonts inside the .app bundle.
FORBIDDEN_FILES="$(find "${APP_PATH}/Contents" \( \
    -name 'ja-jp.ttf' -o \
    -name 'zh-cn.ttf' -o \
    -name '*.usm' -o \
    -name '*.hca' -o \
    -name '*.npz' -o \
    -name 'keys.json' -o \
    -name 'recovered_keys.json' -o \
    -path '*/cards/data/*' -o \
    -path '*/capture/secrets/*' -o \
    -path '*/Subtitle/*' \
\) -print)"
if [[ -n "${FORBIDDEN_FILES}" ]]; then
    fail "Forbidden game assets or fonts found in bundle: ${FORBIDDEN_FILES}"
fi
pass "Zero proprietary game assets, keys, subtitles, or fonts in bundle"

# 6. Verify Hardened Runtime + ZERO JIT/library-validation exemptions on app AND embedded helpers.
check_hardened_runtime_and_entitlements "${APP_PATH}" "Charlotte.app"
if [[ -x "${APP_PATH}/Contents/Helpers/charlotte-cli" ]]; then
    check_hardened_runtime_and_entitlements "${APP_PATH}/Contents/Helpers/charlotte-cli" "Contents/Helpers/charlotte-cli"
fi
if [[ -x "${BUNDLED_FFMPEG}" ]]; then
    check_hardened_runtime_and_entitlements "${BUNDLED_FFMPEG}" "Contents/Frameworks/CharlotteEngine/bin/ffmpeg"
fi

# 7. Verify strict deep code signature.
codesign --verify --deep --strict --verbose=2 "${APP_PATH}" || fail "codesign --verify --deep --strict failed"
pass "codesign --verify --deep --strict passed"

echo "ALL CHECKS PASSED: ${APP_PATH}"
