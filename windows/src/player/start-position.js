import { timeline } from '../core/watch-protocol.js';

export function startPosition(snapshot, saved = 0, now = Date.now()) {
  if (snapshot?.bound && snapshot.state && snapshot.media) {
    const target = timeline(snapshot.state, now + (snapshot.clockOffset ?? 0));
    return Math.max(0, target.position + (!snapshot.state.paused ? (snapshot.media.kind === 'local' ? 1 : 4) * snapshot.state.rate : 0));
  }
  return Number.isFinite(saved) ? Math.max(0, saved) : 0;
}
export function needsInitialSeek(current, target) { return Math.abs(current - target) >= 1; }
