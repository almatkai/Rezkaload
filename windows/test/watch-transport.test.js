import test from 'node:test';
import assert from 'node:assert/strict';
import { WatchTransport } from '../src/player/watch-transport.js';

class Video extends EventTarget {
  constructor() { super(); this.position = 0; this.duration = 120; this.readyState = 4; this.paused = true; this.seeking = false; this.playbackRate = 1; this.error = null; this.seeks = 0; this.bufferedEnd = 120; }
  get buffered() { return { length: 1, start: () => 0, end: () => this.bufferedEnd }; }
  get currentTime() { return this.position; }
  set currentTime(value) { this.position = value; this.seeking = true; this.seeks++; this.dispatchEvent(new Event('seeking')); }
  finishSeek() { this.seeking = false; this.readyState = 4; this.dispatchEvent(new Event('seeked')); }
  play() { this.paused = false; this.dispatchEvent(new Event('play')); return Promise.resolve(); }
  pause() { if (!this.paused) { this.paused = true; this.dispatchEvent(new Event('pause')); } }
}
const snapshot = overrides => ({ status: 'connected', bound: true, code: '0123456789AB', epoch: 1, barrier: 1, participantId: 'self', clockOffset: 0,
  media: { kind: 'catalog', title: 'Test' }, peers: [], state: { paused: true, position: 0, rate: 1, at: 1000, revision: 1, reason: 'media' }, ...overrides });
