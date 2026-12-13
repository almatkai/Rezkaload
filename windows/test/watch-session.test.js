import test from 'node:test';
import assert from 'node:assert/strict';
import { WatchSession } from '../src/core/watch-session.js';

class Socket extends EventTarget {
  static instances = [];
  constructor(url) { super(); this.url = url; this.readyState = 0; this.bufferedAmount = 0; this.sent = []; Socket.instances.push(this); }
  open() { this.readyState = 1; this.dispatchEvent(new Event('open')); }
  message(value) { this.dispatchEvent(new MessageEvent('message', { data: JSON.stringify({ v: 1, ...value }) })); }
  send(json) { this.sent.push(JSON.parse(json)); }
  close() { if (this.readyState === 3) return; this.readyState = 3; this.dispatchEvent(new Event('close')); }
}
function room(overrides = {}) {
  return { type: 'welcome', code: '0123-4567-89AB', participantId: 'self', resumeToken: 'x'.repeat(43), isHost: true,
    serverTime: 2000, epoch: 1, barrier: 1, media: null,
    state: { revision: 1, paused: true, position: 0, rate: 1, at: 2000, reason: 'empty' },
    peers: [{ id: 'self', name: 'Host', isHost: true, connected: true, ready: false, buffering: false }], ...overrides };
}
function connected(t, options = {}) {
  const session = new WatchSession({ WebSocket: Socket, now: () => 1000, random: () => .5, ...options });
  t.after(() => session.leave());
  session.connect({ endpoint: 'ws://127.0.0.1:1234', name: 'Host' });
  const socket = Socket.instances.at(-1); socket.open(); socket.message(room());
  return { session, socket };
}
test('watch main session snapshots/events never expose resume credentials; controls use server revision', t => {
  const { session, socket } = connected(t);
  let emitted; session.on('change', value => { emitted = value; });
  session.control({ action: 'play', position: 55 });
  assert.deepEqual(socket.sent.at(-1), { v: 1, type: 'control', epoch: 1, revision: 1, action: 'play' });
  session.ready({ epoch: 1, barrier: 0, ready: true, buffering: false });
  assert.equal(socket.sent.at(-1).type, 'control');
  socket.message({ ...room(), type: 'snapshot', state: { ...room().state, revision: 2 } });
  assert.ok(!JSON.stringify(session.snapshot()).includes('resumeToken'));
  assert.ok(!JSON.stringify(emitted).includes('resumeToken'));
  const clone = session.snapshot(); clone.peers[0].name = 'mutated';
  assert.equal(session.snapshot().peers[0].name, 'Host');
  socket.message({ ...room(), type: 'snapshot', state: { ...room().state, revision: 1, position: 99 } });
  assert.equal(session.snapshot().state.revision, 2);
  assert.equal(session.snapshot().state.position, 0);
  socket.message({ ...room(), type: 'snapshot', epoch: 0, state: { ...room().state, revision: 100 } });
  assert.equal(session.snapshot().epoch, 1);
});
test('watch midpoint clock selects minimum RTT among eight recent samples', t => {
  let now = 1000;
  const { session, socket } = connected(t, { now: () => now });
  now = 1020; socket.message({ type: 'pong', t0: 1000, serverTime: 2010 });
  assert.equal(session.snapshot().clockOffset, 1000);
  now = 2000; session.ping(); now = 2100;
  socket.message({ type: 'pong', t0: 2000, serverTime: 3150 });
  assert.equal(session.snapshot().clockOffset, 1000);
  now = 3000; session.ping(); now = 3002;
  socket.message({ type: 'pong', t0: 3000, serverTime: 3501 });
  assert.equal(session.snapshot().clockOffset, 500);
  socket.message({ type: 'pong', t0: 999999, serverTime: 999999 });
  assert.equal(session.snapshot().clockOffset, 500);
});
test('watch clock pings in a burst of five, then every second, and stops after leave', t => {
  t.mock.timers.enable({ apis: ['setTimeout', 'setInterval'] });
  const { session, socket } = connected(t);
  assert.equal(socket.sent.filter(m => m.type === 'ping').length, 1);
  for (let i = 0; i < 4; i++) t.mock.timers.tick(200);
  assert.equal(socket.sent.filter(m => m.type === 'ping').length, 5, 'burst: 5 pings 200 ms apart');
  t.mock.timers.tick(5200);
  assert.equal(socket.sent.filter(m => m.type === 'ping').length, 11, 'then 1 Hz');
  session.leave(); const count = socket.sent.length;
  t.mock.timers.tick(10000); assert.equal(socket.sent.length, count);
});
test('watch reconnect sends private resume, ignores superseded socket, caps at five retries', t => {
  t.mock.timers.enable({ apis: ['setTimeout', 'setInterval'] });
  const { session, socket } = connected(t);
  socket.close();
  assert.equal(session.snapshot().status, 'reconnecting');
  assert.equal(session.snapshot().error, 'Связь потеряна');
  const start = Socket.instances.length;
  for (const delay of [500,1000,2000,4000,8000]) {
    t.mock.timers.tick(delay);
    const retry = Socket.instances.at(-1); retry.open();
    assert.deepEqual(retry.sent[0], { v: 1, type: 'resume', code: '0123456789AB', participantId: 'self', resumeToken: 'x'.repeat(43) });
    retry.close();
  }
  assert.equal(Socket.instances.length - start, 5);
  assert.equal(session.snapshot().status, 'error');
  t.mock.timers.tick(100000); assert.equal(Socket.instances.length - start, 5);
  socket.message(room()); assert.equal(session.snapshot().status, 'error');
});
test('watch leave cancels retries and not_found is terminal, not an endless retry', t => {
  t.mock.timers.enable({ apis: ['setTimeout', 'setInterval'] });
  const { session, socket } = connected(t);
  socket.close(); const start = Socket.instances.length;
  session.leave(); t.mock.timers.tick(30000);
  assert.equal(Socket.instances.length, start);
  session.connect({ endpoint: 'wss://rooms.example', name: 'Guest', code: '0123456789ab' });
  const next = Socket.instances.at(-1); next.open();
  assert.equal(next.sent[0].type, 'join');
  next.message({ type: 'error', code: 'not_found', message: 'untrusted details' });
  assert.equal(session.snapshot().status, 'error');
  assert.match(session.snapshot().error, /Комната не найдена/);
  assert.ok(!session.snapshot().error.includes('untrusted'));
  t.mock.timers.tick(60000); assert.equal(Socket.instances.at(-1), next);
});
test('watch malformed snapshots and oversized server messages close safely', t => {
  const { session, socket } = connected(t);
  socket.message({ ...room(), type: 'snapshot', state: { ...room().state, revision: -1 } });
  assert.equal(session.snapshot().status, 'error');
  assert.ok(!JSON.stringify(session.snapshot()).includes('resumeToken'));
  const another = connected(t);
  another.socket.dispatchEvent(new MessageEvent('message', { data: ' '.repeat(16385) }));
  assert.equal(another.session.snapshot().status, 'error');
});
test('watch Tailscale connection failures show the actionable network hint without opening a real connection', t => {
  for (const endpoint of ['100.67.107.38:47631', 'mac.tail1234.ts.net:47631', '[fd7a:115c:a1e0::1]:47631']) {
    const session = new WatchSession({ WebSocket: Socket });
    t.after(() => session.leave());
    session.connect({ endpoint, name: 'Guest', code: 'ABCDEFGHJKMN' });
    Socket.instances.at(-1).close();
    assert.equal(session.snapshot().status, 'error');
    assert.equal(session.snapshot().error, 'Не удаётся подключиться. Проверьте, что Tailscale включён на обоих компьютерах и вы в одной сети');
  }
});
test('watch outgoing backpressure accounts for the pending message and forbids unauthenticated snapshots', t => {
  const { session, socket } = connected(t);
  socket.bufferedAmount = 65530;
  assert.throws(() => session.control({ action: 'pause' }), /Перегрузка/);
  session.leave();
  session.connect({ endpoint: 'wss://rooms.example', name: 'Host' });
  const next = Socket.instances.at(-1); next.open();
  next.message({ ...room(), type: 'snapshot' });
  assert.equal(session.snapshot().status, 'error');
});
test('watch join that fails on a saved port probes 47631–47640 and moves to the port the host now uses', async t => {
  const probes = [];
  const session = new WatchSession({ WebSocket: Socket, now: () => 1000, random: () => .5,
    probe: async (host, ports) => { probes.push({ host, ports }); return 47632; } });
  t.after(() => session.leave());
  const moved = [], diagnostics = [];
  session.on('endpoint', url => moved.push(url));
  session.on('diagnostic', event => diagnostics.push(event));
  session.connect({ endpoint: '100.67.107.38:47631', name: 'Ako', code: '6V47-VP52-JWA0' });
  Socket.instances.at(-1).close();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(probes[0].host, '100.67.107.38');
  assert.ok(!probes[0].ports.includes(47631) && probes[0].ports.includes(47640));
  assert.deepEqual(moved, ['ws://100.67.107.38:47632/ws']);
  const retry = Socket.instances.at(-1);
  assert.equal(retry.url, 'ws://100.67.107.38:47632/ws');
  assert.equal(session.snapshot().status, 'connecting');
  assert.equal(diagnostics[0].event, 'connect-failed');
  assert.equal(diagnostics[1].found, 47632);
  // A second failure does not probe again; it reports the Tailscale error.
  retry.close();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(probes.length, 1);
  assert.equal(session.snapshot().status, 'error');
  assert.equal(session.snapshot().errorCode, 'unreachable');
});
test('watch join gives up with the Tailscale error when no neighbouring port answers', async t => {
  const session = new WatchSession({ WebSocket: Socket, now: () => 1000, random: () => .5, probe: async () => null });
  t.after(() => session.leave());
  session.connect({ endpoint: '100.67.107.38:47631', name: 'Ako', code: '6V47-VP52-JWA0' });
  Socket.instances.at(-1).close();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(session.snapshot().status, 'error');
  assert.match(session.snapshot().error, /Tailscale/);
});
