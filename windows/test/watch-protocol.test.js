import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile, writeFile, mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import * as wire from '../src/core/watch-protocol.js';
import { localFingerprint } from '../src/core/watch-session.js';
const fixtures = JSON.parse(await readFile(new URL('../../shared/watch-fixtures.json', import.meta.url), 'utf8'));

test('watch shared v1 timeline and scheduled start fixtures', () => {
  assert.equal(fixtures.version, 1);
  for (const f of fixtures.timeline) {
    assert.deepEqual(wire.timeline(f.state, f.now), { position: f.expectedPosition, shouldPlay: f.shouldPlay }, f.name);
  }
});
test('watch endpoint fixtures: WSS normalization and plaintext only for exact loopback/tailnet hosts', () => {
  for (const f of fixtures.endpoints) {
    if (f.valid) assert.equal(wire.endpoint(f.input), f.normalized, f.input);
    else assert.throws(() => wire.endpoint(f.input), undefined, f.input);
  }
  for (const url of ['ws://127.1/ws','ws://0x7f000001/ws','wss://rooms.example/ws?','wss://rooms.example/ws#','wss://rooms.example/a/../ws','wss://rooms.example\\ws']) {
    // Dot-segment normalization is safe; aliases/backslashes and even empty query/fragment aren't.
    if (url.includes('/a/../')) assert.equal(wire.endpoint(url), 'wss://rooms.example/ws');
    else assert.throws(() => wire.endpoint(url), undefined, url);
  }
});
test('watch shared invitation fixtures split whitespace/newlines, validate Crockford codes and never accept LAN invitations', () => {
  for (const f of fixtures.invites) {
    if (f.valid) assert.deepEqual(wire.parseInvite(f.input), { endpoint: f.endpoint, code: f.code }, f.input);
    else assert.throws(() => wire.parseInvite(f.input), undefined, f.input);
  }
  for (const [input, expected] of [
    ['localhost:443', 'ws://localhost:443/ws'],
    ['127.0.0.1:1234', 'ws://127.0.0.1:1234/ws'],
    ['[::1]:1234', 'ws://[::1]:1234/ws'],
    ['100.64.0.0:443', 'ws://100.64.0.0:443/ws'],
    ['100.127.255.255:1234', 'ws://100.127.255.255:1234/ws'],
    ['[FD7A:115C:A1E0:ffff::1]:443', 'ws://[fd7a:115c:a1e0:ffff::1]:443/ws'],
    ['MAC.TAIL1234.TS.NET:1234', 'ws://mac.tail1234.ts.net:1234/ws'],
    ['rooms.example:443', 'wss://rooms.example/ws'],
  ]) assert.equal(wire.endpoint(input), expected, input);
  for (const input of ['ws://ts.net/ws', 'ws://mac.ts.net.example/ws', 'ws://mac.ts.net./ws', 'ws://[fd7a:115c:a1df::1]/ws', 'ws://100.128.0.0/ws']) assert.throws(() => wire.endpoint(input), undefined, input);
  assert.throws(() => wire.parseInvite('100.64.0.1:1234 ABCD-EFGH-JKMN extra'));
});
test('watch shared drift fixtures and strict thresholds; corrections are relative to shared rate', () => {
  for (const f of fixtures.drift) {
    const actual = wire.drift(f.target, f.actual, f.paused, f.rate, !!f.correcting);
    assert.equal(actual.action, f.expectedAction, f.name);
    if ('expectedRate' in f) assert.ok(Math.abs(actual.rate - f.expectedRate) < 1e-10, f.name);
    if ('expectedPosition' in f) assert.equal(actual.position, f.expectedPosition, f.name);
  }
  assert.equal(wire.drift(.12, 0, true, 1).action, 'none');
  assert.equal(wire.drift(.12001, 0, true, 1).action, 'seek');
  assert.equal(wire.drift(1, 0, false, 2).action, 'rate');
  assert.equal(wire.drift(1.0001, 0, false, 2).action, 'seek');
  assert.equal(wire.drift(.0199, 0, false, 1).action, 'none');
  assert.equal(wire.drift(.02, 0, false, 1).rate, 1.02);
});
test('watch shared descriptors are allow-listed and never carry stream URLs, paths, cookies or posters', () => {
  for (const f of [fixtures.catalogDescriptor, fixtures.localDescriptor]) {
    assert.deepEqual(wire.descriptor({ ...f, url: 'https://cdn.example/token.m3u8', cookies: 'secret', file: '/private/video.mp4', posterURL: 'poster' }), f);
  }
  assert.deepEqual(wire.descriptor({ ...fixtures.catalogDescriptor, pageURL: fixtures.catalogDescriptor.pageURL + '?token=secret#fragment' }), fixtures.catalogDescriptor);
  for (const pageURL of ['https://user:pass@example.org/card','https://cdn.example/video.m3u8','https://cdn.example/video%2em3u8','https://example.org/embed/123','file:///video.mp4','https://example.org/video.mpd']) {
    assert.throws(() => wire.descriptor({ ...fixtures.catalogDescriptor, pageURL }));
  }
  assert.throws(() => wire.descriptor({ ...fixtures.localDescriptor, fingerprint: 'A'.repeat(64) }));
  assert.equal(wire.localMatches(fixtures.localDescriptor, fixtures.localDescriptor.fingerprint, 120.5), true);
  assert.equal(wire.localMatches(fixtures.localDescriptor, fixtures.localDescriptor.fingerprint, 120.501), false);
  assert.equal(wire.localMatches(fixtures.localDescriptor, '0'.repeat(64), 120), false);
});
test('watch sampled fingerprint matches both shared vectors, including repeated small-file samples', async () => {
  const dir = await mkdtemp(path.join(tmpdir(), 'rezka-watch-fingerprint-'));
  try {
    for (const f of fixtures.localFingerprint) {
      const data = f.base64 ? Buffer.from(f.base64, 'base64') : Buffer.from(Array.from({ length: f.size }, (_, i) => i % 251));
      assert.equal(data.length, f.size);
      const file = path.join(dir, 'fixture'); await writeFile(file, data);
      assert.equal(await localFingerprint(file), f.expected, f.name);
    }
  } finally { await rm(dir, { recursive: true, force: true }); }
});
test('watch commands validate actions, barrier integers and speed; play/pause omit position', () => {
  assert.deepEqual(wire.control({ action: 'play', position: 999 }), { action: 'play' });
  assert.deepEqual(wire.control({ action: 'pause', position: 999 }), { action: 'pause' });
  for (const value of [{ action: 'seek', position: -1 }, { action: 'rate', rate: 2.1 }, { action: 'rate', rate: NaN }, { action: 'unknown' }]) assert.throws(() => wire.control(value));
  assert.throws(() => wire.ready({ epoch: 1.1, barrier: 1, ready: true, buffering: false }));
  assert.equal(wire.roomCode('0123-4567-89ab'), '0123456789AB');
});
