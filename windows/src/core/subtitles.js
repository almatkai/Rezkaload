// This module's parser is also bundled into the sandboxed renderer. Node APIs
// are dynamically imported only by findSidecars(), which main invokes.
function entities(value) {
  return value
    .replace(/&#(x[0-9a-f]+|\d+);/gi, (all, raw) => {
      const n = /^x/i.test(raw) ? parseInt(raw.slice(1), 16) : Number(raw);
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
function seconds(value) {
  const match = /^(?:(\d+):)?(\d{2}):(\d{2})(?:[.,](\d{1,3}))?$/.exec(
    value.trim(),
  );
  if (!match || Number(match[2]) >= 60 || Number(match[3]) >= 60) return null;
  return (
    Number(match[1] || 0) * 3600 +
    Number(match[2]) * 60 +
    Number(match[3]) +
    Number((match[4] || "").padEnd(3, "0")) / 1000
  );
}
function timestamp(seconds) {
  const ms = Math.max(0, Math.round(seconds * 1000));
  return `${String(Math.floor(ms / 3600000)).padStart(2, "0")}:${String(Math.floor(ms / 60000) % 60).padStart(2, "0")}:${String(Math.floor(ms / 1000) % 60).padStart(2, "0")},${String(ms % 1000).padStart(3, "0")}`;
}
export function parseSubtitles(text) {
  const cues = [];
  const normalized = String(text)
    .replace(/^\uFEFF/, "")
    .replace(/\r\n?/g, "\n");
  for (const block of normalized.split(/\n[ \t]*\n/)) {
    const lines = block.split("\n");
    if (/^(?:WEBVTT|NOTE|STYLE|REGION)(?:\s|$)/.test(lines[0])) continue;
    const timing = lines.findIndex((line) => line.includes("-->"));
    if (timing < 0) continue;
    const parts = lines[timing].split("-->");
    if (parts.length !== 2) continue;
    const start = seconds(parts[0]),
      end = seconds(parts[1].trim().split(/\s+/)[0]);
    if (start === null || end === null || !Number.isFinite(end) || end <= start)
      continue;
    // Decode after stripping tags: entity-encoded text remains literal text,
    // never HTML. Consumers must render with textContent, not innerHTML.
    const body = entities(
      lines
        .slice(timing + 1)
        .join("\n")
        .replace(/<[^>]*>/g, "")
        .replace(/\{\\an[1-9]\}/g, ""),
    ).trim();
    if (body) cues.push({ start, end, text: body });
  }
  return cues.sort((a, b) => a.start - b.start);
}
export function toSRT(text, shift = 0) {
  if (!Number.isFinite(shift))
    throw new TypeError("Некорректный сдвиг субтитров.");
  return parseSubtitles(text)
    .filter((cue) => cue.end > shift)
    .map(
      (cue, i) =>
        `${i + 1}\n${timestamp(cue.start - shift)} --> ${timestamp(cue.end - shift)}\n${cue.text}`,
    )
    .join("\n\n")
    .replace(/(.+)$/s, "$1\n");
}
export function subtitleTracks(value, base) {
  const result = [];
  for (const match of String(value || "").matchAll(
    /\[([^\]]*)\](.*?)(?=,\[|$)/gs,
  )) {
    try {
      const url = new URL(entities(match[2].trim()), base);
      if (
        !["http:", "https:"].includes(url.protocol) ||
        url.username ||
        url.password
      )
        continue;
      if (!match[2].trim()) continue;
      if (!result.some((track) => track.url === url.href))
        result.push({
          label: entities(match[1].replace(/<[^>]*>/g, " ")).trim(),
          url: url.href,
        });
    } catch {
      /* Ignore invalid tracks, not the playable video. */
    }
  }
  return result;
}
export function subtitleLanguage(code) {
  const base = String(code).toLowerCase().split(/[-_.]/)[0];
  return (
    {
      rus: "ru",
      eng: "en",
      ukr: "uk",
      fre: "fr",
      fra: "fr",
      ger: "de",
      deu: "de",
      spa: "es",
      ita: "it",
      cze: "cs",
      ces: "cs",
      chi: "zh",
      zho: "zh",
      dut: "nl",
      nld: "nl",
      gre: "el",
      ell: "el",
      rum: "ro",
      ron: "ro",
      slo: "sk",
      slk: "sk",
      per: "fa",
      fas: "fa",
    }[base] || base
  );
}
export function preferredSubtitle(options, saved, system = []) {
  for (const language of [saved, ...system, "rus"].filter(Boolean)) {
    const match = options.find(
      (option) =>
        subtitleLanguage(option.code || option.label) ===
        subtitleLanguage(language),
    );
    if (match) return match;
  }
  return options[0] || null;
}
export function decodeSubtitles(data) {
  const bytes = data instanceof Uint8Array ? data : new Uint8Array(data);
  if (bytes[0] === 0xff && bytes[1] === 0xfe)
    return new TextDecoder("utf-16le").decode(bytes);
  if (bytes[0] === 0xfe && bytes[1] === 0xff)
    return new TextDecoder("utf-16be").decode(bytes);
  try {
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  } catch {
    return new TextDecoder("windows-1251").decode(bytes);
  }
}
export async function findSidecars(videoPath) {
  const fs = await import("node:fs/promises");
  const { default: path } = await import("node:path");
  const directory = path.dirname(videoPath),
    stem = path.basename(videoPath, path.extname(videoPath));
  const options = [];
  for (const entry of await fs.readdir(directory, { withFileTypes: true })) {
    if (!entry.isFile() || !/\.(srt|vtt)$/i.test(entry.name)) continue;
    let name = entry.name.replace(/\.(srt|vtt)$/i, "");
    if (name.startsWith(".") && !stem.startsWith(".")) name = name.slice(1);
    if (name !== stem && !name.startsWith(stem + ".")) continue;
    const code = name === stem ? "" : name.slice(stem.length + 1);
    let label = code || "Субтитры";
    try {
      label = code
        ? new Intl.DisplayNames(["ru"], { type: "language" }).of(
            subtitleLanguage(code),
          ) || code
        : label;
    } catch {
      /* visible code */
    }
    options.push({ label, path: path.join(directory, entry.name) });
  }
  return options.sort((a, b) => a.path.localeCompare(b.path));
}
