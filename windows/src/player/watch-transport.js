import { control, drift, timeline } from '../core/watch-protocol.js';
import { watchReadiness, bufferedRanges } from './watch-readiness.js';

// The only user-intent transport entry point, in both solo and room mode.
// Media events report readiness, NEVER infer play/pause/seek intent.
export class WatchTransport {
  constructor({ video, api, now = Date.now, onError = () => {}, onStatus = () => {}, interval = 200 }) {
    Object.assign(this, { video, api, now, onError, onStatus, snapshot: { status: 'idle' }, generation: 0, listeners: [], buffering: false, mediaError: false });
    const listen = (event, fn) => { video.addEventListener(event, fn); this.listeners.push([event, fn]); };
    for (const event of ['loadedmetadata', 'durationchange', 'canplay', 'canplaythrough', 'playing', 'seeked']) listen(event, () => {
      if (event !== 'loadedmetadata' && event !== 'durationchange') {
        if (!video.error && !this.recovering) this.mediaError = false;
      }
      if (event === 'seeked' && this.applyingRemote?.generation === this.generation) this.applyingRemote.seeking = false;
      this.tick(); this.report();
    });
    for (const event of ['waiting', 'stalled']) listen(event, () => {
      // A remote seek is already behind a server barrier; it is not a fresh stall. 'stalled' only
      // means the network fetch is slow: it counts only once playable data has actually run out.
      if (event === 'stalled' && video.readyState >= 3) return;
      if (this.connected && !this.applyingRemote?.seeking && !video.seeking && (!video.paused || this.applyingRemote?.starting)) {
        this.buffering = true; this.readiness = {}; this.report();
      }
    });
    listen('seeking', () => { this.readiness = {}; });
    listen('error', () => { if (!this.recovering) this.failed(); });
    this.timer = interval ? setInterval(() => this.tick(), interval) : null;
  }
  // v2: the partner link stays connected in the background, so only the player bound to the
  // room's media is in room mode; every other window is an ordinary solo player.
  get roomMode() { return !!this.snapshot.bound && ['connecting', 'connected', 'reconnecting'].includes(this.snapshot.status); }
  get connected() { return this.snapshot.status === 'connected' && this.snapshot.bound && !!this.snapshot.media && !!this.snapshot.state; }
  update(next) {
    const old = this.snapshot;
    if (next.code && next.code === old.code && next.status === 'connected' && old.status === 'connected' &&
      (next.epoch < old.epoch || next.epoch === old.epoch &&
        (next.state?.revision < old.state?.revision || next.barrier < old.barrier))) return;
    const newer = next.code !== old.code || next.epoch !== old.epoch || next.barrier !== old.barrier || next.state?.revision !== old.state?.revision || next.status !== old.status || next.bound !== old.bound;
    this.snapshot = next;
    if (next.code !== old.code || next.epoch !== old.epoch || next.barrier !== old.barrier) this.readiness = {};
    if (newer) {
      ++this.generation;
      this.applyingRemote = null;
      this.correctUntil = 0;
      this.lastReady = null;
      // A server buffering barrier must not pretend the local stall recovered.
      if (next.code !== old.code || next.epoch !== old.epoch) this.buffering = false;
      // A revision/generation owns all pending seeks, scheduled starts and play promises.
      if (this.roomMode || old.bound) this.video.pause();
    }
    if (!this.roomMode && (old.status !== next.status || !!old.bound !== !!next.bound)) this.video.playbackRate = this.soloRate ?? 1;
    const waiting = this.connected && next.peers?.some(p => p.id !== next.participantId && (!p.connected || !p.ready));
    const other = next.peers?.find(p => p.id !== next.participantId);
    const text = !next.bound ? '' : next.status === 'reconnecting' ? 'Связь потеряна — видео приостановлено' :
      this.connected ? (!other ? 'Ждём собеседника' : !other.connected ? `${other.name} не в сети` :
        next.state.paused && waiting ? `Ждём ${other.name}` : next.state.paused ? 'Общий просмотр на паузе' : `Вместе с ${other.name}`) : '';
    this.onStatus(text);
    this.tick();
  }
  async dispatch(value) {
    const command = control(value);
    if (this.roomMode) {
      if (!this.connected) throw Error('Нет готового видео комнаты. Откройте «Смотреть вместе».');
      // No currentTime on ordinary play/pause: the server owns the anchor.
      return this.api.watchControl({ ...command, epoch: this.snapshot.epoch, revision: this.snapshot.state.revision });
    }
    if (command.action === 'play') return this.video.play();
    if (command.action === 'pause') return this.video.pause();
    if (command.action === 'seek') this.video.currentTime = command.position;
    if (command.action === 'rate') this.video.playbackRate = this.soloRate = command.rate;
  }
  get intendsToPlay() {
    const state = this.snapshot.state;
    return this.roomMode ? !!state && (!state.paused || ['waiting', 'buffering'].includes(state.reason)) : !this.video.paused;
  }
  toggle() { return this.dispatch({ action: this.intendsToPlay ? 'pause' : 'play' }); }
  failed() { this.mediaError = true; this.readiness = {}; this.report(); }
  setRecovering(value) {
    this.recovering = value;
    this.buffering = value;
    this.readiness = {};
    if (value) { this.mediaError = false; this.video.pause(); }
    this.tick();
  }
  updateReadiness() {
    const v = this.video;
    this.readiness = watchReadiness(this.readiness, {
      playable: !this.mediaError && !this.recovering && !v.error && !v.seeking && v.readyState >= 3,
      position: v.currentTime, duration: v.duration, ranges: bufferedRanges(v), now: this.now(),
    });
    if (this.readiness.ready) this.buffering = false;
    return this.readiness.ready;
  }
  report() {
    const v = this.video, s = this.snapshot;
    if (!(Number.isFinite(v.duration) && v.duration > 0)) return;
    let ready = this.connected && this.updateReadiness();
    if (ready && s.state.paused) ready = Math.abs(timeline(s.state, this.now() + (s.clockOffset ?? 0)).position - v.currentTime) <= .12;
    if (ready && s.media.kind === 'catalog' && s.peers?.some(p => p.id !== s.participantId && p.duration != null && Math.abs(p.duration - v.duration) > 2)) ready = false;
    const value = { epoch: s.epoch ?? 0, barrier: s.barrier ?? 0, ready: !!ready, buffering: !!(this.connected && (this.recovering || (this.buffering && !s.state.paused))), duration: v.duration };
    const key = JSON.stringify(value);
    if (this.lastReady === key) return;
    this.lastReady = key;
    const generation = this.generation;
    Promise.resolve(this.api.watchReady(value)).catch(error => {
      if (generation !== this.generation) return;
      this.lastReady = null;
      this.onError(error);
    });
  }
  tag() {
    const s = this.snapshot;
    return { generation: this.generation, epoch: s.epoch, revision: s.state.revision, barrier: s.barrier, seeking: false, starting: false };
  }
  tick() {
    const v = this.video, s = this.snapshot;
    // Chromium need not emit canplay again after recovery while the room is paused.
    if (!this.recovering && v.readyState >= 3 && !v.error) this.mediaError = false;
    if (!this.connected) { this.report(); return; }
    if (!Number.isFinite(v.duration) || v.duration <= 0 || v.readyState < 1 || this.mediaError || this.recovering) { v.pause(); this.report(); return; }
    const serverNow = this.now() + (s.clockOffset ?? 0);
    const target = timeline(s.state, serverNow);
    target.position = Math.min(v.duration, target.position);
    if (!target.shouldPlay) v.pause();
    if (this.applyingRemote?.seeking && !v.seeking) this.applyingRemote.seeking = false;
    if (v.seeking || this.applyingRemote?.seeking) { this.report(); return; }
    const correction = drift(target.position, v.currentTime, !target.shouldPlay, s.state.rate);
    if (correction.action === 'seek') {
      this.applyingRemote = { ...this.tag(), seeking: true };
      v.currentTime = correction.position;
      v.playbackRate = s.state.rate;
      this.report();
      return;
    }
    if (correction.action === 'rate' && target.shouldPlay) {
      if (!this.correctUntil) this.correctUntil = this.now() + 2000;
      if (this.now() < this.correctUntil) v.playbackRate = correction.rate;
      else { v.playbackRate = s.state.rate; this.correctUntil = 0; }
    } else { v.playbackRate = s.state.rate; this.correctUntil = 0; }
    const ready = this.updateReadiness();
    if (!ready) v.pause();
    if (target.shouldPlay && ready && v.paused && !this.applyingRemote?.starting) {
      const tag = this.applyingRemote = { ...this.tag(), starting: true };
      Promise.resolve(v.play()).then(() => {
        if (tag.generation !== this.generation) {
          if (!this.connected || !timeline(this.snapshot.state, this.now() + (this.snapshot.clockOffset ?? 0)).shouldPlay) v.pause();
          this.tick(); return;
        }
        tag.starting = false;
        if (!tag.seeking) this.applyingRemote = null;
      }).catch(error => {
        tag.starting = false;
        if (tag.generation !== this.generation || this.applyingRemote !== tag) return;
        this.applyingRemote = null;
        // pause()/seek()/load() commonly interrupt play(). The interval retries; never
        // recursively retry a rejected promise (which could spin in a microtask loop).
        if (error?.name === 'AbortError' || (v.paused && error?.name !== 'NotSupportedError' && !v.error)) return;
        if (error?.name === 'NotSupportedError' || v.error) {
          this.failed(); this.onError(new Error('Не удалось воспроизвести видео. Откройте его заново.'));
        }
      });
    } else if (this.applyingRemote && !this.applyingRemote.starting && !this.applyingRemote.seeking) this.applyingRemote = null;
    this.report();
  }
  dispose() {
    ++this.generation;
    clearInterval(this.timer);
    for (const [event, fn] of this.listeners) this.video.removeEventListener(event, fn);
    this.listeners = []; this.applyingRemote = null;
  }
}
