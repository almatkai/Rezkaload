import test from 'node:test';
import assert from 'node:assert/strict';
import { setTimeout as delay } from 'node:timers/promises';
import { normalizeCode, validateDescriptor } from '../server.js';
import { pair, prepared, setup, catalog, local, assertScheduled } from './helpers.js';

test('shared descriptors validate; catalog metadata can be omitted, secrets and direct streams cannot', () => {
  assert.equal(validateDescriptor(catalog), true);
  assert.equal(validateDescriptor(local), true);
  assert.equal(validateDescriptor({ ...catalog, year: undefined, voiceTitle: undefined }), true);
  for (const pageURL of ['https://user:secret@example.test/movie', 'https://example.test/movie?q=secret', 'https://example.test/movie#secret', 'https://example.test/file.m3u8', 'https://example.test/%65mbed/1', 'file:///private/video']) {
    assert.equal(validateDescriptor({ ...catalog, pageURL }), false);
  }
  assert.equal(validateDescriptor({ ...local, path: '/private/video' }), false);
  assert.equal(validateDescriptor({ ...catalog, cookies: 'secret' }), false);
  assert.equal(validateDescriptor({ ...local, fingerprint: 'A'.repeat(64) }), false);
  assert.equal(normalizeCode('abcd-1234-efgh'), 'ABCD1234EFGH');
  for (const code of ['IIIIIIIIIIII', 'OOOOOOOOOOOO', 'AAAAAAAAAAA', 'AAAA--AAAA-AAAA']) assert.equal(normalizeCode(code), null);
});

test('create/join welcome, peer status, private 32-byte tokens, lowercase and dashed code', async t => {
  const { host, guest, welcome, joined, app } = await pair(t);
  assert.match(welcome.code, /^[0-9A-HJKMNP-TV-Z]{4}(?:-[0-9A-HJKMNP-TV-Z]{4}){2}$/);
  assert.match(welcome.resumeToken, /^[A-Za-z0-9_-]{43}$/);
  assert.equal(Buffer.from(welcome.resumeToken, 'base64url').length, 32);
  assert.notEqual(welcome.resumeToken, joined.resumeToken);
  assert.equal(welcome.isHost, true);
  assert.equal(joined.isHost, false);
  assert.equal(joined.peers.length, 2);
  assert.equal(joined.epoch, 0);
  assert.ok(joined.barrier > welcome.barrier);
  assert.equal(joined.state.paused, true);
  assert.equal(joined.media, null);
  assert.equal(app.getMetrics().reservations, 2);
  await host.wait('snapshot', s => s.peers.length === 2);
  await guest.wait('snapshot');
  for (const client of [host, guest]) {
    const otherToken = client === host ? joined.resumeToken : welcome.resumeToken;
    assert.equal(JSON.stringify(client.messages).includes(otherToken), false, 'another participant token is never disclosed');
    for (const message of client.messages) {
      assert.ok(message.v === 1);
      for (const peer of message.peers ?? []) assert.equal(peer.resumeToken, undefined);
      if (message.type === 'snapshot') assert.equal(message.resumeToken, undefined);
    }
  }
  const extra = await (await setup(t)).client();
  await extra.fail('join', { code: welcome.code.toLowerCase(), name: 'Unknown' }, 'not_found');
});

test('descriptor budget keeps outbound welcomes/snapshots under 16KiB even with maximal UTF-8 names', async t => {
  const { client } = await setup(t);
  const host = await client();
  const welcome = await host.request('create', { name: '界'.repeat(80) }, 'welcome');
  const descriptor = {
    ...catalog, title: '界'.repeat(300), year: '界'.repeat(100), voiceTitle: '界'.repeat(160),
    folderTitles: Array.from({ length: 16 }, () => '界'.repeat(160)),
    pageURL: `https://example.test/${'界'.repeat(1400)}`,
  };
  while (Buffer.byteLength(JSON.stringify(descriptor)) + 3 <= 14 * 1024) descriptor.pageURL += '界';
  assert.equal(validateDescriptor(descriptor), true);
  const media = await host.request('media', { descriptor });
  const guest = await client();
  await guest.request('join', { code: welcome.code, name: '界'.repeat(80) }, 'welcome');
  for (const peer of [host, guest]) {
    for (const message of peer.messages) assert.ok(Buffer.byteLength(JSON.stringify(message)) <= 16384);
  }
  const oversized = { ...descriptor, pageURL: descriptor.pageURL + '界'.repeat(100) };
  assert.ok(Buffer.byteLength(JSON.stringify({ v: 1, type: 'media', descriptor: oversized })) < 16384);
  await host.fail('media', { descriptor: oversized }, 'bad_message');
  const snapshot = host.messages.filter(m => m.type === 'snapshot').at(-1);
  assert.equal(snapshot.epoch, media.epoch, 'oversized descriptor must not mutate the room');
});

