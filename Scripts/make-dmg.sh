#!/usr/bin/env bash
# Package a signed VoiceDictation.app into a drag-to-Applications disk image.
#
#   Scripts/make-dmg.sh [path/to/VoiceDictation.app] [out-dir]
#
# Defaults: build/VoiceDictation.app (from Scripts/build-app.sh) and build/.
# Output: <out-dir>/VoiceDictation-<CFBundleShortVersionString>.dmg
#
# The image itself is not signed: the app's self-signed identity is not a
# Developer ID, so a signature on the image would not change Gatekeeper's verdict.
# This script never touches a keychain.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${1:-$ROOT/build/VoiceDictation.app}"
OUT_DIR="${2:-$ROOT/build}"
APP_NAME="VoiceDictation"
VOLUME_NAME="Voice Dictation"

if [[ ! -d "$APP/Contents" ]]; then
    echo "error: no app bundle at $APP (run Scripts/build-app.sh first)" >&2
    exit 1
fi

echo "==> Verifying the code signature of $APP"
if ! codesign --verify --deep --strict "$APP"; then
    echo "error: $APP is unsigned or its signature is invalid; rebuild it with Scripts/build-app.sh" >&2
    exit 1
fi

if ! version="$(plutil -extract CFBundleShortVersionString raw -o - "$APP/Contents/Info.plist")"; then
    echo "error: could not read CFBundleShortVersionString from $APP/Contents/Info.plist" >&2
    exit 1
fi
if [[ ! "$version" =~ ^[0-9A-Za-z][0-9A-Za-z._-]*$ ]]; then
    echo "error: unusable CFBundleShortVersionString '$version'" >&2
    exit 1
fi

mkdir -p "$OUT_DIR"
DMG="$(cd "$OUT_DIR" && pwd)/$APP_NAME-$version.dmg"

stage="$(mktemp -d "${TMPDIR:-/tmp}/voicedictation-dmg.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
# ditto keeps the signature, extended attributes and resource forks intact.
ditto "$APP" "$stage/$APP_NAME.app"
ln -s /Applications "$stage/Applications"

echo "==> Creating $DMG"
hdiutil create -volname "$VOLUME_NAME" -srcfolder "$stage" -format UDZO -fs HFS+ -ov "$DMG"

echo "==> Verifying $DMG"
if ! hdiutil verify "$DMG"; then
    rm -f "$DMG"
    echo "error: hdiutil verify failed; removed $DMG" >&2
    exit 1
fi

echo "==> SHA-256"
shasum -a 256 "$DMG"
