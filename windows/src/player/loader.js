// HLS transport is deliberately confined to a bounded, cancellable main IPC API.

const rangeHeader = (start, end) =>
  Number.isFinite(start) && Number.isFinite(end) && end > start ? `bytes=${start}-${end - 1}` : undefined;

// hls.js loads one fragment at a time, so a stream runs at the speed of a single connection.
// The prefetcher keeps the next fragments loading in parallel. After a seek (a fragment that
// was not prefetched) that fragment loads alone with the whole connection, and only once it
// has arrived do the following ones start, so the picture at the new position comes first.
export class Prefetcher {
  constructor(api, { ahead = 4 } = {}) {
    Object.assign(this, { api, ahead, entries: new Map(), hls: null });
  }
  attach(hls) { this.hls = hls; }
  key(url, range) { return url + '|' + (range ?? ''); }
  // A main fragment request the prefetcher can answer; key loads and playlists are not.
  fragment(context) {
    const frag = context.frag;
    if (!frag || frag.type !== 'main' || typeof frag.sn !== 'number' || context.url !== frag.url) return null;
    return frag;
  }
  // Takes the prefetched entry for this request (or null) and drops entries outside the new window.
  take(context, range) {
    const frag = this.fragment(context);
    if (!frag) return null;
    for (const [key, entry] of this.entries)
      if (entry.level !== frag.level || entry.sn < frag.sn || entry.sn > frag.sn + this.ahead) this.drop(key);
    const key = this.key(context.url, range), entry = this.entries.get(key);
    if (entry) this.entries.delete(key);
    return entry ?? null;
  }
  // Keeps the fragments after `frag` loading; called once the requested fragment is on its way.
  fill(context) {
    const frag = this.fragment(context);
    const details = frag && this.hls?.levels?.[frag.level]?.details;
    if (!details?.fragments) return;
    for (let sn = frag.sn + 1; sn <= frag.sn + this.ahead; sn++) {
      const next = details.fragments[sn - details.startSN];
      if (!next || next.sn !== sn || !next.url) continue;
      const range = rangeHeader(next.byteRangeStartOffset, next.byteRangeEndOffset);
      const key = this.key(next.url, range);
      if (this.entries.has(key)) continue;
      const entry = { sn, level: frag.level, id: crypto.randomUUID(), start: performance.now(), end: 0 };
      entry.promise = this.api.playerRequest(entry.id, next.url, range).then((response) => {
        entry.end = performance.now();
        return response;
      });
      entry.promise.catch(() => { if (this.entries.get(key) === entry) this.entries.delete(key); });
      this.entries.set(key, entry);
    }
  }
  drop(key) {
    const entry = this.entries.get(key);
    this.entries.delete(key);
    if (entry && !entry.end) this.api.playerCancel(entry.id).catch(() => {});
  }
  reset() {
    for (const key of [...this.entries.keys()]) this.drop(key);
    this.hls = null;
  }
}

export function createLoader(api, prefetch = null, onFragment = () => {}) {
  return class IPCLoader {
    constructor() {
      this.id = crypto.randomUUID();
      this.stats = {
        aborted: false,
        loaded: 0,
        retry: 0,
        total: 0,
        chunkCount: 0,
        bwEstimate: 0,
        loading: { start: 0, first: 0, end: 0 },
        parsing: { start: 0, end: 0 },
        buffering: { start: 0, first: 0, end: 0 },
      };
      this.context = null;
    }
    load(context, config, callbacks) {
      this.context = context;
      this.callbacks = callbacks;
      this.config = config;
      this.attempt();
    }
    attempt() {
      const { context, config, callbacks } = this;
      const attempt = this.attemptID = (this.attemptID ?? 0) + 1;
      this.id = crypto.randomUUID();
      this.stats.loading.start = performance.now();
      const range = rangeHeader(context.rangeStart, context.rangeEnd);
      // A prefetched fragment is served from memory; a miss (start, seek) loads alone first.
      const prefetched = attempt === 1 ? prefetch?.take(context, range) : null;
      if (prefetched) { this.id = prefetched.id; this.stats.loading.start = prefetched.start; }
      const timeout =
        config.timeout ?? config.loadPolicy?.maxLoadTimeMs ?? 45000;
      this.timer = setTimeout(
        () => {
          if (this.done || this.stats.aborted) return;
          this.attemptID++;
          api.playerCancel(this.id).catch(() => {});
          this.retryOrFinish('timeoutRetry', () => callbacks.onTimeout(this.stats, context, null));
        },
        Math.min(timeout, 45000),
      );
      if (prefetched) prefetch.fill(context);
      (prefetched?.promise ?? api.playerRequest(this.id, context.url, range))
        .then((response) => {
          if (this.stats.aborted || this.done || attempt !== this.attemptID) return;
          this.done = true;
          clearTimeout(this.timer);
          this.stats.loading.first = this.stats.loading.end = prefetched?.end || performance.now();
          if (!prefetched) prefetch?.fill(context);
          this.stats.loaded = this.stats.total = response.data.byteLength;
          this.stats.chunkCount = 1;
          const frag = context.frag;
          if (frag?.type === 'main' && typeof frag.sn === 'number' && context.url === frag.url)
            onFragment(frag.duration, this.stats.loading.end - this.stats.loading.start);
          const data =
            context.responseType === "arraybuffer"
              ? response.data
              : new TextDecoder().decode(response.data);
          callbacks.onSuccess(
            { url: response.url, data },
            this.stats,
            context,
            null,
          );
        })
        .catch((error) => {
          if (this.stats.aborted || this.done || attempt !== this.attemptID) return;
          clearTimeout(this.timer);
          // A failed prefetch is simply loaded again the normal way.
          if (prefetched) { this.attempt(); return; }
          const match = /\b(\d{3})\b/.exec(error.message);
          const code = match ? Number(match[1]) : 0;
          this.retryOrFinish('errorRetry', () => callbacks.onError(
            { code, text: error.message }, context, null, this.stats,
          ), code === 0 || code === 408 || code === 429 || code >= 500);
        });
    }
    retryOrFinish(kind, finish, transient = true) {
      const policy = this.config.loadPolicy?.[kind];
      if (transient && policy && this.stats.retry < policy.maxNumRetry) {
        const count = this.stats.retry++;
        const delay = Math.min(policy.maxRetryDelayMs, policy.retryDelayMs * (policy.backoff === 'linear' ? count + 1 : 2 ** count));
        this.retryTimer = setTimeout(() => this.attempt(), delay);
      } else { this.done = true; finish(); }
    }
    abort() {
      if (this.done || this.stats.aborted) return;
      this.stats.aborted = true;
      this.attemptID++;
      clearTimeout(this.timer);
      clearTimeout(this.retryTimer);
      this.stats.loading.end = performance.now();
      api.playerCancel(this.id).catch(() => {});
    }
    destroy() {
      this.abort();
      this.callbacks = null;
      this.context = null;
    }
    getCacheAge() {
      return null;
    }
    getResponseHeader() {
      return null;
    }
  };
}
