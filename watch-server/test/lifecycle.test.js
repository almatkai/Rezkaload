import test from 'node:test';
import assert from 'node:assert/strict';
import { WebSocket } from 'ws';
import { createWatchServer } from '../server.js';
import { pair, prepared, setup, catalog, assertScheduled } from './helpers.js';

function resumeFields(welcome, overrides = {}) {
  return { code: welcome.code, participantId: welcome.participantId, resumeToken: welcome.resumeToken, ...overrides };
}

async function rejected(url, expected, options = {}) {
  const socket = new WebSocket(url, options);
  socket.on('error', () => {});
  const status = await new Promise((resolve, reject) => {
    socket.once('unexpected-response', (_request, response) => {
      response.resume();
      socket.terminate();
      resolve(response.statusCode);
    });
    socket.once('open', () => { socket.terminate(); reject(new Error('Upgrade unexpectedly accepted')); });
  });
  assert.equal(status, expected);
}

test('disconnect keeps the reservation and the others watching; a resumed viewer catches up without stopping anyone', async t => {
  const { host, guest, joined, state, client } = await prepared(t);
  const playing = await host.control(state, 'play');
  const mark = host.messages.length;
  guest.ws.terminate();
  await guest.closed;
  let s = await host.wait('snapshot', m => m.peers.some(p => !p.connected), mark);
  assert.equal(s.state.paused, false, 'the host keeps watching');
  assert.equal(s.state.revision, playing.state.revision);
  assert.equal(s.barrier, playing.barrier);
  assert.equal(s.peers.length, 2);
  assert.equal(s.peers.find(p => !p.isHost).connected, false);
  const returned = await client();
  const welcome = await returned.request('resume', resumeFields(joined), 'welcome');
  assert.equal(welcome.participantId, joined.participantId);
  assert.equal(welcome.isHost, false);
  assert.equal(welcome.state.paused, false, 'the room is still running when the viewer returns');
  assert.equal(welcome.peers.find(p => !p.isHost).catchingUp, true);
  s = await returned.ready(welcome, { ready: false, buffering: true });
  assert.equal(s.state.paused, false, 'catching up never stalls the room');
  s = await returned.ready(s);
  assert.equal(s.peers.find(p => !p.isHost).catchingUp, false);
  assert.equal(s.state.revision, playing.state.revision);
});

test('host rights are never transferred on disconnect; native host can resume using lowercase/dashed code', async t => {
  const { host, guest, welcome, client } = await pair(t);
  const mark = guest.messages.length;
  host.ws.terminate();
  await host.closed;
  const s = await guest.wait('snapshot', m => m.peers.some(p => !p.connected), mark);
  assert.equal(s.peers.find(p => !p.connected).isHost, true);
  const media = await guest.request('media', { descriptor: catalog });
  assert.equal(media.mediaBy, guest.participantId, 'sharing does not transfer close rights');
  await guest.fail('close', {}, 'forbidden');
  const returned = await client();
  const resumed = await returned.request('resume', resumeFields(welcome, { code: welcome.code.toLowerCase() }), 'welcome');
  assert.equal(resumed.isHost, true);
});

test('unknown room, invalid/foreign token or id, and already-connected resume are rejected', async t => {
  const { client, host, guest, welcome, joined } = await pair(t, { maxPeers: 2 });
  const extra = await client();
  await extra.fail('join', { code: '0000-0000-0000', name: 'Other' }, 'not_found');
  await extra.fail('resume', resumeFields(joined), 'forbidden');
  await extra.fail('join', { code: joined.code, name: 'Third' }, 'full');
  guest.ws.terminate();
  await guest.closed;
  await host.wait('snapshot', m => m.peers.some(p => !p.connected));
  await extra.fail('resume', resumeFields(joined, { resumeToken: 'A'.repeat(43) }), 'forbidden');
  await extra.fail('resume', resumeFields(joined, { resumeToken: welcome.resumeToken }), 'forbidden');
  await extra.fail('resume', resumeFields(joined, { participantId: '00000000-0000-0000-0000-000000000000' }), 'forbidden');
  await extra.fail('resume', resumeFields(joined, { resumeToken: 'bad' }), 'bad_message');
});

