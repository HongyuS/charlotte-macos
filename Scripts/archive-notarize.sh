#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
#
# Archives, submits for Apple Developer ID notarization via Xcode's native distribution
# pipeline, staples, exports Charlotte.app, and installs the finalized .xcarchive atomically
# into Xcode Organizer's Archives directory so Organizer immediately shows "Ready to distribute"
# with "Show Status Log" and "Export Notarized App" enabled.
#
# Signing credentials are never hardcoded in this script. Configure them locally in gitignored
# Config/LocalSigning.xcconfig (see Config/LocalSigning.xcconfig.example) or via environment
# variables DEVELOPMENT_TEAM and CODE_SIGN_IDENTITY.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EXPORT_DIR="${EXPORT_DIR:-${ROOT_DIR}/.build/export}"
ARCHIVES_ROOT="${ARCHIVES_ROOT:-${HOME}/Library/Developer/Xcode/Archives}"
NOTARY_POLL_INTERVAL="${NOTARY_POLL_INTERVAL:-15}"
NOTARY_TIMEOUT_SECONDS="${NOTARY_TIMEOUT_SECONDS:-1800}"
ARCHIVE_ONLY=0
SKIP_ORGANIZER_INSTALL=0

usage() {
    cat <<'EOF'
Usage: Scripts/archive-notarize.sh [options]

Options:
  --archive-only             Build, sign, and verify the Release .xcarchive without uploading to Apple.
  --skip-organizer-install   Keep the finalized .xcarchive under .build/archive/ instead of moving it
                             into ~/Library/Developer/Xcode/Archives/YYYY-MM-DD/.
  -h, --help                 Show this help text.

Environment overrides:
  DEVELOPMENT_TEAM           Apple Developer Team ID (defaults to Config/LocalSigning.xcconfig).
  CODE_SIGN_IDENTITY         Developer ID Application signing identity (defaults to Release entry in
                             Config/LocalSigning.xcconfig).
  EXPORT_DIR                 Destination directory for the exported notarized Charlotte.app
                             (default: .build/export).
  ARCHIVES_ROOT              Xcode Archives root (default: ~/Library/Developer/Xcode/Archives).
  NOTARY_POLL_INTERVAL       Seconds between -exportNotarizedApp polls (default: 15).
  NOTARY_TIMEOUT_SECONDS     Maximum seconds to wait for Apple notarization (default: 1800).
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --archive-only)
            ARCHIVE_ONLY=1
            shift
            ;;
        --skip-organizer-install)
            SKIP_ORGANIZER_INSTALL=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR[archive-notarize]: Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

require_cmd() {
    if ! command -v "$1" >/dev/null 2>&1; then
        echo "ERROR[archive-notarize]: Required tool '$1' not found in PATH." >&2
        exit 1
    fi
}

for cmd in swift cargo xcodegen xcodebuild codesign xcrun plutil spctl python3 ditto security; do
    require_cmd "${cmd}"
done