test('only host selects media or closes; media resets epoch/readiness/rate/timeline', async t => {
  const { host, guest, state } = await prepared(t);
  await guest.fail('media', { descriptor: local }, 'forbidden');
  await guest.fail('close', {}, 'forbidden');
  const speed = await guest.control(state, 'rate', { rate: 1.5 });
  const replaced = await host.request('media', { descriptor: local });
  assert.equal(replaced.epoch, state.epoch + 1);
  assert.ok(replaced.barrier > state.barrier);
  assert.ok(replaced.state.revision > speed.state.revision);
  assert.deepEqual(replaced.media, local);
  assert.equal(replaced.state.position, 0);
  assert.equal(replaced.state.rate, 1);
  assert.equal(replaced.state.reason, 'media');
  assert.ok(replaced.peers.every(p => !p.ready && !p.buffering && p.duration === undefined));
  const closed = await host.request('close', {}, 'closed');
  assert.equal(closed.reason, 'host_closed');
  assert.equal((await guest.wait('closed')).reason, 'host_closed');
  assert.equal((await host.closed).code, 1000);
});

test('v2: host media null removes media, bumps epoch/barrier, resets ready and pauses at 0; guest forbidden', async t => {
  const { host, guest, state } = await prepared(t);
  const playing = await guest.control(state, 'play');
  await guest.fail('media', { descriptor: null }, 'forbidden');
  const cleared = await host.request('media', { descriptor: null });
  assert.equal(cleared.media, null);
  assert.equal(cleared.epoch, playing.epoch + 1);
  assert.ok(cleared.barrier > playing.barrier);
  assert.ok(cleared.state.revision > playing.state.revision);
  assert.equal(cleared.state.paused, true);
  assert.equal(cleared.state.position, 0);
  assert.equal(cleared.state.rate, 1);
  assert.equal(cleared.state.reason, 'media');
  assert.ok(cleared.peers.every(p => !p.ready && !p.buffering && p.duration === undefined));
  const seen = await guest.wait('snapshot', m => m.epoch === cleared.epoch);
  assert.equal(seen.media, null);
  await guest.fail('ready', { epoch: cleared.epoch, barrier: cleared.barrier, ready: true, buffering: false }, 'not_ready');
  await guest.fail('control', { epoch: cleared.epoch, revision: cleared.state.revision, action: 'play' }, 'not_ready');
  await host.fail('media', { descriptor: undefined }, 'bad_message');
  const again = await host.request('media', { descriptor: catalog });
  assert.equal(again.epoch, cleared.epoch + 1);
  assert.deepEqual(again.media, catalog);
});

test('both control scheduled play/rate, immediate pause and paused seek; play/pause ignore local currentTime', async t => {
  const { host, guest, state } = await prepared(t);
  let s = await guest.control(state, 'play');
  assertScheduled(s);
  assert.equal(s.state.position, 0);
  s = await host.control(s, 'rate', { rate: 1.5 });
  assertScheduled(s);
  assert.equal(s.state.rate, 1.5);
  s = await guest.control(s, 'pause');
  assert.equal(s.state.paused, true);
  assert.ok(s.state.at <= s.serverTime);
  const position = s.state.position;
  s = await host.control(s, 'play');
  assert.equal(s.state.position, position);
  s = await guest.control(s, 'pause');
  s = await guest.control(s, 'seek', { position: 52.5 });
  assert.equal(s.state.position, 52.5);
  assert.equal(s.state.paused, true);
  s = await host.ready(s);
  s = await guest.ready(s);
  assert.equal(s.state.paused, true, 'seek while explicitly paused must not autoplay');
  s = await host.control(s, 'rate', { rate: 2 });
  assert.equal(s.state.at <= s.serverTime, true);
  assert.equal(s.state.paused, true);
  s = await host.control(s, 'play');
  assert.equal(s.state.position, 52.5);
  assertScheduled(s);
});