function setup(t) {
  const video = new Video(), controls = [], readiness = [], errors = [], statuses = [];
  let now = 1000;
  const transport = new WatchTransport({ video, interval: 0, now: () => now,
    api: { watchControl: async value => controls.push(value), watchReady: async value => readiness.push(value) },
    onError: e => errors.push(e), onStatus: s => statuses.push(s) });
  t.after(() => transport.dispose());
  return { transport, video, controls, readiness, errors, statuses, clock: value => { now = value; } };
}
test('watch transport solo buttons/slider/rate retain local behaviour without any room command', async t => {
  const { transport, video, controls } = setup(t);
  await transport.toggle(); assert.equal(video.paused, false);
  await transport.toggle(); assert.equal(video.paused, true);
  await transport.dispatch({ action: 'seek', position: 42 }); assert.equal(video.currentTime, 42);
  await transport.dispatch({ action: 'rate', rate: 1.5 }); assert.equal(video.playbackRate, 1.5);
  assert.deepEqual(controls, []);
});
test('room toggle and button intent pause while waiting or buffering, play after explicit pause', async t => {
  const { transport, controls, video } = setup(t);
  for (const [index, reason] of ['waiting', 'buffering', 'pause'].entries()) {
    // Each new state acknowledges our previous control, so it is applied rather than skipped.
    const last = controls.at(-1);
    transport.update(snapshot({ lastControl: last ? { by: 'self', action: last.action, revision: last.revision } : null,
      state: { ...snapshot().state, revision: index + 1, reason } }));
    assert.equal(video.paused, true);
    assert.equal(transport.intendsToPlay, reason !== 'pause');
    await transport.toggle();
    assert.equal(controls.at(-1).action, reason === 'pause' ? 'play' : 'pause');
  }
});
test('watch remote paused seek remains tagged across async events and never echoes user intent', async t => {
  const { transport, video, controls, readiness } = setup(t);
  const s = snapshot({ state: { ...snapshot().state, position: 20 } });
  transport.update(s);
  assert.equal(video.currentTime, 20);
  assert.deepEqual({ ...transport.applyingRemote }, { generation: 1, epoch: 1, revision: 1, barrier: 1, seeking: true, starting: false });
  assert.equal(readiness.at(-1).ready, false);
  video.dispatchEvent(new Event('waiting')); video.finishSeek();
  assert.equal(readiness.at(-1).ready, true);
  assert.deepEqual(controls, []);
  const seeks = video.seeks;
  transport.update({ ...s, peers: [{ id: 'guest', ready: true, duration: 120 }] });
  assert.equal(video.seeks, seeks, 'peer-only snapshot does not create a command');
  transport.update({ ...s, state: { ...s.state, revision: 0, position: 60 } });
  assert.equal(video.currentTime, 20, 'a late playerInit cannot roll back the latest revision');
  await transport.toggle();
  await transport.dispatch({ action: 'seek', position: 30 });
  await transport.dispatch({ action: 'rate', rate: 1.25 });
  assert.deepEqual(controls, [{ action: 'play', epoch: 1, revision: 1 }, { action: 'seek', position: 30, epoch: 1, revision: 1 }, { action: 'rate', rate: 1.25, epoch: 1, revision: 1 }]);
});
test('watch scheduled start, real buffering and recovery use barrier readiness, not pause intent', async t => {
  const { transport, video, clock, controls, readiness } = setup(t);
  const s = snapshot({ state: { ...snapshot().state, paused: false, at: 1400 } });
  transport.update(s); assert.equal(video.paused, true);
  clock(1399); transport.tick(); assert.equal(video.paused, true);
  clock(1400); transport.tick(); await Promise.resolve(); assert.equal(video.paused, false);
  video.readyState = 2; video.dispatchEvent(new Event('waiting'));
  assert.equal(readiness.at(-1).buffering, true);
  transport.update(snapshot({ barrier: 2, state: { ...s.state, paused: true, revision: 2, reason: 'buffering' } }));
  assert.equal(video.paused, true);
  assert.equal(readiness.at(-1).ready, false, 'server barrier does not clear a local stall');
  transport.tick();
  assert.equal(readiness.at(-1).ready, false, 'tick keeps a stall while data is still missing');
  video.readyState = 4; video.dispatchEvent(new Event('canplay'));
  assert.equal(readiness.at(-1).ready, true);
  assert.equal(readiness.at(-1).barrier, 2);
  assert.deepEqual(controls, []);
});
test('watch stalled fetch with playable data is not a stall; a paused stall recovers on tick without canplay', async t => {
  const { transport, video, clock, readiness } = setup(t);
  const s = snapshot({ state: { ...snapshot().state, paused: false, at: 1000 } });
  transport.update(s); await Promise.resolve(); assert.equal(video.paused, false);
  video.dispatchEvent(new Event('stalled'));
  assert.notEqual(readiness.at(-1).buffering, true, 'slow network with buffered data must not pause the room');
  video.readyState = 1; video.dispatchEvent(new Event('stalled'));
  assert.equal(readiness.at(-1).buffering, true, 'stalled without data is a real stall');
  transport.update(snapshot({ barrier: 2, state: { ...s.state, paused: true, revision: 2, reason: 'buffering' } }));
  assert.equal(readiness.at(-1).ready, false);
  video.readyState = 4; clock(2000); transport.tick();
  assert.equal(readiness.at(-1).buffering, false, 'recovered data clears buffering even when no canplay fires');
  assert.equal(readiness.at(-1).ready, true);
  assert.equal(readiness.at(-1).barrier, 2);
});
test('watch soft correction is proportional, relative to shared rate, and settles inside 10 ms', async t => {
  const { transport, video, clock } = setup(t);
  video.position = 9.96;
  const s = snapshot({ state: { ...snapshot().state, paused: false, position: 10, rate: 1.5, at: 1000 } });
  transport.update(s); await Promise.resolve();
  transport.tick();
  assert.equal(video.playbackRate, 1.56, '40 ms behind → +4 % of the shared rate');
  clock(3000); video.position = 13 - .005;
  for (let i = 0; i < 4; i++) transport.tick();
  assert.equal(video.playbackRate, 1.5, 'smoothed error below 10 ms ends the correction');
  video.position = 13 + .015; transport.tick();
  assert.equal(video.playbackRate, 1.5, '15 ms is inside the 20 ms dead-band');
});
test('watch drift correction seek inside the buffer stays local and never pauses the room', async t => {
  const { transport, video, clock, readiness } = setup(t);
  const s = snapshot({ state: { ...snapshot().state, paused: false, position: 0, at: 1000 } });
  transport.update(s); await Promise.resolve(); transport.tick();
  const reports = readiness.length;
  assert.equal(readiness.at(-1).ready, true);
  clock(11000); video.position = 8.5; transport.tick();
  assert.equal(video.position, 10.1, 'a 1.5 s error seeks, aiming 100 ms (initial lead) ahead');
  assert.equal(readiness.length, reports, 'no ready:false/buffering report while seeking inside the buffer');
  video.readyState = 2; video.dispatchEvent(new Event('waiting'));
  assert.equal(readiness.length, reports, 'waiting during a local seek is not a stall');
  video.finishSeek();
  assert.equal(readiness.at(-1).ready, true);
  assert.equal(readiness.at(-1).buffering, false);
  // Outside the buffer the same correction is a real stall that the room must wait for.
  video.bufferedEnd = 12; clock(21000); video.position = 17; transport.tick();
  assert.equal(readiness.at(-1).ready, false);
});
test('watch shared start fires on its own timer, early by the measured play latency', async t => {
  const video = new Video(), timers = [];
  let now = 1000;
  const transport = new WatchTransport({ video, interval: 0, now: () => now, api: { watchControl: async () => {}, watchReady: async () => {} },
    schedule: (fn, ms) => { timers.push({ fn, ms }); return timers.length; }, cancel: () => {} });
  t.after(() => transport.dispose());
  transport.playLatency = 50;
  transport.update(snapshot({ state: { ...snapshot().state, paused: false, position: 0, at: 1400 } }));
  assert.equal(video.paused, true);
  assert.equal(timers.at(-1).ms, 350, 'fires 50 ms before the shared instant');
  now = 1350; timers.at(-1).fn(); await Promise.resolve();
  assert.equal(video.paused, false);
});
test('watch disconnect and player unbinding pause locally; a stale play promise cannot restart video', async t => {
  const { transport, video, controls, statuses } = setup(t);
  let complete;
  video.play = () => { video.paused = false; return new Promise(resolve => { complete = resolve; }); };
  transport.update(snapshot({ state: { ...snapshot().state, paused: false, at: 1000 } }));
  transport.update(snapshot({ status: 'reconnecting' }));
  assert.equal(video.paused, true);
  video.paused = false; complete(); await Promise.resolve();
  assert.equal(video.paused, true);
  assert.match(statuses.at(-1), /Связь потеряна/);
  await assert.rejects(transport.toggle(), /Нет готового видео/);
  transport.update(snapshot({ bound: false }));
  assert.equal(video.paused, true);
  assert.deepEqual(controls, []);
});
test('watch buffering during an asynchronous scheduled start is reported, not hidden as remote apply', t => {
  const { transport, video, readiness, controls } = setup(t);
  video.play = () => { video.paused = false; return new Promise(() => {}); };
  transport.update(snapshot({ state: { ...snapshot().state, paused: false, at: 1000 } }));
  assert.equal(transport.applyingRemote.starting, true);
  video.readyState = 2;
  video.dispatchEvent(new Event('waiting'));
  assert.equal(readiness.at(-1).buffering, true);
  assert.equal(readiness.at(-1).ready, false);
  assert.deepEqual(controls, []);
});
test('watch source errors and catalog duration mismatch remain not-ready; disposal removes callbacks', t => {
  const { transport, video, readiness } = setup(t);
  transport.update(snapshot({ peers: [{ id: 'guest', duration: 124 }] }));
  assert.equal(readiness.at(-1).ready, false);
  transport.update(snapshot());
  transport.failed(); assert.equal(readiness.at(-1).ready, false);
  const count = readiness.length;
  transport.dispose(); video.dispatchEvent(new Event('canplay'));
  assert.equal(readiness.length, count);
});
test('interrupted play is transient and the next tick can start playback', async t => {
  const { transport, video, errors } = setup(t);
  const play = video.play.bind(video);
  video.play = () => { video.play = play; return Promise.reject(new DOMException('interrupted by pause', 'AbortError')); };
  transport.update(snapshot({ state: { ...snapshot().state, paused: false } }));
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(transport.mediaError, false);
  assert.deepEqual(errors, []);
  transport.tick(); await Promise.resolve();
  assert.equal(video.paused, false);
});
test('tick clears a previous media failure when playable data returns without an event', t => {
  const { transport, video, readiness } = setup(t);
  transport.update(snapshot());
  video.readyState = 1; transport.failed();
  video.readyState = 3; transport.tick();
  assert.equal(transport.mediaError, false);
  assert.equal(readiness.at(-1).ready, true);
});
test('stall readiness waits for ten buffered seconds, not a short canplay burst', async t => {
  const { transport, video, readiness } = setup(t);
  const s = snapshot({ state: { ...snapshot().state, paused: false } });
  transport.update(s); await Promise.resolve();
  video.readyState = 2; video.dispatchEvent(new Event('waiting'));
  transport.update(snapshot({ barrier: 2, state: { ...s.state, paused: true, revision: 2, reason: 'buffering' } }));
  video.bufferedEnd = 3; video.readyState = 3; video.dispatchEvent(new Event('canplay'));
  assert.equal(readiness.at(-1).ready, false);
  assert.equal(readiness.at(-1).buffering, false, 'paused barrier waits without reporting a new playback stall');
  video.bufferedEnd = 10; transport.tick();
  assert.equal(readiness.at(-1).ready, true);
});
test('short buffers become ready after four continuous playable seconds', t => {
  const { transport, video, readiness, clock } = setup(t);
  video.bufferedEnd = 3;
  transport.update(snapshot());
  assert.equal(readiness.at(-1).ready, false);
  clock(4999); transport.tick(); assert.equal(readiness.at(-1).ready, false);
  clock(5000); transport.tick(); assert.equal(readiness.at(-1).ready, true);
  transport.update(snapshot({ barrier: 2 }));
  assert.equal(readiness.at(-1).ready, false, 'new barriers reset the fallback clock');
  clock(16000); video.readyState = 2; transport.tick();
  clock(17000); video.readyState = 3; transport.tick();
  clock(20999); transport.tick(); assert.equal(readiness.at(-1).ready, false);
  clock(21000); transport.tick(); assert.equal(readiness.at(-1).ready, true);
});

