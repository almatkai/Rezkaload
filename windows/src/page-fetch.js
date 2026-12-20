import { session } from "electron";

// HDrezka mirrors sit behind Cloudflare, which turns Node's fetch away with HTTP 403
// but lets Chromium's network stack through. Card and search pages therefore go
// through an in-memory Chromium session; players, playlists and segments keep
// Node's client. Chromium follows redirects and keeps the cookies itself.
let pages;
export function chromiumFetch(url, init = {}) {
  pages ??= session.fromPartition("rezka-pages");
  const { Cookie, ...headers } = init.headers ?? {};
  return pages
    .fetch(url, { ...init, headers, redirect: "follow", credentials: "include" })
    .catch((error) => {
      if (error?.name === "AbortError" || init.signal?.aborted) throw error;
      // The shape of Node's network failures, so a blocked mirror still falls back.
      throw new TypeError("fetch failed", { cause: error });
    });
}
