import test from 'node:test';
import assert from 'node:assert/strict';
import { watchReadiness } from '../src/player/watch-readiness.js';
const input = overrides => ({ playable: true, position: 20, duration: 120, ranges: [[20, 23]], now: 0, ...overrides });

test('readiness latches through a short readyState dip; only an explicit reset re-arms the threshold', () => {
  let gate = watchReadiness({}, input({ ranges: [[20, 26]] }));
  assert.equal(gate.ready, true);
  gate = watchReadiness(gate, input({ now: 1000 })); assert.equal(gate.ready, true);
  gate = watchReadiness(gate, input({ playable: false, now: 2000 })); assert.equal(gate.ready, false);
  gate = watchReadiness(gate, input({ now: 3000 })); assert.equal(gate.ready, true, 'a dip without a stall/seek does not pause the room');
  // Seek/stall/barrier pass {}: 3 s buffered is not enough until 6 s ahead or 4 s playable.
  gate = watchReadiness({}, input({ now: 4000 })); assert.equal(gate.ready, false);
  gate = watchReadiness(gate, input({ playable: false, now: 5000 })); assert.equal(gate.ready, false);
  gate = watchReadiness(gate, input({ now: 6000 })); assert.equal(gate.ready, false, 'loss of playability restarts the fallback clock');
  gate = watchReadiness(gate, input({ now: 9999 })); assert.equal(gate.ready, false);
  gate = watchReadiness(gate, input({ now: 10000 })); assert.equal(gate.ready, true);
});
test('buffered to end is ready immediately; disjoint future ranges do not count', () => {
  assert.equal(watchReadiness({}, input({ position: 117, ranges: [[116, 120]] })).ready, true);
  assert.equal(watchReadiness({}, input({ ranges: [[20, 23], [30, 120]] })).ready, false);
  assert.equal(watchReadiness({}, input({ ranges: [[25, 30], [20, 25]] })).ready, true);
});
test('about one chunk (6 s) ahead is enough; 5.9 s is not', () => {
  assert.equal(watchReadiness({}, input({ ranges: [[20, 25.9]] })).ready, false);
  assert.equal(watchReadiness({}, input({ ranges: [[19, 26]] })).ready, true);
});