test('playing seek holds target until both acknowledge newest barrier; old ready never releases it', async t => {
  const { host, guest, state } = await prepared(t);
  let s = await host.control(state, 'play');
  const first = await guest.control(s, 'seek', { position: 30 });
  s = await host.ready(first);
  const second = await host.control(s, 'seek', { position: 70 });
  assert.ok(second.barrier > first.barrier);
  assert.equal(second.state.paused, true);
  assert.equal(second.state.position, 70);
  await guest.fail('ready', { epoch: first.epoch, barrier: first.barrier, ready: true, buffering: false, duration: 120 }, 'stale');
  s = await guest.ready(second);
  assert.equal(s.state.paused, true);
  assert.equal(s.peers.find(p => p.isHost).ready, false);
  s = await host.ready(s);
  assert.equal(s.state.position, 70);
  assertScheduled(s);
});

test('old revision controls are last-writer-wins; stale epoch always rejected', async t => {
  const { host, guest, state } = await prepared(t);
  let s = await host.control(state, 'play');
  // A play while already playing is acknowledged without a new revision.
  const repeated = await guest.request('control', { epoch: s.epoch, revision: state.state.revision, action: 'play' });
  assert.equal(repeated.state.revision, s.state.revision);
  assert.equal(repeated.lastControl.by, guest.participantId);
  for (const action of ['seek', 'rate']) {
    const fields = { epoch: s.epoch, revision: state.state.revision, action, ...(action === 'seek' ? { position: 4 } : {}), ...(action === 'rate' ? { rate: 1.25 } : {}) };
    const previous = s;
    s = await guest.request('control', fields);
    assert.equal(s.state.revision, previous.state.revision + 1);
    if (action === 'seek') assert.equal(s.state.position, 4);
    if (action === 'rate') assert.equal(s.state.rate, 1.25);
  }
  s = await guest.request('control', { epoch: s.epoch, revision: 0, action: 'pause' });
  assert.equal(s.state.paused, true);
  const newMedia = await host.request('media', { descriptor: local });
  for (const action of ['pause', 'play', 'seek', 'rate']) {
    await guest.fail('control', { epoch: s.epoch, revision: 0, action,
      ...(action === 'seek' ? { position: 4 } : {}), ...(action === 'rate' ? { rate: 1.25 } : {}) }, 'stale');
  }
  await guest.fail('ready', { epoch: s.epoch, barrier: newMedia.barrier, ready: true, buffering: false }, 'stale');
});

test('buffering creates a barrier, pauses both and resumes only once both newly ready', async t => {
  const { host, guest, state } = await prepared(t);
  const playing = await host.control(state, 'play');
  let s = await guest.ready(playing, { ready: false, buffering: true });
  assert.equal(s.state.paused, true);
  assert.equal(s.state.reason, 'buffering');
  assert.equal(s.barrier, playing.barrier + 1);
  assert.ok(s.peers.every(p => !p.ready));
  const barrier = s.barrier;
  s = await guest.ready(s, { ready: false, buffering: true });
  assert.equal(s.barrier, barrier, 'repeated buffering does not create a barrier storm');
  await host.fail('ready', { epoch: playing.epoch, barrier: playing.barrier, ready: true, buffering: false }, 'stale');
  s = await host.ready(s);
  assert.equal(s.state.paused, true);
  const position = s.state.position;
  s = await guest.ready(s);
  assertScheduled(s);
  assert.equal(s.state.position, position);
});

test('both participants can play, pause and seek with old revisions', async t => {
  const { host, guest, state } = await prepared(t);
  let s = state;
  for (const client of [host, guest]) {
    s = await client.control(s, 'play', { revision: 0 }); assertScheduled(s);
    s = await client.control(s, 'pause', { revision: 0 }); assert.equal(s.state.reason, 'pause');
    s = await client.control(s, 'seek', { position: 42, revision: 0 }); assert.equal(s.state.position, 42);
    s = await host.ready(s); s = await guest.ready(s); assert.equal(s.state.paused, true);
  }
});

