#!/bin/bash
# Launch an isolated real AVPlayerView for GUI interception checks. No listener.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
OUTPUT="${1:-/tmp/rezkaload-v2-mac}"
mkdir -p "$OUTPUT/AVKitInterception.app/Contents/MacOS"
ffmpeg -hide_banner -loglevel error -y -f lavfi -i testsrc2=size=960x540:rate=24 -t 120 -c:v libx264 -pix_fmt yuv420p "$OUTPUT/interception.mp4"
cat > "$OUTPUT/AVKitInterception.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>dev.rezkaload.avkit-interception</string><key>CFBundleExecutable</key><string>AVKitInterception</string><key>CFBundleName</key><string>AVKitInterception</string></dict></plist>
PLIST
xcrun swiftc -parse-as-library -swift-version 5 Rezkaload/Core/*.swift scripts/test-player-avkit.swift -o "$OUTPUT/AVKitInterception.app/Contents/MacOS/AVKitInterception"
if [[ "${2:-}" == "--self-test" ]]; then
  "$OUTPUT/AVKitInterception.app/Contents/MacOS/AVKitInterception" --self-test
fi
printf 'Harness: %s\n' "$OUTPUT/AVKitInterception.app"
