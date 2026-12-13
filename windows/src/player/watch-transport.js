import { control, drift, timeline } from '../core/watch-protocol.js';
import { watchReadiness, bufferedRanges } from './watch-readiness.js';

const LOCAL_SEEK_TIMEOUT = 3000;
const SAMPLE_EVERY = 5000;
// Our control in flight: other participants' intermediate states are skipped until the room
// acknowledges it (last action wins), at most this long.
export const PENDING_TIMEOUT = 1500;
// Errors above this jump inside the buffer instead of a seconds-long rate correction.
export const LOCAL_SEEK_THRESHOLD = .3;

// The only user-intent transport entry point, in both solo and room mode.
// Media events report readiness, NEVER infer play/pause/seek intent.
export class WatchTransport {
  constructor({ video, api, now = Date.now, onError = () => {}, onStatus = () => {}, log = () => {}, interval = 100,
    schedule = (fn, ms) => setTimeout(fn, ms), cancel = id => clearTimeout(id), fastNetwork = () => false }) {
    Object.assign(this, { video, api, now, onError, onStatus, log, schedule, cancel, fastNetwork, snapshot: { status: 'idle' }, generation: 0, listeners: [],
      buffering: false, mediaError: false, playLatency: 0, error: null, correcting: false, lastSample: 0, seekLead: .1, lastLocalSeek: -Infinity, catchUpLead: null });
    const listen = (event, fn) => { video.addEventListener(event, fn); this.listeners.push([event, fn]); };
    for (const event of ['loadedmetadata', 'durationchange', 'canplay', 'canplaythrough', 'playing', 'seeked']) listen(event, () => {
      if (event !== 'loadedmetadata' && event !== 'durationchange') {
        if (!video.error && !this.recovering) this.mediaError = false;
      }
      if (event === 'seeked') {
        if (this.applyingRemote?.generation === this.generation) this.applyingRemote.seeking = false;
        if (this.localSeek) {
          // Measured in-buffer seek time is the lead for the next one (playback runs meanwhile).
          const took = (this.now() - this.localSeek.startedAt) / 1000;
          if (Number.isFinite(took)) this.seekLead = Math.min(.5, Math.max(.03, this.seekLead * .6 + took * .4));
          this.localSeek = null; this.error = null;
        }
      }
      if (event === 'playing' && this.playCalledAt != null) {
        // Measured play() → first frame latency lets the scheduled start fire early by that much.
        const latency = Math.min(300, Math.max(0, this.now() - this.playCalledAt));
        this.playLatency = this.playLatency ? this.playLatency * .7 + latency * .3 : latency;
        this.playCalledAt = null; this.error = null;
      }
      this.tick(); this.report();
    });
    for (const event of ['waiting', 'stalled']) listen(event, () => {
      // A remote seek is already behind a server barrier, and a local in-buffer correction seek is not
      // a stall. 'stalled' only means the fetch is slow: it counts once playable data has run out.
      if (event === 'stalled' && video.readyState >= 3) return;
      if (this.localSeek) return;
      if (this.connected && !this.applyingRemote?.seeking && !video.seeking && (!video.paused || this.applyingRemote?.starting)) {
        this.buffering = true; this.readiness = {}; this.log({ event: 'stall', source: event, position: round(video.currentTime) }); this.report();
      }
    });
    listen('seeking', () => { if (!this.localSeek) this.readiness = {}; });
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
    const sameRoom = next.code && next.code === old.code && next.status === 'connected' && old.status === 'connected' &&
      next.epoch === old.epoch && !!next.bound === !!old.bound;
    if (this.pending && sameRoom) {
      const ack = next.lastControl, pending = this.pending;
      if (ack && ack.by === next.participantId && ack.action === pending.action && ack.revision >= pending.revision) this.pending = null;
      else if (this.now() - pending.at < PENDING_TIMEOUT) {
        if (next.state?.revision !== old.state?.revision)
          this.log({ event: 'skip', revision: next.state?.revision, reason: next.state?.reason, pending: pending.action });
        return;
      } else this.pending = null;
    } else if (!sameRoom) this.pending = null;
    const newer = next.code !== old.code || next.epoch !== old.epoch || next.barrier !== old.barrier || next.state?.revision !== old.state?.revision || next.status !== old.status || next.bound !== old.bound;
    this.snapshot = next;
    if (next.code !== old.code || next.epoch !== old.epoch || next.barrier !== old.barrier) this.readiness = {};
    // How far ahead of a running room a (re)joining player waits; grows if the room overtakes it.
    if (next.code !== old.code || next.epoch !== old.epoch) { this.catchUpLead = null; this.caughtUp = false; }
    if (newer) {
      ++this.generation;
      this.applyingRemote = null; this.localSeek = null;
      this.clearStart();
      this.error = null; this.correcting = false;
      this.lastReady = null;
      // A server buffering barrier must not pretend the local stall recovered.
      if (next.code !== old.code || next.epoch !== old.epoch) this.buffering = false;
      // A revision/generation owns all pending seeks, scheduled starts and play promises. Playback
      // already running continues into a new running revision (a crossed pause that was undone,
      // a rate change) instead of pausing until its start instant.
      const continuing = sameRoom && this.roomMode && next.barrier === old.barrier && next.state && !next.state.paused && !this.video.paused;
      this.continuing = continuing ? next.state.revision : null;
      if (!continuing && (this.roomMode || old.bound)) this.video.pause();
      if (next.state && (next.state.revision !== old.state?.revision || next.barrier !== old.barrier))
        this.log({ event: 'state', revision: next.state.revision, barrier: next.barrier, paused: next.state.paused, reason: next.state.reason,
          position: round(next.state.position), startsInMs: Math.round(next.state.at - this.serverNow(next)) });
    }
    if (!this.roomMode && (old.status !== next.status || !!old.bound !== !!next.bound)) this.video.playbackRate = this.soloRate ?? 1;
    const others = (next.peers ?? []).filter(p => p.id !== next.participantId), online = others.filter(p => p.connected);
    // Viewers catching up (joining, reconnecting, player closed) never hold the room back.
    const loading = online.find(p => p.buffering && !p.catchingUp), syncing = online.find(p => !p.ready && !p.catchingUp);
    const names = list => list.map(p => p.name).join(', ');
    const text = !next.bound ? '' : next.status === 'reconnecting' ? 'Связь потеряна — видео приостановлено' :
      this.connected ? (!others.length ? 'Ждём участников' : !online.length ? `${names(others)} не в сети` :
        next.state.paused && loading ? `Ждём ${loading.name}: загрузка видео` :
        next.state.paused && syncing ? `Ждём ${syncing.name}: синхронизация` :
        next.state.paused && (this.buffering || this.recovering) ? 'Загружаем видео…' :
        next.state.paused ? 'Общий просмотр на паузе' : `Вместе с ${names(online)}`) : '';
    this.onStatus(text);
    this.tick();
  }
  serverNow(snapshot = this.snapshot) { return this.now() + (snapshot.clockOffset ?? 0); }
  async dispatch(value) {
    const command = control(value);
    if (this.roomMode) {
      if (!this.connected) throw Error('Нет готового видео комнаты. Откройте «Смотреть вместе».');
      // No currentTime on ordinary play/pause: the server owns the anchor. `revision` is the last
      // state shown here; until the room acknowledges this action, other states are skipped.
      const revision = this.snapshot.state.revision;
      this.pending = { action: command.action, revision, at: this.now() };
      this.log({ event: 'control', action: command.action, revision });
      try { return await this.api.watchControl({ ...command, epoch: this.snapshot.epoch, revision }); }
      catch (error) { this.pending = null; throw error; }
    }
    if (command.action === 'play') return this.video.play();
    if (command.action === 'pause') return this.video.pause();
    if (command.action === 'seek') this.video.currentTime = command.position;
    if (command.action === 'rate') this.video.playbackRate = this.soloRate = command.rate;
  }
  get intendsToPlay() {
    const state = this.snapshot.state, pending = this.pending;
    if (!this.roomMode) return !this.video.paused;
    // Our own in-flight play/pause first, so a quick double press undoes itself.
    if (pending && ['play', 'pause'].includes(pending.action) && this.now() - pending.at < PENDING_TIMEOUT) return pending.action === 'play';
    return !!state && (!state.paused || ['waiting', 'buffering'].includes(state.reason));
  }
  toggle() { return this.dispatch({ action: this.intendsToPlay ? 'pause' : 'play' }); }
  failed() { this.mediaError = true; this.readiness = {}; this.report(); }
  // `failed`: recovery gave up; that is not a recovered stream, whatever the flag says.
  setRecovering(value, failed = false) {
    if (!!this.recovering !== !!value) this.log({ event: value ? 'recovering' : failed ? 'recovery-failed' : 'recovered' });
    if (value && !this.recovering) this.followedRecovery = null;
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
      fast: this.snapshot.media?.kind !== 'local' && this.fastNetwork(),
    });
    if (this.readiness.ready) this.buffering = false;
    return this.readiness.ready;
  }
  // A local correction seek inside the buffer keeps the last report: it must never pause the room.
  get inLocalSeek() {
    if (!this.localSeek) return false;
    if (this.now() < this.localSeek.until) return true;
    this.localSeek = null; this.readiness = {};
    this.log({ event: 'local-seek-timeout' });
    return false;
  }
  report() {
    const v = this.video, s = this.snapshot;
    if (!(Number.isFinite(v.duration) && v.duration > 0) || this.inLocalSeek) return;
    let ready = this.connected && this.updateReadiness(), reason = ready ? 'ok' : this.notReadyReason();
    if (ready && s.state.paused && Math.abs(timeline(s.state, this.serverNow()).position - v.currentTime) > .12) { ready = false; reason = 'position'; }
    if (ready && s.media.kind === 'catalog' && s.peers?.some(p => p.id !== s.participantId && p.duration != null && Math.abs(p.duration - v.duration) > 2)) { ready = false; reason = 'duration'; }
    const value = { epoch: s.epoch ?? 0, barrier: s.barrier ?? 0, ready: !!ready, buffering: !!(this.connected && (this.recovering || (this.buffering && !s.state.paused))), duration: v.duration };
    const key = JSON.stringify(value);
    if (this.lastReady === key) return;
    if (this.connected) this.log({ event: 'ready', ready: value.ready, buffering: value.buffering, barrier: value.barrier, reason,
      position: round(v.currentTime), ahead: round(bufferedAhead(v)) });
    this.lastReady = key;
    const generation = this.generation;
    Promise.resolve(this.api.watchReady(value)).catch(error => {
      if (generation !== this.generation) return;
      this.lastReady = null;
      this.onError(error);
    });
  }
  notReadyReason() {
    const v = this.video;
    if (!this.connected) return 'disconnected';
    if (this.recovering) return 'recovering';
    if (this.mediaError || v.error) return 'media-error';
    if (v.seeking) return 'seeking';
    if (v.readyState < 3) return 'no-data';
    return 'buffer-ahead';
  }
  tag() {
    const s = this.snapshot;
    return { generation: this.generation, epoch: s.epoch, revision: s.state.revision, barrier: s.barrier, seeking: false, starting: false };
  }
  catchUp(target) {
    const v = this.video, goal = Math.min(v.duration, target.position + this.catchUpLead * this.snapshot.state.rate);
    this.log({ event: 'catch-up', position: round(goal), leadMs: Math.round(this.catchUpLead * 1000) });
    this.caughtUp = true;
    this.applyingRemote = { ...this.tag(), seeking: true };
    this.error = null; this.correcting = false;
    v.currentTime = goal;
    this.report();
  }
  clearStart() { if (this.startTimer != null) this.cancel(this.startTimer); this.startTimer = null; }
  // The 100 ms tick is only a safety net; the shared start fires on its own timer, early by the
  // measured play() latency, so both screens begin at the room's `at` instant.
  scheduleStart(delay) {
    if (this.startTimer != null) return;
    const generation = this.generation;
    this.startTimer = this.schedule(() => { this.startTimer = null; if (generation === this.generation) this.tick(); }, Math.max(0, delay));
  }
  tick() {
    const v = this.video, s = this.snapshot;
    // Chromium need not emit canplay again after recovery while the room is paused.
    if (!this.recovering && v.readyState >= 3 && !v.error) this.mediaError = false;
    if (!this.connected) { this.report(); return; }
    // While the stream recovers, a seek in the room moves the media element too: the next reload
    // then fetches the room's new position instead of the one it was stuck on.
    if (this.recovering && Number.isFinite(v.duration) && v.duration > 0 && v.readyState >= 1 && s.state &&
      this.followedRecovery !== s.state.revision) {
      const goal = Math.min(v.duration, timeline(s.state, this.serverNow()).position);
      this.followedRecovery = s.state.revision;
      if (Math.abs(v.currentTime - goal) > 1) {
        this.log({ event: 'recover-follow', from: round(v.currentTime), position: round(goal) });
        v.currentTime = goal;
      }
    }
    if (!Number.isFinite(v.duration) || v.duration <= 0 || v.readyState < 1 || this.mediaError || this.recovering) { v.pause(); this.report(); return; }
    const serverNow = this.serverNow();
    const target = timeline(s.state, serverNow);
    target.position = Math.min(v.duration, target.position);
    // Our own pause/seek is in flight: hold still until the room acknowledges it.
    if (this.pending && ['pause', 'seek'].includes(this.pending.action) && this.now() - this.pending.at < PENDING_TIMEOUT) { v.pause(); this.report(); return; }
    const startDue = !s.state.paused && serverNow >= s.state.at - this.playLatency;
    const continuing = this.continuing === s.state.revision && !v.paused;
    if (!startDue && continuing) { this.report(); return; }
    if (!s.state.paused && !startDue) this.scheduleStart(s.state.at - this.playLatency - serverNow);
    if (!startDue) v.pause();
    if (this.applyingRemote?.seeking && !v.seeking) this.applyingRemote.seeking = false;
    if (v.seeking || this.applyingRemote?.seeking || this.inLocalSeek) { this.report(); return; }
    // Catching up to a running room (joined, reconnected, reopened the player): wait just ahead of
    // it and start exactly when it reaches this frame; if it already passed, jump ahead again.
    if (target.shouldPlay && v.paused && !this.applyingRemote?.starting) {
      this.catchUpLead ??= s.media?.kind === 'local' ? 1 : 4;
      const ahead = v.currentTime - target.position, early = this.playLatency / 1000 * s.state.rate;
      if (ahead > .03 + early) {
        if (ahead > this.catchUpLead + 3) { this.catchUp(target); return; }
        if (this.updateReadiness()) this.scheduleStart((ahead - early) / s.state.rate * 1000);
        this.report(); return;
      }
      if (-ahead > .5 && !inBuffer(v, target.position)) {
        // The room overtook an earlier catch-up: aim further ahead this time.
        if (this.caughtUp) this.catchUpLead = Math.min(15, this.catchUpLead * 1.5);
        this.catchUp(target); return;
      }
    }
    // Smooth currentTime jitter; a fresh start/seek restarts the estimate.
    const playing = target.shouldPlay && !v.paused;
    const raw = target.position - v.currentTime;
    this.error = playing && this.error != null && Math.abs(raw - this.error) < .5 ? this.error * .6 + raw * .4 : raw;
    let correction = drift(target.position, target.position - this.error, !target.shouldPlay, s.state.rate, this.correcting);
    // A crossed pause/play or a late start leaves a few hundred ms: jump inside the buffer.
    // One jump at most every 3 s, the rest is rate correction: back-to-back seeks only fall further behind.
    if (playing && correction.action === 'rate' && Math.abs(this.error) > LOCAL_SEEK_THRESHOLD &&
      this.now() - this.lastLocalSeek > 3000 && inBuffer(v, target.position))
      correction = { action: 'seek', position: target.position };
    if (correction.action === 'seek' && (!startDue || target.shouldPlay)) {
      const local = target.shouldPlay && inBuffer(v, correction.position);
      // While playing, aim where the room will be when the seek lands.
      const goal = local ? Math.min(v.duration, correction.position + this.seekLead * s.state.rate) : correction.position;
      this.log({ event: 'correct-seek', errorMs: Math.round(raw * 1000), local, position: round(goal), ...(local ? { leadMs: Math.round(this.seekLead * 1000) } : {}) });
      if (local) { this.localSeek = { until: this.now() + LOCAL_SEEK_TIMEOUT, startedAt: this.now() }; this.lastLocalSeek = this.now(); }
      else this.applyingRemote = { ...this.tag(), seeking: true };
      this.error = null; this.correcting = false;
      v.currentTime = goal;
      v.playbackRate = s.state.rate;
      this.report();
      return;
    }
    const rate = playing && correction.action === 'rate' ? correction.rate : s.state.rate;
    if (playing && (correction.action === 'rate') !== this.correcting) {
      this.correcting = correction.action === 'rate';
      this.log({ event: this.correcting ? 'correct-start' : 'correct-end', errorMs: Math.round(this.error * 1000), rate });
    }
    if (Math.abs(v.playbackRate - rate) > 1e-4) v.playbackRate = rate;
    // Sampled on the room clock's grid, so both devices log the same instants (sync.log).
    const slot = Math.floor(serverNow / SAMPLE_EVERY);
    if (playing && slot !== this.lastSample) {
      this.lastSample = slot;
      this.log({ event: 'sync', roomMs: slot * SAMPLE_EVERY, position: round(v.currentTime), errorMs: Math.round(this.error * 1000), rawMs: Math.round(raw * 1000), rate: Math.round(rate * 1000) / 1000,
        ahead: round(bufferedAhead(v)), latencyMs: Math.round(this.playLatency), offsetMs: Math.round(s.clockOffset ?? 0) });
    }
    const ready = this.updateReadiness();
    if (!ready) v.pause();
    if (startDue && ready && v.paused && !this.applyingRemote?.starting) {
      const tag = this.applyingRemote = { ...this.tag(), starting: true };
      this.playCalledAt = this.now(); this.error = null;
      Promise.resolve(v.play()).then(() => {
        if (tag.generation !== this.generation) {
          if (!this.connected || this.snapshot.state.paused) v.pause();
          this.tick(); return;
        }
        tag.starting = false;
        if (!tag.seeking) this.applyingRemote = null;
      }).catch(error => {
        tag.starting = false; this.playCalledAt = null;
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
    clearInterval(this.timer); this.clearStart();
    for (const [event, fn] of this.listeners) this.video.removeEventListener(event, fn);
    this.listeners = []; this.applyingRemote = null;
  }
}
const round = value => Number.isFinite(value) ? Math.round(value * 1000) / 1000 : null;
function bufferedAhead(video) {
  let end = video.currentTime;
  for (const [start, stop] of bufferedRanges(video).sort((a, b) => a[0] - b[0])) if (start <= end + .05 && stop >= video.currentTime) end = Math.max(end, stop);
  return end - video.currentTime;
}
// A correction target is "in buffer" when it and the next half second are already loaded.
function inBuffer(video, position) {
  return bufferedRanges(video).some(([start, stop]) => start <= position + .05 && stop >= position + .5);
}
