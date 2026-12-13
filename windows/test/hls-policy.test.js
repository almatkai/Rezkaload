import test from 'node:test';
import assert from 'node:assert/strict';
import Hls from 'hls.js';
import { hlsConfig, HlsRecovery, STREAM_FAILURE } from '../src/player/hls-policy.js';
import { createLoader } from '../src/player/loader.js';

const network = { fatal: true, type: 'networkError', details: 'fragLoadError' };
function setup(t, options = {}) {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const calls = [], statuses = [], failures = [];
  const hls = Object.fromEntries(['stopLoad', 'startLoad', 'recoverMediaError', 'swapAudioCodec', 'loadSource'].map(name => [name, (...args) => calls.push([name, ...args])]));
  const recovery = new HlsRecovery({ hls, url: 'fixture.m3u8', onRecovering: value => statuses.push(value),
    onFailure: error => failures.push(error), hasRecovered: () => false, random: () => 0, ...options });
  t.after(() => recovery.dispose());
  return { recovery, calls, statuses, failures, tick: ms => t.mock.timers.tick(ms) };
}
test('HLS configuration caps forward buffering at two minutes and preserves current load-policy defaults', () => {
  const config = hlsConfig(Hls.DefaultConfig);
  assert.equal(config.maxBufferLength, 120); assert.equal(config.maxMaxBufferLength, 120);
  assert.equal(config.maxBufferSize, 200 * 1024 * 1024); assert.equal(config.backBufferLength, 30);
  for (const [key, retries] of [['fragLoadPolicy', 6], ['playlistLoadPolicy', 3], ['manifestLoadPolicy', 3]]) {
    assert.equal(config[key].default.errorRetry.maxNumRetry, retries);
    assert.equal(config[key].default.timeoutRetry.maxNumRetry, retries);
    assert.equal(config[key].default.errorRetry.retryDelayMs, Hls.DefaultConfig[key].default.errorRetry.retryDelayMs);
    assert.equal(config[key].default.maxLoadTimeMs, Hls.DefaultConfig[key].default.maxLoadTimeMs);
    assert.notEqual(config[key].default.errorRetry, Hls.DefaultConfig[key].default.errorRetry);
  }
  assert.equal(Hls.DefaultConfig.manifestLoadPolicy.default.errorRetry.maxNumRetry, 1, 'defaults not mutated');
});
test('fatal network recovery backs off 1, 2, 4, 8, 16 seconds then gives up in Russian', t => {
  const { recovery, calls, statuses, failures, tick } = setup(t);
  for (const delay of [1000, 2000, 4000, 8000, 16000]) {
    const before = calls.filter(c => c[0] === 'startLoad').length;
    recovery.handle(network); recovery.handle(network);
    tick(delay - 1); assert.equal(calls.filter(c => c[0] === 'startLoad').length, before);
    tick(1); assert.equal(calls.filter(c => c[0] === 'startLoad').length, before + 1);
    assert.equal(failures.length, 0);
  }
  recovery.handle(network);
  assert.deepEqual(statuses, [true, false]);
  assert.equal(failures.length, 1); assert.equal(failures[0].message, STREAM_FAILURE);
  recovery.handle(network); tick(60000); assert.equal(failures.length, 1);
});
test('recovery watchdog terminates silent unsuccessful reloads at sixty seconds', t => {
  const { recovery, failures, tick } = setup(t);
  recovery.handle(network); tick(59999); assert.equal(failures.length, 0);
  tick(1); assert.equal(failures.length, 1);
});
test('network retry jitter is bounded and a failed manifest is actually reloaded', t => {
  const { recovery, calls, tick } = setup(t, { random: () => 1 });
  recovery.handle({ ...network, details: 'manifestLoadError' });
  tick(1199); assert.equal(calls.some(c => c[0] === 'loadSource'), false);
  tick(1); assert.deepEqual(calls.at(-1), ['loadSource', 'fixture.m3u8']);
});
test('fatal media recovery uses recover, then codec swap plus recover, then gives up', t => {
  const { recovery, calls, failures } = setup(t);
  const media = { fatal: true, type: 'mediaError' };
  recovery.handle(media); recovery.handle(media); recovery.handle(media);
  assert.deepEqual(calls.slice(0, 3), [['recoverMediaError'], ['swapAudioCodec'], ['recoverMediaError']]);
  assert.equal(failures.length, 1);
});
test('playable recovered data clears recovery; disposal cancels every pending retry and watchdog', t => {
  let playable = false;
  const { recovery, statuses, calls, failures, tick } = setup(t, { hasRecovered: () => playable });
  recovery.handle(network); tick(1000); playable = true; tick(250);
  assert.deepEqual(statuses, [true, false]);
  recovery.handle(network); recovery.dispose(); const count = calls.length;
  tick(60000); assert.equal(calls.length, count); assert.deepEqual(failures, []);
});
test('nonfatal HLS errors do not enter recovery', t => {
  const { recovery, statuses, calls } = setup(t);
  recovery.handle({ ...network, fatal: false });
  assert.deepEqual(statuses, []); assert.deepEqual(calls, []);
});
test('IPC manifest loader honors LoadPolicy retries and cancellation, but does not retry expired URLs', async t => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const flush = () => new Promise(resolve => setImmediate(resolve));
  let requests = 0, status = 503;
  const Loader = createLoader({ playerRequest: async () => { requests++; throw new Error(`HTTP ${status}`); }, playerCancel: async () => {} });
  const loader = new Loader(); t.after(() => loader.destroy());
  const errors = [];
  const config = { loadPolicy: { errorRetry: { maxNumRetry: 3, retryDelayMs: 1000, maxRetryDelayMs: 8000 } } };
  const callbacks = { onError: error => errors.push(error), onTimeout: () => assert.fail('unexpected timeout') };
  loader.load({ url: 'fixture.m3u8' }, config, callbacks); await flush();
  for (const delay of [1000, 2000, 4000]) { t.mock.timers.tick(delay); await flush(); }
  assert.equal(requests, 4); assert.equal(errors.length, 1); assert.equal(loader.stats.retry, 3);
  status = 403;
  const expired = new Loader(); t.after(() => expired.destroy());
  expired.load({ url: 'fixture.m3u8' }, config, callbacks); await flush();
  assert.equal(requests, 5); assert.equal(errors.at(-1).code, 403);
  status = 503;
  const cancelled = new Loader();
  cancelled.load({ url: 'fixture.m3u8' }, config, callbacks); await flush(); cancelled.destroy();
  t.mock.timers.tick(60000); await flush(); assert.equal(requests, 6);
});

