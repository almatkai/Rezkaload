#!/usr/bin/env python3
"""Local HTTP fixtures for integration tests. No connection to a movie site."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import time


def packet(marker):
    return bytes([0x47, marker]) + bytes(186)


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        path = self.path
        if path == '/master.m3u8':
            self.send_response(302)
            self.send_header('Location', '/cdn/master.m3u8')
            self.end_headers()
            return
        if path == '/sample.m3u8':
            body = b'#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\n/sample.ts\n#EXT-X-ENDLIST\n'
        elif path == '/sample.ts':
            body = (Path(__file__).resolve().parent.parent / 'Tests/RezkaloadCoreTests/Fixtures/sample.ts').read_bytes()
        elif path == '/cdn/master.m3u8':
            body = b'#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=42,RESOLUTION=1280x720\n./media-v1-a4.m3u8\n'
        elif path in ['/cdn/media-v1-a4.m3u8', '/failure.m3u8', '/invalid.m3u8', '/cancel.m3u8', '/partial.m3u8', '/delete-active.m3u8']:
            second = '/missing.ts' if path == '/failure.m3u8' else '/html.ts' if path == '/invalid.m3u8' else '/partial.ts' if path == '/partial.m3u8' else '/slow.ts' if path == '/delete-active.m3u8' else '/second-v1-a4.ts'
            first = '/slow.ts' if path == '/cancel.m3u8' else '/first-v1-a4.ts'
            body = f'#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\n{first}\n#EXTINF:1.25,\n{second}\n#EXT-X-ENDLIST\n'.encode()
        elif path == '/missing.ts':
            self.send_response(404)
            self.end_headers()
            return
        elif path == '/html.ts':
            body = b'<html>Access denied</html>'
        elif path == '/slow.ts':
            time.sleep(4)
            body = packet(3) * 2
        elif path == '/first-v1-a4.ts':
            time.sleep(0.15)  # Finish out of order to verify ordered concatenation.
            body = packet(1) * 2
        elif path in ['/second-v1-a4.ts', '/partial.ts']:
            body = packet(2) * 2
        else:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(206 if path == '/partial.ts' else 200)
        # Deliberately mislabel html.ts to exercise MPEG-TS byte validation.
        self.send_header('Content-Type', 'application/octet-stream')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass


if __name__ == '__main__':
    ThreadingHTTPServer(('127.0.0.1', 18739), Handler).serve_forever()
