#!/usr/bin/env bash
set -euo pipefail

# Developer ID code signing, Apple notarization, stapling, and release ZIP packaging for Fukuro.
#
# Required environment variables:
#   DEVELOPER_ID_APP : Signing identity name, e.g. "Developer ID Application: Example Name (TEAMID)"
#   NOTARY_PROFILE   : Keychain profile name registered via `xcrun notarytool store-credentials`
#                      (not required when --skip-notarize is passed)
#
# Optional environment variables:
#   APP_PATH         : Path to Release Fukuro.app (default: build/Build/Products/Release/Fukuro.app)
#   DIST_DIR         : Output directory for release archive (default: dist)
#   VERSION          : Archive version suffix (default: CFBundleShortVersionString from Info.plist)
#
# Usage:
#   DEVELOPER_ID_APP="Developer ID Application: ..." NOTARY_PROFILE="fukuro-notary" \
#     bash scripts/sign_and_notarize.sh
#
#   # Local sign + verification dry-run without uploading to Apple:
#   DEVELOPER_ID_APP="Developer ID Application: ..." \
#     bash scripts/sign_and_notarize.sh --skip-notarize

SKIP_NOTARIZE=0
for arg in "$@"; do
    case "$arg" in
        --skip-notarize)
            SKIP_NOTARIZE=1
            ;;
        -h|--help)
            sed -n '3,24p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

APP_PATH="${APP_PATH:-build/Build/Products/Release/Fukuro.app}"
DIST_DIR="${DIST_DIR:-dist}"

if [[ ! -d "$APP_PATH" ]]; then
    echo "Error: Release app bundle not found at '$APP_PATH'. Run 'make build' first." >&2
    exit 1
fi

if [[ -z "${DEVELOPER_ID_APP:-}" ]]; then
    echo "Error: DEVELOPER_ID_APP is not set." >&2
    echo "Available signing identities:" >&2
    security find-identity -v -p codesigning >&2 || true
    exit 1
fi

if [[ "$SKIP_NOTARIZE" -eq 0 && -z "${NOTARY_PROFILE:-}" ]]; then
    echo "Error: NOTARY_PROFILE is not set." >&2
    echo "Create one with: xcrun notarytool store-credentials <profile> --apple-id <id> --team-id <team> --password <app-specific-password>" >&2
    exit 1
fi

INFO_PLIST="$APP_PATH/Contents/Info.plist"
VERSION="${VERSION:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INFO_PLIST" 2>/dev/null || echo "1.0")}"
mkdir -p "$DIST_DIR"

SUBMIT_ZIP="$DIST_DIR/Fukuro-${VERSION}-submit.zip"
FINAL_ZIP="$DIST_DIR/Fukuro-${VERSION}.zip"

verify_no_pre_staple_coderesources() {
    local stage="$1"
    local root_code_resources="$APP_PATH/Contents/CodeResources"
    if [[ -e "$root_code_resources" ]]; then
        echo "Error: Unexpected '$root_code_resources' exists ($stage)." >&2
        echo "       Contents/CodeResources must only be created by 'xcrun stapler staple'." >&2
        echo "       Remove '$APP_PATH' and run a clean Release build before signing." >&2
        exit 1
    fi
}

verify_zip_no_appledouble() {
    local zip_path="$1"
    local entries bad_entries
    entries="$(unzip -Z1 "$zip_path")"
    bad_entries="$(printf '%s\n' "$entries" | grep -E '(^|/)\._|^__MACOSX/' || true)"
    if [[ -n "$bad_entries" ]]; then
        echo "Error: AppleDouble (._*) or __MACOSX entries found in '$zip_path':" >&2
        echo "$bad_entries" >&2
        exit 1
    fi
}

create_clean_zip() {
    local src_app="$1"
    local dst_zip="$2"
    rm -f "$dst_zip"
    ditto -c -k --keepParent --norsrc --noextattr "$src_app" "$dst_zip"
    verify_zip_no_appledouble "$dst_zip"
}

# Records the bare file name: the checksum is published, so it must not reveal local folders, and
# `shasum -c` has to work next to a downloaded ZIP.
write_checksum() {
    local zip_path="$1"
    local name
    name="$(basename "$zip_path")"
    (cd "$(dirname "$zip_path")" && shasum -a 256 "$name" > "$name.sha256" && shasum -c "$name.sha256")
}

echo "==> Checking app bundle before signing..."
verify_no_pre_staple_coderesources "before signing"

echo "==> Signing $APP_PATH with Hardened Runtime..."
codesign \
    --force \
    --deep \
    --options runtime \
    --timestamp \
    --sign "$DEVELOPER_ID_APP" \
    "$APP_PATH"

echo "==> Verifying code signature..."
codesign --verify --deep --strict --verbose=2 "$APP_PATH"
verify_no_pre_staple_coderesources "after signing, before stapling"

if [[ "$SKIP_NOTARIZE" -eq 1 ]]; then
    echo "==> --skip-notarize specified; packaging signed archive without notarization..."
    create_clean_zip "$APP_PATH" "$FINAL_ZIP"
    echo "==> Done (signed only): $FINAL_ZIP"
    exit 0
fi

echo "==> Creating ZIP for notarization submission..."
rm -f "$FINAL_ZIP"
create_clean_zip "$APP_PATH" "$SUBMIT_ZIP"

echo "==> Submitting to Apple notary service (profile: $NOTARY_PROFILE)..."
xcrun notarytool submit "$SUBMIT_ZIP" \
    --keychain-profile "$NOTARY_PROFILE" \
    --wait
rm -f "$SUBMIT_ZIP"

echo "==> Stapling notarization ticket..."
xcrun stapler staple "$APP_PATH"
xcrun stapler validate "$APP_PATH"

echo "==> Verifying Gatekeeper assessment..."
spctl --assess --type execute --verbose "$APP_PATH"

echo "==> Packaging final notarized release archive..."
create_clean_zip "$APP_PATH" "$FINAL_ZIP"
write_checksum "$FINAL_ZIP"

echo "==> Release ready:"
echo "    Archive : $FINAL_ZIP"
echo "    SHA-256 : $(cat "${FINAL_ZIP}.sha256")"
