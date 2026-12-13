import { appendFile, mkdir, rename, stat } from 'node:fs/promises';
import path from 'node:path';

// Human-readable error log (errors.log next to watch.log) that a user can send as-is.
// Secrets are masked: room codes, resume tokens and query strings never reach the file.
export class ErrorLog {
  constructor(directory, { maxBytes = 2 * 1024 * 1024, now = Date.now, perSecond = 20 } = {}) {
    Object.assign(this, { directory, maxBytes, now, perSecond, file: path.join(directory, 'errors.log'), queue: Promise.resolve(), window: 0, count: 0 });
  }
  write(scope, message, details) {
    const time = this.now();
    if (Math.floor(time / 1000) !== this.window) { this.window = Math.floor(time / 1000); this.count = 0; }
    if (++this.count > this.perSecond) return this.queue;
    let line = `${new Date(time).toISOString()} [${String(scope).slice(0, 32)}] ${redact(String(message ?? '')).slice(0, 4000)}`;
    if (details !== undefined) {
      let text;
      try { text = typeof details === 'string' ? details : JSON.stringify(details); } catch { text = String(details); }
      line += ` ${redact(text).slice(0, 4000)}`;
    }
    line = line.replace(/\r?\n/g, '\n    ') + '\n';
    this.queue = this.queue.then(async () => {
      await mkdir(this.directory, { recursive: true });
      const size = await stat(this.file).then(s => s.size, () => 0);
      if (size + line.length > this.maxBytes) await rename(this.file, path.join(this.directory, 'errors.1.log')).catch(() => {});
      await appendFile(this.file, line);
    }).catch(() => {});
    return this.queue;
  }
}

/** One line (plus a short stack) describing any thrown value, including Node's nested causes. */
export function describeError(error) {
  if (error == null) return String(error);
  if (typeof error !== 'object') return String(error);
  const parts = [];
  let current = error;
  for (let depth = 0; current && depth < 4; depth++) {
    const code = current.code ?? current.errno;
    parts.push(`${current.name ?? 'Error'}${code ? `(${code})` : ''}: ${current.message ?? ''}`.trim());
    current = current.cause;
  }
  const stack = typeof error.stack === 'string' ? error.stack.split('\n').slice(1, 6).map(s => s.trim()).join('\n') : '';
  return parts.join(' ← ') + (stack ? `\n${stack}` : '');
}

export function redact(text) {
  return text
    .replace(/\b[0-9A-HJKMNP-TV-Z]{4}-?[0-9A-HJKMNP-TV-Z]{4}-?[0-9A-HJKMNP-TV-Z]{4}\b/g, '****-****-****')
    .replace(/("?(?:resumeToken|token|cookie|authorization|password)"?\s*[:=]\s*"?)[^"&\s,}]+/gi, '$1***')
    .replace(/(https?:\/\/[^\s"?#]+)\?[^\s"]*/gi, '$1?…');
}
