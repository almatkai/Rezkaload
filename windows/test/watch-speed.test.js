import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile, mkdtemp, mkdir, writeFile, rm } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { SourceCache, SOURCE_TTL, OfferPreparation, historySource, claimStoredFallback, autoStart, cacheInterval } from '../src/core/watch-speed.js';
import { FragmentSpeed, watchReadiness } from '../src/player/watch-readiness.js';
import { startPosition, needsInitialSeek } from '../src/player/start-position.js';
import { createLoader } from '../src/player/loader.js';
import { DownloadQueue } from '../src/core/queue.js';
import { HTTPClient } from '../src/core/http.js';
import { reconcileRows } from '../src/renderer/queue-rows.js';
const fixtures = JSON.parse(await readFile(new URL('../../shared/watch-fixtures.json', import.meta.url), 'utf8'));
const media = fixtures.catalogStreamDescriptor;
const source = { qualities: [{ height: 1080, url: 'https://cdn.test/1080.m3u8' }, { height: 720, url: 'https://cdn.test/720.m3u8' }] };

test('speed: source cache is per sender/selection, expires at ten minutes and selects quality like resolve', () => {
  let now = 0;
  const cache = new SourceCache(() => now);
  cache.set(1, media, source);
  assert.equal(cache.get(2, media), null);
  assert.equal(cache.get(1, { ...media, qualityHeight: 900 }).quality.height, 720);
  assert.equal(cache.get(1, { ...media, qualityHeight: 100 }).quality.height, 720);
  assert.equal(cache.get(1, { ...media, qualityHeight: 2160 }).quality.height, 1080);
  for (const spec of [{ ...media, pageURL: 'https://other.test/film' }, { ...media, folderTitles: ['other'] }, { ...media, voiceTitle: 'other' }]) assert.equal(cache.get(1, spec), null);
  now = SOURCE_TTL; assert.equal(cache.get(1, media).openSource, 'cached');
  now++; assert.equal(cache.get(1, media), null);
  cache.set(1, media, source); cache.delete(1); assert.equal(cache.get(1, media), null);
});

test('speed: offered source is shared by speculative and accepted work, reused while fresh, cancelled on epoch/dismiss/disconnect', async () => {
  let now = 0, calls = 0, finish, signal;
  const preparation = new OfferPreparation(() => now);
  const prepare = s => { calls++; signal = s; return new Promise(resolve => { finish = resolve; }); };
  const speculative = preparation.get('epoch1', prepare);
  const accepted = preparation.get('epoch1', prepare);
  assert.equal(accepted, speculative);
  await Promise.resolve(); assert.equal(calls, 1);
  finish(source); assert.equal(await accepted, source);
  assert.equal(await preparation.get('epoch1', prepare), source); assert.equal(calls, 1);
  const next = preparation.get('epoch2', async () => source);
  assert.equal(signal.aborted, true); await next;
  preparation.cancel(); assert.equal(preparation.entry, null);
  const stale = preparation.get('epoch3', prepare);
  await Promise.resolve(); preparation.cancel(); finish(source);
  await assert.rejects(stale, { name: 'AbortError' });
  assert.equal(preparation.entry, null);
  const retry = preparation.get('epoch4', async () => { throw Error('private provider error'); });
  await assert.rejects(retry); assert.equal(preparation.entry, null);
  assert.equal(await preparation.get('epoch4', async () => source), source);
  now += SOURCE_TTL + 1;
  let refreshed = false;
  await preparation.get('epoch4', async () => { refreshed = true; return source; });
  assert.equal(refreshed, true);
});

test('an accepted offer observes the in-flight lookup without a second request', async () => {
  const preparation = new OfferPreparation(), seen = [];
  let notify, finish;
  const prepared = preparation.get('one', (signal, phase) => {
    notify = phase;
    phase('check');
    return new Promise(resolve => { finish = resolve; });
  });
  await Promise.resolve();
  const accepted = preparation.get('one', () => assert.fail('duplicate request'), stage => seen.push(stage));
  notify('refresh');
  finish(source);
  assert.equal(await accepted, await prepared);
  assert.deepEqual(seen, ['check', 'refresh']);
  await preparation.get('one', () => assert.fail('uncached'), () => assert.fail('stale progress'));
});

test('speed: all online history opens first probe main-owned stored URL, with saved subtitles and no card request', async () => {
  let requests = 0, resolutions = 0;
  const http = new HTTPClient({ fetch: async (url, options) => {
    requests++; assert.equal(url, media.stream.url); assert.equal(options.headers.Referer, media.stream.referer);
    return new Response('#EXTM3U\n');
  } });
  const entry = { spec: media, ...media.stream, playbackPosition: 81, playbackDuration: 120 };
  const resolve = async () => { resolutions++; return source; };
  const result = await historySource(http, entry, resolve);
  assert.equal(requests, 1); assert.equal(resolutions, 0);
  assert.equal(result.stored, true); assert.equal(result.openSource, 'stored');
  assert.deepEqual(result.source.subtitles, entry.subtitles);
  const noSubs = await historySource(http, { ...entry, subtitles: undefined }, resolve);
  assert.deepEqual(noSubs.source.subtitles, []);
  assert.equal((await historySource(http, { spec: media }, resolve)).openSource, 'resolved');
  assert.equal(resolutions, 1);
  http.fetch = async () => new Response('expired', { status: 403 });
  assert.equal((await historySource(http, entry, resolve)).openSource, 'resolved'); assert.equal(resolutions, 2);
  const controller = new AbortController(); controller.abort();
  await assert.rejects(historySource(http, entry, resolve, { signal: controller.signal }), { name: 'AbortError' });
  assert.equal(resolutions, 2);
});

