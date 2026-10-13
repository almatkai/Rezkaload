#!/bin/bash
# Run with the local fixture server active (see README). Builds the production
# ViewModel together with Core so this tests actual queue/cache orchestration.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${REZKALOAD_TEST_SERVER:?Start test-download-server.py and set REZKALOAD_TEST_SERVER}"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT
xcrun swiftc -parse-as-library -swift-version 5 -target "$(uname -m)-apple-macos14.4" \
  Rezkaload/Core/*.swift Rezkaload/ViewModel.swift Tests/AppStateHarness.swift \
  -o "$BUILD_DIR/app-state-tests"
"$BUILD_DIR/app-state-tests"
