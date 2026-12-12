import test from 'node:test';
import assert from 'node:assert/strict';
import { validateDescriptor } from '../server.js';
import { fixtures, catalog, local, pair } from './helpers.js';

test('v3 stream hints: shared fixtures and exact keys, including local rejection', () => {
  for (const key of ['catalogStreamDescriptor', 'catalogStreamMinimal']) assert.equal(validateDescriptor(fixtures[key]), true, key);
  for (const [index, stream] of fixtures.invalidStreamHints.entries()) assert.equal(validateDescriptor({ ...catalog, stream }), false, `invalid hint ${index}`);
  assert.equal(validateDescriptor({ ...local, stream: fixtures.catalogStreamMinimal.stream }), false);
  const huge = { ...fixtures.catalogStreamDescriptor, folderTitles: Array(16).fill('界'.repeat(160)),
    stream: { ...fixtures.catalogStreamDescriptor.stream, subtitles: Array(8).fill({ label: 's', url: 'https://cdn.test/' + 'a'.repeat(4000) }) } };
  assert.equal(validateDescriptor(huge), false, '14 KiB remains the full descriptor budget');
});

test('v3 guest sends media, mediaBy survives welcome/resume/departure, null allowed; close remains host-only', async t => {
  const { host, guest, welcome, joined, client } = await pair(t);
  assert.equal(welcome.mediaBy, null); assert.equal(joined.mediaBy, null);
  const media = await guest.request('media', { descriptor: fixtures.catalogStreamDescriptor, position: 20 });
  assert.equal(media.mediaBy, joined.participantId);
  assert.deepEqual(media.media, fixtures.catalogStreamDescriptor);
  assert.equal(media.state.position, 20);
  const newcomer = await client();
  const next = await newcomer.request('join', { code: welcome.code, name: 'Third' }, 'welcome');
  assert.equal(next.mediaBy, joined.participantId);
  const cleared = await guest.request('media', { descriptor: null });
  assert.equal(cleared.mediaBy, joined.participantId); assert.equal(cleared.media, null);
  await guest.fail('close', {}, 'forbidden');
  const shown = await guest.request('media', { descriptor: fixtures.catalogStreamMinimal });
  await host.ready(shown); // The host keeps watching, so the film outlives its sender.
  guest.send('leave');
  const departed = await host.wait('snapshot', s => s.mediaBy === joined.participantId && !s.peers.some(p => p.id === joined.participantId));
  assert.equal(departed.mediaBy, joined.participantId);
});
