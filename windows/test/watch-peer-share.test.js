import test from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import * as wire from '../src/core/watch-protocol.js';
import { WatchSession } from '../src/core/watch-session.js';
import { WatchLog } from '../src/core/watch-log.js';
import { DownloadQueue } from '../src/core/queue.js';
import { HTTPClient } from '../src/core/http.js';
import { shareDescriptor, probeStream, resolveOfferedSource, claimHintFallback, sameCatalog, waitForConnection } from '../src/core/watch-source.js';
const fixtures = JSON.parse(await readFile(new URL('../../shared/watch-fixtures.json', import.meta.url), 'utf8'));

test('v3 JS validates both shared hints verbatim and rejects all invalid hints, local hints and full budget overflow', () => {
  for (const key of ['catalogStreamDescriptor', 'catalogStreamMinimal']) assert.deepEqual(wire.descriptor(fixtures[key]), fixtures[key]);
  for (const [index, stream] of fixtures.invalidStreamHints.entries()) assert.throws(() => wire.descriptor({ ...fixtures.catalogDescriptor, stream }), `invalid hint ${index}`);
  assert.throws(() => wire.descriptor({ ...fixtures.localDescriptor, stream: fixtures.catalogStreamMinimal.stream }));
  const p = { spec: fixtures.catalogDescriptor, ...fixtures.catalogStreamDescriptor.stream };
  assert.deepEqual(shareDescriptor(p).stream, fixtures.catalogStreamDescriptor.stream);
  const subtitles = Array(8).fill({ label: 'English', url: 'https://cdn.test/' + 's'.repeat(4000) });
  const pruned = shareDescriptor({ ...p, subtitles });
  assert.ok(pruned.stream); assert.equal(pruned.stream.subtitles, undefined);
  const big = { ...p, spec: { ...p.spec, title: '界'.repeat(300), voiceTitle: '界'.repeat(160), year: '界'.repeat(100), folderTitles: Array(16).fill('界'.repeat(160)), pageURL: 'https://example.test/' + 'a'.repeat(1400) }, url: 'https://cdn.test/' + 'x'.repeat(4000) };
  assert.equal(shareDescriptor(big).stream, undefined, 'drop the whole hint after subtitles');
  assert.throws(() => wire.descriptor({ ...big.spec, stream: { url: big.url } }));
});

test('v3 guest session shares catalog and null; renderer snapshot carries mediaBy without credentials', t => {
  const session = new WatchSession(); t.after(() => session.dispose());
  const sent = [];
  session.status = 'connected'; session.identity = { participantId: 'guest', isHost: false, resumeToken: 'secret' };
  session.socket = { readyState: 1, bufferedAmount: 0, send: s => sent.push(JSON.parse(s)), close() {} };
  session.room = { mediaBy: 'guest', media: fixtures.catalogStreamDescriptor };
  session.share(fixtures.catalogStreamDescriptor, 47); session.share(null);
  assert.deepEqual(sent.map(m => m.descriptor), [fixtures.catalogStreamDescriptor, null]);
  assert.equal(sent[0].position, 47);
  assert.equal(session.snapshot().mediaBy, 'guest');
  assert.ok(!JSON.stringify(session.snapshot()).includes('secret'));
  assert.throws(() => session.close(), /создатель/);
});

function http(fetch) { return new HTTPClient({ fetch }); }
const hint = fixtures.catalogStreamDescriptor.stream;
test('v3 hint probe preserves signed query/Referer and cookies, accepts playlist signature and cancels body', async () => {
  const calls = [];
  const client = http(async (url, options) => { calls.push({ url, ...options }); return new Response('\uFEFF \n #EXTM3U\n#EXT-X-ENDLIST'); });
  await client.cookieJar.setCookie('session=value; Secure', hint.url);
  assert.equal(await probeStream(client, hint), true);
  assert.equal(calls.length, 1); assert.equal(calls[0].url, hint.url);
  assert.equal(calls[0].headers.Referer, hint.referer);
  assert.equal(calls[0].headers.Cookie, 'session=value');
  assert.equal(calls[0].headers.Range, undefined);
  for (const [body, status, expected] of [['<html>expired', 200, false], ['#EXTM3U', 206, false], ['#EXTM3U', 403, false], ['#EXTM3U', 200, true]])
    assert.equal(await probeStream(http(async () => new Response(body, { status })), hint), expected);
});

test('v3 hint probe uses Range for non-playlists, total timeout, and at most five redirects', async () => {
  for (const status of [200, 206, 404]) {
    let cancelled = false;
    const client = http(async (_url, options) => {
      assert.equal(options.headers.Range, 'bytes=0-0');
      return new Response(new ReadableStream({ cancel() { cancelled = true; } }), { status });
    });
    assert.equal(await probeStream(client, { url: 'https://cdn.test/movie.mp4?token=x' }), status !== 404);
    assert.equal(cancelled, true, 'never read a whole movie');
  }
  for (const redirects of [5, 6]) {
    let calls = 0;
    const client = http(async () => ++calls <= redirects ? new Response(null, { status: 302, headers: { Location: '/next.m3u8' } }) : new Response('#EXTM3U'));
    assert.equal(await probeStream(client, hint), redirects === 5);
    assert.equal(calls, 6);
  }
  const client = http((_url, { signal }) => new Promise((_, reject) => signal.addEventListener('abort', () => reject(signal.reason), { once: true })));
  const keepAlive = setTimeout(() => {}, 1000);
  try { assert.equal(await probeStream(client, hint, { timeout: 15 }), false); } finally { clearTimeout(keepAlive); }
});

