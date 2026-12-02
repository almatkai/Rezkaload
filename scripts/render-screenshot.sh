#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
TARGET_DIR="${1:-/Users/almat/.t3/userdata/providers/antigravity/ac0a3dfd6dddb20962cecff6ee5fe65e19d3923be20e52c5ab52ff877f7e4c32/antigravity-acp/brain/c1dac103-6e33-465a-aa9c-348b4c3ecb0b}"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT

xcrun swiftc -parse-as-library -swift-version 5 -target "$(uname -m)-apple-macos14.4" \
  Rezkaload/Core/*.swift \
  Rezkaload/ViewModel.swift \
  Rezkaload/PlayerViewModel.swift \
  Rezkaload/FloatingPlayer.swift \
  Rezkaload/SubtitlePlayback.swift \
  Rezkaload/DownloadsListView.swift \
  scripts/RenderScreenshot.swift \
  -o "$BUILD_DIR/render-screenshot"

"$BUILD_DIR/render-screenshot" "$TARGET_DIR"