test('last action wins: our in-flight control skips a crossed state until it is acknowledged', async t => {
  const { transport, video, clock, controls } = setup(t);
  const playing = snapshot({ state: { ...snapshot().state, paused: false, at: 1000, revision: 3, reason: 'play' } });
  transport.update(playing); transport.tick(); await Promise.resolve();
  assert.equal(video.paused, false);
  // A peer paused (revision 4) while our toggle → pause was in flight, then we toggled again → play.
  await transport.toggle();
  assert.equal(controls.at(-1).action, 'pause');
  await transport.toggle();
  assert.equal(controls.at(-1).action, 'play', 'a quick double press follows our own intent, not the stale state');
  const crossed = snapshot({ lastControl: { by: 'peer', action: 'pause', revision: 3 },
    state: { ...playing.state, paused: true, position: 0.2, at: 1200, revision: 4, reason: 'pause' } });
  transport.update(crossed);
  assert.equal(transport.snapshot.state.revision, 3, 'the crossed pause is skipped');
  // The room acknowledges our play and continues the running timeline: no pause in between.
  clock(1300);
  video.paused = false;
  const resumed = snapshot({ lastControl: { by: 'self', action: 'play', revision: 3 },
    state: { ...playing.state, paused: false, position: 0.3, at: 1300, revision: 6, reason: 'play' } });
  const pauses = [];
  video.addEventListener('pause', () => pauses.push(true));
  transport.update(resumed);
  assert.equal(transport.snapshot.state.revision, 6);
  assert.equal(transport.pending, null);
  assert.deepEqual(pauses, [], 'running playback continues into the acknowledged revision');
});
test('an unacknowledged control stops skipping after the timeout', async t => {
  const { transport, clock } = setup(t);
  transport.update(snapshot({ state: { ...snapshot().state, revision: 2, reason: 'pause' } }));
  await transport.toggle();
  transport.update(snapshot({ state: { ...snapshot().state, revision: 3, reason: 'seek', position: 5 } }));
  assert.equal(transport.snapshot.state.revision, 2);
  clock(1000 + 1600);
  transport.update(snapshot({ state: { ...snapshot().state, revision: 3, reason: 'seek', position: 5 } }));
  assert.equal(transport.snapshot.state.revision, 3);
});
test('room status names every viewer', t => {
  const { transport, statuses } = setup(t);
  const peers = [{ id: 'self', name: 'Me', connected: true, ready: true }, { id: 'a', name: 'Аня', connected: true, ready: true },
    { id: 'b', name: 'Боря', connected: true, ready: false }];
  transport.update(snapshot({ peers, state: { ...snapshot().state, revision: 2, reason: 'waiting' } }));
  assert.equal(statuses.at(-1), 'Ждём Боря: синхронизация');
  transport.update(snapshot({ peers: peers.map(p => ({ ...p, ready: true })), state: { ...snapshot().state, paused: false, revision: 3, reason: 'play' } }));
  assert.equal(statuses.at(-1), 'Вместе с Аня, Боря');
});