test('speed: stored history probe has a single three-second deadline before resolving the card', { timeout: 5000 }, async () => {
  let aborted = false, resolved = false;
  const http = new HTTPClient({ fetch: async (_url, { signal }) => new Promise((_, reject) => {
    signal.addEventListener('abort', () => { aborted = true; reject(signal.reason); }, { once: true });
  }) });
  const keepAlive = setTimeout(() => {}, 4000), started = performance.now();
  try {
    const result = await historySource(http, { spec: media, ...media.stream }, async () => { resolved = true; return source; });
    assert.equal(result.openSource, 'resolved'); assert.equal(aborted, true); assert.equal(resolved, true);
    assert.ok(performance.now() - started >= 2900 && performance.now() - started < 4000);
  } finally { clearTimeout(keepAlive); }
});

test('speed: a stored source has exactly one pre-readiness catalog fallback', () => {
  const player = { stored: true, firstReady: false };
  assert.equal(claimStoredFallback(player), true);
  assert.equal(claimStoredFallback(player), false);
  assert.equal(claimStoredFallback({ stored: true, firstReady: true }), false);
  assert.equal(claimStoredFallback({ stored: false }), false);
});

test('speed: accept auto-start is once per media, with current epoch/revision, never running/reconnected/reopened media', () => {
  const sent = [], keys = new Set();
  const snapshot = { status: 'connected', epoch: 7, state: { paused: true, revision: 13 } };
  assert.equal(autoStart(snapshot, 'film', keys, v => sent.push(v)), true);
  assert.deepEqual(sent, [{ action: 'play', epoch: 7, revision: 13 }]);
  assert.equal(autoStart(snapshot, 'film', keys, v => sent.push(v)), false);
  assert.equal(autoStart({ ...snapshot, status: 'reconnecting' }, 'other', keys, v => sent.push(v)), false);
  assert.equal(autoStart({ ...snapshot, state: { ...snapshot.state, paused: false } }, 'other', keys, v => sent.push(v)), false);
  assert.equal(autoStart(snapshot, 'other', keys, v => sent.push(v)), false, 'accepting a running film then reopening it paused must not auto-start');
  assert.equal(sent.length, 1);
});

test('speed: Windows readiness consumes the shared cases verbatim', () => {
  for (const example of fixtures.readiness.cases) {
    assert.equal(watchReadiness({}, { ...example, playable: true, now: 1000 }).ready, example.expectedReady, example.name);
  }
  assert.equal(watchReadiness({ playableSince: 0 }, { playable: true, position: 10, duration: 100, ranges: [], now: 4000, fast: false }).ready, true);
});

test('speed: fast network needs two samples, sums ratios, and retains at most three main fragments', () => {
  const speed = new FragmentSpeed();
  speed.add(6, 1000); assert.equal(speed.fast, false);
  speed.add(6, 3000); assert.equal(speed.fast, true, '12 / 4 = 3');
  speed.add(6, 4000); assert.equal(speed.fast, false);
  speed.add(6, 100); assert.equal(speed.samples.length, 3); assert.equal(speed.fast, false, 'old fast fragment evicted');
  speed.add(6, 100); assert.equal(speed.fast, true);
  for (const [duration, ms] of [[0, 1], [1, 0], [NaN, 10], [2, Infinity]]) speed.add(duration, ms);
  assert.equal(speed.samples.length, 3);
});

test('speed: loader records original prefetch duration, not time waiting in memory; ignores non-main requests', async () => {
  const measurements = [];
  const prefetch = { take: () => ({ id: 'prefetched', start: 100, end: 1100, promise: Promise.resolve({ data: new ArrayBuffer(8), url: 'https://cdn.test/frag' }) }), fill() {} };
  const Loader = createLoader({}, prefetch, (...sample) => measurements.push(sample));
  const load = type => new Promise((resolve, reject) => {
    new Loader().load({ url: 'https://cdn.test/frag', frag: { url: 'https://cdn.test/frag', type, sn: 1, duration: 6 }, responseType: 'arraybuffer' }, { timeout: 1000 }, { onSuccess: resolve, onError: reject });
  });
  await load('main'); await load('audio');
  assert.deepEqual(measurements, [[6, 1000]]);
});

