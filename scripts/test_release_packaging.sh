#!/usr/bin/env bash
set -euo pipefail

# Runs sign_and_notarize.sh with stand-ins for Apple's tools (nothing is signed or uploaded) and
# checks that the published checksum names only the ZIP, whatever kind of DIST_DIR is given.

SCRIPT="$(cd "$(dirname "$0")" && pwd)/sign_and_notarize.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/bin" "$WORK/Fukuro.app/Contents"
for tool in codesign xcrun spctl; do
    printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/$tool"
    chmod +x "$WORK/bin/$tool"
done
/usr/libexec/PlistBuddy -c 'Add :CFBundleShortVersionString string 9.9.9' "$WORK/Fukuro.app/Contents/Info.plist" >/dev/null

cd "$WORK"
for dist in "$WORK/absolute dist" "relative"; do
    PATH="$WORK/bin:$PATH" DEVELOPER_ID_APP=test NOTARY_PROFILE=test \
        APP_PATH="$WORK/Fukuro.app" DIST_DIR="$dist" bash "$SCRIPT" >/dev/null
    if ! grep -Eq '^[0-9a-f]{64}  Fukuro-9\.9\.9\.zip$' "$dist/Fukuro-9.9.9.zip.sha256"; then
        echo "FAIL: unexpected checksum file for DIST_DIR='$dist':" >&2
        cat "$dist/Fukuro-9.9.9.zip.sha256" >&2
        exit 1
    fi
    (cd "$dist" && shasum -c Fukuro-9.9.9.zip.sha256 >/dev/null)
done
echo "Release packaging: OK"