test('in-buffer correction jumps at most once per 3 s and learns the seek time as its lead', async t => {
  const { transport, video, clock } = setup(t);
  transport.update(snapshot({ state: { ...snapshot().state, paused: false, position: 0, at: 1000 } }));
  await Promise.resolve(); transport.tick();
  clock(11000); video.position = 9.5; transport.tick();
  assert.equal(video.position, 10.1, 'a 0.5 s error jumps inside the buffer');
  clock(11200); video.finishSeek();
  assert.ok(transport.seekLead > .1, 'a 200 ms seek raises the lead');
  clock(12000); video.position = 10.5; transport.tick();
  assert.equal(video.position, 10.5, 'no second jump within 3 s');
  assert.ok(video.playbackRate > 1, 'the rest is rate correction');
  clock(15000); video.position = 13.5; transport.tick(); transport.tick();
  assert.ok(video.position > 14, 'after the cooldown it may jump again');
});
test('rejoining a running room lands ahead of it, waits, and starts exactly when the room arrives', async t => {
  const { transport, video, clock, readiness } = setup(t);
  video.bufferedEnd = 5; // only the start is loaded, the room is far ahead
  transport.update(snapshot({ peers: [{ id: 'self', name: 'Me', connected: true, ready: false, catchingUp: true }],
    state: { ...snapshot().state, paused: false, position: 100, at: 1000, revision: 2, reason: 'play' } }));
  transport.tick();
  assert.equal(video.currentTime, 104, 'jumps 4 s ahead of the room instead of chasing it');
  assert.equal(video.paused, true);
  video.bufferedEnd = 200; video.finishSeek();
  clock(2000); transport.tick();
  assert.equal(video.paused, true, 'waits for the room, frozen on its frame');
  assert.equal(readiness.at(-1).ready, true, 'reports ready so the room stops counting it as catching up');
  assert.notEqual(transport.startTimer, null, 'a start is scheduled for the rendezvous');
  clock(5000); transport.tick(); await Promise.resolve();
  assert.equal(video.paused, false, 'starts when the room reaches this frame');
  assert.equal(video.currentTime, 104, 'without any seek');
});
test('a catch-up that the room overtakes jumps further ahead next time', async t => {
  const { transport, video, clock } = setup(t);
  video.bufferedEnd = 5;
  transport.update(snapshot({ state: { ...snapshot().state, paused: false, position: 100, at: 1000, revision: 2, reason: 'play' } }));
  transport.tick(); video.finishSeek();
  clock(9000); transport.tick(); // still loading while the room went to 108
  assert.equal(video.currentTime, 108 + 6, 'lead grows 4 → 6 s');
});
test('a room seek during stream recovery moves the media element, and a failed recovery is logged as failed', t => {
  const video = new Video(), logs = [];
  video.duration = 7200; video.bufferedEnd = 7200;
  const transport = new WatchTransport({ video, interval: 0, now: () => 1000, log: event => logs.push(event),
    api: { watchControl: async () => {}, watchReady: async () => {} } });
  t.after(() => transport.dispose());
  transport.update(snapshot({ state: { ...snapshot().state, position: 1752.333 } }));
  video.finishSeek();
  transport.setRecovering(true);
  const seeks = video.seeks;
  // The room is paused at the same spot: nothing to follow.
  transport.tick();
  assert.equal(video.seeks, seeks);
  transport.update(snapshot({ state: { ...snapshot().state, revision: 2, position: 1304.593, reason: 'seek' } }));
  assert.equal(video.currentTime, 1304.593, 'the next reload loads the room position');
  assert.ok(logs.some(e => e.event === 'recover-follow' && e.position === 1304.593));
  const after = video.seeks;
  transport.tick();
  assert.equal(video.seeks, after, 'each room revision is followed once');
  transport.setRecovering(false, true);
  assert.equal(logs.filter(e => ['recovered', 'recovery-failed'].includes(e.event)).at(-1).event, 'recovery-failed');
});