test('speed: HLS starts at bookmark or current room timeline plus four seconds when running, without duplicate small seek', () => {
  assert.equal(startPosition({}, 83, 5000), 83);
  const snapshot = { bound: true, media: { kind: 'catalog' }, state: { position: 90, at: 1000, rate: 1, paused: true }, clockOffset: 20 };
  assert.equal(startPosition(snapshot, 83, 5000), 90);
  snapshot.state.paused = false;
  assert.equal(startPosition(snapshot, 83, 4980), 98);
  assert.equal(needsInitialSeek(83.5, 83), false);
  assert.equal(needsInitialSeek(82, 83), true);
});

test('speed: progress coalesces before snapshot/IPC, terminal and other changes flush latest state immediately', t => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 1000 });
  const queue = new DownloadQueue({ dataDir: '/tmp/rezka-speed/data', defaultDirectory: '/tmp/rezka-speed/out' });
  const snapshots = []; queue.on('change', value => snapshots.push(value));
  let clones = 0; const original = queue.snapshot.bind(queue); queue.snapshot = () => { clones++; return original(); };
  queue.items = [{ id: 'test', progress: 0 }]; queue.changed();
  for (let i = 1; i <= 100; i++) { queue.items[0].progress = i / 100; queue.changed(true); }
  assert.equal(clones, 1);
  t.mock.timers.tick(499); assert.equal(snapshots.length, 1);
  t.mock.timers.tick(1); assert.equal(snapshots.length, 2); assert.equal(snapshots[1].items[0].progress, 1);
  queue.items[0].progress = .5; queue.changed(true);
  queue.items[0].status = 'completed'; queue.items[0].progress = 1; queue.changed();
  assert.equal(snapshots.at(-1).items[0].status, 'completed');
  t.mock.timers.tick(1000); assert.equal(snapshots.length, 3, 'no stale trailing progress after completion');
});

test('speed: cache scans every two seconds while active, thirty otherwise, and ignores finished partial files', async t => {
  const directory = await mkdtemp(path.join(os.tmpdir(), 'rezka-speed-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const queue = new DownloadQueue({ dataDir: path.join(directory, 'data'), defaultDirectory: path.join(directory, 'out') });
  await mkdir(queue.cacheDir, { recursive: true }); await mkdir(queue.settings.directory);
  queue.items = ['completed', 'streamed', 'paused'].map((status, index) => ({ id: `id${index}`, status, spec: { ...media, format: 'ts' }, directory: queue.settings.directory }));
  for (const item of queue.items) await writeFile(queue.files(item).partial, Buffer.alloc(item.status === 'paused' ? 7 : 100));
  await queue.refreshUsage(); assert.equal(queue.cacheBytes, 7);
  assert.equal(cacheInterval(queue.items), 30000);
  for (const status of ['queued', 'downloading']) assert.equal(cacheInterval([{ status }]), 2000);
});

test('speed: row reconciliation does not detach reused rows and restores focus by stable item/control', () => {
  const document = { activeElement: null }, body = { ownerDocument: document, children: [], scrollTop: 123, scrollLeft: 0, insertBefore(node, before) {
    this.scrollTop = 0; // Simulate scroll anchoring during a row replacement.
    this.children = this.children.filter(n => n !== node);
    this.children.splice(before ? this.children.indexOf(before) : this.children.length, 0, node);
  } };
  const make = id => {
    const row = { dataset: { id }, querySelectorAll: () => [control], remove() { body.children = body.children.filter(n => n !== row); if (document.activeElement === control) document.activeElement = null; } };
    const control = { closest: () => row, focus: options => { assert.equal(options.preventScroll, true); document.activeElement = control; } };
    return row;
  };
  const first = make('a'), second = make('b'); body.children = [first, second]; document.activeElement = first.querySelectorAll()[0];
  let inserts = 0; const insert = body.insertBefore.bind(body); body.insertBefore = (...args) => { inserts++; insert(...args); };
  reconcileRows(body, [first, second]); assert.equal(inserts, 0);
  const updated = make('a'); reconcileRows(body, [updated, second]);
  assert.equal(body.children[1], second); assert.equal(document.activeElement, updated.querySelectorAll()[0]);
  assert.equal(body.scrollTop, 123);
});

test('speed: main wires fast paths only to main-owned source/history and logs scalar open/prepare metadata', async () => {
  const main = await readFile(new URL('../src/main.js', import.meta.url), 'utf8');
  assert.match(main, /sourceCache\.set\(e\.sender\.id/);
  assert.match(main, /resolved: sourceCache\.get\(e\.sender\.id, spec\)/);
  assert.match(main, /if \(i\.spec\) return openHistory\(i\)/);
  assert.match(main, /localPlayer\(entry\.filePath, entry\) : openHistory\(entry\)/);
  assert.match(main, /await queue\.recordStream\(p\.spec, \{ \.\.\.source, url: quality\.url \}\)/);
  assert.match(main, /offerPreparation\.cancel\(\)/);
  assert.match(main, /source: p\.openTiming\.source, msToSource/);
});
