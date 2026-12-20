import { CoreError, plainText, webURL } from "./util.js";

const HOSTS = ["datavex.ws"];
const MAX_CONFIG = 8 * 1024 * 1024;

export function isCollapsEmbed(url) {
  const parsed = URL.parse(url);
  if (!parsed) return false;
  const { hostname, pathname } = parsed;
  return pathname.startsWith("/embed/") &&
    HOSTS.some((host) => hostname === host || hostname.endsWith(`.${host}`));
}

// The outer config is a JS literal (it even contains functions). Split only
// top-level fields; decode the known JSON values, and never evaluate anything.
function fields(object) {
  if (!object?.startsWith("{")) return new Map();
  const result = new Map();
  const tokens = /"(?:[^"\\]|\\[\s\S])*"|'(?:[^'\\]|\\[\s\S])*'|`(?:[^`\\]|\\[\s\S])*`|\/\*[\s\S]*?\*\/|\/\/[^\r\n]*|[{}()[\],]/g;
  const stack = [];
  let start = 1;
  for (const { 0: token, index } of object.matchAll(tokens)) {
    const top = stack.length === 1;
    if (top && (token === "," || token === "}")) {
      const property = /^\s*([a-zA-Z][\w]*)\s*:\s*([\s\S]+)$/.exec(object.slice(start, index));
      if (property) result.set(property[1], property[2].trim());
      start = index + 1;
    }
    if (token.length !== 1) continue;
    if ("{[(".includes(token)) {
      if (stack.length >= 64) break;
      stack.push(token);
    } else if ("}])".includes(token)) {
      if (stack.pop() !== "{[("["}])".indexOf(token)]) break;
      if (!stack.length) return result;
    }
  }
  return new Map();
}

function json(value) {
  try { return JSON.parse(value); } catch { return null; }
}

function tracks(raw, base) {
  const result = new Map();
  for (const track of Array.isArray(raw) ? raw.slice(0, 32) : []) {
    if (typeof track?.name !== "string" || typeof track.url !== "string" || !track.url.trim()) continue;
    try {
      const url = webURL(track.url, base);
      const label = plainText(track.name).slice(0, 200);
      if (label && !result.has(url)) result.set(url, { label, url });
    } catch { /* Ignore malformed subtitle tracks. */ }
  }
  return [...result.values()];
}

function voices(source, base, key, id) {
  if (source?.blocked === true || typeof source?.hls !== "string" || !source.hls.trim() ||
      !Array.isArray(source.audio?.names) || !Array.isArray(source.audio?.order)) return [];
  let hls;
  try {
    const url = new URL(webURL(source.hls, base));
    url.hash = "";
    if (key) url.search += `${url.search ? "&" : "?"}${key}`;
    hls = url.href;
  } catch { return []; }
  const cc = tracks(source.cc, base);
  const duration = Number.isFinite(source.duration) && source.duration > 0 ? source.duration : null;
  const entries = source.audio.names.slice(0, 128).flatMap((name, i) => {
    const audio = source.audio.order[i];
    const title = typeof name === "string" ? plainText(name).slice(0, 990) : "";
    return title && Number.isSafeInteger(audio) && audio >= 0 ? [{ title, audio, i }] : [];
  });
  const originals = new Set(entries.map(({ title }) => title));
  const used = new Set();
  return entries.map(({ title: name, audio, i }) => {
    let title = name;
    for (let n = 2; used.has(title) || (title !== name && originals.has(title)); n++)
      title = `${name} (${n})`;
    used.add(title);
    return { id: `${id}v${i}`, title, title2: "", data: JSON.stringify({ hls, audio, cc, duration }) };
  });
}

function numbered(values, key) {
  const result = new Map();
  for (const item of Array.isArray(values) ? values : []) {
    if (!item || item.blocked === true || !/^\d{1,6}$/.test(String(item[key]))) continue;
    const number = Number(item[key]);
    if (!result.has(number)) result.set(number, item);
  }
  return [...result].sort(([a], [b]) => a - b);
}

export function collapsCatalog(html, base) {
  if (html.length > MAX_CONFIG) throw new CoreError("Конфигурация Collaps слишком велика.");
  let call;
  for (const match of html.matchAll(/\bmakePlayer\s*\(\s*(?=\{)/g)) call = match;
  const config = fields(call && html.slice(call.index + call[0].length));
  const title = plainText(json(config.get("title")) ?? /<title\b[^>]*>([^<]*)<\/title\s*>/i.exec(html)?.[1] ?? "")
    .replace(/\s*\(\d+\s*сезон\)\s*-\s*\d+\s*серия\s*$/iu, "").slice(0, 1000);
  if (config.get("blocked") === "true") return { title, blocked: true, nodes: [] };
  const key = /\bvar\s+lok\s*=\s*1\s*,\s*[\w$]{1,80}\s*=\s*"([\da-f]{8})"/i.exec(html)?.[1];
  const source = fields(config.get("source"));
  let nodes;
  if (source.size) {
    const data = Object.fromEntries(["hls", "audio", "cc", "duration"].map((name) => [name, json(source.get(name))]));
    nodes = voices(data, base, key, "");
  } else {
    const seasons = json(fields(config.get("playlist")).get("seasons"));
    nodes = numbered(seasons, "season").flatMap(([season, data]) => {
      const id = `s${season}`;
      const folder = numbered(data.episodes, "episode").flatMap(([episode, entry]) => {
        const episodeID = `${id}e${episode}`;
        const folder = voices(entry, base, key, episodeID);
        return folder.length ? [{ id: episodeID, title: `Серия ${episode}`, title2: "", folder }] : [];
      });
      return folder.length ? [{ id, title: `Сезон ${season}`, title2: "", folder }] : [];
    });
  }
  return { title, blocked: false, nodes };
}

export function collapsVoice(voice) {
  const data = json(voice?.data);
  if (!data || typeof data.hls !== "string" || !Number.isSafeInteger(data.audio))
    throw new CoreError("Озвучка Collaps недоступна.", { recovery: "unavailable" });
  return data;
}
