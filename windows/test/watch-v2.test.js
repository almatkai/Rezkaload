import test from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { readInvite, detectInvite, formatInvite, humanMessage, INVITE_ERRORS } from '../src/core/watch-invite.js';
import { PartnerLink } from '../src/core/watch-partner.js';
import { WatchSession } from '../src/core/watch-session.js';
import { WatchTransport } from '../src/player/watch-transport.js';

test('watch v2 invitation: whole line in either order; address-only/code-only/LAN get human hints', () => {
  const expected = { endpoint: 'ws://100.64.1.2:47631/ws', code: 'ABCDEFGHJKMN' };
  for (const input of ['100.64.1.2:47631 ABCD-EFGH-JKMN', '  100.64.1.2:47631\nabcd-efgh-jkmn ', 'ABCD-EFGH-JKMN 100.64.1.2:47631', 'ws://100.64.1.2:47631/ws\tABCDEFGHJKMN'])
    assert.deepEqual(readInvite(input), expected, input);
  assert.throws(() => readInvite('ABCD-EFGH-JKMN'), { message: INVITE_ERRORS.codeOnly });
  assert.throws(() => readInvite('100.64.1.2:47631'), { message: INVITE_ERRORS.addressOnly });
  assert.throws(() => readInvite(''), { message: INVITE_ERRORS.empty });
  assert.throws(() => readInvite('192.168.1.5:47631 ABCD-EFGH-JKMN'), { message: INVITE_ERRORS.lan });
  assert.throws(() => readInvite('hello world again'), { message: INVITE_ERRORS.invalid });
  assert.match(INVITE_ERRORS.codeOnly, /вся строка приглашения из Mac/);
  assert.equal(detectInvite('Алмат'), null);
  assert.deepEqual(detectInvite('100.64.1.2:47631 ABCD-EFGH-JKMN'), expected);
  assert.equal(formatInvite(expected), '100.64.1.2:47631 ABCD-EFGH-JKMN');
  assert.equal(formatInvite({ endpoint: 'wss://rooms.example/ws', code: 'ABCDEFGHJKMN' }), 'wss://rooms.example/ws ABCD-EFGH-JKMN');
});

test('watch v2 never shows raw IPC/Electron error text', () => {
  const raw = new Error("Error invoking remote method 'rezka:watchConnect': Error: Некорректное сообщение комнаты");
  const text = humanMessage(raw);
  assert.ok(!/Error|invoking|rezka:/.test(text), text);
  assert.match(text, /Проверьте приглашение/);
  assert.equal(humanMessage(new Error("Error invoking remote method 'rezka:x': Error: Введите код комнаты")), 'Введите код комнаты');
  assert.equal(humanMessage(new Error('ECONNREFUSED 127.0.0.1')), 'Не удалось выполнить действие');
  assert.equal(humanMessage(new Error("Error invoking remote method 'rezka:x': Error: Недоверенный отправитель")), 'Не удалось выполнить действие');
});

class FakeSession extends EventEmitter {
  constructor() { super(); this.state = { status: 'idle', peers: [] }; this.connects = []; }
  snapshot() { return structuredClone(this.state); }
  set(patch) { this.state = { ...this.state, ...patch }; this.emit('change', this.snapshot()); }
  connect(options) { this.connects.push(options); this.set({ status: 'connecting' }); }
}
function link(t) {
  const session = new FakeSession(), timers = [];
  let now = 0;
  const partner = new PartnerLink({ session, now: () => now,
    setTimer: (fn, delay) => { const timer = { fn, delay }; timers.push(timer); return timer; },
    clearTimer: timer => { timer.cleared = true; } });
  t.after(() => partner.dispose());
  const fire = () => { const timer = timers.filter(x => !x.cleared && !x.fired).at(-1); timer.fired = true; now += timer.delay; timer.fn(); return timer.delay; };
  return { session, partner, timers, fire };
}
const host = { id: 'h', name: 'Алмат', isHost: true, connected: true, ready: false, buffering: false };
const me = { id: 'g', name: 'Winda', isHost: false, connected: true, ready: false, buffering: false };

test('watch v2 partner link: quiet join retries with 5 s → 5 min backoff, reset on success, stop cancels', t => {
  const { session, partner, timers, fire } = link(t);
  partner.start({ endpoint: 'ws://100.64.1.2:47631/ws', name: 'Winda', code: 'ABCDEFGHJKMN', hostName: 'Алмат' });
  assert.deepEqual(session.connects[0], { endpoint: 'ws://100.64.1.2:47631/ws', name: 'Winda', code: 'ABCDEFGHJKMN' });
  assert.equal(partner.view().connecting, true);
  const delays = [];
  for (let i = 0; i < 9; i++) { session.set({ status: 'error', errorCode: 'unreachable' }); delays.push(fire()); }
  assert.deepEqual(delays, [5000, 10000, 20000, 40000, 80000, 160000, 300000, 300000, 300000]);
  assert.equal(session.connects.length, 10);
  const view = partner.view();
  assert.equal(view.online, false); assert.equal(view.hostName, 'Алмат'); assert.ok(view.failures > 0);
  assert.ok(!JSON.stringify(view).includes('ABCDEFGHJKMN'), 'renderer view never carries the room code');
  assert.ok(!JSON.stringify(view).includes('100.64.1.2'));
  // Success resets backoff and reports the host's current display name for persistence.
  let saved = null; partner.on('partner', value => { saved = value; });
  session.set({ status: 'connected', participantId: 'g', peers: [{ ...host, name: 'Алмат К.' }, me] });
  assert.equal(partner.view().online, true);
  assert.equal(saved.hostName, 'Алмат К.');
  session.set({ status: 'error' });
  assert.equal(timers.at(-1).delay, 5000);
  partner.stop();
  assert.equal(timers.at(-1).cleared, true);
  session.set({ status: 'error' });
  assert.equal(timers.filter(x => !x.cleared && !x.fired).length, 0, 'stopped link never retries');
  partner.retryNow();
  assert.equal(session.connects.at(-1).code, 'ABCDEFGHJKMN');
  partner.forget();
  assert.equal(partner.view().saved, false);
});