resolve_xcconfig_setting() {
    local key="$1"
    local cfg parsed
    for cfg in "${ROOT_DIR}/Config/LocalSigning.xcconfig" "${ROOT_DIR}/LocalSigning.xcconfig"; do
        if [[ -f "${cfg}" ]]; then
            parsed="$(awk -v key="${key}" '
                {
                    line = $0
                    sub(/\/\/.*$/, "", line)
                    if (line ~ "^[[:space:]]*" key "\\[config=Release\\][[:space:]]*=") {
                        sub("^[[:space:]]*" key "\\[config=Release\\][[:space:]]*=[[:space:]]*", "", line)
                        sub(/[[:space:]]+$/, "", line)
                        gsub(/^"|"$/, "", line)
                        matched = line
                        next
                    }
                    if (line ~ "^[[:space:]]*" key "[[:space:]]*=") {
                        sub("^[[:space:]]*" key "[[:space:]]*=[[:space:]]*", "", line)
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
            if [[ -n "${parsed}" ]]; then
                printf '%s' "${parsed}"
                return 0
            fi
        fi
    done
    return 0
}

TEAM_ID="${DEVELOPMENT_TEAM:-$(resolve_xcconfig_setting DEVELOPMENT_TEAM)}"
SIGN_IDENTITY="${CODE_SIGN_IDENTITY:-$(resolve_xcconfig_setting CODE_SIGN_IDENTITY)}"

if [[ -z "${TEAM_ID}" || "${TEAM_ID}" == *"YOUR_APPLE_TEAM_ID"* ]]; then
    echo "ERROR[archive-notarize]: Missing real DEVELOPMENT_TEAM. Configure gitignored Config/LocalSigning.xcconfig (from Config/LocalSigning.xcconfig.example) or set DEVELOPMENT_TEAM." >&2
    exit 1
fi

if [[ -z "${SIGN_IDENTITY}" || "${SIGN_IDENTITY}" == "-" || "${SIGN_IDENTITY}" == *"YOUR_APPLE_TEAM_ID"* || "${SIGN_IDENTITY}" != Developer\ ID\ Application* ]]; then
    echo "ERROR[archive-notarize]: Release CODE_SIGN_IDENTITY must be a 'Developer ID Application' certificate (got: '${SIGN_IDENTITY}'). Configure gitignored Config/LocalSigning.xcconfig." >&2
    exit 1
fi

if ! security find-identity -v -p codesigning | grep -Fq "\"${SIGN_IDENTITY}\""; then
    echo "ERROR[archive-notarize]: Signing identity not found in Keychain: ${SIGN_IDENTITY}" >&2
    exit 1
fi

STAGE_DIR="$(mktemp -d /tmp/charlotte-archive-XXXXXX)"
cleanup() {
    rm -rf "${STAGE_DIR}"
}
trap cleanup EXIT

cd "${ROOT_DIR}"

echo "==> Step 1/7: Ensuring prebuilt native dependencies & Rust static library"
if [[ ! -x "${ROOT_DIR}/.build/tools/ffmpeg" || ! -d "${ROOT_DIR}/Vendor/HarfBuzzSubset.xcframework" || ! -d "${ROOT_DIR}/.build/tools/licenses" ]]; then
    "${ROOT_DIR}/Scripts/fetch-native-deps.sh"
fi
(cd "${ROOT_DIR}/Rust/charlotte-cards" && cargo build --release)

echo "==> Step 2/7: Building fresh Release charlotte-cli (arm64) & generating Charlotte.xcodeproj"
swift build --package-path "${ROOT_DIR}/Packages/CharlotteEngine" -c release --product charlotte-cli --arch arm64
xcodegen generate --spec "${ROOT_DIR}/project.yml"

STAMP_DAY="$(date +%Y-%m-%d)"
STAMP_HM="$(date '+%Y-%m-%d, %H.%M')"
ARCHIVE_NAME="Charlotte ${STAMP_HM}.xcarchive"
STAGE_ARCHIVE="${STAGE_DIR}/${ARCHIVE_NAME}"

echo "==> Step 3/7: Archiving Release Charlotte.app in temporary staging area"
xcodebuild \
    -project "${ROOT_DIR}/Charlotte.xcodeproj" \
    -scheme Charlotte \
    -configuration Release \
    -destination 'generic/platform=macOS' \
    -archivePath "${STAGE_ARCHIVE}" \
    "DEVELOPMENT_TEAM=${TEAM_ID}" \
    "CODE_SIGN_STYLE=Manual" \
    "CODE_SIGN_IDENTITY=${SIGN_IDENTITY}" \
    "AD_HOC_CODE_SIGNING_ALLOWED=NO" \
    "CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO" \
    "OTHER_CODE_SIGN_FLAGS=--timestamp" \
    archive

ARCHIVED_APP="${STAGE_ARCHIVE}/Products/Applications/Charlotte.app"

echo "==> Step 4/7: Pre-upload bundle, timestamp, and entitlement gate"
"${ROOT_DIR}/Scripts/verify-bundle.sh" "${ARCHIVED_APP}"

for bin in \
    "${ARCHIVED_APP}" \
    "${ARCHIVED_APP}/Contents/Frameworks/CharlotteEngine/bin/ffmpeg" \
    "${ARCHIVED_APP}/Contents/Helpers/charlotte-cli"; do
    sig_out="$(codesign -dvv "${bin}" 2>&1)"
    if [[ "${sig_out}" != *"Timestamp="* ]]; then
        echo "ERROR[archive-notarize]: Missing secure Apple timestamp on ${bin}" >&2
        exit 1
    fi
    if [[ "${sig_out}" != *"Authority=Developer ID Application:"* ]]; then
        echo "ERROR[archive-notarize]: Expected Developer ID Application authority on ${bin}" >&2
        exit 1
    fi
done

if codesign -d --entitlements - --xml "${ARCHIVED_APP}" 2>/dev/null | grep -q "com.apple.security.get-task-allow"; then
    echo "ERROR[archive-notarize]: Archived app contains forbidden com.apple.security.get-task-allow entitlement." >&2
    exit 1
fi

install_archive() {
    local dest_dir final_archive
    if [[ "${SKIP_ORGANIZER_INSTALL}" -eq 1 ]]; then
        dest_dir="${ROOT_DIR}/.build/archive"
    else
        dest_dir="${ARCHIVES_ROOT}/${STAMP_DAY}"
    fi
    mkdir -p "${dest_dir}"
    final_archive="${dest_dir}/${ARCHIVE_NAME}"
    if [[ -e "${final_archive}" ]]; then
        final_archive="${dest_dir}/Charlotte $(date '+%Y-%m-%d, %H.%M.%S').xcarchive"
    fi
    # Atomic move into Xcode's Archives directory ONLY after Info.plist & Submissions are finalized
    # so a running Xcode Organizer immediately indexes the complete Ready-to-distribute state.
    mv "${STAGE_ARCHIVE}" "${final_archive}"
    printf '%s' "${final_archive}"
}

if [[ "${ARCHIVE_ONLY}" -eq 1 ]]; then
    FINAL_ARCHIVE="$(install_archive)"
    echo "OK[archive-notarize]: Archive-only build verified at ${FINAL_ARCHIVE}"
    exit 0
fi

echo "==> Step 5/7: Uploading archive to Apple Notary Service via Xcode distribution pipeline"
EXPORT_OPTIONS="${STAGE_DIR}/ExportOptions.plist"
cat <<EOF > "${EXPORT_OPTIONS}"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>developer-id</string>
    <key>destination</key>
    <string>upload</string>
    <key>teamID</key>
    <string>${TEAM_ID}</string>
    <key>signingStyle</key>
    <string>manual</string>
    <key>signingCertificate</key>
    <string>Developer ID Application</string>
</dict>
</plist>
EOF

xcodebuild -exportArchive \
    -archivePath "${STAGE_ARCHIVE}" \
    -exportOptionsPlist "${EXPORT_OPTIONS}" \
    -allowProvisioningUpdates

SUBMISSION_ID="$(/usr/libexec/PlistBuddy -c 'Print :Distributions:0:identifier' "${STAGE_ARCHIVE}/Info.plist" 2>/dev/null || true)"
if [[ -z "${SUBMISSION_ID}" ]]; then
    echo "ERROR[archive-notarize]: Archive Info.plist missing Distributions[0].identifier after upload." >&2
    exit 1
fi
echo "==> Submitted to Apple Notary Service (identifier=${SUBMISSION_ID})"

echo "==> Step 6/7: Polling Apple Notary Service & exporting stapled Charlotte.app"
STAGE_EXPORT="${STAGE_DIR}/export"
START_TS="$(date +%s)"
EXPORT_SUCCEEDED=0

while true; do
    rm -rf "${STAGE_EXPORT}"
    mkdir -p "${STAGE_EXPORT}"
    if xcodebuild -exportNotarizedApp \
        -archivePath "${STAGE_ARCHIVE}" \
        -exportPath "${STAGE_EXPORT}" \
        -allowProvisioningUpdates; then
        EXPORT_SUCCEEDED=1
        break
    fi

    NOTARY_LOG="${STAGE_ARCHIVE}/Submissions/${SUBMISSION_ID}/notarization-log.json"
    if [[ -f "${NOTARY_LOG}" ]]; then
        notary_status="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("status",""))' "${NOTARY_LOG}" 2>/dev/null || true)"
        if [[ "${notary_status}" == "Invalid" || "${notary_status}" == "Rejected" ]]; then
            echo "ERROR[archive-notarize]: Apple Notary Service rejected submission (${notary_status}). Log:" >&2
            cat "${NOTARY_LOG}" >&2
            exit 1
        fi
    fi

    NOW_TS="$(date +%s)"
    ELAPSED="$((NOW_TS - START_TS))"
    if (( ELAPSED >= NOTARY_TIMEOUT_SECONDS )); then
        echo "ERROR[archive-notarize]: Timed out after ${ELAPSED}s waiting for notarization (${SUBMISSION_ID})." >&2
        exit 1
    fi
    echo "    Notarization still in progress (${ELAPSED}s elapsed); retrying in ${NOTARY_POLL_INTERVAL}s..."
    sleep "${NOTARY_POLL_INTERVAL}"
done

if [[ "${EXPORT_SUCCEEDED}" -ne 1 || ! -d "${STAGE_EXPORT}/Charlotte.app" ]]; then
    echo "ERROR[archive-notarize]: Exported Charlotte.app not found after -exportNotarizedApp." >&2
    exit 1
fi

echo "==> Step 7/7: Verifying notarization log, stapled tickets, Organizer Info.plist, and final export"
SUBMISSION_DIR="${STAGE_ARCHIVE}/Submissions/${SUBMISSION_ID}"
NOTARY_LOG="${SUBMISSION_DIR}/notarization-log.json"
SUBMISSION_APP="${SUBMISSION_DIR}/Charlotte.app"

if [[ ! -f "${NOTARY_LOG}" ]]; then
    echo "ERROR[archive-notarize]: Expected notarization-log.json at ${NOTARY_LOG}" >&2
    exit 1
fi

# Validate both stapled copies before updating Organizer status metadata.
xcrun stapler validate "${STAGE_EXPORT}/Charlotte.app"
xcrun stapler validate "${SUBMISSION_APP}"

# Sync Distributions[0] from processingEvent -> processingCompletedEvent strictly from verified
# Apple notarization-log.json so Xcode Organizer immediately displays "Ready to distribute" and
# enables "Show Status Log" + "Export Notarized App".
python3 - "${STAGE_ARCHIVE}" "${SUBMISSION_ID}" <<'PY'
import datetime, json, os, plistlib, sys

arc_path, sub_id = sys.argv[1], sys.argv[2]
plist_path = os.path.join(arc_path, "Info.plist")
log_path = os.path.join(arc_path, "Submissions", sub_id, "notarization-log.json")

with open(log_path, "r", encoding="utf-8") as f:
    notary_log = json.load(f)

status = notary_log.get("status")
status_code = notary_log.get("statusCode")
issues = notary_log.get("issues")
if status != "Accepted" or status_code != 0 or issues:
    sys.stderr.write(f"ERROR[archive-notarize]: Notarization did not cleanly accept: status={status!r} code={status_code!r} issues={issues!r}\n")
    sys.exit(1)

with open(plist_path, "rb") as f:
    plist = plistlib.load(f)

dist = plist["Distributions"][0]
completed_iso = datetime.datetime.fromtimestamp(
    os.path.getmtime(log_path), tz=datetime.timezone.utc
).strftime("%Y-%m-%dT%H:%M:%SZ")

dist.pop("processingEvent", None)
dist["processingCompletedEvent"] = {
    "date": completed_iso,
    "errors": [],
    "infoMessages": [],
    "shortTitle": "Ready",
    "state": "success",
    "title": "Ready to distribute",
    "warnings": [],
}

with open(plist_path, "wb") as f:
    plistlib.dump(plist, f, fmt=plistlib.FMT_XML, sort_keys=True)
PY

plutil -lint "${STAGE_ARCHIVE}/Info.plist"

# Stage exported notarized app to EXPORT_DIR and verify thoroughly.
mkdir -p "${EXPORT_DIR}"
rm -rf "${EXPORT_DIR}/Charlotte.app"
ditto "${STAGE_EXPORT}/Charlotte.app" "${EXPORT_DIR}/Charlotte.app"

"${ROOT_DIR}/Scripts/verify-bundle.sh" "${EXPORT_DIR}/Charlotte.app"
xcrun stapler validate "${EXPORT_DIR}/Charlotte.app"
spctl -a -vvv -t exec "${EXPORT_DIR}/Charlotte.app" || true

FINAL_ARCHIVE="$(install_archive)"

echo ""
echo "OK[archive-notarize]:"
echo "  Xcode Organizer Archive : ${FINAL_ARCHIVE}"
echo "  Exported Notarized App  : ${EXPORT_DIR}/Charlotte.app"
echo "  Notarization Identifier : ${SUBMISSION_ID}"
