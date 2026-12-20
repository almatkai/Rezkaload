import { HTTPClient, HTTPStatusError } from "./http.js";
import {
  CoreError,
  webURL,
  plainText,
  attribute,
  entities,
  checkAbort,
} from "./util.js";
import { parseQualities } from "./hls.js";
import { subtitleTracks } from "./subtitles.js";
import { collapsCatalog, collapsVoice, isCollapsEmbed } from "./collaps.js";

function first(pattern, text) {
  return pattern.exec(text)?.[1];
}
function isCinemar(value) {
  const host = new URL(value).hostname.toLowerCase();
  return host === "cinemar.cc" || host.endsWith(".cinemar.cc");
}
function schemaIn(value) {
  if (Array.isArray(value)) return value.map(schemaIn).find(Boolean);
  if (!value || typeof value !== "object") return null;
  if (value.video || value["@type"] === "Movie") return value;
  return schemaIn(value["@graph"]);
}
function optionalURL(value, base) {
  try {
    return value ? webURL(entities(value), base) : null;
  } catch {
    return null;
  }
}
/** A card page with no supported player: what the page calls the film, so it can be
 * looked up on a site that has the player. `elsewhere` is what that lookup found. */
export class PlayerlessPageError extends CoreError {
  /** `otherNames`: other names the card gives the film (og:title, schema name);
   * `originalTitle`: its foreign name, such as "Spider-Man: Brand New Day". */
  constructor({ title, year, removed, elsewhere = null, otherNames = [], originalTitle = "" }) {
    const film = `«${title}»` + (year ? ` (${year})` : "");
    const reason = removed
      ? "Сайт убрал это видео по просьбе правообладателя."
      : "На странице не найден поддерживаемый плеер.";
    const tail = !elsewhere
      ? " Вставьте карточку фильма/сериала с HDrezka или прямую ссылку .m3u8."
      : elsewhere.found
        ? ` На ${elsewhere.host} ${film} есть, но тоже без видео: смотреть его сейчас негде.`
        : ` На ${elsewhere.host} ${film} тоже не нашёлся. Попробуйте найти его по названию.`;
    super(reason + tail);
    this.name = "PlayerlessPageError";
    Object.assign(this, { title, year, removed, elsewhere, otherNames, originalTitle });
  }
  /** Each name of "Name / Other name", then the card's other names: at most four. */
  get titles() {
    const names = [];
    for (const name of [...this.title.split(" / "), ...this.otherNames].map((n) => n.trim()))
      if (name && !names.includes(name)) names.push(name);
    return names.slice(0, 4);
  }
  lookedUp(host, found) {
    const { title, year, removed, otherNames, originalTitle } = this;
    return new PlayerlessPageError({
      title,
      year,
      removed,
      otherNames,
      originalTitle,
      elsewhere: { host, found },
    });
  }
}
/** A site's "are you a robot?" page instead of the one asked for: a Cloudflare
 * challenge, or AntiBot (kinogo mirrors), which answers 404 with a fake browser
 * error page to clients that do not run JavaScript. */
export function isBotCheck(html, status) {
  html = String(html || "");
  if (html.includes("window._cf_chl_opt")) return true;
  if (![403, 404, 429, 503].includes(status)) return false;
  return (
    html.includes("/antibot/static/") ||
    (html.includes("jstcache") && html.includes("ERR_NAME_NOT_RESOLVED"))
  );
}
/** A card's film name without what sites add to it: "(2026)", "38 сезон 11 серия",
 * "смотреть онлайн бесплатно…". */
