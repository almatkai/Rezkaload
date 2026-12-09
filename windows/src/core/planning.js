import { CoreError, safeFilename, webURL } from "./util.js";

export function normalizeSpec(spec) {
  if (
    !spec ||
    typeof spec !== "object" ||
    typeof spec.title !== "string" ||
    !spec.title.trim()
  )
    throw new CoreError("Укажите название видео.");
  if (
    spec.folderTitles !== undefined &&
    (!Array.isArray(spec.folderTitles) ||
      spec.folderTitles.length > 32 ||
      spec.folderTitles.some((title) => typeof title !== "string"))
  )
    throw new CoreError("Некорректный путь серии.");
  if (
    spec.title.length > 2000 ||
    (spec.folderTitles || []).some((title) => title.length > 2000)
  )
    throw new CoreError("Название видео или группы слишком длинное.");
  if (
    spec.voiceTitle != null &&
    (typeof spec.voiceTitle !== "string" || spec.voiceTitle.length > 2000)
  )
    throw new CoreError("Некорректная озвучка.");
  if (spec.format !== undefined && !["mp4", "ts"].includes(spec.format))
    throw new CoreError("Выберите MP4 или TS.");
  if (
    spec.startTime != null &&
    (!Number.isFinite(spec.startTime) || spec.startTime < 0)
  )
    throw new CoreError("Некорректная позиция начала видео.");
  return {
    pageURL: webURL(spec.pageURL),
    title: spec.title.trim().slice(0, 2000),
    year: String(spec.year || "").slice(0, 20),
    folderTitles: [...(spec.folderTitles || [])],
    voiceTitle: spec.voiceTitle ?? null,
    qualityHeight: Math.max(0, Math.round(Number(spec.qualityHeight) || 0)),
    format: spec.format ?? "mp4",
    seriesFolders: spec.seriesFolders !== false,
    subtitles: spec.subtitles !== false,
    startTime: spec.startTime ?? null,
  };
}
export function resolveVoice(catalog, spec) {
  if (catalog.directURL) return null;
  let nodes = catalog.nodes;
  for (const title of spec.folderTitles || []) {
    const folder = nodes.find(
      (node) => Array.isArray(node.folder) && node.title === title,
    );
    if (!folder)
      throw new CoreError(`«${title}» больше нет в плеере.`, {
        recovery: "unavailable",
      });
    nodes = folder.folder;
  }
  const voices = nodes.filter((node) => !Array.isArray(node.folder));
  const voice =
    spec.voiceTitle == null
      ? voices[0]
      : voices.find((node) => node.title === spec.voiceTitle);
  if (!voice)
    throw new CoreError(
      `Озвучка «${spec.voiceTitle || ""}» недоступна для этой серии.`,
      { recovery: "unavailable" },
    );
  return voice;
}
export function chooseQuality(qualities, height = 0) {
  if (!qualities?.length)
    throw new CoreError("Нет доступного качества видео.", {
      recovery: "unavailable",
    });
  const sorted = [...qualities].sort(
    (a, b) => b.height - a.height || b.bandwidth - a.bandwidth,
  );
  return sorted.find((quality) => quality.height <= height) || sorted.at(-1);
}
export function episodePaths(nodes, prefix = []) {
  const result = [];
  for (const node of nodes) {
    if (!Array.isArray(node.folder)) continue;
    const next = [...prefix, node];
    if (node.folder.some((child) => !Array.isArray(child.folder)))
      result.push(next);
    result.push(...episodePaths(node.folder, next));
  }
  return result;
}
export function batchSpecs(
  catalog,
  {
    paths = episodePaths(catalog.nodes),
    voiceTitle = null,
    qualityHeight = 1080,
    format = "mp4",
    seriesFolders = true,
    subtitles = true,
  } = {},
) {
  return paths.map((nodes) => {
    const folderTitles = nodes.map((node) =>
      typeof node === "string" ? node : node.title,
    );
    const spec = normalizeSpec({
      pageURL: catalog.pageURL,
      title: catalog.title,
      year: catalog.year,
      folderTitles,
      voiceTitle,
      qualityHeight,
      format,
      seriesFolders,
      subtitles,
    });
    resolveVoice(catalog, spec);
    return spec;
  });
}
export function displayName(spec) {
  return [
    spec.title + (spec.year ? ` (${spec.year})` : ""),
    ...spec.folderTitles,
    spec.voiceTitle,
    spec.qualityHeight > 0 ? `${spec.qualityHeight}p` : null,
  ]
    .filter(Boolean)
    .join(" — ");
}
export function clock(seconds) {
  const value = Math.max(0, Math.round(seconds));
  return `${value >= 3600 ? Math.floor(value / 3600) + ":" : ""}${String(Math.floor(value / 60) % 60).padStart(2, "0")}:${String(value % 60).padStart(2, "0")}`;
}
export function outputLocation(spec) {
  const suffix =
    spec.startTime != null
      ? ` — с ${clock(spec.startTime).replaceAll(":", ".")}`
      : "";
  const numbers = spec.folderTitles.map((title) => /\d+/.exec(title)?.[0]);
  if (
    !spec.seriesFolders ||
    !numbers.length ||
    numbers.some((n) => n === undefined)
  )
    return { folders: [], name: safeFilename(displayName(spec) + suffix) };
  const episode = Number(numbers.at(-1));
  const folders = [safeFilename(spec.title)];
  let code = `E${String(episode).padStart(2, "0")}`;
  if (numbers.length >= 2) {
    const season = String(Number(numbers.at(-2))).padStart(2, "0");
    code = `S${season}${code}`;
    folders.push(`Сезон ${season}`);
  }
  return { folders, name: safeFilename(code + suffix) };
}
export function playbackResume(position, duration) {
  if (
    !Number.isFinite(position) ||
    position <= 5 ||
    (Number.isFinite(duration) && duration > 0 && position >= duration * 0.95)
  )
    return null;
  return position;
}
export class TransferMeter {
  constructor(window = 15) {
    this.window = window;
    this.samples = [];
  }
  add(bytes, now = performance.now() / 1000) {
    this.samples.push({ bytes, now });
    while (this.samples.length > 2 && now - this.samples[0].now > this.window)
      this.samples.shift();
    const first = this.samples[0],
      last = this.samples.at(-1);
    return last.now - first.now >= 1 && last.bytes >= first.bytes
      ? (last.bytes - first.bytes) / (last.now - first.now)
      : null;
  }
}