test('watch v2 partner link adopts a first successful join without reconnecting', t => {
  const { session, partner } = link(t);
  session.set({ status: 'connected', participantId: 'g', peers: [host, me] });
  partner.adopt({ endpoint: 'ws://100.64.1.2:47631/ws', name: 'Winda', code: 'ABCDEFGHJKMN', hostName: 'Алмат' });
  assert.equal(session.connects.length, 0);
  assert.equal(partner.view().online, true);
  assert.equal(partner.view().hostConnected, true);
});

class Socket extends EventTarget {
  static last;
  constructor(url) { super(); this.url = url; this.readyState = 0; this.bufferedAmount = 0; this.sent = []; Socket.last = this; }
  open() { this.readyState = 1; this.dispatchEvent(new Event('open')); }
  message(value) { this.dispatchEvent(new MessageEvent('message', { data: JSON.stringify({ v: 1, ...value }) })); }
  send(json) { this.sent.push(JSON.parse(json)); }
  close() { if (this.readyState === 3) return; this.readyState = 3; this.dispatchEvent(new Event('close')); }
}
test('watch v2 session: host sends media null, accepts a null-media snapshot and keeps errorCode', t => {
  const session = new WatchSession({ WebSocket: Socket, now: () => 1000 });
  t.after(() => session.leave());
  session.connect({ endpoint: 'ws://127.0.0.1:1234', name: 'Host' });
  const socket = Socket.last; socket.open();
  const base = { code: '0123-4567-89AB', serverTime: 2000, epoch: 1, barrier: 1, peers: [{ id: 'self', name: 'Host', isHost: true, connected: true, ready: false, buffering: false }],
    state: { revision: 1, paused: true, position: 0, rate: 1, at: 2000, reason: 'media' } };
  socket.message({ ...base, type: 'welcome', participantId: 'self', resumeToken: 'x'.repeat(43), isHost: true,
    media: { kind: 'catalog', pageURL: 'https://example.test/film', title: 'Фильм', year: '2024', folderTitles: [], voiceTitle: '', qualityHeight: 1080 } });
  session.share(null);
  assert.deepEqual(socket.sent.at(-1), { v: 1, type: 'media', descriptor: null });
  socket.message({ ...base, type: 'snapshot', epoch: 2, barrier: 2, media: null, state: { ...base.state, revision: 2 } });
  assert.equal(session.snapshot().media, null);
  assert.equal(session.snapshot().epoch, 2);
  socket.message({ type: 'error', code: 'stale', message: 'x' });
  assert.equal(session.snapshot().errorCode, 'stale');
  assert.equal(session.snapshot().status, 'connected');
});

class Video extends EventTarget {
  constructor() { super(); this.currentTime = 0; this.duration = 120; this.readyState = 4; this.paused = true; this.seeking = false; this.playbackRate = 1; this.error = null; }
  play() { this.paused = false; return Promise.resolve(); }
  pause() { this.paused = true; }
}
test('watch v2 transport: an unbound player stays solo while the partner link is connected; unbinding pauses once', async t => {
  const video = new Video(), controls = [];
  const transport = new WatchTransport({ video, interval: 0, now: () => 1000,
    api: { watchControl: async value => controls.push(value), watchReady: async () => {} } });
  t.after(() => transport.dispose());
  const room = { status: 'connected', code: '0123456789AB', epoch: 1, barrier: 1, participantId: 'g', clockOffset: 0,
    media: { kind: 'catalog', title: 'Фильм' }, peers: [], state: { paused: true, position: 0, rate: 1, at: 1000, revision: 1, reason: 'media' } };
  transport.update({ ...room, bound: false });
  assert.equal(transport.roomMode, false);
  await transport.toggle(); assert.equal(video.paused, false);
  transport.update({ ...room, bound: false, state: { ...room.state, revision: 2 } });
  assert.equal(video.paused, false, 'room snapshots never touch an unbound solo player');
  await transport.dispatch({ action: 'seek', position: 30 }); assert.equal(video.currentTime, 30);
  assert.deepEqual(controls, []);
  transport.update({ ...room, bound: true, state: { ...room.state, revision: 3 } });
  assert.equal(transport.roomMode, true);
  assert.equal(video.paused, true);
  await transport.toggle();
  assert.equal(controls.at(-1).action, 'play');
  transport.update({ ...room, bound: false, media: null, epoch: 2, state: { ...room.state, revision: 4 } });
  assert.equal(transport.roomMode, false);
  assert.equal(video.paused, true);
  await transport.toggle(); assert.equal(video.paused, false, 'after media null the player is solo again');
});
