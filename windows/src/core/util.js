import {
  open,
  mkdir,
  rename,
  rm,
  lstat,
  readdir,
  link,
} from "node:fs/promises";
import path from "node:path";
import { randomUUID } from "node:crypto";

export class CoreError extends Error {
  constructor(message, { recovery = null, code, cause } = {}) {
    super(message, { cause });
    this.name = "CoreError";
    this.recovery = recovery;
    this.code = code;
  }
}
export function abortError() {
  return new DOMException("Операция отменена.", "AbortError");
}
export function checkAbort(signal) {
  if (signal?.aborted) throw signal.reason ?? abortError();
}
export function clamp(value, low, high) {
  return Math.max(low, Math.min(high, Math.round(Number(value) || low)));
}
export function webURL(value, base) {
  let url;
  try {
    url = new URL(value, base);
  } catch {
    throw new CoreError("Нужна корректная HTTP(S)-ссылка.");
  }
  if (
    !["http:", "https:"].includes(url.protocol) ||
    !url.hostname ||
    url.username ||
    url.password
  )
    throw new CoreError("Нужна HTTP(S)-ссылка без имени и пароля.");
  return url.href;
}
export function entities(value = "") {
  return String(value)
    .replace(/&#(x[0-9a-f]+|\d+);/gi, (all, raw) => {
      const n =
        raw[0].toLowerCase() === "x" ? parseInt(raw.slice(1), 16) : Number(raw);
      return n > 0 && n <= 0x10ffff && !(n >= 0xd800 && n <= 0xdfff)
        ? String.fromCodePoint(n)
        : all;
    })
    .replace(
      /&(quot|apos|nbsp|lt|gt|amp);/g,
      (_, key) =>
        ({ quot: '"', apos: "'", nbsp: " ", lt: "<", gt: ">", amp: "&" })[key],
    );
}
export function plainText(value = "") {
  return entities(String(value).replace(/<[^>]*>/g, " "))
    .replace(/\s+/g, " ")
    .trim();
}
export function attribute(name, tag) {
  return new RegExp(
    `\\s${name}\\s*=\\s*(?:"([^"]*)"|'([^']*)'|([^\\s>]+))`,
    "i",
  )
    .exec(tag)
    ?.slice(1)
    .find((v) => v !== undefined);
}
export function safeFilename(value, maxBytes = 180) {
  let result = String(value ?? "")
    .normalize("NFKC")
    .replace(/[<>:"/\\|?*\x00-\x1f\x7f]/g, " ")
    .replace(/\s+/g, " ")
    .trim()
    .replace(/[. ]+$/g, "");
  if (!result || /^\.+$/.test(result)) result = "Видео";
  if (/^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)/i.test(result))
    result = "_" + result;
  // Keep room for collision suffixes, extension and subtitle language on Windows.
  let bounded = "";
  for (const char of result) {
    if (Buffer.byteLength(bounded + char) > maxBytes) break;
    bounded += char;
  }
  return bounded.replace(/[. ]+$/g, "") || "Видео";
}
export async function atomicJSON(file, value, maxBytes = 16 * 1024 * 1024) {
  const serialized = JSON.stringify(value);
  if (Buffer.byteLength(serialized) > maxBytes)
    throw new CoreError(
      "Очередь превышает бюджет сохранения 16 MiB. Очистите старую историю.",
    );
  await mkdir(path.dirname(file), { recursive: true });
  const temporary = `${file}.${randomUUID()}.tmp`;
  try {
    const handle = await open(temporary, "wx", 0o600);
    try {
      await handle.writeFile(serialized);
      await handle.sync();
    } finally {
      await handle.close();
    }
    await rename(temporary, file);
  } finally {
    await rm(temporary, { force: true });
  }
}
export async function sizeOf(file) {
  try {
    return (await lstat(file)).size;
  } catch (error) {
    if (error.code === "ENOENT") return null;
    throw error;
  }
}
export async function directoryUsage(directory) {
  let total = 0;
  const entries = await readdir(directory, { withFileTypes: true });
  for (const entry of entries) {
    const file = path.join(directory, entry.name);
    if (entry.isDirectory()) total += await directoryUsage(file);
    else if (entry.isFile()) total += (await lstat(file)).size;
  }
  return total;
}
// NTFS hard-link publication is atomic and no-replace. exFAT lacks links: use
// an exclusively created file, preserve the checkpoint until copy+fsync succeeds,
// and explicitly tell callers that this compatibility fallback is not atomic.
export async function publish(
  partial,
  directory,
  name,
  extension,
  onNonAtomic = () => {},
  signal,
) {
  for (let index = 0; index < 10000; index++) {
    checkAbort(signal);
    const destination = path.join(
      directory,
      `${safeFilename(name, 220)}${index ? ` (${index + 1})` : ""}.${extension}`,
    );
    try {
      await link(partial, destination);
    } catch (error) {
      if (error.code === "EEXIST") continue;
      if (
        !["EPERM", "ENOTSUP", "EOPNOTSUPP", "EXDEV", "ENOSYS"].includes(
          error.code,
        )
      )
        throw error;
      let target;
      try {
        target = await open(destination, "wx", 0o600);
      } catch (failure) {
        if (failure.code === "EEXIST") continue;
        throw failure;
      }
      let successful = false;
      try {
        const source = await open(partial, "r");
        try {
          const buffer = Buffer.alloc(1024 * 1024);
          while (true) {
            checkAbort(signal);
            const { bytesRead } = await source.read(buffer);
            if (!bytesRead) break;
            let offset = 0;
            while (offset < bytesRead)
              offset += (await target.write(buffer, offset, bytesRead - offset))
                .bytesWritten;
          }
          await target.sync();
          successful = true;
        } finally {
          await source.close();
        }
      } finally {
        await target.close();
        if (!successful) await rm(destination, { force: true });
      }
      onNonAtomic(
        "Файловая система не поддерживает атомарную публикацию: файл скопирован без перезаписи существующих файлов.",
      );
    }
    await rm(partial, { force: true }).catch(() => {});
    return destination;
  }
  throw new CoreError("Не удалось выбрать свободное имя файла.");
}
export function delay(ms, signal) {
  checkAbort(signal);
  return new Promise((resolve, reject) => {
    const aborted = () => {
      clearTimeout(timer);
      reject(signal.reason ?? abortError());
    };
    const timer = setTimeout(() => {
      signal?.removeEventListener("abort", aborted);
      resolve();
    }, ms);
    signal?.addEventListener("abort", aborted, { once: true });
  });
}
export class Semaphore {
  constructor(limit = 32) {
    this.limit = limit;
    this.active = 0;
    this.waiters = [];
  }
  async acquire(signal) {
    checkAbort(signal);
    if (this.active >= this.limit)
      await new Promise((resolve, reject) => {
        const waiter = { resolve, reject, signal, abort: null };
        waiter.abort = () => {
          this.waiters = this.waiters.filter((v) => v !== waiter);
          reject(signal.reason ?? abortError());
        };
        signal?.addEventListener("abort", waiter.abort, { once: true });
        this.waiters.push(waiter);
      });
    else this.active++;
    let released = false;
    return () => {
      if (released) return;
      released = true;
      const waiter = this.waiters.shift();
      if (waiter) {
        waiter.signal?.removeEventListener("abort", waiter.abort);
        waiter.resolve();
      } else this.active--;
    };
  }
}
