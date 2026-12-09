// Pure, latched readiness gate. Reset on a barrier/seek/stall, not on ordinary ticks.
// All times are milliseconds except media positions/ranges (seconds).
export function watchReadiness(previous = {}, { playable, position, duration, ranges, now }) {
  // A short readyState dip keeps the latch; only an explicit reset ({}) on seek/stall/barrier
  // re-arms the buffered-ahead threshold.
  const latched = !!(previous.ready || previous.latched);
  if (!playable) return { ready: false, playableSince: null, latched };
  if (latched) return { ready: true, playableSince: previous.playableSince ?? now, latched };
  const playableSince = previous.playableSince ?? now;
  let end = position;
  for (const [start, stop] of [...ranges].sort((a, b) => a[0] - b[0])) {
    if (start <= end + .05 && stop >= position) end = Math.max(end, stop);
  }
  const enough = end - position >= 10 || (duration > 0 && end >= duration - .25);
  return { ready: !!previous.ready || enough || now - playableSince >= 8000, playableSince };
}

export function bufferedRanges(video) {
  const buffered = video.buffered;
  if (!buffered?.length) return [];
  return Array.from({ length: buffered.length }, (_, i) => [buffered.start(i), buffered.end(i)]);
}