test('v2: join with the right code replaces a disconnected guest reservation; connected guest means full', async t => {
  const { client, host, guest, welcome, joined } = await pair(t, { maxPeers: 2 });
  const third = await client();
  await third.fail('join', { code: welcome.code, name: 'Third' }, 'full');
  const mark = host.messages.length;
  guest.ws.terminate();
  await guest.closed;
  const gone = await host.wait('snapshot', m => m.peers.some(p => !p.connected), mark);
  assert.equal(gone.peers.length, 2);
  const returned = await client();
  await returned.fail('join', { code: '0000-0000-0000', name: 'Guest' }, 'not_found');
  const again = await returned.request('join', { code: welcome.code.toLowerCase(), name: 'Guest again' }, 'welcome');
  assert.notEqual(again.participantId, joined.participantId);
  assert.notEqual(again.resumeToken, joined.resumeToken);
  assert.equal(again.isHost, false);
  assert.equal(again.peers.length, 2);
  assert.deepEqual(again.peers.map(p => p.name).sort(), ['Guest again', 'Host']);
  assert.ok(again.peers.every(p => p.connected));
  assert.ok(again.barrier > gone.barrier);
  const stale = await client();
  await stale.fail('resume', resumeFields(joined), 'forbidden');
  await stale.fail('join', { code: welcome.code, name: 'Fourth' }, 'full');
  // The host reservation is never replaceable by a join.
  host.ws.terminate();
  await host.closed;
  await returned.wait('snapshot', m => m.peers.some(p => p.isHost && !p.connected));
  await stale.fail('join', { code: welcome.code, name: 'Usurper' }, 'full');
});

test('guest leave removes reservation immediately and invalidates resume token; next join creates barrier', async t => {
  const { host, guest, joined, client } = await pair(t);
  const mark = host.messages.length;
  assert.equal((await guest.request('leave', {}, 'closed')).reason, 'left');
  await guest.closed;
  const left = await host.wait('snapshot', m => m.peers.length === 1, mark);
  assert.equal(left.state.paused, true);
  const next = await client();
  await next.fail('resume', resumeFields(joined), 'forbidden');
  const welcome = await next.request('join', { code: joined.code.toLowerCase(), name: 'New guest' }, 'welcome');
  assert.notEqual(welcome.participantId, joined.participantId);
  assert.ok(welcome.barrier > left.barrier);
});

test('host leave closes room and makes future join not_found', async t => {
  const { host, guest, welcome, client, app } = await pair(t);
  assert.equal((await host.request('leave', {}, 'closed')).reason, 'host_left');
  assert.equal((await guest.wait('closed')).reason, 'host_left');
  await Promise.all([host.closed, guest.closed]);
  assert.equal(app.getMetrics().reservations, 0);
  const next = await client();
  await next.fail('join', { code: welcome.code, name: 'New' }, 'not_found');
});

test('guest reservation expires and frees a slot; host reservation expiry closes the room', async t => {
  const { host, guest, joined, client } = await pair(t, { reservationMs: 60, maintenanceMs: 5 });
  const mark = host.messages.length;
  guest.ws.terminate();
  await guest.closed;
  const expired = await host.wait('snapshot', m => m.peers.length === 1, mark);
  assert.equal(expired.state.paused, true);
  const next = await client();
  await next.fail('resume', resumeFields(joined), 'forbidden');
  await next.request('join', { code: joined.code, name: 'Replacement' }, 'welcome');
  host.ws.terminate();
  await host.closed;
  assert.equal((await next.wait('closed')).reason, 'host_timeout');
  const late = await client();
  await late.fail('join', { code: joined.code, name: 'Late' }, 'not_found');
});

test('room maxAge expires even with both peers connected', async t => {
  const { host, guest, client, welcome, app } = await pair(t, { maxAgeMs: 150, maintenanceMs: 5 });
  const closed = await host.wait('closed');
  assert.equal(closed.reason, 'expired');
  assert.equal((await guest.wait('closed')).reason, 'expired');
  assert.equal(app.getMetrics().rooms, 0);
  const late = await client();
  await late.fail('resume', resumeFields(welcome), 'not_found');
});

