import test from 'node:test';
import assert from 'node:assert/strict';
import { setTimeout as delay } from 'node:timers/promises';
import { setup, pair } from './helpers.js';
import { createWatchServer } from '../server.js';

test('server clock remains monotonic across wall-clock jumps', async t => {
  const { client } = await setup(t);
  const peer = await client();
  const first = await peer.request('ping', { t0: 1 }, 'pong');
  const realDateNow = Date.now;
  try {
    Date.now = () => realDateNow() - 86400000;
    await delay(10);
    const backward = await peer.request('ping', { t0: 2 }, 'pong');
    assert.ok(backward.serverTime >= first.serverTime);
    Date.now = () => realDateNow() + 86400000;
    const forward = await peer.request('ping', { t0: 3 }, 'pong');
    assert.ok(forward.serverTime >= backward.serverTime);
    assert.ok(forward.serverTime - first.serverTime < 2000);
  } finally {
    Date.now = realDateNow;
  }
});

test('room with all peers disconnected is removed after host grace, not left as an empty leak', async t => {
  const { host, guest, app } = await pair(t, { reservationMs: 25, maintenanceMs: 5 });
  host.ws.terminate();
  guest.ws.terminate();
  await Promise.all([host.closed, guest.closed]);
  await delay(75);
  assert.equal(app.getMetrics().rooms, 0);
  assert.equal(app.getMetrics().reservations, 0);
});

test('listen/shutdown clear maintenance and heartbeat timers, including listen/close race', async t => {
  const realSetInterval = globalThis.setInterval;
  const realClearInterval = globalThis.clearInterval;
  const intervals = new Set();
  globalThis.setInterval = (...args) => {
    const timer = realSetInterval(...args);
    intervals.add(timer);
    return timer;
  };
  globalThis.clearInterval = timer => {
    intervals.delete(timer);
    return realClearInterval(timer);
  };
  try {
    const { app } = await setup(t);
    assert.equal(intervals.size, 2);
    await app.close();
    assert.equal(intervals.size, 0);
    const racing = createWatchServer({ host: '127.0.0.1', port: 0 });
    const listening = racing.listen();
    await racing.close();
    await listening;
    assert.equal(intervals.size, 0);
  } finally {
    for (const timer of intervals) realClearInterval(timer);
    globalThis.setInterval = realSetInterval;
    globalThis.clearInterval = realClearInterval;
  }
});
