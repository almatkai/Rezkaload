// HLS transport is deliberately confined to a bounded, cancellable main IPC API.
export function createLoader(api) {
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
      this.stats.loading.start = performance.now();
      const range =
        context.rangeEnd > context.rangeStart
          ? `bytes=${context.rangeStart}-${context.rangeEnd - 1}`
          : undefined;
      const timeout =
        config.timeout ?? config.loadPolicy?.maxLoadTimeMs ?? 45000;
      this.timer = setTimeout(
        () => {
          if (this.done || this.stats.aborted) return;
          this.abort();
          callbacks.onTimeout(this.stats, context, null);
        },
        Math.min(timeout, 45000),
      );
      api
        .playerRequest(this.id, context.url, range)
        .then((response) => {
          if (this.stats.aborted || this.done) return;
          this.done = true;
          clearTimeout(this.timer);
          this.stats.loading.first = this.stats.loading.end = performance.now();
          this.stats.loaded = this.stats.total = response.data.byteLength;
          this.stats.chunkCount = 1;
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
          if (this.stats.aborted || this.done) return;
          this.done = true;
          clearTimeout(this.timer);
          const match = /\b(\d{3})\b/.exec(error.message);
          callbacks.onError(
            { code: match ? Number(match[1]) : 0, text: error.message },
            context,
            null,
            this.stats,
          );
        });
    }
    abort() {
      if (this.done || this.stats.aborted) return;
      this.stats.aborted = true;
      clearTimeout(this.timer);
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
