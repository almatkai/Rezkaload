// Browser-safe wire validation and shared timeline math. No credentials or sources here.
export const VERSION = 1;
export const TAILSCALE_CONNECTION_ERROR = 'Не удаётся подключиться. Проверьте, что Tailscale включён на обоих компьютерах и вы в одной сети';
const fail = () => { throw Error('Некорректное сообщение комнаты'); };
export function boundedText(v, max = 1000) {
  if (typeof v !== 'string' || !v.trim() || v.length > max || /[\u0000-\u001f\u007f]/.test(v)) fail();
  return v.trim();
}
export function finite(v, min = 0, max = 6048000) {
  if (typeof v !== 'number' || !Number.isFinite(v) || v < min || v > max) fail();
  return v;
}
export function isTailscaleHost(host) {
  const name = host.toLowerCase();
  if (name.endsWith('.ts.net') && /^(?:[a-z0-9-]+\.)+ts\.net$/.test(name)) return true;
  if (name.startsWith('[fd7a:115c:a1e0:')) return true;
  const octets = name.split('.');
  return octets.length === 4 && octets.every(v => /^\d{1,3}$/.test(v) && Number(v) <= 255) &&
    Number(octets[0]) === 100 && Number(octets[1]) >= 64 && Number(octets[1]) <= 127;
}
function loopback(host) { return ['localhost', '127.0.0.1', '[::1]'].includes(host); }
export function endpoint(input) {
  const raw = boundedText(input, 2048);
  if (/[?#\\\s]/.test(raw) || raw.startsWith('//')) fail();
  const explicit = /^[a-z][a-z\d+.-]*:\/\//i.test(raw);
  let u = new URL(explicit ? raw : `wss://${raw}`);
  if (u.username || u.password || u.search || u.hash || !['/', '/ws'].includes(u.pathname)) fail();
  // URL canonicalization must not silently expand legacy IPv4 forms (127.1,
  // octal/hex/integer addresses) into an address granted plaintext access.
  const authority = (explicit ? raw.split('://')[1] : raw).split('/')[0];
  const literal = authority.startsWith('[') ? authority.slice(0, authority.indexOf(']') + 1) : authority.split(':')[0];
  const exactIPv4 = !/^\d+(?:\.\d+){3}$/.test(u.hostname) || literal === u.hostname;
  const privateTransport = exactIPv4 && (loopback(u.hostname) || isTailscaleHost(u.hostname));
  if (!explicit) u = new URL(`${privateTransport ? 'ws' : 'wss'}://${raw}`);
  if (!(u.protocol === 'wss:' || u.protocol === 'ws:' && privateTransport)) fail();
  u.pathname = '/ws';
  return u.href;
}
export function parseInvite(input) {
  if (typeof input !== 'string' || input.length > 2200) fail();
  const parts = input.trim().split(/\s+/);
  if (parts.length < 1 || parts.length > 2) fail();
  const address = endpoint(parts[0]);
  // A bare LAN address is not a direct-room invitation. Explicit WSS still
  // supports independently configured secure hosts; WS never permits the LAN.
  if (!parts[0].includes('://')) {
    const host = new URL(address).hostname.split('.').map(Number);
    if (host.length === 4 && (host[0] === 10 || host[0] === 192 && host[1] === 168 || host[0] === 172 && host[1] >= 16 && host[1] <= 31)) fail();
  }
  return { endpoint: address, code: parts.length === 2 ? roomCode(parts[1]) : null };
}
export function roomCode(value) {
  const code = boundedText(value, 32).replace(/-/g, '').toUpperCase();
  if (!/^[0-9A-HJKMNP-TV-Z]{12}$/.test(code)) fail();
  return code;
}
const exact = (v, keys) => v && typeof v === 'object' && !Array.isArray(v) && Object.keys(v).every(k => keys.includes(k));
export function streamURL(value, max = 4096) {
  if (typeof value !== 'string' || value.length > max || /[\s\\#]/u.test(value)) fail();
  const u = new URL(value);
  if (!['http:', 'https:'].includes(u.protocol) || !u.hostname || u.username || u.password) fail();
  return value; // Preserve signed CDN queries verbatim.
}
export function streamHint(value) {
  if (!exact(value, ['url', 'referer', 'duration', 'subtitles'])) fail();
  const out = { url: streamURL(value.url) };
  if ('referer' in value) out.referer = streamURL(value.referer, 2048);
  if ('duration' in value) { if (!(value.duration > 0)) fail(); out.duration = finite(value.duration, 0, 604800); }
  if ('subtitles' in value) {
    if (!Array.isArray(value.subtitles) || value.subtitles.length > 8) fail();
    out.subtitles = value.subtitles.map(s => {
      if (!exact(s, ['label', 'url'])) fail();
      return { label: boundedText(s.label, 160), url: streamURL(s.url) };
    });
  }
  return out;
}
export const MAX_DESCRIPTOR_BYTES = 14 * 1024;
const descriptorBytes = value => new TextEncoder().encode(JSON.stringify(value)).length;
export function descriptor(value) {
  if (!value || typeof value !== 'object' || Array.isArray(value)) fail();
  // The wire budget is UTF-8 JSON before URL canonicalization can expand Unicode paths.
  if (descriptorBytes(value) > MAX_DESCRIPTOR_BYTES) fail();
  const title = boundedText(value.title, 300);
  if (value.kind === 'local') {
    if ('stream' in value) fail();
    if (typeof value.fingerprint !== 'string' || !/^[a-f0-9]{64}$/.test(value.fingerprint)) fail();
    return {kind:'local', title, duration:finite(value.duration, .001, 604800), fingerprint:value.fingerprint};
  }
  if (value.kind !== 'catalog') fail();
  const u = new URL(boundedText(value.pageURL, 2048));
  const path = decodeURIComponent(u.pathname);
  if (!['https:','http:'].includes(u.protocol) || !u.hostname || u.username || u.password || /\.(m3u8|mp4|ts|webm|mkv|mpd)(?:$|\/)/i.test(path) || /(?:^|\/)embed(?:\/|$)/i.test(path)) fail();
  u.search = ''; u.hash = '';
  if (!Array.isArray(value.folderTitles) || value.folderTitles.length > 16) fail();
  const optional = (v, max) => v === '' || v == null ? '' : boundedText(v, max);
  const out = {kind:'catalog',pageURL:u.href,title,year:optional(value.year,100),folderTitles:value.folderTitles.map(v=>boundedText(v,160)),voiceTitle:optional(value.voiceTitle,160),qualityHeight:finite(integer(value.qualityHeight),0,8640)};
  if ('stream' in value) out.stream = streamHint(value.stream);
  return out;
}
export function timeline(state, now) {
  return {position:state.position + (state.paused ? 0 : Math.max(0,now-state.at)/1000*state.rate), shouldPlay:!state.paused && now >= state.at};
}
// Shared sync controller (identical in WatchTimeline.correction on the Mac). `difference` is in
// seconds, positive = behind the room. Within the dead-band nothing changes (20 ms to start a
// correction, 10 ms to finish one); otherwise the playback rate is proportional to the error
// (1 % per 10 ms, at most ±6 %, pitch-preserving), and only gross errors seek.
export const SYNC = { deadband: .02, settle: .01, gain: 1, maxAdjust: .06, seekPlaying: 1, seekPaused: .12 };
export function drift(target, actual, paused, rate, correcting = false) {
  const difference = target-actual;
  if (Math.abs(difference) > (paused ? SYNC.seekPaused : SYNC.seekPlaying)) return {action:'seek',position:target};
  if (paused || Math.abs(difference) < (correcting ? SYNC.settle : SYNC.deadband)) return {action:'none',rate};
  const adjust = Math.round(Math.max(-SYNC.maxAdjust, Math.min(SYNC.maxAdjust, difference*SYNC.gain))*1000)/1000;
  return {action:'rate',rate:rate*(1+adjust)};
}
export function control(value) {
  if (!value || !['play','pause','seek','rate'].includes(value.action)) fail();
  const out = {action:value.action};
  if (value.action === 'seek') out.position = finite(value.position);
  if (value.action === 'rate') out.rate = finite(value.rate,.5,2);
  return out;
}
export function integer(value) {
  if (!Number.isSafeInteger(value) || value < 0) fail();
  return value;
}
export function localMatches(media, fingerprint, duration) {
  return media?.kind === 'local' && fingerprint === media.fingerprint &&
    Number.isFinite(duration) && Math.abs(media.duration - duration) <= .5;
}
export function ready(value) {
  if (!value || typeof value.ready !== 'boolean' || typeof value.buffering !== 'boolean') fail();
  const out = {epoch:integer(value.epoch),barrier:integer(value.barrier),ready:value.ready,buffering:value.buffering};
  if (value.duration != null) out.duration = finite(value.duration,.001,604800);
  return out;
}
export const MAX_PEERS = 8;
export function snapshot(value) {
  if (!value || value.v !== 1 || !['snapshot','welcome'].includes(value.type)) fail();
  const s = value.state;
  if (!s || typeof s.paused !== 'boolean') fail();
  const state = {revision:integer(s.revision),paused:s.paused,position:finite(s.position),rate:finite(s.rate,.5,2),at:finite(s.at,0,Number.MAX_SAFE_INTEGER),reason:boundedText(s.reason,40)};
  if (!Array.isArray(value.peers) || value.peers.length > MAX_PEERS) fail();
  const peers = value.peers.map(p => {
    for (const key of ['isHost','connected','ready','buffering']) if (typeof p[key] !== 'boolean') fail();
    return {id:boundedText(p.id,128),name:boundedText(p.name,80),isHost:p.isHost,connected:p.connected,ready:p.ready,buffering:p.buffering,catchingUp:p.catchingUp===true,...(typeof p.viewing === 'boolean' ? {viewing:p.viewing} : {}),...(p.duration == null ? {} : {duration:finite(p.duration,.001)})};
  });
  // The last accepted control: its sender skips intermediate states until it sees it (last action wins).
  const c = value.lastControl;
  const lastControl = c == null ? null : {by:boundedText(c.by,128),action:['play','pause','seek','rate'].includes(c.action)?c.action:fail(),revision:integer(c.revision)};
  return {code:roomCode(value.code),serverTime:finite(value.serverTime,0,Number.MAX_SAFE_INTEGER),epoch:integer(value.epoch),barrier:integer(value.barrier),mediaBy:value.mediaBy == null ? null : boundedText(value.mediaBy,128),media:value.media == null?null:descriptor(value.media),state,peers,lastControl};
}