test('authentication deadline applies even to pinging unauthenticated clients', async t => {
  const { client } = await setup(t, { authTimeoutMs: 50 });
  const socket = await client();
  await socket.request('ping', { t0: 1 }, 'pong');
  assert.equal((await socket.closed).code, 1008);
});

test('unanswered transport heartbeat terminates a client', async t => {
  const { client } = await setup(t, { heartbeatMs: 20 });
  const socket = await client({ autoPong: false });
  await socket.request('create', { name: 'Host' }, 'welcome');
  assert.equal((await socket.closed).code, 1006);
});

test('Origin rejected by default; explicit allowlist only; URL must be exactly /ws', async t => {
  const { url, app, client } = await setup(t);
  await rejected(url, 403, { origin: 'https://example.test' });
  await rejected(url.replace('/ws', '/other'), 404);
  await rejected(`${url}?token=secret`, 404);
  await client();
  assert.equal(app.getMetrics().rejected_total, 3);
  const allowed = await setup(t, { allowedOrigins: ['https://example.test'] });
  const socket = await allowed.client({ origin: 'https://example.test' });
  await socket.request('create', { name: 'Host' }, 'welcome');
  await rejected(allowed.url, 403, { origin: 'https://unlisted.test' });
});

test('room, connection and per-IP admission limits; forwarded headers cannot bypass per-IP cap', async t => {
  const { client, url, app } = await setup(t, { maxRooms: 1, maxConnections: 2 });
  const host = await client();
  const welcome = await host.request('create', { name: 'Host' }, 'welcome');
  const extra = await client();
  await extra.fail('create', { name: 'Other' }, 'capacity');
  await extra.request('join', { code: welcome.code, name: 'Guest' }, 'welcome');
  await rejected(url, 503);
  assert.equal(app.getMetrics().connections, 2);
  const perIP = await setup(t, { maxConnectionsPerIP: 1 });
  await perIP.client();
  await rejected(perIP.url, 503, { headers: { 'X-Forwarded-For': '203.0.113.1' } });
});

test('payload boundary is 16KiB; oversized text or binary closes with 1009', async t => {
  const { client } = await setup(t);
  const text = await client();
  const padded = JSON.stringify({ v: 1, type: 'ping', t0: 0, pad: '' });
  const exact = padded.replace('"pad":""', `"pad":"${'x'.repeat(16384 - Buffer.byteLength(padded))}"`);
  assert.equal(Buffer.byteLength(exact), 16384);
  text.ws.send(exact);
  await text.wait('error', m => m.code === 'bad_message');
  assert.equal(text.ws.readyState, WebSocket.OPEN);
  text.ws.send(`${exact} `);
  assert.equal((await text.closed).code, 1009);
  const binary = await client();
  binary.ws.send(Buffer.alloc(16385));
  assert.equal((await binary.closed).code, 1009);
});

test('10 msg/s token bucket permits burst20 then sends rate_limited and closes', async t => {
  const { client, app } = await setup(t);
  const peer = await client();
  for (let i = 0; i < 21; i++) peer.send('ping', { t0: i });
  await peer.wait('error', m => m.code === 'rate_limited');
  assert.equal((await peer.closed).code, 1008);
  assert.equal(peer.messages.filter(m => m.type === 'pong').length, 20);
  assert.equal(app.getMetrics().rate_limited_total, 1);
});

test('send backpressure cutoff disconnects only slow consumer and records aggregate metric', async t => {
  const { host, guest, app } = await pair(t);
  // The kernel absorbs loopback sends; inject the queued-byte measurement at the ws boundary
  // while retaining two real clients. This deterministically tests the exact 64KiB cutoff.
  const serverHost = [...app.wss.clients][0];
  Object.defineProperty(serverHost, 'bufferedAmount', { configurable: true, get: () => 65536 });
  const mark = guest.messages.length;
  host.send('ping', { t0: 1 });
  assert.equal((await host.closed).code, 1013);
  const snapshot = await guest.wait('snapshot', m => m.peers.some(p => !p.connected), mark);
  assert.equal(snapshot.peers.find(p => p.isHost).connected, false);
  assert.equal(guest.ws.readyState, WebSocket.OPEN);
  assert.ok(app.getMetrics().backpressure_total >= 1);
});

