#!/bin/bash
# Production player + provider regression tests, isolated from the user's history.
# HTTP/HTML fixtures are local; ffmpeg creates a seekable HLS video.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
command -v ffmpeg >/dev/null || { echo 'Install ffmpeg to generate the playback fixture.' >&2; exit 1; }
BUILD_DIR="$(mktemp -d)"
SERVER_PID=""
trap 'if [[ -n "$SERVER_PID" ]]; then kill "$SERVER_PID" 2>/dev/null || true; wait "$SERVER_PID" 2>/dev/null || true; fi; rm -rf "$BUILD_DIR"' EXIT
ffmpeg -hide_banner -loglevel error -f lavfi -i color=c=blue:s=64x64:r=2 \
  -t 90 -c:v libx264 -g 4 -pix_fmt yuv420p -hls_time 2 -hls_list_size 0 "$BUILD_DIR/video.m3u8"
ffmpeg -hide_banner -loglevel error -i "$BUILD_DIR/video.m3u8" -c copy "$BUILD_DIR/local.mp4"
python3 - "$BUILD_DIR" <<'PY' > "$BUILD_DIR/server.log" 2>&1 &
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from functools import partial
import sys
root = Path(sys.argv[1])
server = ThreadingHTTPServer(('127.0.0.1', 0), partial(SimpleHTTPRequestHandler, directory=str(root)))
(root / 'server-url').write_text(f'http://127.0.0.1:{server.server_port}')
server.serve_forever()
PY
SERVER_PID=$!
for _ in {1..50}; do [[ -f "$BUILD_DIR/server-url" ]] && break; sleep 0.1; done
SERVER_URL="$(<"$BUILD_DIR/server-url")"
xcrun swiftc -parse-as-library -swift-version 5 -target "$(uname -m)-apple-macos14.4" \
  Rezkaload/Core/*.swift Rezkaload/ViewModel.swift Rezkaload/PlayerViewModel.swift \
  Rezkaload/FloatingPlayer.swift Rezkaload/SubtitlePlayback.swift Tests/PlayerStateHarness.swift -o "$BUILD_DIR/player-state-tests"
"$BUILD_DIR/player-state-tests" "$SERVER_URL" "$BUILD_DIR/local.mp4"
