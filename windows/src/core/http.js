import { open, rm } from "node:fs/promises";
import { CookieJar } from "tough-cookie";
import { CoreError, webURL, checkAbort, delay, Semaphore } from "./util.js";

export class HTTPStatusError extends CoreError {
  /** `body` is the start of the error page, for documents (not segments): it tells
   * a site's "are you a robot?" page from a real error. */
  constructor(status, body = "") {
    super(`Сервер вернул HTTP ${status}. Загрузка не завершена.`, {
      code: status,
    });
    this.status = status;
    this.body = body;
  }
}
/** Text in the charset the server or the page's `<meta charset>` names: some sites
 * still serve windows-1251. UTF-8 otherwise. */
export function decodeText(data, contentType = "") {
  const declared =
    /charset\s*=\s*["']?([\w-]+)/i.exec(contentType)?.[1] ??
    /<meta\b[^>]*charset\s*=\s*["']?([\w-]+)/i.exec(
      data.subarray(0, 4096).toString("latin1"),
    )?.[1];
  if (declared && !/^utf-?8$/i.test(declared)) {
    try {
      return new TextDecoder(declared).decode(data);
    } catch {
      /* An unknown label: read it as UTF-8. */
    }
  }
  return data.toString("utf8");
}
async function errorPage(response, limit = 256 * 1024) {
  const reader = response.body?.getReader();
  if (!reader) return "";
  const chunks = [];
  let bytes = 0;
  try {
    while (bytes < limit) {
      const { done, value } = await reader.read();
      if (done) break;
      chunks.push(Buffer.from(value));
      bytes += value.byteLength;
    }
  } catch {
    /* Whatever arrived is enough. */
  } finally {
    await reader.cancel().catch(() => {});
  }
  return Buffer.concat(chunks).subarray(0, limit).toString("utf8");
}
export class HTTPClient {
  constructor({
    fetch: fetcher = globalThis.fetch,
    cookieJar = new CookieJar(),
    requestLimit = 32,
    documentLimit = 8 * 1024 * 1024,
    segmentLimit = 128 * 1024 * 1024,
    documentTimeout = 45000,
    segmentTimeout = 180000,
    retryDelay = 500,
  } = {}) {
    this.fetch = fetcher;
    this.cookieJar = cookieJar;
    this.slots = new Semaphore(requestLimit);
    this.documentLimit = documentLimit;
    this.segmentLimit = segmentLimit;
    this.documentTimeout = documentTimeout;
    this.segmentTimeout = segmentTimeout;
    this.retryDelay = retryDelay;
  }
  async storeResponseCookies(response, url) {
    // A public HTTP session, not an authentication bypass. Cookies remain only
    // in memory; tough-cookie enforces domain/path/secure/public-suffix rules.
    for (const cookie of (response.headers.getSetCookie?.() ?? []).slice(
      0,
      64,
    )) {
      if (Buffer.byteLength(cookie) <= 4096)
        await this.cookieJar.setCookie(cookie, webURL(url), {
          ignoreError: true,
        });
    }
    // Bound session metadata too. Evict old cookies rather than retaining an
    // unbounded unique Set-Cookie from every segment in a long playlist.
    const cookies = await this.cookieJar.store.getAllCookies();
    if (cookies.length > 1024) {
      cookies.sort((a, b) => Number(a.creation) - Number(b.creation));
      for (const cookie of cookies.slice(0, cookies.length - 1024))
        await this.cookieJar.store.removeCookie(
          cookie.domain,
          cookie.path,
          cookie.key,
        );
    }
  }
  async read(
    url,
    {
      referer,
      body,
      signal,
      timeout = this.documentTimeout,
      limit = this.documentLimit,
      destination,
      durable = true,
    } = {},
  ) {
    url = webURL(url);
    checkAbort(signal);
    const timed = AbortSignal.timeout(timeout);
    const combined = signal ? AbortSignal.any([signal, timed]) : timed;
    const release = await this.slots.acquire(combined);
    let handle, response, reader;
    try {
      const headers = {
        "User-Agent":
          "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_4) AppleWebKit/605.1.15 Safari/605.1.15",
        Accept: "*/*",
      };
      if (referer) headers.Referer = webURL(referer);
      if (body !== undefined) {
        headers["Content-Type"] = "application/json";
        headers.Origin = new URL(url).origin;
      }
      let method = body === undefined ? "GET" : "POST",
        payload = body === undefined ? undefined : JSON.stringify(body);
      for (let hop = 0; ; hop++) {
        const cookies = await this.cookieJar.getCookieString(url);
        if (cookies) headers.Cookie = cookies;
        else delete headers.Cookie;
        response = await this.fetch(url, {
          method,
          headers,
          body: payload,
          signal: combined,
          redirect: "manual",
          credentials: "omit",
        });
        await this.storeResponseCookies(response, url);
        if (![301, 302, 303, 307, 308].includes(response.status)) break;
        const location = response.headers.get("location");
        await response.body?.cancel();
        if (!location || hop >= 8)
          throw new CoreError(
            "Слишком много перенаправлений или отсутствует адрес.",
          );
        url = webURL(location, url);
        if (
          response.status === 303 ||
          ((response.status === 301 || response.status === 302) &&
            method === "POST")
        ) {
          method = "GET";
          payload = undefined;
          delete headers["Content-Type"];
          delete headers.Origin;
        }
      }
      if (
        response.status < 200 ||
        response.status >= 300 ||
        (destination && response.status !== 200)
      )
        throw new HTTPStatusError(
          response.status,
          destination ? "" : await errorPage(response),
        );
      const finalURL = webURL(response.url || url);
      const mime = response.headers.get("content-type") || "";
      if (destination && /text\/html|json/i.test(mime))
        throw new CoreError("Вместо видео сервер вернул страницу ошибки.", {
          recovery: "restartRequired",
        });
      const expected = Number(response.headers.get("content-length"));
      if (Number.isFinite(expected) && expected > limit)
        throw new CoreError("Ответ превышает бюджет размера файла.", {
          recovery: "restartRequired",
        });
      if (!response.body) throw new CoreError("Сервер вернул пустой файл.");
      if (destination) handle = await open(destination, "w", 0o600);
      reader = response.body.getReader();
      const chunks = [];
      let bytes = 0;
      while (true) {
        checkAbort(combined);
        const { done, value } = await reader.read();
        if (done) break;
        bytes += value.byteLength;
        if (bytes > limit)
          throw new CoreError("Ответ превышает бюджет размера файла.", {
            recovery: "restartRequired",
          });
        if (handle) {
          let offset = 0;
          while (offset < value.length)
            offset += (await handle.write(value, offset, value.length - offset))
              .bytesWritten;
        } else chunks.push(Buffer.from(value));
      }
      if (
        !bytes ||
        (!response.headers.get("content-encoding") &&
          response.headers.has("content-length") &&
          expected !== bytes)
      )
        throw new CoreError("Файл получен не полностью.");
      if (handle && durable) await handle.sync();
      checkAbort(combined);
      const data = handle ? undefined : Buffer.concat(chunks, bytes);
      return {
        data,
        text: data && decodeText(data, mime),
        url: finalURL,
        bytes,
      };
    } finally {
      if (reader) await reader.cancel().catch(() => {});
      else await response?.body?.cancel().catch(() => {});
      try {
        await handle?.close();
      } finally {
        release();
      }
    }
  }
  document(url, options) {
    return this.read(url, options);
  }
  async segment(url, destination, { referer, signal } = {}) {
    for (let attempt = 0; attempt < 3; attempt++) {
      checkAbort(signal);
      try {
        return await this.read(url, {
          destination,
          referer,
          signal,
          timeout: this.segmentTimeout,
          limit: this.segmentLimit,
          // Scratch segments are re-downloadable and are read back at once. Flushing each
          // one costs milliseconds on NTFS and used to throttle the whole download.
          durable: false,
        });
      } catch (error) {
        await rm(destination, { force: true });
        checkAbort(signal);
        const temporary =
          error instanceof HTTPStatusError
            ? error.status === 429 || error.status >= 500
            : error.name === "TypeError" ||
              error.name === "TimeoutError" ||
              ["ECONNRESET", "ETIMEDOUT", "EPIPE", "UND_ERR_SOCKET"].includes(
                error.cause?.code,
              );
        if (!temporary || attempt === 2) throw error;
        await delay(
          this.retryDelay * 2 ** attempt * (0.75 + Math.random() * 0.5),
          signal,
        );
      }
    }
  }
}
