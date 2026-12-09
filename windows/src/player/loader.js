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
      this.config = config;
      this.attempt();
    }
    attempt() {
      const { context, config, callbacks } = this;
      const attempt = this.attemptID = (this.attemptID ?? 0) + 1;
      this.id = crypto.randomUUID();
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
          this.attemptID++;
          api.playerCancel(this.id).catch(() => {});
          this.retryOrFinish('timeoutRetry', () => callbacks.onTimeout(this.stats, context, null));
        },
        Math.min(timeout, 45000),
      );
      api
        .playerRequest(this.id, context.url, range)
        .then((response) => {
          if (this.stats.aborted || this.done || attempt !== this.attemptID) return;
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
          if (this.stats.aborted || this.done || attempt !== this.attemptID) return;
          clearTimeout(this.timer);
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
