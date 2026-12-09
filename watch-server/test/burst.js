// Local acceptance load only: 2 x assumed test peak (50 rooms / 100 connections).
// Both server and ws load generator share a process: RSS is NOT server-only sizing data.
import assert from 'node:assert/strict';
import { createWatchServer } from '../server.js';
import { Client, catalog, assertScheduled } from './helpers.js';

const roomCount = 100;
const connectionCount = roomCount * 2;
const rssBaseline = process.memoryUsage().rss;
let rssPeakSampled = rssBaseline;
const sample = () => { rssPeakSampled = Math.max(rssPeakSampled, process.memoryUsage().rss); };
const sampler = setInterval(sample, 5);
const app = createWatchServer({ host: '127.0.0.1', port: 0 });
const clients = [];
const started = performance.now();
let completed = false;
try {
  const address = await app.listen();
  const url = `ws://127.0.0.1:${address.port}/ws`;
  // Synchronous connection launch, not a gradual steady-state ramp.
  await Promise.all(Array.from({ length: connectionCount }, () => {
    const client = new Client(url);
    clients.push(client);
    return client.open();
  }));
  sample();
  const welcomes = await Promise.all(clients.slice(0, roomCount).map(host => host.request('create', { name: 'Load host' }, 'welcome')));
  await Promise.all(clients.slice(roomCount).map((guest, i) => guest.request('join', { code: welcomes[i].code, name: 'Load guest' }, 'welcome')));
  assert.equal(app.getMetrics().rooms, roomCount);
  assert.equal(app.getMetrics().connections, connectionCount);
  await Promise.all(welcomes.map(async (_welcome, i) => {
    const host = clients[i];
    const guest = clients[roomCount + i];
    let s = await host.request('media', { descriptor: catalog });
    s = await host.ready(s);
    s = await guest.ready(s);
    s = await host.control(s, 'play');
    assertScheduled(s);
    s = await guest.control(s, 'seek', { position: 20 });
    assert.equal(s.state.paused, true);
    s = await host.ready(s);
    s = await guest.ready(s);
    assertScheduled(s);
    await host.control(s, 'pause');
  }));
  sample();
  assert.equal(app.getMetrics().errors_total, 0);
  assert.equal(app.getMetrics().rejected_total, 0);
  completed = true;
} finally {
  await app.close();
  for (const client of clients) client.ws.terminate();
  await Promise.all(clients.map(client => client.closed));
  sample();
  clearInterval(sampler);
}
assert.equal(app.getMetrics().rooms, 0);
assert.equal(app.getMetrics().connections, 0);
console.log(JSON.stringify({
  ok: completed,
  scope: 'loopback port 0; server + load generator in one process; no production capacity claim',
  expected_test_peak_rooms: 50,
  multiplier: 2,
  rooms: roomCount,
  connections: connectionCount,
  elapsed_ms: Math.round(performance.now() - started),
  rss_baseline_bytes: rssBaseline,
  rss_peak_sampled_bytes: rssPeakSampled,
  rss_high_water_bytes: process.resourceUsage().maxRSS * 1024,
  rss_after_shutdown_bytes: process.memoryUsage().rss,
  remaining_rooms: app.getMetrics().rooms,
  remaining_connections: app.getMetrics().connections,
}, null, 2));
