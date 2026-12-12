import test from 'node:test';
import assert from 'node:assert/strict';
import { catalog, pair, prepared } from './helpers.js';

const open = (client, snapshot, viewing) => client.send('viewing', { epoch: snapshot.epoch, viewing });
// Snapshots of one epoch only: earlier room states must not satisfy a wait.
const until = (client, epoch, predicate) => client.wait('snapshot', s => s.epoch === epoch && predicate(s));
const of = (snapshot, id) => snapshot.peers.find(peer => peer.id === id);

test('viewing: a new film is open only at its sender; opening it is announced to everyone', async t => {
  const { host, guest, welcome, joined } = await pair(t);
  const media = await host.request('media', { descriptor: catalog });
  assert.equal(of(media, welcome.participantId).viewing, true);
  assert.equal(of(media, joined.participantId).viewing, false);
  open(guest, media, true);
  const seen = await host.wait('snapshot', s => of(s, joined.participantId)?.viewing === true);
  assert.equal(seen.epoch, media.epoch); assert.deepEqual(seen.media, media.media);
});

test('viewing: closing it on both devices removes the film from the room, in either order', async t => {
  for (const order of [['host', 'guest'], ['guest', 'host']]) {
    const env = await prepared(t);
    const [first, last] = order.map(name => env[name]);
    const before = await env.host.control(env.state, 'play');
    assert.ok(before.peers.every(p => p.viewing));
    open(first, before, false);
    const alone = await until(last, before.epoch, s => s.state.revision >= before.state.revision && s.peers.some(p => !p.viewing));
    assert.deepEqual(alone.media, env.state.media, 'the one still watching keeps the film');
    assert.equal(alone.state.paused, false, 'and is not paused');
    open(last, before, false);
    for (const client of [first, last]) {
      const cleared = await client.wait('snapshot', s => s.epoch === before.epoch + 1);
      assert.equal(cleared.media, null); assert.equal(cleared.mediaBy, null);
      assert.equal(cleared.state.paused, true); assert.equal(cleared.state.position, 0);
      assert.ok(cleared.peers.every(p => !p.viewing && !p.ready));
    }
  }
});

test('viewing: a film nobody accepted disappears when its sender closes it', async t => {
  const { host, guest } = await pair(t);
  const media = await host.request('media', { descriptor: catalog });
  open(guest, media, false); // The offer is on screen, the film is not: nothing changes.
  open(host, media, false);
  const cleared = await guest.wait('snapshot', s => s.epoch === media.epoch + 1);
  assert.equal(cleared.media, null);
});

test('viewing: reopening before the other leaves keeps the film; a late message for an old film is ignored', async t => {
  const { host, guest, state, joined } = await prepared(t);
  open(guest, state, false);
  await until(host, state.epoch, s => !of(s, joined.participantId).viewing && of(s, joined.participantId).catchingUp);
  open(guest, state, true);
  await until(host, state.epoch, s => of(s, joined.participantId).viewing && of(s, joined.participantId).catchingUp);
  open(host, state, false);
  const next = await until(guest, state.epoch, s => s.peers.some(p => p.isHost && !p.viewing));
  assert.deepEqual(next.media, state.media);
  const fresh = await host.request('media', { descriptor: { ...catalog, title: 'Другой фильм' } });
  open(host, state, false); // Old epoch.
  const pong = await host.request('ping', { t0: 5 }, 'pong');
  assert.ok(pong);
  assert.equal(host.messages.filter(m => m.type === 'snapshot').at(-1).epoch, fresh.epoch);
});

test('viewing: closing while the room waits for this viewer lets the others go on', async t => {
  const { host, guest, state } = await prepared(t);
  const buffering = await guest.ready(state, { ready: false, buffering: true });
  await host.ready(buffering);
  await host.control(buffering, 'play');
  open(guest, buffering, false);
  const running = await host.wait('snapshot', s => s.epoch === state.epoch && !s.state.paused);
  assert.equal(running.state.reason, 'play');
});

test('viewing: a dropped viewer counts until the reservation expires, a leaving one does not', async t => {
  const dropped = await prepared(t, { reservationMs: 150, maintenanceMs: 20 });
  dropped.guest.ws.terminate();
  await until(dropped.host, dropped.state.epoch, s => s.peers.some(p => !p.connected));
  open(dropped.host, dropped.state, false);
  const kept = await until(dropped.host, dropped.state.epoch, s => s.peers.some(p => p.isHost && !p.viewing));
  assert.notEqual(kept.media, null);
  const expired = await dropped.host.wait('snapshot', s => s.epoch === dropped.state.epoch + 1);
  assert.equal(expired.media, null);

  const left = await prepared(t);
  open(left.host, left.state, false);
  await until(left.host, left.state.epoch, s => s.peers.some(p => p.isHost && !p.viewing));
  left.guest.send('leave');
  const cleared = await left.host.wait('snapshot', s => s.epoch === left.state.epoch + 1);
  assert.equal(cleared.media, null);
});

test('viewing: malformed messages are rejected', async t => {
  const { host, state } = await prepared(t);
  for (const fields of [{}, { epoch: state.epoch }, { epoch: state.epoch, viewing: 1 }, { epoch: -1, viewing: true }, { epoch: state.epoch, viewing: true, extra: 1 }])
    await host.fail('viewing', fields, 'bad_message');
});
