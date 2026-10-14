#!/bin/bash
# Creates update assets locally. Does not push, upload, publish, or change main.
# Upload BOTH the ZIP and appcast.xml to the same GitHub release when approved.
set -euo pipefail
APP="${1:?Usage: prepare-app-update.sh APP OUTPUT_DIR TAG [NOTES.md]}"
OUTPUT="${2:?Output directory is required}"
TAG="${3:?Release tag is required}"
TOOLS="${SPARKLE_TOOLS_DIR:?Set SPARKLE_TOOLS_DIR to SourcePackages/artifacts/sparkle/Sparkle/bin}"
ACCOUNT="almatkai.Rezkaload.updates"
PLIST="$APP/Contents/Info.plist"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$PLIST")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$PLIST")"
KEY="$(/usr/libexec/PlistBuddy -c 'Print SUPublicEDKey' "$PLIST")"
PUBLIC="$("$TOOLS/generate_keys" --account "$ACCOUNT" -p)"
[[ "$KEY" == "$PUBLIC" ]] || { echo 'App update public key does not match the signing account' >&2; exit 1; }
[[ "$BUILD" =~ ^[0-9]+([.][0-9]+)*$ ]] || { echo 'CFBundleVersion must be an increasing numeric build number' >&2; exit 1; }
[[ -d "$APP" ]] || exit 1
/usr/bin/codesign --verify --deep --strict "$APP"
mkdir -p "$OUTPUT"
ARCHIVE="$OUTPUT/Rezkaload-$TAG.zip"
[[ ! -e "$ARCHIVE" ]] || { echo 'Output archive already exists; use a fresh output directory' >&2; exit 1; }
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP" "$ARCHIVE"
if [[ -n "${4:-}" ]]; then cp "$4" "${ARCHIVE%.zip}.md"; fi
PREFIX="${UPDATE_DOWNLOAD_PREFIX:-https://github.com/almatkai/Rezkaload-updates/releases/download/$TAG/}"
"$TOOLS/generate_appcast" --account "$ACCOUNT" --maximum-deltas 0 --embed-release-notes \
  --download-url-prefix "$PREFIX" -o "$OUTPUT/appcast.xml" "$OUTPUT"
"$TOOLS/sign_update" --account "$ACCOUNT" --verify "$OUTPUT/appcast.xml"
(cd "$OUTPUT"; shasum -a 256 "$(basename "$ARCHIVE")" > "$(basename "$ARCHIVE").sha256")
printf 'Ready: %s (build %s)\nUpload the ZIP and signed appcast.xml together.\n' "$VERSION" "$BUILD"
