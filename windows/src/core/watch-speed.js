import { probeStream } from './watch-source.js';

export const SOURCE_TTL = 10 * 60 * 1000;
export const selectionKey = spec => JSON.stringify([spec.pageURL, spec.folderTitles, spec.voiceTitle ?? '']);
export function selectQuality(source, height) {
  const sorted = [...source.qualities].sort((a, b) => b.height - a.height);
  const quality = sorted.find(q => q.height <= height) ?? sorted.at(-1);
  if (!quality) throw Error('Нет доступного качества');
  return quality;
}
export class SourceCache {
  constructor(now = Date.now) { this.now = now; this.entries = new Map(); }
  set(owner, spec, source) { this.entries.set(owner, { key: selectionKey(spec), source, at: this.now() }); }
  get(owner, spec) {
    const entry = this.entries.get(owner);
    if (!entry || entry.key !== selectionKey(spec) || this.now() - entry.at > SOURCE_TTL) return null;
    return { source: entry.source, quality: selectQuality(entry.source, spec.qualityHeight), openSource: 'cached' };
  }
  delete(owner) { this.entries.delete(owner); }
}
// One shared, cancellable preparation per epoch. Failed work is never cached.
export class OfferPreparation {
  constructor(now = Date.now) { this.now = now; this.entry = null; }
  cancel() { this.entry?.controller.abort(); this.entry = null; }
  get(key, prepare, onPhase) {
    let entry = this.entry;
    if (entry?.key === key && this.now() - entry.at <= SOURCE_TTL) {
      // Acceptance can attach before the probe starts, or during its fallback.
      if (onPhase && !entry.finished) {
        entry.onPhase = onPhase;
        if (entry.phase) onPhase(entry.phase);
      }
      return entry.promise;
    }
    this.cancel();
    entry = { key, at: this.now(), controller: new AbortController(), onPhase };
    this.entry = entry;
    const phase = value => {
      if (entry !== this.entry) return;
      entry.phase = value;
      entry.onPhase?.(value);
    };
    entry.promise = Promise.resolve().then(() => prepare(entry.controller.signal, phase)).then(result => {
      entry.controller.signal.throwIfAborted();
      entry.at = this.now();
      entry.onPhase = null;
      entry.finished = true;
      return result;
    }).catch(error => { if (this.entry === entry) this.entry = null; throw error; });
    return entry.promise;
  }
}
export async function historySource(http, entry, resolve, options = {}) {
  if (entry.spec && entry.url && await probeStream(http, entry, { ...options, timeout: 3000 })) {
    options.signal?.throwIfAborted();
    return { source: { url: entry.url, referer: entry.referer, subtitles: entry.subtitles ?? [], duration: entry.playbackDuration },
      quality: { url: entry.url }, stored: true, openSource: 'stored' };
  }
  options.signal?.throwIfAborted();
  return { ...await resolve(), openSource: 'resolved' };
}
export function claimStoredFallback(player) {
  if (!player.stored || player.firstReady || player.refreshed) return false;
  player.refreshed = true;
  return true;
}
export function autoStart(snapshot, key, sent, control) {
  if (snapshot.status !== 'connected' || !snapshot.state || sent.has(key)) return false;
  sent.add(key); // A running first acceptance also counts: reopening it must never send play later.
  if (sent.size > 128) sent.delete(sent.values().next().value);
  if (!snapshot.state.paused) return false;
  control({ action: 'play', epoch: snapshot.epoch, revision: snapshot.state.revision });
  return true;
}
export function cacheInterval(items) {
  return items.some(item => ['queued', 'downloading'].includes(item.status)) ? 2000 : 30000;
}
