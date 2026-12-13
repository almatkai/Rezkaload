import test from 'node:test';
import assert from 'node:assert/strict';
import { startupPosition, startupDuration, startupText } from '../src/player/startup.js';
import { startPosition } from '../src/player/start-position.js';

test('startup preserves the bookmark before metadata and treats unknown duration as unknown', () => {
  assert.equal(startupPosition(null, 8), 8);
  assert.equal(startupDuration(12), 12);
  for (const value of [null, undefined, 0, NaN, Infinity]) assert.equal(startupDuration(value), null);
});
test('startup room clock overrides bookmark without the load catch-up lead', () => {
  const watch = { bound: true, media: { kind: 'catalog' }, clockOffset: 500,
    state: { position: 60, paused: false, rate: 2, at: 1000 } };
  assert.equal(startupPosition(watch, 8, 2500), 64);
  assert.equal(startPosition(watch, 8, 2500), 72);
  watch.state.paused = true;
  assert.equal(startupPosition(watch, 8, 2500), 60);
  watch.bound = false;
  assert.equal(startupPosition(watch, 8, 2500), 8);
});
test('startup labels follow real preparation phases', () => {
  assert.deepEqual(['search', 'check', 'refresh', 'buffer'].map(startupText),
    ['Ищем видео…', 'Проверяем ссылку…', 'Обновляем ссылку…', 'Загрузка видео…']);
});

// Run the renderer with an inert media element: no source or browser process is needed.
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import { time } from '../src/renderer/model.js';
import { needsInitialSeek } from '../src/player/start-position.js';
function renderer() {
  const nodes = new Map(), timers = new Map(), frames = new Map();
  let serial = 0, subscribe, resolveInit, close;
  const makeNode = () => {
    const classes = new Set(), listeners = new Map();
    return { hidden: true, textContent: '', value: '', style: {}, currentTime: 0, duration: NaN, readyState: 0,
      classList: { contains: x => classes.has(x), add: x => classes.add(x), remove: x => classes.delete(x), toggle(x, on) { if (on) classes.add(x); else classes.delete(x); } },
      addEventListener(event, fn) { const list = listeners.get(event) ?? []; list.push(fn); listeners.set(event, list); },
      emit(event) { for (const fn of listeners.get(event) ?? []) fn(); this['on' + event]?.(); },
      setAttribute() {}, removeAttribute() {}, replaceChildren() {}, append() {}, matches: () => false, contains: () => false,
      getBoundingClientRect: () => ({ height: 500, top: 0 }), pause() {}, load() {},
      requestVideoFrameCallback(fn) { const id = ++serial; frames.set(id, fn); return id; },
      cancelVideoFrameCallback(id) { frames.delete(id); },
    };
  };
  const get = id => { if (!nodes.has(id)) nodes.set(id, makeNode()); return nodes.get(id); };
  const saves = [], calls = [];
  const api = { playerStartup() { calls.push('startup'); return Promise.resolve({ phase: 'search', position: 8, duration: 12 }); },
    playerInit() { calls.push('init'); return new Promise(resolve => resolveInit = resolve); },
    subscribe(fn) { subscribe = fn; }, onPlayerClose(fn) { close = fn; },
    playerSave: async (...args) => saves.push(args), playerWindow: async () => {}, watchLog: async () => {},
  };
  class Transport {
    constructor() { this.snapshot = {}; }
    update(s) { this.snapshot = s; this.roomMode = !!s.bound; }
    setRecovering() {} tick() {} dispose() {} failed() {}
    async dispatch(command) { if (command.action === 'seek') get('video').currentTime = command.position; }
  }
  const context = { window: { rezka: api, addEventListener() {} },
    document: { getElementById: get, body: makeNode(), documentElement: makeNode(), addEventListener() {}, querySelector: () => null, querySelectorAll: () => [], createElement: makeNode },
    navigator: { languages: [] }, performance, console,
    setInterval() {}, clearInterval() {}, setTimeout(fn, ms) { const id = ++serial; timers.set(id, { fn, ms }); return id; }, clearTimeout: id => timers.delete(id),
    Hls: { isSupported: () => false }, WatchTransport: Transport, FragmentSpeed: class {},
    installWatchDialog: () => ({}), presenceText: () => '', humanMessage: e => e?.message ?? String(e),
    startupPosition, startupDuration, startupText, startPosition, needsInitialSeek, time,
    parseSubtitles: () => [], preferredSubtitle: () => null,
  };
  const source = readFileSync(new URL('../src/player/player.js', import.meta.url), 'utf8').replace(/^import .*;\r?\n/gm, '');
  vm.runInNewContext(source, context);
  return { get, saves, calls, resolveInit: value => resolveInit(value), close: () => close(), subscribe: state => subscribe(state),
    delay() { for (const [id, timer] of [...timers]) if (timer.ms === 300) { timers.delete(id); timer.fn(); } },
    frame() { for (const [id, fn] of [...frames]) { frames.delete(id); fn(); } },
  };
}
const flush = () => new Promise(resolve => setImmediate(resolve));
test('renderer shows bookmark and delayed phase before source, and never saves a zero on close', async () => {
  const r = renderer();
  assert.deepEqual(r.calls, ['startup', 'init']);
  await flush();
  assert.equal(r.get('current').textContent, '00:08');
  assert.equal(r.get('seek').value, '8');
  assert.equal(r.get('seek').max, '12');
  assert.equal(r.get('startup').classList.contains('visible'), false);
  r.delay();
  assert.equal(r.get('startup').classList.contains('visible'), true);
  assert.equal(r.get('startup-text').textContent, 'Ищем видео…');
  await r.close();
  assert.deepEqual(r.saves, []);
});
test('renderer retains resume controls and waits for a frame rather than play to dismiss startup', async () => {
  const r = renderer(); await flush();
  r.resolveInit({ local: true, url: 'fixture', title: 'Fixture', position: 8, duration: 12 }); await flush();
  assert.equal(r.get('resume').hidden, false);
  const video = r.get('video');
  video.duration = 12; video.readyState = 2; video.emit('loadedmetadata');
  assert.equal(video.currentTime, 8);
  video.emit('play'); r.delay();
  assert.equal(r.get('startup').classList.contains('visible'), true);
  r.frame();
  assert.equal(r.get('startup').classList.contains('visible'), false);
  assert.equal(r.get('current').textContent, '00:08');
  await r.get('resume-no').onclick();
  assert.equal(video.currentTime, 0);
  assert.equal(r.get('resume').hidden, true);
});
test('renderer displays current room timeline while preparing and suppresses startup beneath errors', async () => {
  const r = renderer(); await flush();
  r.subscribe({ startup: { phase: 'check', position: 8, duration: null, watch: { bound: true, media: { kind: 'catalog' }, state: { paused: true, position: 72, rate: 1, at: 0 } } } });
  assert.equal(r.get('current').textContent, '01:12');
  assert.equal(r.get('duration').textContent, '--:--');
  assert.equal(r.get('seek').style.visibility, 'hidden');
  r.delay();
  assert.equal(r.get('startup-detail').textContent, 'Позиция комнаты · 01:12');
  r.subscribe({ playerError: 'fixture failure' });
  assert.equal(r.get('startup').classList.contains('visible'), false);
});