test('player prefetch: a seek target loads alone, then the next fragments load in parallel and are served from memory', async () => {
  const { Prefetcher } = await import('../src/player/loader.js');
  const requests = [], cancelled = [], pending = new Map();
  const api = {
    playerRequest: (id, url) => new Promise((resolve) => { requests.push(url); pending.set(url, () => resolve({ url, data: new ArrayBuffer(8) })); }),
    playerCancel: async (id) => { cancelled.push(id); },
  };
  const fragments = Array.from({ length: 40 }, (_, sn) => ({ sn, type: 'main', level: 0, url: `f${sn}.ts`, byteRangeStartOffset: undefined, byteRangeEndOffset: undefined }));
  const prefetch = new Prefetcher(api);
  prefetch.attach({ levels: [{ details: { startSN: 0, fragments } }] });
  const Loader = createLoader(api, prefetch);
  const config = { loadPolicy: { errorRetry: { maxNumRetry: 0 }, timeoutRetry: { maxNumRetry: 0 } } };
  const load = (sn) => new Promise((resolve) => {
    const frag = fragments[sn];
    new Loader().load({ url: frag.url, frag, responseType: 'arraybuffer' }, config, { onSuccess: resolve, onError: resolve, onTimeout: resolve });
  });
  const flush = () => new Promise((resolve) => setTimeout(resolve, 0));
  // Seek to fragment 10: only that fragment is requested until it arrives.
  const first = load(10); await flush();
  assert.deepEqual(requests, ['f10.ts']);
  pending.get('f10.ts')(); await first;
  assert.deepEqual(requests, ['f10.ts', 'f11.ts', 'f12.ts', 'f13.ts', 'f14.ts']);
  // The next fragment comes from the prefetch, and the window moves one further.
  pending.get('f11.ts')();
  await load(11);
  assert.deepEqual(requests.slice(5), ['f15.ts']);
  // A seek far away cancels the old window and again loads the target alone.
  const far = load(30); await flush();
  assert.equal(cancelled.length, 4);
  assert.deepEqual(requests.slice(6), ['f30.ts']);
  pending.get('f30.ts')(); await far;
  assert.deepEqual(requests.slice(7), ['f31.ts', 'f32.ts', 'f33.ts', 'f34.ts']);
  prefetch.reset();
});
test('network recovery resumes loading where the media element now is, and a failure is reported as such', t => {
  let at = 1304.5;
  const recovering = [];
  const { recovery, calls, failures, tick } = setup(t, { position: () => at, onRecovering: (value, failed) => recovering.push([value, Boolean(failed)]) });
  recovery.handle(network); tick(1000);
  assert.deepEqual(calls.filter(c => c[0] === 'startLoad').at(-1), ['startLoad', 1304.5]);
  at = NaN; recovery.handle(network); tick(2000);
  assert.deepEqual(calls.filter(c => c[0] === 'startLoad').at(-1), ['startLoad', -1]);
  tick(60000);
  assert.equal(failures.length, 1);
  assert.deepEqual(recovering, [[true, false], [false, true]]);
});
