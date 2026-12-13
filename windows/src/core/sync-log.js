import { appendFile, mkdir, rename, stat } from 'node:fs/promises';
import path from 'node:path';

// sync.log: one readable line every 5 s of shared playback. Samples are taken on the room
// clock's 5-second grid, so a Mac line and a Windows line with the same «комната» time describe
// the same moment and their «отставание» values can be subtracted (scripts/watch-sync-compare.mjs).
export class SyncLog {
  constructor(directory, { maxBytes = 5 * 1024 * 1024, now = Date.now } = {}) {
    Object.assign(this, { directory, maxBytes, now, file: path.join(directory, 'sync.log'), queue: Promise.resolve() });
  }
  line(text) {
    const entry = `${stamp(this.now())}  ${text}\n`;
    this.queue = this.queue.then(async () => {
      await mkdir(this.directory, { recursive: true });
      const size = await stat(this.file).then(s => s.size, () => 0);
      if (size + entry.length > this.maxBytes) await rename(this.file, path.join(this.directory, 'sync.1.log')).catch(() => {});
      await appendFile(this.file, entry);
    }).catch(() => {});
    return this.queue;
  }
  /** Turns a player event into a line; returns the queued write or null for other events. */
  event(value, { device = 'Windows', title = '' } = {}) {
    const text = formatSyncEvent(value);
    if (!text) return null;
    // A new film (or a new app run) starts with a header that explains the columns.
    if (value.event === 'sync' && title !== this.title) { this.title = title; this.line(syncHeader(device, title)); }
    return this.line(text);
  }
}

export const syncHeader = (device, title) =>
  `▶ ${device}: совместный просмотр${title ? ` «${String(title).replace(/[\r\n]+/g, ' ').slice(0, 120)}»` : ''}. «отставание» — насколько это устройство позади общей шкалы комнаты (+ отстаёт, − спешит)`;

export function formatSyncEvent(value) {
  switch (value?.event) {
    case 'sync': {
      if (!Number.isFinite(value.roomMs) || !Number.isFinite(value.errorMs)) return null;
      return [`комната ${roomTime(value.roomMs)}`, `фильм ${clock(value.position)}`, `отставание ${signed(value.errorMs)} мс`,
        `скорость ${Number(value.rate ?? 1).toFixed(3)}`,
        Number.isFinite(value.ahead) ? `буфер ${value.ahead.toFixed(1)} с` : null].filter(Boolean).join('  ');
    }
    case 'correct-seek':
      return `↷ коррекция прыжком: было ${signed(value.errorMs)} мс → ${clock(value.position)}${value.local ? ' (внутри буфера)' : ''}`;
    case 'correct-start':
      return `≈ коррекция скоростью ${Number(value.rate).toFixed(3)}: отставание ${signed(value.errorMs)} мс`;
    case 'correct-end':
      return `≈ коррекция закончена: отставание ${signed(value.errorMs)} мс`;
    case 'stall':
      return `⏸ подгрузка видео${Number.isFinite(value.position) ? ` на ${clock(value.position)}` : ''}`;
    case 'recovering':
      return '⚠ поток прервался, восстанавливаем';
    case 'recovered':
      return '✓ поток восстановлен';
    case 'recovery-failed':
      return '✗ поток не восстановился за 60 с';
    case 'recover-follow':
      return `↷ во время восстановления комната перешла на ${clock(value.position)}`;
    case 'seek-stuck':
      return `⚠ перемотка на ${clock(value.position)} не завершилась за 10 с, перезапускаем загрузку`;
    case 'slow-fragment':
      return `🐢 фрагмент ${value.seconds} с видео грузился ${(value.ms / 1000).toFixed(1)} с`;
    case 'hls-error':
      return value.fatal ? `✗ ошибка потока ${value.type}/${value.details}${value.status ? ` (HTTP ${value.status})` : ''}` : null;
    default:
      return null;
  }
}

const pad = (n, w = 2) => String(n).padStart(w, '0');
function stamp(ms) {
  const d = new Date(ms);
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}.${pad(d.getMilliseconds(), 3)}`;
}
/** Room clock in UTC, the same on both devices whatever their time zones. */
export function roomTime(ms) { return new Date(ms).toISOString().slice(11, 19) + 'Z'; }
export function clock(seconds) {
  if (!Number.isFinite(seconds)) return '—';
  const total = Math.max(0, seconds), h = Math.floor(total / 3600), m = Math.floor(total / 60) % 60, s = total % 60;
  return `${pad(h)}:${pad(m)}:${s.toFixed(3).padStart(6, '0')}`;
}
const signed = ms => `${ms >= 0 ? '+' : '−'}${Math.abs(Math.round(ms))}`;
