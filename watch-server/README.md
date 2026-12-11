# Watch-together room server

Node >=22.12, ESM, `ws` 8.23.1. Protocol: [`../docs/watch-together-protocol.md`](../docs/watch-together-protocol.md). One process and in-memory state only; restart loses rooms. No video/file relay, persistence, or payload/code/token logging.

```sh
npm ci
npm test
npm run test:burst
# Local development only:
HOST=127.0.0.1 PORT=8080 npm start
```

External service/WSS deployment is not configured or authorized here. Native clients omit Origin; provided Origin is rejected unless explicitly included in the comma-separated `ALLOWED_ORIGINS`. Forwarded IP headers are never trusted.

## Embedding / tests

```js
import { createWatchServer } from './server.js';
const app = createWatchServer({ host: '127.0.0.1', port: 0 }); // synchronous; no listener yet
const address = await app.listen();
app.address();
app.server; // underlying HTTP server
app.getMetrics(); // aggregate counts, RSS, uptime; no room or participant identifiers
await app.close(); // idempotent, closes peers and clears timers
```

`GET /healthz` is a minimal health object; `GET /metrics` exposes aggregate Prometheus-format metrics. WS endpoint is exactly `/ws` with no query string.

Injectable options (milliseconds unless noted):

| Option | Default |
| --- | ---: |
| `maxRooms` | 100 |
| `maxConnections` | 400 |
| `maxConnectionsPerIP` | 400 |
| `messagesPerSecond` | 10 |
| `messageBurst` | 20 |
| `maxBufferedAmount` (bytes) | 65536 |
| `authTimeoutMs` | 10000 |
| `reservationMs` | 60000 |
| `maxAgeMs` | 43200000 |
| `heartbeatMs` | 15000 |
| `maintenanceMs` | 250 |
| `playingSnapshotMs` | 1000 |
| `pausedSnapshotMs` | 5000 |
| `startDelayMs` | 400 |
| `shutdownTimeoutMs` | 1000 |

The 16KiB inbound payload limit is fixed. Catalog descriptors have an additional 14KiB UTF-8 JSON budget, reserving 2KiB for peer names/state/welcome metadata so outbound messages also fit the frame budget. Tests use actual WS clients and only bind `127.0.0.1:0`. Backpressure tests inject the server socket's queued-byte measurement at the ws boundary because the loopback kernel may absorb small messages; they do not claim to reproduce real WAN saturation. No Docker, firewall, or route changes are needed.

The burst launches 200 connections / 100 rooms synchronously, twice an assumed *test* peak of 100 connections / 50 rooms. Each room runs media/readiness/play/seek/barrier/readiness/pause, then all connections are shut down. It reports baseline, sampled peak, OS RSS high-water, and post-shutdown RSS. Server and load generator share a process: these measurements are not server-only capacity estimates, and the 100-room admission limit is not derived from memory sizing. No production resource limits are inferred from this run.

## v1 interpretation

- v3 keeps wire version 1: every participant may send `media` (including `null`); only the creator may `close`. `mediaBy` in welcome/snapshot identifies the last sender and survives their departure.
- Catalog descriptors may contain an exact, validated `stream` hint (signed HTTP(S) queries preserved). The full descriptor still fits 14 KiB. These URLs/referers/subtitles are never logged; local descriptors cannot carry hints.

- A catalog year is text in the shared fixture; omitted unknown `year`/`voiceTitle` metadata is accepted, and legacy numeric years remain accepted.
- An omitted ready `duration` means no new measurement, not removal of a known duration. Measurements persist within an epoch and reset on media replacement. Catalog mismatches over 2s and local differences over 0.5s prevent play.
- A failed play while not ready returns `not_ready` without arming autoplay. Seek while playing/buffering retains existing intent, but explicit pause, join/rejoin and disconnect cancel it as specified. Reconnect requires fresh readiness and a new explicit play.
