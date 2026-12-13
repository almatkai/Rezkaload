import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, readFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { ErrorLog, describeError, redact } from '../src/core/error-log.js';

test('error log masks room codes, tokens and query strings but keeps error codes', () => {
  const text = redact('join 6V47-VP52-JWA0 and 6V47VP52JWA0 {"resumeToken":"abc","code":"ECONNREFUSED"} https://x.test/a.m3u8?sig=1&token=2');
  assert.ok(!text.includes('6V47'));
  assert.ok(!text.includes('abc'));
  assert.ok(text.includes('ECONNREFUSED'));
  assert.ok(text.includes('https://x.test/a.m3u8?…'));
});
test('error log writes readable lines with nested causes', async () => {
  const directory = await mkdtemp(path.join(tmpdir(), 'rezka-errors-'));
  const log = new ErrorLog(directory, { now: () => Date.UTC(2026, 11, 13) });
  const error = Object.assign(new TypeError('fetch failed'), { cause: Object.assign(new Error('connect ECONNREFUSED 100.67.107.38:47631'), { code: 'ECONNREFUSED' }) });
  await log.write('watch', describeError(error));
  const text = await readFile(path.join(directory, 'errors.log'), 'utf8');
  assert.match(text, /^2026-12-13T00:00:00.000Z \[watch\] TypeError: fetch failed ← Error\(ECONNREFUSED\): connect ECONNREFUSED/);
});
