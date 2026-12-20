import { descriptor, streamHint, MAX_DESCRIPTOR_BYTES } from './watch-protocol.js';
import { webURL } from './util.js';
import { isCollapsEmbed } from './collaps.js';

// Only serializable, validated metadata crosses the room. Never log these values.
export function shareDescriptor(player) {
  const spec = player.spec;
  if (spec?.pageURL && isCollapsEmbed(spec.pageURL))
    throw Error('Для совместного просмотра Collaps откройте карточку фильма или сериала вместо прямой ссылки на плеер.');
  const media = descriptor({ ...spec, kind: 'catalog' });
  // The room wire format carries only one URL. Share the durable selection so
  // the guest resolves both tracks, rather than sending a video-only hint.
  if (player.manifest || !/^https?:/i.test(player.url ?? '')) return media;
  try {
    media.stream = streamHint({ url: player.url,
      ...(player.referer ? { referer: player.referer } : {}),
      ...(player.duration > 0 && player.duration <= 604800 ? { duration: player.duration } : {}),
      ...(player.subtitles?.length ? { subtitles: player.subtitles.slice(0, 8).map(s => ({ label: s.label, url: s.url })) } : {}) });
  } catch { return media; }
  const size = () => Buffer.byteLength(JSON.stringify(media));
  if (size() > MAX_DESCRIPTOR_BYTES) delete media.stream.subtitles;
  if (size() > MAX_DESCRIPTOR_BYTES) delete media.stream;
  return descriptor(media);
}
export function playlistPath(url) { return /\.(?:m3u8?|mpd)$/i.test(new URL(url).pathname); }

// Same cookie jar, URL policy and Referer handling as the normal provider/player fetch path.
// Read only the signature, never download a movie to test it. One total deadline, no retries.
export async function probeStream(http, hint, { signal, timeout = 5000, validateURL = webURL } = {}) {
  let response, reader;
  const timed = AbortSignal.timeout(timeout);
  signal = signal ? AbortSignal.any([signal, timed]) : timed;
  try {
    let url = validateURL(hint.url);
    const playlist = playlistPath(url);
    for (let hop = 0; ; hop++) {
      const cookies = await http.cookieJar?.getCookieString(url);
      response = await http.fetch(url, { signal, redirect: 'manual', credentials: 'omit', headers: {
        'User-Agent': 'Mozilla/5.0', ...(cookies ? { Cookie: cookies } : {}),
        ...(hint.referer ? { Referer: validateURL(hint.referer) } : {}),
        ...(!playlist ? { Range: 'bytes=0-0' } : {}),
      } });
      await http.storeResponseCookies(response, url);
      if (![301, 302, 303, 307, 308].includes(response.status)) break;
      const location = response.headers.get('location');
      await response.body?.cancel();
      if (!location || hop >= 5) return false;
      url = validateURL(new URL(location, url).href);
    }
    if (!playlist) return response.status === 200 || response.status === 206;
    if (response.status !== 200 || !response.body) return false;
    reader = response.body.getReader();
    let prefix = Buffer.alloc(0);
    while (prefix.length < 65536) {
      const { value, done } = await reader.read();
      if (done) break;
      prefix = Buffer.concat([prefix, Buffer.from(value).subarray(0, 65536 - prefix.length)]);
      const text = prefix.toString('utf8').replace(/^\uFEFF/, '').trimStart();
      if (text.length >= 7) return text.startsWith('#EXTM3U');
    }
    return prefix.toString('utf8').replace(/^\uFEFF/, '').trimStart().startsWith('#EXTM3U');
  } catch { return false; }
  finally { if (reader) await reader.cancel().catch(() => {}); else await response?.body?.cancel().catch(() => {}); }
}

export async function resolveOfferedSource(http, media, resolve, { signal, skipHint = false, log = () => {}, now = Date.now, validateURL = webURL } = {}) {
  if (media.stream && !skipHint) {
    const started = now();
    const ok = await probeStream(http, media.stream, { signal, validateURL });
    log({ event: 'hint-probe', ok, ms: now() - started });
    signal?.throwIfAborted();
    if (ok) return { source: media.stream, quality: { url: media.stream.url }, hint: true };
  }
  return { ...await resolve(), hint: false };
}

export function claimHintFallback(player, key, attempted) {
  if (!player.hintKey || player.hintKey !== key || player.firstReady || attempted.has(key)) return false;
  attempted.add(key);
  return true;
}

export function sameCatalog(a, b) {
  return a && b && JSON.stringify([a.pageURL, a.folderTitles, a.voiceTitle]) === JSON.stringify([b.pageURL, b.folderTitles, b.voiceTitle]);
}

export function waitForConnection(session, retryNow, { timeout = 10000 } = {}) {
  if (session.snapshot().status === 'connected') { retryNow(); return Promise.resolve(); }
  return new Promise((resolve, reject) => {
    const finish = error => { clearTimeout(timer); session.off('change', changed); error ? reject(error) : resolve(); };
    const changed = s => { if (s.status === 'connected') finish(); };
    const timer = setTimeout(() => finish(Error('Не удалось связаться с собеседником за 10 секунд. Видео можно смотреть одному; попробуйте ещё раз.')), timeout);
    session.on('change', changed);
    try { retryNow(); } catch (error) { finish(error); }
  });
}
