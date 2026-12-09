import { EventEmitter } from 'node:events';

const ACTIVE = ['connecting', 'connected', 'reconnecting'];

/**
 * Keeps the single remembered partner room connected in the background.
 * Unreachable host → quiet join retries with exponential backoff (5 s → 5 min);
 * never surfaces popups. The room code stays in memory here; persistence
 * (encrypted) is the caller's job.
 */
export class PartnerLink extends EventEmitter {
  constructor({ session, setTimer = setTimeout, clearTimer = clearTimeout, now = Date.now, min = 5000, max = 300000 }) {
    super();
    Object.assign(this, { session, setTimer, clearTimer, now, min, max });
    this.partner = null; this.active = false; this.online = false; this.timer = null;
    this.delay = min; this.failures = 0; this.nextAttemptAt = 0;
    this.listener = s => this.onSession(s);
    session.on('change', this.listener);
  }
  /** Starts (or restarts) the link and connects immediately. */
  start(partner) {
    this.partner = { ...partner };
    this.active = true; this.online = false; this.delay = this.min; this.failures = 0;
    this.attempt();
  }
  /** Adopts a link whose session is already connected (first successful join). */
  adopt(partner) {
    this.partner = { ...partner };
    this.active = true; this.delay = this.min; this.failures = 0; this.clear();
    this.onSession(this.session.snapshot());
  }
  stop() {
    this.active = false; this.online = false; this.clear(); this.failures = 0; this.nextAttemptAt = 0;
    this.emit('change', this.view());
  }
  forget() { this.stop(); this.partner = null; this.emit('change', this.view()); }
  retryNow() {
    if (!this.partner) return;
    if (!this.active) { this.start(this.partner); return; }
    this.clear(); this.attempt();
  }
  clear() { if (this.timer) this.clearTimer(this.timer); this.timer = null; }
  attempt() {
    this.clear();
    if (!this.active || !this.partner) return;
    if (ACTIVE.includes(this.session.snapshot().status)) return;
    const { endpoint, name, code } = this.partner;
    try { this.session.connect({ endpoint, name, code }); }
    catch { this.schedule(); }
    this.emit('change', this.view());
  }
  schedule() {
    if (!this.active || this.timer) return;
    this.failures++;
    const delay = this.delay;
    this.delay = Math.min(this.max, this.delay * 2);
    this.nextAttemptAt = this.now() + delay;
    this.timer = this.setTimer(() => { this.timer = null; this.attempt(); }, delay);
    this.timer?.unref?.();
  }
  onSession(s) {
    if (!this.active) return;
    const wasOnline = this.online;
    if (s.status === 'connected') {
      this.online = true; this.failures = 0; this.delay = this.min; this.nextAttemptAt = 0; this.clear();
      const host = s.peers?.find(peer => peer.isHost && peer.id !== s.participantId);
      if (host && host.name !== this.partner.hostName) {
        this.partner.hostName = host.name;
        this.emit('partner', { ...this.partner });
      }
    } else if (['error', 'closed', 'idle'].includes(s.status)) {
      this.online = false;
      this.schedule();
    } else this.online = false;
    if (wasOnline !== this.online || s.status !== 'connected') this.emit('change', this.view());
  }
  /** Renderer-safe view: no code, no endpoint credentials. */
  view() {
    const s = this.session.snapshot();
    const host = s.peers?.find(peer => peer.isHost && peer.id !== s.participantId);
    return {
      saved: Boolean(this.partner), active: this.active, hostName: this.partner?.hostName ?? '',
      online: this.active && this.online, hostConnected: Boolean(this.online && host?.connected),
      connecting: this.active && ['connecting', 'reconnecting'].includes(s.status),
      failures: this.failures, nextAttemptAt: this.nextAttemptAt, errorCode: s.errorCode ?? '',
    };
  }
  dispose() { this.stop(); this.session.off('change', this.listener); }
}
