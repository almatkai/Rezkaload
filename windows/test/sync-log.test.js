import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { SyncLog, formatSyncEvent } from '../src/core/sync-log.js';

test('sync log: a header per film, then one readable line per room-clock sample', async t => {
  const dir = await mkdtemp(path.join(os.tmpdir(), 'sync-log-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const log = new SyncLog(dir, { now: () => 0 });
  const sample = { event: 'sync', roomMs: Date.UTC(2026, 11, 13, 13, 4, 25), position: 754.5674, errorMs: -12, rate: 1, ahead: 23.42 };
  log.event(sample, { title: 'Фильм' });
  log.event({ ...sample, roomMs: sample.roomMs + 5000, errorMs: 340 }, { title: 'Фильм' });
  assert.equal(log.event({ event: 'ready', ready: true }), null);
  await log.event({ event: 'correct-seek', errorMs: 340, position: 760, local: true }, { title: 'Фильм' });
  const lines = (await readFile(path.join(dir, 'sync.log'), 'utf8')).trim().split('\n');
  assert.equal(lines.length, 4);
  assert.match(lines[0], /▶ Windows: совместный просмотр «Фильм»/);
  assert.match(lines[1], /комната 13:04:25Z  фильм 00:12:34\.567  отставание −12 мс  скорость 1\.000  буфер 23\.4 с$/);
  assert.match(lines[2], /комната 13:04:30Z .* отставание \+340 мс/);
  assert.match(lines[3], /↷ коррекция прыжком: было \+340 мс → 00:12:40\.000 \(внутри буфера\)$/);
  assert.equal(formatSyncEvent({ event: 'sync', errorMs: 5 }), null);
});