test('play while buffering waits without error, repeated play is a no-op, then both ready auto-start', async t => {
  const { host, guest, state } = await prepared(t);
  let s = await guest.ready(state, { ready: false, buffering: true });
  s = await host.control(s, 'play');
  assert.equal(s.state.paused, true); assert.equal(s.state.reason, 'waiting');
  await guest.request('ping', { t0: 0 }, 'pong');
  const revision = s.state.revision, mark = guest.messages.length;
  guest.send('control', { epoch: s.epoch, revision: 0, action: 'play' });
  guest.send('ping', { t0: 1 });
  await guest.wait('pong', m => m.t0 === 1, mark);
  // Acknowledged (lastControl) without a new revision.
  assert.deepEqual(guest.messages.slice(mark).map(m => m.type), ['snapshot', 'pong']);
  assert.equal(guest.messages[mark].state.revision, revision);
  s = await host.ready(s);
  assert.equal(s.state.revision, revision); assert.equal(s.state.paused, true);
  s = await guest.ready(s); assertScheduled(s);
  assert.ok(!host.messages.some(m => m.type === 'error'));
  assert.ok(!guest.messages.some(m => m.type === 'error'));
});

test('pause while waiting prevents auto-start; a repeated pause is acknowledged without a new revision', async t => {
  const { host, guest, state } = await prepared(t);
  let s = await guest.ready(state, { ready: false, buffering: true });
  s = await host.control(s, 'play');
  s = await guest.control(s, 'pause', { revision: 0 });
  assert.equal(s.state.reason, 'pause'); assert.equal(s.state.paused, true);
  const revision = s.state.revision;
  s = await host.control(s, 'pause', { revision: 0 }); assert.equal(s.state.revision, revision);
  assert.equal(s.lastControl.by, host.participantId);
  s = await host.ready(s); s = await guest.ready(s);
  assert.equal(s.state.paused, true); assert.equal(s.state.reason, 'pause');
});

test('explicit pause cancels pending buffering and seek autoplay', async t => {
  const { host, guest, state } = await prepared(t);
  let s = await host.control(state, 'play');
  s = await guest.ready(s, { ready: false, buffering: true });
  s = await host.control(s, 'pause');
  s = await host.ready(s);
  s = await guest.ready(s);
  assert.equal(s.state.paused, true);
  s = await host.control(s, 'play');
  s = await guest.control(s, 'seek', { position: 5 });
  s = await host.control(s, 'pause');
  s = await host.ready(s);
  s = await guest.ready(s);
  assert.equal(s.state.paused, true);
});

test('play needs media and waits for two connected ready participants', async t => {
  const { host, guest, joined } = await pair(t);
  await host.fail('control', { epoch: joined.epoch, revision: joined.state.revision, action: 'play' }, 'not_ready');
  let s = await host.request('media', { descriptor: catalog });
  s = await host.ready(s);
  s = await host.control(s, 'play');
  assert.equal(s.state.paused, true); assert.equal(s.state.reason, 'waiting');
  const mark = host.messages.length;
  await guest.request('leave', {}, 'closed');
  s = await host.wait('snapshot', m => m.peers.length === 1, mark);
  s = await host.ready(s);
  s = await host.control(s, 'play');
  assert.equal(s.state.paused, true); assert.equal(s.state.reason, 'waiting');
});

test('catalog duration mismatch cannot be erased by omitted duration; seek bounded by common duration', async t => {
  const { host, guest } = await pair(t);
  let s = await host.request('media', { descriptor: catalog });
  s = await host.ready(s, { duration: 120 });
  await guest.fail('ready', { epoch: s.epoch, barrier: s.barrier, ready: true, buffering: false, duration: 123 }, 'mismatch');
  await guest.fail('ready', { epoch: s.epoch, barrier: s.barrier, ready: true, buffering: false }, 'mismatch');
  s = await host.control(s, 'play');
  assert.equal(s.state.paused, true); assert.equal(s.state.reason, 'waiting');
  s = await guest.ready(s, { duration: 121.5 });
  assert.equal(s.peers.find(p => !p.isHost).ready, true);
  await guest.fail('control', { epoch: s.epoch, revision: s.state.revision, action: 'seek', position: 120.01 }, 'bad_message');
  s = await host.control(s, 'seek', { position: 120 });
  assert.equal(s.state.position, 120);
});

test('local readiness requires matching durations within 0.5 seconds', async t => {
  const { host, guest } = await pair(t);
  let s = await host.request('media', { descriptor: local });
  await host.fail('ready', { epoch: s.epoch, barrier: s.barrier, ready: true, buffering: false }, 'mismatch');
  s = await host.ready(s, { duration: 120.5 });
  await guest.fail('ready', { epoch: s.epoch, barrier: s.barrier, ready: true, buffering: false, duration: 119.49 }, 'mismatch');
  s = await guest.ready(s, { duration: 119.5 });
  s = await host.control(s, 'play');
  assertScheduled(s);
});