export function cardName(value) {
  return String(value)
    .replace(/\s*смотреть\s+онлайн.*$/isu, "")
    .replace(/\s*\d+\s*сезон(?![\p{L}\p{N}]).*$/isu, "")
    .replace(/\s*\(\d{4}(?:\s*[-–]\s*(?:\d{4}|\.{3}|…))?\)\s*$/u, "")
    .replace(/\s+(?:19|20)\d{2}\s*$/u, "")
    .replace(/^[\s\-–—:|,]+|[\s\-–—:|,]+$/gu, "");
}
/** The release year, wherever the card puts it. */
function cardYear(html, heading, schema) {
  const candidates = [
    typeof schema.dateCreated === "string" ? schema.dateCreated : "",
    first(/itemprop=["']dateCreated["'][^>]*>([^<]*)/i, html),
    plainText(first(/Год(?:\s+(?:выпуска|выхода))?\s*:(.{0,240})/is, html) ?? ""),
    plainText(
      first(/<[^>]*class=["'][^"']*__year\b[^"']*["'][^>]*>(.{0,400}?)<\/div/is, html) ?? "",
    ),
    first(/\((\d{4})\)\s*$/, heading),
    first(/<title[^>]*>[^<]*\(((?:19|20)\d{2})\)/i, html),
  ];
  for (const value of candidates) {
    const year = /\b((?:19|20)\d{2})\b/.exec(value ?? "")?.[1];
    if (year) return year;
  }
  return "";
}
/** The card's original (foreign) name, when it shows one. */
function originalName(html, schema) {
  const candidates = [
    typeof schema.alternateName === "string" ? schema.alternateName : null,
    first(/<[^>]*itemprop=["']alternateName["'][^>]*>(.*?)<\//is, html),
    first(
      /<[^>]*class=["'][^"']*\b(?:altName|[a-z_-]*original-title)\b[^"']*["'][^>]*>(.*?)<\//is,
      html,
    ),
    first(/(?:Зарубежное|Оригинальное)\s+название\s*:((?:\s*<[^>]+>)*[^<]*)/i, html),
    first(/>\s*Название\s*:\s*<[^>]+>(?:\s*<[^>]+>)*([^<]*)/i, html),
  ];
  for (const value of candidates) {
    if (value == null) continue;
    const name = plainText(value);
    if (!name || name.length > 200) continue;
    if (["отсутствует", "нет", "-", "—", "null"].includes(name.toLowerCase())) continue;
    return name;
  }
  return "";
}
/** Letters and digits only, lowercased, with ё read as е. */
export function comparableTitle(title) {
  return String(title)
    .toLowerCase()
    .replaceAll("ё", "е")
    .replace(/[^\p{L}\p{N}]/gu, "");
}
function resultYear(result) {
  const year = /\b(\d{4})\b/.exec(result.info || "")?.[1];
  return year ? Number(year) : null;
}
/** The words of a name, lowercased, with ё read as е and numbers left out. */
function words(title) {
  return new Set(
    String(title)
      .toLowerCase()
      .replaceAll("ё", "е")
      .split(/[^\p{L}\p{N}]+/u)
      .filter((word) => word && !/^\d+$/.test(word)),
  );
}
/** A close name with the same year, when only one result is that close: the words
 * match once numbers are left out ("Человек Паук 4: Новый день" and "Человек-паук:
 * Новый день"), or all words of a name of two or more words are in the other. */
export function similarMedia(title, year, results) {
  const target = Number.parseInt(year, 10);
  if (!Number.isFinite(target)) return null;
  const wanted = words(title);
  if (!wanted.size) return null;
  const close = results.filter((result) => {
    if (resultYear(result) !== target) return false;
    const other = words(result.title);
    const [small, large] = other.size < wanted.size ? [other, wanted] : [wanted, other];
    if (small.size === large.size && [...small].every((w) => large.has(w))) return true;
    return small.size >= 2 && [...small].every((w) => large.has(w));
  });
  return close.length === 1 ? close[0] : null;
}
/** The search result for the same film: the same title, and the same year when the
 * card names one. Sites disagree by a year now and then, so a lone title one year
 * off still counts. */
export function sameMedia(title, year, results) {
  const wanted = comparableTitle(title);
  if (!wanted) return null;
  const named = results.filter((r) => comparableTitle(r.title) === wanted);
  const target = Number.parseInt(year, 10);
  if (!Number.isFinite(target)) return named.length === 1 ? named[0] : null;
  const exact = named.find((r) => resultYear(r) === target);
  if (exact) return exact;
  const near = named.filter((r) => Math.abs(resultYear(r) - target) <= 1);
  return near.length === 1 ? near[0] : null;
}
export function metadata(html, url, { allowCollaps = true, blocked = false } = {}) {
  let schema = {};
  for (const match of html.matchAll(/(<script\b[^>]*>)(.*?)<\/script\s*>/gis)) {
    if (attribute("type", match[1])?.toLowerCase() !== "application/ld+json")
      continue;
    try {
      const found = schemaIn(JSON.parse(match[2]));
      if (found) {
        schema = found;
        break;
      }
    } catch {
      /* Ignore unrelated/malformed schema. */
    }
  }
  let embedURL = null, collapsURL = null;
  for (const match of html.matchAll(/<iframe\b[^>]*>/gi)) {
    for (const key of ["data-src", "src"]) {
      const candidate = optionalURL(attribute(key, match[0]), url);
      if (!candidate) continue;
      if (isCinemar(candidate)) {
        embedURL = candidate;
        break;
      }
      if (allowCollaps && !collapsURL && isCollapsEmbed(candidate)) collapsURL = candidate;
    }
    if (embedURL) break;
  }
  if (!embedURL) {
    const candidate = optionalURL(schema.video?.embedUrl, url);
    if (candidate && isCinemar(candidate)) embedURL = candidate;
  }
  const collaps = !embedURL && Boolean(collapsURL);
  embedURL ??= collapsURL;
  const heading = plainText(
    first(/<h1\b[^>]*>(.*?)<\/h1\s*>/is, html) ?? schema.name ?? (collaps ? "" : "Видео"),
  );
  // Kinogo-style cards name the film "Title (2026)"; the year is shown on its own.
  const title = cardName(heading) || heading;
  const year = cardYear(html, heading, schema);
  if (!embedURL) {
    // Look-alike sites and other players: what the card calls the film, so the
    // same film can be found on the search site.
    const names = [];
    for (const raw of [
      heading,
      first(/<meta\b[^>]*property=["']og:title["'][^>]*content=["']([^"']*)/i, html) ?? "",
      typeof schema.name === "string" ? schema.name : "",
    ]) {
      const name = cardName(plainText(raw));
      if (name && !names.some((n) => comparableTitle(n) === comparableTitle(name)))
        names.push(name);
    }
    let originalTitle = originalName(html, schema);
    if (names.some((n) => comparableTitle(n) === comparableTitle(originalTitle)))
      originalTitle = "";
    throw new PlayerlessPageError({
      title: names[0] ?? title,
      year,
      removed: blocked || (/правообладател/i.test(html) && html.includes("block.png")),
      otherNames: names.slice(1),
      originalTitle,
    });
  }
  const originalTitle = plainText(
    schema.alternateName ??
      first(
        /<[^>]*class=["'][^"']*\baltName\b[^"']*["'][^>]*>(.*?)<\//is,
        html,
      ) ??
      "",
  );
  const image =
    typeof schema.image === "string" ? schema.image : schema.image?.url;
  const posterURL =
    optionalURL(image, url) ??
    optionalURL(
      first(
        /<div[^>]*class=["'][^"']*\bpostImg\b[^"']*["'][^>]*>\s*<img[^>]*src=["']([^"']+)/is,
        html,
      ),
      url,
    );
  return {
    pageURL: url,
    embedURL,
    title,
    originalTitle,
    year,
    posterURL,
    description: plainText(schema.description || ""),
    ...(collaps ? { collaps: true } : {}),
    nodes: [],
    directURL: null,
  };
}
export function jsonArgument(text, marker = "Cinemar(") {
  const position = text.indexOf(marker);
  if (position < 0) throw new CoreError("Конфигурация Cinemar не найдена.");
  const tail = text.slice(position + marker.length).trimStart();
  if (tail[0] !== "{") throw new CoreError("Некорректная конфигурация плеера.");
  let depth = 0,
    quoted = false,
    escaped = false;
  for (let i = 0; i < tail.length; i++) {
    const char = tail[i];
    if (quoted) {
      if (escaped) escaped = false;
      else if (char === "\\") escaped = true;
      else if (char === '"') quoted = false;
    } else if (char === '"') quoted = true;
    else if (char === "{") depth++;
    else if (char === "}" && --depth === 0)
      return JSON.parse(tail.slice(0, i + 1));
  }
  throw new CoreError("Конфигурация плеера получена не полностью.");
}
export function decodeCatalog(encoded) {
  if (!/^#2\d{2}/.test(encoded))
    throw new CoreError("Некорректный каталог плеера.");
  const delimiter = String.fromCharCode(Number(encoded.slice(2, 4)));
  let base64 = "";
  for (const chunk of encoded.slice(4).split(delimiter)) {
    if (chunk.length > 32) {
      if (!/\d$/.test(chunk))
        throw new CoreError("Не удалось декодировать каталог плеера.");
      const rotation = Number(chunk.at(-1)),
        start = rotation * 2,
        end = chunk.length - rotation - 1;
      if (start > end) throw new CoreError("Некорректная длина каталога.");
      base64 += chunk.slice(start, end) + chunk.slice(0, rotation);
    } else base64 += chunk;
  }
  if (
    !/^[A-Za-z0-9+/]+={0,2}$/.test(base64) ||
    base64.replace(/=+$/, "").length % 4 === 1
  )
    throw new CoreError("Не удалось прочитать каталог плеера.");
  const data = Buffer.from(base64, "base64");
  if (!data.length) throw new CoreError("Пустой каталог плеера.");
  return new TextDecoder("utf-8", { fatal: true }).decode(data);
}
export function catalogNodes(html) {
  const config = jsonArgument(html);
  let raw = config.file;
  if (typeof raw === "string") {
    if (raw.startsWith("#2")) raw = JSON.parse(decodeCatalog(raw));
    else if (raw.trimStart().startsWith("[")) raw = JSON.parse(raw);
    else
      throw new CoreError("Плеер использует неподдерживаемый формат каталога.");
  }
  let count = 0;
  function normalize(nodes, depth = 0) {
    if (!Array.isArray(nodes) || depth > 32)
      throw new CoreError("Некорректная структура каталога.");
    return nodes.map((node) => {
      if (
        !node ||
        typeof node !== "object" ||
        typeof node.id !== "string" ||
        typeof node.title !== "string" ||
        ++count > 100000
      )
        throw new CoreError("Некорректная запись каталога.");
      const normalized = {
        id: node.id,
        title: plainText(node.title),
        title2: plainText(node.title2 ?? ""),
      };
      if (node.folder !== undefined && node.folder !== null) {
        normalized.folder = normalize(node.folder, depth + 1);
        if (!normalized.folder.length)
          throw new CoreError("Плеер содержит пустую группу серий.");
      } else {
        if (node.data === undefined || node.data === null)
          throw new CoreError("Для озвучки отсутствуют данные видео.");
        normalized.data = node.data; // opaque, pass it back unchanged
      }
      return normalized;
    });
  }
  return normalize(raw);
}
export function searchResults(html, base) {
  const starts = [
    ...html.matchAll(
      /<div\b[^>]*class=["'][^"']*\b(?:postItem|b-content__inline_item)(?=[\s"'])[^>]*>/gi,
    ),
  ];
  const results = [],
    seen = new Set();
  for (let i = 0; i < starts.length; i++) {
    const chunk = html.slice(
      starts[i].index,
      starts[i + 1]?.index ?? html.length,
    );
    const titleLink =
      first(
        /(<(?:h2|div)\b[^>]*class=["'][^"']*\b(?:postTitle|b-content__inline_item-link)\b[^"']*["'][^>]*>\s*<a\b[^>]*>.*?<\/a>)/is,
        chunk,
      ) || "";
    const tag = first(/(<a\b[^>]*>)/i, titleLink) || "";
    const url = optionalURL(
      attribute("href", tag) ??
        attribute("data-link", chunk) ??
        attribute("data-url", chunk),
      base,
    );
    const title = plainText(first(/<a\b[^>]*>(.*?)<\/a>/is, titleLink) || "");
    if (!url || !title || seen.has(url)) continue;
    seen.add(url);
    const image = first(/(<img\b[^>]*>)/i, chunk) || "";
    const posterURL =
      [attribute("data-src", image), attribute("src", image)]
        .map((value) => optionalURL(value, base))
        .find(Boolean) || null;
    const info = plainText(
      first(/<span\b[^>]*class=["']misc["'][^>]*>(.*?)<\/span>/is, chunk) ??
        first(
          /b-content__inline_item-link\b.*?<\/a>\s*<div>(.*?)<\/div>/is,
          chunk,
        ) ??
        "",
    );
    results.push({
      url,
      title,
      posterURL,
      info,
      year: /\b(?:19|20)\d{2}\b/.exec(info)?.[0] || "",
      kind: plainText(
        first(/<i\b[^>]*class=["']entity["'][^>]*>(.*?)<\/i>/is, chunk) || "",
      ),
      episodes: plainText(
        first(
          /<span\b[^>]*class=["'](?:serialInfo|info)["'][^>]*>(.*?)<\/span>/is,
          chunk,
        ) || "",
      ),
    });
  }
  return results;
}
function mirrorNetworkError(error) {
  if (error instanceof HTTPStatusError || error.name === "AbortError")
    return false;
  return (
    error.name === "TimeoutError" ||
    (error.name === "TypeError" && !!error.cause) ||
    /^(?:ECONN|ENOTFOUND|EAI_|CERT_|DEPTH_|UNABLE_|ERR_TLS|ETIMEDOUT)/.test(
      error.cause?.code || error.code || "",
    )
  );
}
export class Provider {
  /** `pages` loads card and search pages, which may need another network stack
   * than the player and its playlists (see page-fetch.js). */
  /** `browser(url, { signal })` opens a page in a real browser engine and returns
   * `{ url, text }` once the site's "are you a robot?" check has passed. */
  constructor({ http, fetch, pages, mirrors = new Map(), browser = null } = {}) {
    this.http = http ?? new HTTPClient({ fetch });
    this.pages = pages ?? this.http;
    this.mirrors = mirrors;
    this.browser = browser;
  }
  /** A page, through the browser when the site answers with a robot check. */
  async page(url, options) {
    let document;
    try {
      document = await this.pages.document(url, options);
    } catch (error) {
      if (!(error instanceof HTTPStatusError) || !isBotCheck(error.body, error.status))
        throw error;
      return this.passCheck(url, options);
    }
    if (isBotCheck(document.text, 200)) return this.passCheck(url, options);
    return document;
  }
  async passCheck(url, { signal } = {}) {
    if (!this.browser)
      throw new CoreError(
        `Сайт ${new URL(url).hostname} проверяет, что вы не робот, и не пускает приложение.`,
      );
    return this.browser(url, { signal });
  }
  async pageDocument(value, { signal } = {}) {
    const url = new URL(webURL(value)),
      host = url.hostname;
    const replaceHost = (hostname) => {
      const next = new URL(url);
      next.hostname = hostname;
      return next.href;
    };
    const remembered = this.mirrors.get(host);
    if (remembered) {
      try {
        return await this.page(replaceHost(remembered), {
          signal,
          timeout: 15000,
        });
      } catch (error) {
        checkAbort(signal);
        if (!mirrorNetworkError(error)) throw error;
        this.mirrors.delete(host);
      }
    }
    try {
      return await this.page(url.href, { signal, timeout: 15000 });
    } catch (error) {
      checkAbort(signal);
      if (!mirrorNetworkError(error) || host.split(".").length < 3) throw error;
    }
    try {
      const document = await this.page(
        replaceHost(host.split(".").slice(1).join(".")),
        { signal, timeout: 15000 },
      );
      const finalHost = new URL(document.url).hostname;
      if (finalHost !== host) this.mirrors.set(host, finalHost);
      return document;
    } catch (error) {
      checkAbort(signal);
      if (!mirrorNetworkError(error)) throw error;
      throw new CoreError(
        `Сайт ${host} не отвечает. Включите VPN или откройте рабочее зеркало.`,
        { cause: error },
      );
    }
  }
  /** A card without a player (a look-alike site, or a film it took down) opens the
   * same film found on `fallbackSite`, the site that searches go to. */
  async catalog(value, { signal, fallbackSite = null } = {}) {
    checkAbort(signal);
    const url = webURL(value);
    if (/\.m3u8$/i.test(new URL(url).pathname))
      return {
        pageURL: url,
        embedURL: null,
        title: decodeURIComponent(
          new URL(url).pathname
            .split("/")
            .pop()
            .replace(/\.m3u8$/i, ""),
        ),
        originalTitle: "",
        year: "",
        posterURL: null,
        description: "",
        nodes: [],
        directURL: url,
      };
    const directEmbed = isCollapsEmbed(url);
    const page = directEmbed ? { url } : await this.pageDocument(url, { signal });
    let result;
    try {
      result = directEmbed
        ? { pageURL: url, embedURL: url, collaps: true, title: "", year: "", originalTitle: "", posterURL: null, description: "", directURL: null }
        : metadata(page.text, page.url);
      if (result.collaps) {
        let parsed;
        try {
          // Use the bounded HTTP client, not the browser: never execute embed JS.
          const embed = await this.http.document(result.embedURL, {
            referer: directEmbed ? undefined : page.url, signal,
          });
          checkAbort(signal);
          parsed = collapsCatalog(embed.text, embed.url);
          result.embedURL = embed.url;
        } catch {
          checkAbort(signal);
        }
        if (!parsed?.nodes.length) {
          if (!directEmbed) metadata(page.text, page.url, { allowCollaps: false, blocked: parsed?.blocked });
          throw new PlayerlessPageError({ title: parsed?.title || "Видео", year: "", removed: Boolean(parsed?.blocked) });
        }
        return { ...result, title: result.title || parsed.title || "Видео", nodes: parsed.nodes };
      }
    } catch (missing) {
      if (!(missing instanceof PlayerlessPageError) || !fallbackSite) throw missing;
      const siteHost = new URL(webURL(fallbackSite)).hostname.toLowerCase();
      if (siteHost === new URL(page.url).hostname.toLowerCase()) throw missing;
      const found = await this.lookUp(missing, fallbackSite, siteHost, { signal });
      return { ...found, foundFor: page.url };
    }
    const embed = await this.http.document(result.embedURL, {
      referer: page.url,
      signal,
    });
    result.embedURL = embed.url;
    result.nodes = catalogNodes(embed.text);
    if (!result.nodes.length)
      throw new CoreError("Плеер не содержит доступных озвучек.");
    return result;
  }
  /** The same film on `site`. Tried in order, each name of the card first: the same
   * name and year; a close name ("Человек Паук 4: Новый день" for "Человек-паук:
   * Новый день") with the same year; and a search by the original name, kept only
   * if the found card names the same original. */
  async lookUp(missing, site, siteHost, { signal } = {}) {
    const searched = new Map();
    const results = async (name) => {
      if (!searched.has(name)) {
        let found = [];
        try {
          found = await this.search(name, site, { signal });
        } catch {
          checkAbort(signal);
        }
        searched.set(name, found);
      }
      return searched.get(name);
    };
    let withoutPlayer = null;
    const open = async (match) => {
      try {
        return await this.catalog(match.url, { signal });
      } catch (error) {
        if (!(error instanceof PlayerlessPageError)) throw error;
        withoutPlayer = new URL(match.url).hostname;
        return null;
      }
    };
    for (const pick of [sameMedia, similarMedia]) {
      for (const name of missing.titles) {
        const match = pick(name, missing.year, await results(name));
        if (!match) continue;
        const found = await open(match);
        if (found) return found;
        throw missing.lookedUp(withoutPlayer ?? siteHost, true);
      }
    }
    const original = comparableTitle(missing.originalTitle);
    const target = Number.parseInt(missing.year, 10);
    if (original && Number.isFinite(target)) {
      const candidates = (await results(missing.originalTitle))
        .filter((result) => resultYear(result) === target)
        .slice(0, 3);
      for (const candidate of candidates) {
        const found = await open(candidate);
        if (found && comparableTitle(found.originalTitle) === original) return found;
      }
    }
    if (withoutPlayer) throw missing.lookedUp(withoutPlayer, true);
    throw missing.lookedUp(siteHost, false);
  }
  async source(catalog, voice, { signal } = {}) {
    let masterURL = catalog.directURL,
      duration = null,
      subtitles = [];
    const referer = catalog.embedURL || catalog.pageURL;
    let audio;
    if (catalog.collaps) {
      const selected = collapsVoice(voice);
      masterURL = selected.hls;
      audio = selected.audio;
      duration = selected.duration;
      subtitles = selected.cc;
    } else if (!masterURL) {
      if (!catalog.embedURL || voice?.data === undefined)
        throw new CoreError("Выберите доступную озвучку.");
      const document = await this.http.document(
        webURL("/api/playlist/load", catalog.embedURL),
        { referer: catalog.embedURL, body: voice.data, signal },
      );
      const object = JSON.parse(document.text);
      if (!object || typeof object !== "object")
        throw new CoreError("Не удалось прочитать ответ плеера.");
      if (object.success === false)
        throw new CoreError(
          typeof object.error === "string"
            ? plainText(object.error).slice(0, 2000)
            : "Плеер отказал в доступе к видео.",
        );
      const values = object.data ?? object;
      if (typeof values.file !== "string" || !values.file)
        throw new CoreError("Плеер не вернул ссылку на видео.");
      masterURL = webURL(values.file, catalog.embedURL);
      duration =
        Number.isFinite(values.duration) && values.duration > 0
          ? values.duration
          : null;
      subtitles = subtitleTracks(values.subtitle, catalog.embedURL);
    }
    const master = await this.http.document(masterURL, { referer, signal });
    return {
      qualities: parseQualities(master.text, master.url, { audio }),
      duration,
      referer,
      subtitles,
    };
  }
  async search(query, site, { signal } = {}) {
    if (!String(query).trim()) return [];
    const url = new URL("/search/", webURL(site));
    url.search = new URLSearchParams({
      do: "search",
      subaction: "search",
      q: String(query).trim(),
    }).toString();
    const page = await this.pageDocument(url.href, { signal });
    return searchResults(page.text, page.url);
  }
}
