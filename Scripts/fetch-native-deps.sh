#!/usr/bin/env bash
#
# Download and verify prebuilt native arm64 dependencies for Charlotte for macOS:
#   - Minimal static arm64 ffmpeg      -> .build/tools/ffmpeg
#   - HarfBuzzSubset.xcframework       -> Vendor/HarfBuzzSubset.xcframework
#   - Upstream third-party licenses    -> .build/tools/licenses/
#
# Configuration is read from Config/NativeDeps.env. Contributors do not compile
# FFmpeg or HarfBuzz locally.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONFIG_FILE="${REPO_ROOT}/Config/NativeDeps.env"

OVERRIDE_TAG=""
FORCE=0
FETCH_FFMPEG=1
FETCH_HARFBUZZ=1
FETCH_LICENSES=1
USE_RELEASE_CHECKSUMS=0

usage() {
    cat <<'EOF'
Usage: Scripts/fetch-native-deps.sh [options]

Downloads and verifies the pinned prebuilt arm64 native toolchain archives from
GitHub Releases into:
  - .build/tools/ffmpeg
  - Vendor/HarfBuzzSubset.xcframework
  - .build/tools/licenses/

Options:
  --tag <release-tag>        Override NATIVE_DEPS_TAG from Config/NativeDeps.env
  --use-release-checksums    Fetch SHA256SUMS.txt from the target release instead
                             of requiring pinned hashes in Config/NativeDeps.env
                             (for testing a newly published release before pinning)
  --ffmpeg-only              Fetch and verify only .build/tools/ffmpeg
  --harfbuzz-only            Fetch and verify only Vendor/HarfBuzzSubset.xcframework
  --licenses-only            Fetch and verify only .build/tools/licenses/
  --force                    Re-download and reinstall even if pinned checksums match
  -h, --help                 Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --tag)
            if [[ $# -lt 2 || -z "$2" ]]; then
                echo "Error: --tag requires a non-empty release tag." >&2
                exit 2
            fi
            OVERRIDE_TAG="$2"
            shift 2
            ;;
        --use-release-checksums)
            USE_RELEASE_CHECKSUMS=1
            shift
            ;;
        --ffmpeg-only)
            FETCH_FFMPEG=1
            FETCH_HARFBUZZ=0
            FETCH_LICENSES=0
            shift
            ;;
        --harfbuzz-only)
            FETCH_FFMPEG=0
            FETCH_HARFBUZZ=1
            FETCH_LICENSES=0
            shift
            ;;
        --licenses-only)
            FETCH_FFMPEG=0
            FETCH_HARFBUZZ=0
            FETCH_LICENSES=1
            shift
            ;;
        --force)
            FORCE=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: Unknown option '$1'." >&2
            usage >&2
            exit 2
            ;;
    esac
done

if [[ ! -f "${CONFIG_FILE}" ]]; then
    echo "Error: Missing dependency manifest at ${CONFIG_FILE}." >&2
    exit 1
fi

# shellcheck source=Config/NativeDeps.env
source "${CONFIG_FILE}"

REPO="${NATIVE_DEPS_REPO:-}"
TAG="${OVERRIDE_TAG:-${NATIVE_DEPS_TAG:-}}"
FFMPEG_ARCHIVE="${FFMPEG_ARCHIVE:-ffmpeg-macos-arm64.tar.xz}"
HARFBUZZ_SUBSET_ARCHIVE="${HARFBUZZ_SUBSET_ARCHIVE:-HarfBuzzSubset.xcframework.tar.xz}"
LICENSES_ARCHIVE="${LICENSES_ARCHIVE:-licenses.tar.gz}"

if [[ -z "${REPO}" ]]; then
    echo "Error: NATIVE_DEPS_REPO is not set in Config/NativeDeps.env." >&2
    exit 1
fi

if [[ -z "${TAG}" ]]; then
    cat >&2 <<EOF
Error: No native dependency release tag is pinned in Config/NativeDeps.env yet.

Before running this script for the first time:
  1. Trigger the native dependency build workflow on GitHub Actions:
       gh workflow run build-native-deps.yml -R ${REPO}
  2. Once the workflow publishes its immutable release (native-deps-YYYY.MM.DD),
     copy the printed NATIVE_DEPS_TAG, FFMPEG_SHA256, and HARFBUZZ_SUBSET_SHA256
     values into Config/NativeDeps.env.
  3. Re-run:
       Scripts/fetch-native-deps.sh

To test an unpinned release tag explicitly, run:
  Scripts/fetch-native-deps.sh --tag <release-tag> --use-release-checksums
EOF
    exit 1
fi

for cmd in curl tar shasum lipo otool nm; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        echo "Error: Required tool '${cmd}' was not found on PATH." >&2
        exit 1
    fi