test('bad JSON, binary, schema/version, unknown field and invalid controls are isolated errors', async t => {
  const { host, guest, state } = await prepared(t);
  for (const raw of ['{', 'null', '[]', JSON.stringify({ v: 2, type: 'ping', t0: 0 }), JSON.stringify({ v: 1, type: 'unknown' }), Buffer.from('{}')]) {
    const mark = guest.messages.length;
    guest.ws.send(raw);
    await guest.wait('error', m => m.code === 'bad_message', mark);
  }
  for (const fields of [
    { action: 'rate', rate: 0.49 }, { action: 'rate', rate: 2.01 }, { action: 'seek', position: -1 },
    { action: 'play', token: 'secret' }, { action: 'seek', position: '4' },
  ]) await guest.fail('control', { epoch: state.epoch, revision: state.state.revision, ...fields }, 'bad_message');
  await guest.fail('create', { name: 'Again' }, 'forbidden');
  assert.equal(host.ws.readyState, WebSocket.OPEN);
});

test('healthz and metrics contain only health/aggregate values, never codes/tokens/names/media', async t => {
  const { address, welcome, app, host } = await pair(t);
  await host.request('media', { descriptor: catalog });
  const base = `http://127.0.0.1:${address.port}`;
  const health = await fetch(`${base}/healthz`);
  assert.equal(health.status, 200);
  assert.deepEqual(await health.json(), { ok: true });
  const metrics = await fetch(`${base}/metrics`);
  assert.match(metrics.headers.get('content-type'), /^text\/plain/);
  const body = await metrics.text();
  assert.match(body, /watch_rooms 1\n/);
  assert.match(body, /watch_connections 2\n/);
  assert.match(body, /watch_rss_bytes \d+\n/);
  for (const secret of [welcome.code, welcome.resumeToken, 'Host', catalog.pageURL, catalog.title]) assert.equal(body.includes(secret), false);
  assert.equal((await fetch(`${base}/other`)).status, 404);
  assert.equal((await fetch(`${base}/healthz`, { method: 'POST' })).status, 405);
  assert.equal(app.getMetrics().rooms_created_total, 1);
});

test('graceful shutdown closes sockets/rooms, resolves idempotently and cannot listen again', async t => {
  const { host, guest, app } = await pair(t, { shutdownTimeoutMs: 30 });
  const first = app.close();
  const second = app.close();
  assert.equal(first, second);
  assert.equal((await host.wait('closed')).reason, 'shutdown');
  assert.equal((await guest.wait('closed')).reason, 'shutdown');
  await first;
  assert.equal(app.address(), null);
  assert.equal(app.wss.clients.size, 0);
  assert.equal(app.getMetrics().connections, 0);
  assert.equal(app.getMetrics().reservations, 0);
  await assert.rejects(app.listen(), /closing/);
});

test('shutdown racing listen and close-before-listen release handles', async () => {
  const unopened = createWatchServer({ host: '127.0.0.1', port: 0 });
  await unopened.close();
  await unopened.close();
  assert.equal(unopened.address(), null);
  const racing = createWatchServer({ host: '127.0.0.1', port: 0 });
  const listening = racing.listen();
  await racing.close();
  await listening;
  assert.equal(racing.address(), null);
});

test('forced shutdown terminates peers that never complete a close handshake', async t => {
  const { app, client } = await setup(t, { shutdownTimeoutMs: 30 });
  const peer = await client();
  await peer.request('create', { name: 'Host' }, 'welcome');
  // Stop consuming TCP, including the close frame, so the server fallback must terminate it.
  peer.ws._socket.pause();
  const started = performance.now();
  await app.close();
  assert.ok(performance.now() - started < 2000);
  assert.equal(app.getMetrics().connections, 0);
  peer.ws.terminate();
});
