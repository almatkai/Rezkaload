import { appendFile, mkdir, rename, stat } from 'node:fs/promises';
import path from 'node:path';

// Append-only JSON-lines diagnostics for watch-together. One line per room-affecting decision,
// so a real-world pause can be explained afterwards. Never logs URLs, tokens or file paths.
export class WatchLog {
  constructor(directory, { maxBytes = 5 * 1024 * 1024, now = Date.now, perSecond = 40 } = {}) {
    Object.assign(this, { directory, maxBytes, now, perSecond, file: path.join(directory, 'watch.log'), queue: Promise.resolve(), window: 0, count: 0 });
  }
  write(source, event) {
    const time = this.now();
    if (Math.floor(time / 1000) !== this.window) { this.window = Math.floor(time / 1000); this.count = 0; }
    if (++this.count > this.perSecond) return this.queue;
    const line = JSON.stringify({ t: new Date(time).toISOString(), src: ['player', 'session'].includes(source) ? source : 'unknown', ...sanitize(event) }) + '\n';
    this.queue = this.queue.then(async () => {
      await mkdir(this.directory, { recursive: true });
      const size = await stat(this.file).then(s => s.size, () => 0);
      if (size + line.length > this.maxBytes) await rename(this.file, path.join(this.directory, 'watch.1.log')).catch(() => {});
      await appendFile(this.file, line);
    }).catch(() => {});
    return this.queue;
  }
}
// Only flat scalars with short keys; anything else is dropped.
export function sanitize(event) {
  const out = {};
  if (!event || typeof event !== 'object') return out;
  for (const [key, value] of Object.entries(event).slice(0, 20)) {
    if (!/^[A-Za-z][A-Za-z0-9]{0,23}$/.test(key) || /url|referer|token|path|code|file|cookie/i.test(key)) continue;
    if (typeof value === 'number' && Number.isFinite(value)) out[key] = value;
    else if (typeof value === 'boolean' || value === null) out[key] = value;
    else if (typeof value === 'string' && value.length <= 64 && !/[/\\:]/.test(value)) out[key] = value;
  }
  return out;
}
