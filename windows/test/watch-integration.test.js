import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { createWatchServer } from '../../watch-server/server.js';
import { WatchSession } from '../src/core/watch-session.js';
const fixtures = JSON.parse(await readFile(new URL('../../shared/watch-fixtures.json', import.meta.url), 'utf8'));

// Network-change safety: this test creates only an ephemeral IPv4 loopback listener.
// No external traffic, proxy, firewall, routes, public listener or fixed port.
function until(session, predicate, description, timeout = 6000) {
  if (predicate(session.snapshot())) return Promise.resolve(session.snapshot());
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => { cleanup(); reject(Error(`${description}: ${JSON.stringify(session.snapshot())}`)); }, timeout);
    const listener = s => { if (predicate(s)) { cleanup(); resolve(s); } };
    const cleanup = () => { clearTimeout(timer); session.off('change', listener); };
    session.on('change', listener);
  });
}
const both = (a, b, predicate, description) => Promise.all([until(a, predicate, description), until(b, predicate, description)]);
function ready(session, duration = 120) {
  const s = session.snapshot(); session.ready({ epoch: s.epoch, barrier: s.barrier, ready: true, buffering: false, duration });
}
const allReady = s => s.peers.length === 2 && s.peers.every(p => p.connected && p.ready && !p.buffering);

test('watch two real main sessions create/join/share/ready/play/seek/pause/rate/buffer/disconnect-resume', { timeout: 15000 }, async t => {
  const instance = createWatchServer({ host: '127.0.0.1', port: 0 });
  const address = await instance.listen();
  assert.equal(address.address, '127.0.0.1'); assert.ok(address.port > 0);
  const endpoint = `ws://127.0.0.1:${address.port}`;
  const host = new WatchSession({ random: () => .5 }), guest = new WatchSession({ random: () => .5 });
  t.after(async () => { guest.leave(); host.leave(); await instance.close(); });
  host.connect({ endpoint, name: 'Создатель' });
  const created = await until(host, s => s.status === 'connected', 'create');
  assert.equal(created.isHost, true); assert.equal(created.media, null);
  guest.connect({ endpoint, name: 'Гость', code: created.code.toLowerCase() });
  await both(host, guest, s => s.peers.length === 2, 'join');
  assert.equal(guest.snapshot().isHost, false);
  assert.throws(() => guest.share(fixtures.localDescriptor), /создателю/);
  host.share(fixtures.localDescriptor);
  await both(host, guest, s => s.epoch === 1 && s.media?.kind === 'local', 'share');
  assert.deepEqual(guest.snapshot().media, fixtures.localDescriptor);
  ready(host); ready(guest);
  await both(host, guest, allReady, 'ready');
  host.control({ action: 'play' });
  await both(host, guest, s => !s.state.paused && s.state.reason === 'play', 'play');
  assert.ok(host.snapshot().state.at >= host.snapshot().state.position);
  const oldBarrier = host.snapshot().barrier;
  host.control({ action: 'seek', position: 45 });
  await both(host, guest, s => s.barrier > oldBarrier && s.state.paused && s.state.position === 45, 'playing seek barrier');
  assert.ok(host.snapshot().peers.every(p => !p.ready));
  guest.ready({ epoch: 1, barrier: oldBarrier, ready: true, buffering: false, duration: 120 });
  assert.equal(host.snapshot().state.paused, true);
  ready(host); ready(guest);
  await both(host, guest, s => !s.state.paused && s.state.position === 45, 'seek resumes only after new barrier ready');
  guest.control({ action: 'pause' });
  await both(host, guest, s => s.state.paused && s.state.reason === 'pause', 'guest pause');
  const pausedBarrier = host.snapshot().barrier;
  host.control({ action: 'seek', position: 12 });
  await both(host, guest, s => s.barrier > pausedBarrier && s.state.position === 12, 'paused seek');
  ready(host); ready(guest); await both(host, guest, allReady, 'paused seek ready');
  assert.equal(host.snapshot().state.paused, true);
  host.control({ action: 'rate', rate: 1.5 });
  await both(host, guest, s => s.state.rate === 1.5, 'rate');
  host.control({ action: 'play' });
  await both(host, guest, s => !s.state.paused, 'play before buffering');
  const stall = guest.snapshot();
  guest.ready({ epoch: stall.epoch, barrier: stall.barrier, ready: false, buffering: true, duration: 120 });
  await both(host, guest, s => s.state.paused && s.state.reason === 'buffering' && s.barrier > stall.barrier, 'buffering barrier');
  ready(host); ready(guest);
  await both(host, guest, s => !s.state.paused, 'buffering resumes after both ready');
  const participantId = guest.snapshot().participantId;
  guest.socket.close(); // Transport loss, deliberately NOT leave: keep the reservation.
  await until(guest, s => s.status === 'reconnecting', 'lost connection');
  await until(host, s => !s.state.paused && s.peers.some(p => !p.connected), 'the host keeps watching');
  await both(host, guest, s => s.status === 'connected' && s.peers.every(p => p.connected), 'resume');
  assert.equal(guest.snapshot().participantId, participantId);
  assert.equal(guest.snapshot().state.paused, false, 'the returning viewer joins the running room');
  assert.equal(guest.snapshot().peers.find(p => p.id === participantId).catchingUp, true);
  ready(guest); await both(host, guest, s => s.peers.every(p => p.ready && !p.catchingUp), 'caught up');
  assert.equal(host.snapshot().state.paused, false);
  host.control({ action: 'pause' });
  await both(host, guest, s => s.state.paused && s.state.reason === 'pause', 'final shared pause');
  for (const client of [host, guest]) assert.ok(!JSON.stringify(client.snapshot()).includes('resumeToken'));
  host.close();
  await until(guest, s => s.status === 'closed', 'host closes room');
});

test('watch real session sees full/not_found as terminal without credential leakage', { timeout: 8000 }, async t => {
  const instance = createWatchServer({ host: '127.0.0.1', port: 0, maxPeers: 2 });
  const address = await instance.listen(), endpoint = `ws://127.0.0.1:${address.port}/ws`;
  const clients = Array.from({ length: 4 }, () => new WatchSession());
  t.after(async () => { clients.forEach(c => c.leave()); await instance.close(); });
  const [host, guest, extra, missing] = clients;
  host.connect({ endpoint, name: 'Host' }); await until(host, s => s.status === 'connected', 'create');
  guest.connect({ endpoint, name: 'Guest', code: host.snapshot().code }); await until(guest, s => s.status === 'connected', 'join');
  extra.connect({ endpoint, name: 'Extra', code: host.snapshot().code }); await until(extra, s => s.status === 'error', 'full');
  assert.match(extra.snapshot().error, /заполнена/);
  missing.connect({ endpoint, name: 'Missing', code: 'ZZZZZZZZZZZZ' }); await until(missing, s => s.status === 'error', 'not_found');
  assert.match(missing.snapshot().error, /Комната не найдена/);
});
