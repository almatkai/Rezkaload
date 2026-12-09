#!/bin/bash
# Desktop regression: opens a fixture player and enters/leaves full screen.
# Requires ffmpeg and Screen Recording permission for the invoking terminal.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
command -v ffmpeg >/dev/null || { echo 'Install ffmpeg to generate the white fixture video.' >&2; exit 1; }
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT
ffmpeg -hide_banner -loglevel error -f lavfi -i color=c=white:s=960x540:r=24 \
  -t 60 -c:v libx264 -pix_fmt yuv420p "$BUILD_DIR/white.mp4"
xcrun swiftc -parse-as-library -swift-version 5 -target "$(uname -m)-apple-macos14.4" \
  Rezkaload/Core/*.swift Rezkaload/ViewModel.swift Rezkaload/PlayerViewModel.swift \
  Rezkaload/FloatingPlayer.swift Rezkaload/SubtitlePlayback.swift Rezkaload/PlayerView.swift \
  Rezkaload/WatchTogetherController.swift Rezkaload/WatchTogetherView.swift Tests/PlayerBrightnessHarness.swift \
  -o "$BUILD_DIR/player-brightness-tests"
"$BUILD_DIR/player-brightness-tests" "$BUILD_DIR/white.mp4" "$BUILD_DIR"
