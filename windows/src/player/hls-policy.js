export const STREAM_FAILURE = 'Не удалось загрузить видео. Проверьте интернет и откройте видео заново.';

// hls.js 1.7 uses LoadPolicy. Preserve its timeouts and exponential backoff;
// legacy *LoadingMaxRetry keys are deprecated. The IPC loader also honors these.
export function hlsConfig(defaults) {
  const policy = (value, retries) => ({ default: {
    ...value.default,
    errorRetry: { ...value.default.errorRetry, maxNumRetry: retries },
    timeoutRetry: { ...value.default.timeoutRetry, maxNumRetry: retries },
  } });
  return {
    enableWorker: false,
    // The first fragment starts loading while the media element is still being attached.
    startFragPrefetch: true,
    maxBufferLength: 120,
    maxMaxBufferLength: 120,
    // A target, not an allocation/hard cap: 200 MiB covers ~14 Mbit/s for 120s.
    // The 120s cap and 30s back buffer limit retention; hls.js handles MSE quota
    // pressure by trimming/reducing its target on devices with a smaller quota.
    maxBufferSize: 200 * 1024 * 1024,
    backBufferLength: 30,
    manifestLoadPolicy: policy(defaults.manifestLoadPolicy, 3),
    playlistLoadPolicy: policy(defaults.playlistLoadPolicy, 3),
    fragLoadPolicy: policy(defaults.fragLoadPolicy, 6),
  };
}

// Owns a single bounded recovery episode, including a watchdog when startLoad()
// produces neither success nor another fatal error. Timers never outlive begin().
export class HlsRecovery {
  constructor({ hls, url, onRecovering, onFailure, hasRecovered,
    // Where loading resumes: the media element's position, which follows the room while recovering.
    position = () => -1,
    // Chromium rejects native timer functions invoked with HlsRecovery as their receiver.
    schedule = (fn, ms) => setTimeout(fn, ms), cancel = id => clearTimeout(id), random = Math.random }) {
    Object.assign(this, { hls, url, onRecovering, onFailure, hasRecovered, position, schedule, cancel, random });
    this.networkAttempts = 0;
    this.mediaAttempts = 0;
  }
  handle(data) {
    if (!data.fatal || this.disposed || this.exhausted) return;
    if (!this.active) {
      this.active = true;
      this.onRecovering(true);
      this.deadline = this.schedule(() => this.fail(), 60000);
      this.check = this.schedule(() => this.poll(), 250);
    }
    if (data.type === 'networkError') {
      if (this.retry != null) return;
      if (this.networkAttempts >= 5) { this.fail(); return; }
      this.hls.stopLoad();
      const delay = 1000 * 2 ** this.networkAttempts++;
      // Small positive jitter prevents both room participants hammering the CDN together.
      this.retry = this.schedule(() => {
        this.retry = null;
        if (!this.active) return;
        this.didAttempt = true;
        // startLoad cannot restart a manifest that never successfully loaded.
        if (data.details?.startsWith('manifest')) this.hls.loadSource(this.url);
        else {
          const at = this.position();
          this.hls.startLoad(Number.isFinite(at) && at >= 0 ? at : -1);
        }
      }, delay * (1 + .2 * this.random()));
    } else if (data.type === 'mediaError' && this.mediaAttempts < 2) {
      if (this.mediaAttempts++ === 1) this.hls.swapAudioCodec();
      this.didAttempt = true;
      this.hls.recoverMediaError();
    } else this.fail();
  }
  poll() {
    if (!this.active) return;
    if (this.didAttempt && this.retry == null && this.hasRecovered()) {
      this.clear();
      this.networkAttempts = 0; this.mediaAttempts = 0; this.didAttempt = false;
      this.onRecovering(false);
    } else this.check = this.schedule(() => this.poll(), 250);
  }
  fail() {
    if (!this.active) return;
    this.exhausted = true;
    this.clear(); this.hls.stopLoad();
    this.onRecovering(false, true);
    this.onFailure(new Error(STREAM_FAILURE));
  }
  clear() {
    this.active = false;
    for (const timer of [this.retry, this.deadline, this.check]) this.cancel(timer);
    this.retry = this.deadline = this.check = null;
  }
  dispose() { this.disposed = true; this.clear(); }
}
