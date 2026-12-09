import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { WatchLog, sanitize } from '../src/core/watch-log.js';

test('watch log writes JSON lines, drops URLs/paths/nested values, rotates and rate-limits', async t => {
  const dir = await mkdtemp(path.join(os.tmpdir(), 'watch-log-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  let now = 1_000_000;
  const log = new WatchLog(dir, { maxBytes: 400, now: () => now, perSecond: 3 });
  await log.write('player', { event: 'ready', ready: true, errorMs: 12, url: 'https://cdn/x.m3u8', file: 'C:\\x.mp4', nested: { a: 1 } });
  const first = JSON.parse((await readFile(path.join(dir, 'watch.log'), 'utf8')).trim());
  assert.deepEqual({ ...first, t: undefined }, { t: undefined, src: 'player', event: 'ready', ready: true, errorMs: 12 });
  for (let i = 0; i < 10; i++) log.write('player', { event: 'sync', i });
  await log.queue;
  const lines = (await readFile(path.join(dir, 'watch.log'), 'utf8')).trim().split('\n');
  assert.equal(lines.length, 3, 'only 3 lines per second');
  now += 1000;
  for (let i = 0; i < 3; i++) await log.write('player', { event: 'sync', padding: 'x'.repeat(60) });
  assert.ok((await readFile(path.join(dir, 'watch.1.log'), 'utf8')).length > 0, 'rotated');
  assert.deepEqual(sanitize({ 'bad key': 1, ok: 'a/b', n: Infinity }), {});
});