test('v3 offered source opens hint without card requests; failed or missing hint resolves; stale abort never resolves', async () => {
  let resolved = 0;
  const resolve = async () => { resolved++; return { source: { referer: 'https://card.test/' }, quality: { url: 'https://cdn.test/resolved.m3u8' } }; };
  const events = [];
  const fast = await resolveOfferedSource(http(async () => new Response('#EXTM3U')), fixtures.catalogStreamDescriptor, resolve, { log: e => events.push(e) });
  assert.equal(fast.hint, true); assert.equal(fast.quality.url, hint.url); assert.equal(resolved, 0);
  assert.equal(events[0].event, 'hint-probe'); assert.equal(events[0].ok, true);
  const fallback = await resolveOfferedSource(http(async () => new Response('expired', { status: 403 })), fixtures.catalogStreamDescriptor, resolve);
  assert.equal(fallback.hint, false); assert.equal(resolved, 1);
  await resolveOfferedSource(http(async () => { throw Error('must not fetch'); }), fixtures.catalogDescriptor, resolve);
  assert.equal(resolved, 2);
  const controller = new AbortController(); controller.abort();
  await assert.rejects(resolveOfferedSource(http(async () => { throw Error('aborted'); }), fixtures.catalogStreamDescriptor, resolve, { signal: controller.signal }));
  assert.equal(resolved, 2);
  const attempted = new Set();
  assert.equal(claimHintFallback({ hintKey: 'epoch1', firstReady: true }, 'epoch1', attempted), false);
  assert.equal(claimHintFallback({ hintKey: 'epoch1' }, 'epoch2', attempted), false);
  assert.equal(claimHintFallback({ hintKey: 'epoch1' }, 'epoch1', attempted), true);
  assert.equal(claimHintFallback({ hintKey: 'epoch1' }, 'epoch1', attempted), false);
  assert.equal(claimHintFallback({ hintKey: 'epoch2' }, 'epoch2', attempted), true);
});

test('v3 received online history is durable without network or a URL, deduplicated, and retains position', async t => {
  const dir = await mkdtemp(path.join(os.tmpdir(), 'watch-history-'));
  const queue = new DownloadQueue({ dataDir: dir, defaultDirectory: dir, provider: { catalog() { throw Error('no network'); } } });
  t.after(async () => { await queue.shutdown(); await rm(dir, { recursive: true, force: true }); });
  await queue.init();
  const spec = { ...fixtures.catalogDescriptor, format: 'mp4' };
  const first = await queue.recordStream(spec);
  assert.equal(first.status, 'streamed'); assert.equal(first.url, undefined);
  await queue.savePlayback(first.id, 47, 120);
  const second = await queue.recordStream(spec, hint);
  assert.equal(second.id, first.id); assert.equal(second.playbackPosition, 47);
  assert.equal(second.url, hint.url); assert.equal(second.referer, hint.referer);
  await queue.recordStream(spec);
  assert.equal(queue.snapshot().items.length, 1);
  assert.equal(queue.snapshot().items[0].url, hint.url);
  assert.equal(sameCatalog(spec, second.spec), true);
});

test('v3 share wait retries immediately and cleans up on connection or ten-second deadline', async () => {
  const session = new EventEmitter(); session.snapshot = () => ({ status: 'error' });
  let retries = 0;
  const pending = waitForConnection(session, () => { retries++; }, { timeout: 50 });
  assert.equal(retries, 1); session.emit('change', { status: 'connected' }); await pending;
  assert.equal(session.listenerCount('change'), 0);
  await assert.rejects(waitForConnection(session, () => { retries++; }, { timeout: 10 }), /10 секунд/);
  assert.equal(session.listenerCount('change'), 0);
});

test('v3 timing logs contain no URL, Referer, subtitle URLs, codes, tokens or paths', async t => {
  const dir = await mkdtemp(path.join(os.tmpdir(), 'watch-private-log-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const log = new WatchLog(dir);
  for (const event of ['share', 'offer', 'accept', 'hint-probe', 'resolve', 'player-open', 'first-ready', 'start'])
    await log.write('session', { event, kind: 'catalog', hint: true, ok: true, ms: 12, msSinceAccept: 15,
      url: hint.url, referer: hint.referer, subtitles: hint.subtitles, token: 'secretToken', code: 'ABCDEFGHJKMN', path: '/private/video', nested: hint });
  const lines = await readFile(path.join(dir, 'watch.log'), 'utf8');
  assert.doesNotMatch(lines, /https?:|stream\.example|secretToken|ABCDEFGHJKMN|private|referer|subtitles|token/);
  assert.equal(lines.trim().split('\n').length, 8);
});

test('v3 Electron wiring: wake/dialog retry, sender binding, list share and first readiness', async () => {
  const main = await readFile(new URL('../src/main.js', import.meta.url), 'utf8');
  assert.match(main, /\['resume', 'unlock-screen'\].*powerMonitor\.on\(event, \(\) => partnerLink\.retryNow\(\)\)/);
  assert.match(main, /watchDialogOpened.*partnerLink\.retryNow\(\)/);
  assert.match(main, /s\.mediaBy === s\.participantId && shared/);
  assert.match(main, /queue\.recordStream\(\{ \.\.\.s\.media/);
  assert.match(main, /event: 'first-ready'/);
  const renderer = await readFile(new URL('../src/renderer/app.js', import.meta.url), 'utf8');
  assert.match(renderer, /button\('Смотреть вместе'/); assert.match(renderer, /api\.watchShare\(item\.id\)/);
  assert.match(renderer, /result\?\.needsPartner.*watchDialog\.open/);
});