test('ping clock and periodic playing/paused snapshots do not create revisions', async t => {
  const { host, state } = await prepared(t, { maintenanceMs: 5, playingSnapshotMs: 20, pausedSnapshotMs: 40 });
  const before = Date.now();
  const pong = await host.request('ping', { t0: 42.25 }, 'pong');
  assert.equal(pong.t0, 42.25);
  assert.ok(pong.serverTime >= before - 5 && pong.serverTime <= Date.now() + 5);
  let mark = host.messages.length;
  const paused = await host.wait('snapshot', () => true, mark);
  assert.equal(paused.state.revision, state.state.revision);
  const playing = await host.control(state, 'play');
  mark = host.messages.length;
  const repeated = await host.wait('snapshot', () => true, mark);
  assert.equal(repeated.state.revision, playing.state.revision);
  assert.deepEqual(repeated.state, playing.state);
  assert.ok(repeated.serverTime > playing.serverTime);
});

test('pause freezes an advancing timeline rather than seeking to supplied client time', async t => {
  const { host, state } = await prepared(t, { startDelayMs: 0 });
  const playing = await host.control(state, 'play');
  await delay(25);
  const paused = await host.control(playing, 'pause');
  assert.ok(paused.state.position > 0);
  assert.ok(Math.abs(paused.state.position - (paused.state.at - playing.state.at) / 1000) < 0.01);
  await host.fail('control', { epoch: paused.epoch, revision: paused.state.revision, action: 'play', position: 99 }, 'bad_message');
});

test('crossed pause and play: the unseen play cancels the pause and the running timeline continues', async t => {
  const { host, guest, state } = await prepared(t, { startDelayMs: 0 });
  const playing = await host.control(state, 'play');
  await new Promise(resolve => setTimeout(resolve, 150));
  const paused = await host.control(playing, 'pause');
  assert.equal(paused.state.paused, true);
  // The guest had not seen the pause yet (its revision is the playing one).
  const resumed = await guest.control(playing, 'play');
  assert.equal(resumed.state.paused, false);
  assert.equal(resumed.state.reason, 'play');
  assert.ok(resumed.state.at <= resumed.serverTime, 'no scheduled restart delay');
  const expected = playing.state.position + (resumed.state.at - playing.state.at) / 1000;
  assert.ok(Math.abs(resumed.state.position - expected) < 0.05, 'continues as if the pause never happened');
  // A play that had seen the pause is an ordinary scheduled start from the paused position.
  const again = await host.control(resumed, 'pause');
  const fresh = await guest.control(again, 'play');
  assert.equal(fresh.state.position, again.state.position);
});

test('a play from the participant who paused does not undo their own pause', async t => {
  const { host, state } = await prepared(t);
  const playing = await host.control(state, 'play');
  const paused = await host.control(playing, 'pause');
  const play = await host.control(playing, 'play');
  assert.equal(play.state.position, paused.state.position);
  assertScheduled(play);
});

test('media can start at the shared position instead of 00:00', async t => {
  const { host } = await pair(t);
  const s = await host.request('media', { descriptor: catalog, position: 3327.5 });
  assert.equal(s.state.position, 3327.5);
  assert.equal(s.state.paused, true);
  const capped = await host.request('media', { descriptor: local, position: 1e5 });
  assert.equal(capped.state.position, local.duration);
  await host.fail('media', { descriptor: catalog, position: -1 }, 'bad_message');
});

test('three viewers: everyone connected must be ready, and one leaving lets the others continue', async t => {
  const { client, host, guest, welcome } = await pair(t);
  const third = await client();
  const joined = await third.request('join', { code: welcome.code, name: 'Third' }, 'welcome');
  assert.equal(joined.peers.length, 3);
  let s = await host.request('media', { descriptor: catalog });
  s = await host.ready(s); s = await guest.ready(s);
  s = await host.control(s, 'play');
  assert.equal(s.state.paused, true); assert.equal(s.state.reason, 'waiting');
  // A third duration that differs from the others is a mismatch.
  await third.fail('ready', { epoch: s.epoch, barrier: s.barrier, ready: true, buffering: false, duration: 125 }, 'mismatch');
  s = await third.ready(s, { duration: 120.5 });
  assertScheduled(s);
  const mark = host.messages.length;
  third.ws.terminate();
  await third.closed;
  s = await host.wait('snapshot', m => m.state.reason === 'disconnect', mark);
  s = await host.ready(s); s = await guest.ready(s);
  assertScheduled(s);
});