done

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/charlotte-native-deps.XXXXXX")"
cleanup() {
    rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

download_asset() {
    local asset_name="$1"
    local dest_path="$2"
    local url="https://github.com/${REPO}/releases/download/${TAG}/${asset_name}"

    echo "Downloading ${asset_name} (${REPO}@${TAG})..."
    # GitHub web release download URLs redirect to S3 and reject Bearer tokens with HTTP 401;
    # try unauthenticated curl first, then fall back to gh CLI (which uses API auth for private/rate-limited repos).
    if curl -fsSL --retry 3 --retry-delay 2 -o "${dest_path}" "${url}"; then
        return 0
    fi

    if command -v gh >/dev/null 2>&1; then
        echo "Direct curl download failed; retrying with gh release download..." >&2
        gh release download "${TAG}" -R "${REPO}" -p "${asset_name}" -O "${dest_path}"
        return 0
    fi

    echo "Error: Failed to download ${url}." >&2
    echo "Verify that release '${TAG}' exists in '${REPO}' and is accessible." >&2
    return 1
}

validate_sha256_format() {
    local label="$1"
    local value="$2"
    if [[ ! "${value}" =~ ^[0-9a-fA-F]{64}$ ]]; then
        echo "Error: ${label} is missing or not a valid 64-character SHA-256 hex digest." >&2
        echo "Update Config/NativeDeps.env with the verified SHA-256 from SHA256SUMS.txt." >&2
        exit 1
    fi
}

verify_sha256() {
    local file_path="$1"
    local expected="$2"
    local expected_lower
    local actual_lower

    expected_lower="$(printf '%s' "${expected}" | tr '[:upper:]' '[:lower:]')"
    actual_lower="$(shasum -a 256 "${file_path}" | awk '{print $1}' | tr '[:upper:]' '[:lower:]')"

    if [[ "${actual_lower}" != "${expected_lower}" ]]; then
        echo "Error: SHA-256 checksum mismatch for ${file_path##*/}!" >&2
        echo "  Expected: ${expected_lower}" >&2
        echo "  Actual:   ${actual_lower}" >&2
        exit 1
    fi
    echo "Verified SHA-256 for ${file_path##*/}: ${actual_lower}"
}

if [[ "${USE_RELEASE_CHECKSUMS}" -eq 1 ]]; then
    echo "Warning: Loading checksums dynamically from ${REPO}@${TAG}/SHA256SUMS.txt (unpinned mode)." >&2
    SUMS_FILE="${TMP_DIR}/SHA256SUMS.txt"
    download_asset "SHA256SUMS.txt" "${SUMS_FILE}"
    if [[ "${FETCH_FFMPEG}" -eq 1 ]]; then
        FFMPEG_SHA256="$(awk -v f="${FFMPEG_ARCHIVE}" '$2 == f {print $1}' "${SUMS_FILE}")"
    fi
    if [[ "${FETCH_HARFBUZZ}" -eq 1 ]]; then
        HARFBUZZ_SUBSET_SHA256="$(awk -v f="${HARFBUZZ_SUBSET_ARCHIVE}" '$2 == f {print $1}' "${SUMS_FILE}")"
    fi
    if [[ "${FETCH_LICENSES}" -eq 1 ]]; then
        LICENSES_SHA256="$(awk -v f="${LICENSES_ARCHIVE}" '$2 == f {print $1}' "${SUMS_FILE}")"
    fi
elif [[ -n "${OVERRIDE_TAG}" && "${OVERRIDE_TAG}" != "${NATIVE_DEPS_TAG:-}" ]]; then
    echo "Note: --tag '${OVERRIDE_TAG}' differs from Config/NativeDeps.env; verifying against pinned SHA-256 values." >&2
    echo "      Pass --use-release-checksums if testing an unpinned release." >&2
fi

verify_ffmpeg_binary() {
    local bin_path="$1"
    local archs
    local otool_out
    local otool_deps
    local bad_libs

    if [[ ! -x "${bin_path}" ]]; then
        echo "Error: Extracted ffmpeg binary is missing or not executable: ${bin_path}" >&2
        exit 1
    fi

    archs="$(lipo -archs "${bin_path}")"
    if [[ "${archs}" != "arm64" ]]; then
        echo "Error: Expected arm64-only ffmpeg binary, got '${archs}'." >&2
        exit 1
    fi

    otool_out="$(otool -L "${bin_path}")"
    otool_deps="$(awk 'NR > 1 {print $1}' <<< "${otool_out}")"
    if grep -qE '(/opt/homebrew/|/usr/local/|/Users/|/nix/)' <<< "${otool_deps}"; then
        echo "Error: ffmpeg binary has non-system dynamic library links:" >&2
        echo "${otool_out}" >&2
        exit 1
    fi

    bad_libs="$(grep -vE '^(/System/Library/|/usr/lib/)' <<< "${otool_deps}" || true)"
    if [[ -n "${bad_libs}" ]]; then
        echo "Error: ffmpeg binary links unexpected dynamic libraries:" >&2
        echo "${bad_libs}" >&2
        exit 1
    fi

    echo "Verified ffmpeg binary: arm64-only, Apple system libraries only."
}

verify_harfbuzz_xcframework() {
    local xcfw_path="$1"
    local static_lib
    local archs
    local ft_syms

    if [[ ! -f "${xcfw_path}/Info.plist" ]]; then
        echo "Error: Extracted HarfBuzzSubset.xcframework is missing Info.plist." >&2
        exit 1
    fi

    static_lib="$(find "${xcfw_path}" -type f -name '*.a' | head -n 1)"
    if [[ -z "${static_lib}" ]]; then
        echo "Error: No static archive (*.a) found inside HarfBuzzSubset.xcframework." >&2
        exit 1
    fi

    archs="$(lipo -archs "${static_lib}")"
    if [[ "${archs}" != "arm64" ]]; then
        echo "Error: Expected arm64-only HarfBuzzSubset static library, got '${archs}'." >&2
        exit 1
    fi

    ft_syms="$(nm -u "${static_lib}" | grep -E '(^|[[:space:]])_?FT_' || true)"
    if [[ -n "${ft_syms}" ]]; then
        echo "Error: HarfBuzzSubset static library contains unexpected FreeType (_FT_*) symbols." >&2
        exit 1
    fi

    echo "Verified HarfBuzzSubset.xcframework: arm64-only, zero FreeType symbols."
}

verify_tar_members() {
    local archive_path="$1"
    local bad_entries
    local unsafe_types
    bad_entries="$(tar -tf "${archive_path}" | grep -E '(^/|^\.\.(/|$)|/\.\.(/|$))' || true)"
    if [[ -n "${bad_entries}" ]]; then
        echo "Error: Archive ${archive_path##*/} contains unsafe paths:" >&2
        echo "${bad_entries}" >&2
        exit 1
    fi
    unsafe_types="$(tar -tvf "${archive_path}" | grep -E '^[lhcb]' || true)"
    if [[ -n "${unsafe_types}" ]]; then
        echo "Error: Archive ${archive_path##*/} contains unsafe link or device entries:" >&2
        echo "${unsafe_types}" >&2
        exit 1
    fi
}

verify_licenses_dir() {
    local lic_dir="$1"
    local rel
    local required=(
        "ffmpeg/LICENSE.md"
        "x265/COPYING"
        "libvpx/LICENSE"
        "libvpx/PATENTS"
        "opus/COPYING"
        "freetype/LICENSE_ELECTION.txt"
        "freetype/GPLv2.TXT"
        "harfbuzz/COPYING"
        "fribidi/COPYING"
        "libunibreak/LICENCE"
        "libass/COPYING"
    )
    for rel in "${required[@]}"; do
        if [[ ! -f "${lic_dir}/${rel}" ]]; then
            echo "Error: Extracted licenses archive is missing expected file: ${rel}" >&2
            exit 1
        fi
    done
    echo "Verified upstream license notices (${#required[@]} required files present)."
}

install_ffmpeg() {
    validate_sha256_format "FFMPEG_SHA256" "${FFMPEG_SHA256:-}"

    local dest_dir="${REPO_ROOT}/.build/tools"
    local dest_bin="${dest_dir}/ffmpeg"
    local stamp_file="${dest_dir}/.ffmpeg.sha256"
    local expected_lower
    expected_lower="$(printf '%s' "${FFMPEG_SHA256}" | tr '[:upper:]' '[:lower:]')"

    if [[ "${FORCE}" -eq 0 && -x "${dest_bin}" && -f "${stamp_file}" ]] \
        && [[ "$(cat "${stamp_file}")" == "${expected_lower}" ]]; then
        echo "Up to date: .build/tools/ffmpeg (${expected_lower:0:12})"
        verify_ffmpeg_binary "${dest_bin}"
        return 0
    fi

    local archive_path="${TMP_DIR}/${FFMPEG_ARCHIVE}"
    local extract_dir="${TMP_DIR}/ffmpeg-extract"
    mkdir -p "${extract_dir}"

    download_asset "${FFMPEG_ARCHIVE}" "${archive_path}"
    verify_sha256 "${archive_path}" "${FFMPEG_SHA256}"
    verify_tar_members "${archive_path}"

    tar -xJf "${archive_path}" -C "${extract_dir}"
    local extracted_bin="${extract_dir}/ffmpeg"
    chmod 0755 "${extracted_bin}"
    verify_ffmpeg_binary "${extracted_bin}"

    mkdir -p "${dest_dir}"
    cp "${extracted_bin}" "${dest_bin}.tmp.$$"
    chmod 0755 "${dest_bin}.tmp.$$"
    mv -f "${dest_bin}.tmp.$$" "${dest_bin}"
    printf '%s\n' "${expected_lower}" > "${stamp_file}"
    echo "Installed .build/tools/ffmpeg"
}

install_harfbuzz_xcframework() {
    validate_sha256_format "HARFBUZZ_SUBSET_SHA256" "${HARFBUZZ_SUBSET_SHA256:-}"

    local dest_dir="${REPO_ROOT}/Vendor"
    local dest_xcfw="${dest_dir}/HarfBuzzSubset.xcframework"
    local stamp_file="${dest_dir}/.HarfBuzzSubset.xcframework.sha256"
    local expected_lower
    expected_lower="$(printf '%s' "${HARFBUZZ_SUBSET_SHA256}" | tr '[:upper:]' '[:lower:]')"

    if [[ "${FORCE}" -eq 0 && -d "${dest_xcfw}" && -f "${stamp_file}" ]] \
        && [[ "$(cat "${stamp_file}")" == "${expected_lower}" ]]; then
        echo "Up to date: Vendor/HarfBuzzSubset.xcframework (${expected_lower:0:12})"
        verify_harfbuzz_xcframework "${dest_xcfw}"
        return 0
    fi

    local archive_path="${TMP_DIR}/${HARFBUZZ_SUBSET_ARCHIVE}"
    local extract_dir="${TMP_DIR}/harfbuzz-extract"
    mkdir -p "${extract_dir}"

    download_asset "${HARFBUZZ_SUBSET_ARCHIVE}" "${archive_path}"
    verify_sha256 "${archive_path}" "${HARFBUZZ_SUBSET_SHA256}"
    verify_tar_members "${archive_path}"

    tar -xJf "${archive_path}" -C "${extract_dir}"
    local extracted_xcfw="${extract_dir}/HarfBuzzSubset.xcframework"
    verify_harfbuzz_xcframework "${extracted_xcfw}"

    mkdir -p "${dest_dir}"
    local staging_xcfw="${dest_dir}/.HarfBuzzSubset.xcframework.tmp.$$"
    rm -rf "${staging_xcfw}"
    cp -R "${extracted_xcfw}" "${staging_xcfw}"
    rm -rf "${dest_xcfw}"
    mv "${staging_xcfw}" "${dest_xcfw}"
    printf '%s\n' "${expected_lower}" > "${stamp_file}"
    echo "Installed Vendor/HarfBuzzSubset.xcframework"
}

install_licenses() {
    validate_sha256_format "LICENSES_SHA256" "${LICENSES_SHA256:-}"

    local dest_dir="${REPO_ROOT}/.build/tools"
    local dest_lic="${dest_dir}/licenses"
    local stamp_file="${dest_dir}/.licenses.sha256"
    local expected_lower
    expected_lower="$(printf '%s' "${LICENSES_SHA256}" | tr '[:upper:]' '[:lower:]')"

    if [[ "${FORCE}" -eq 0 && -d "${dest_lic}" && -f "${stamp_file}" ]] \
        && [[ "$(cat "${stamp_file}")" == "${expected_lower}" ]]; then
        echo "Up to date: .build/tools/licenses (${expected_lower:0:12})"
        verify_licenses_dir "${dest_lic}"
        return 0
    fi

    local archive_path="${TMP_DIR}/${LICENSES_ARCHIVE}"
    local extract_dir="${TMP_DIR}/licenses-extract"
    mkdir -p "${extract_dir}"

    download_asset "${LICENSES_ARCHIVE}" "${archive_path}"
    verify_sha256 "${archive_path}" "${LICENSES_SHA256}"
    verify_tar_members "${archive_path}"

    tar -xzf "${archive_path}" -C "${extract_dir}"
    verify_licenses_dir "${extract_dir}"

    mkdir -p "${dest_dir}"
    local staging_lic="${dest_dir}/.licenses.tmp.$$"
    rm -rf "${staging_lic}"
    cp -R "${extract_dir}" "${staging_lic}"
    rm -rf "${dest_lic}"
    mv "${staging_lic}" "${dest_lic}"
    printf '%s\n' "${expected_lower}" > "${stamp_file}"
    echo "Installed .build/tools/licenses"
}

if [[ "${FETCH_FFMPEG}" -eq 1 ]]; then
    install_ffmpeg
fi

if [[ "${FETCH_HARFBUZZ}" -eq 1 ]]; then
    install_harfbuzz_xcframework
fi

if [[ "${FETCH_LICENSES}" -eq 1 ]]; then
    install_licenses
fi

if [[ "${USE_RELEASE_CHECKSUMS}" -eq 1 ]]; then
    echo "Reminder: Pin NATIVE_DEPS_TAG and SHA-256 digests in Config/NativeDeps.env before committing."
fi
