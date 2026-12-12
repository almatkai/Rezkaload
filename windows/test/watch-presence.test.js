import test from 'node:test';
import assert from 'node:assert/strict';
import { ViewingReport, offerFrom } from '../src/core/watch-presence.js';
import { filterItems, resumePoint } from '../src/renderer/model.js';

function room() {
  return { status: 'connected', epoch: 1, media: {}, participantId: 'guest', mediaBy: 'host',
    peers: [{ id: 'host', connected: true, viewing: true }, { id: 'guest', connected: true, viewing: false }] };
}

test('offer disappears when the other viewer closes or disconnects', () => {
  const s = room();
  assert.equal(offerFrom(s).id, 'host');
  s.peers[0].connected = false;
  assert.equal(offerFrom(s), null);
  s.peers[0].connected = true;
  s.peers[0].viewing = false;
  assert.equal(offerFrom(s), null);
});

test('quick close before server acknowledgement and reconnect both report the actual window', () => {
  const s = room(), report = new ViewingReport();
  assert.equal(report.next(s, false), null);
  assert.equal(report.next(s, true), true);
  assert.equal(report.next(s, true), null);
  assert.equal(report.next(s, false), false);
  s.peers[1].viewing = true;
  report.reset();
  assert.equal(report.next(s, false), false);
  delete s.peers[1].viewing;
  assert.equal(report.next(s, true), null);
});

test('shared online history remains visible and resumes only unfinished playback', () => {
  const film = { status: 'streamed', movieName: 'Дюна', playbackPosition: 310, playbackDuration: 7200 };
  const items = [film, { status: 'queued' }];
  assert.deepEqual(filterItems(items, 'all'), items);
  assert.deepEqual(filterItems(items, 'online', 'дюна'), [film]);
  assert.deepEqual(filterItems(items, 'active'), [items[1]]);
  assert.equal(resumePoint(film), 310);
  for (const playbackPosition of [0, 5, 6840]) assert.equal(resumePoint({ ...film, playbackPosition }), null);
});
