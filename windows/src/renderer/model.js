export const statuses = {
  queued: "В очереди",
  downloading: "Загружается",
  paused: "Приостановлено",
  completed: "Готово",
  failed: "Ошибка",
  cancelled: "Остановлено",
  streamed: "Онлайн-просмотр",
};
export const finished = (item) =>
  ["completed", "failed", "cancelled", "streamed"].includes(item.status);
export function bytes(value) {
  if (!Number.isFinite(value) || value < 0) return "—";
  const units = ["Б", "КБ", "МБ", "ГБ", "ТБ"];
  let i = 0;
  while (value >= 1024 && i < units.length - 1) {
    value /= 1024;
    i++;
  }
  return `${value.toLocaleString("ru-RU", { maximumFractionDigits: i ? 1 : 0 })} ${units[i]}`;
}
export function time(value) {
  if (!Number.isFinite(value) || value < 0) return "—";
  const s = Math.floor(value);
  return `${Math.floor(s / 3600) ? `${Math.floor(s / 3600)}:` : ""}${String(Math.floor(s / 60) % 60).padStart(2, "0")}:${String(s % 60).padStart(2, "0")}`;
}
export function hierarchy(nodes, selected = []) {
  const levels = [],
    path = [];
  while (nodes?.some((n) => Array.isArray(n.folder))) {
    const choices = nodes.filter((n) => Array.isArray(n.folder));
    const node =
      choices.find((n) => n.id === selected[levels.length]) ?? choices[0];
    levels.push({ choices, node });
    path.push(node);
    nodes = node.folder;
  }
  return {
    levels,
    path,
    voices: (nodes ?? []).filter((n) => !Array.isArray(n.folder)),
  };
}
export function episodes(nodes, path = []) {
  const result = [];
  if (nodes.some((n) => !Array.isArray(n.folder)))
    result.push({
      path,
      voices: nodes.filter((n) => !Array.isArray(n.folder)),
    });
  for (const node of nodes.filter((n) => Array.isArray(n.folder)))
    result.push(...episodes(node.folder, [...path, node]));
  return result;
}
export function preferredQuality(qualities, height) {
  const sorted = [...qualities].sort((a, b) => b.height - a.height);
  return sorted.find((q) => q.height <= height) ?? sorted.at(-1);
}
export function makeSpec(
  catalog,
  path,
  voice,
  quality,
  settings,
  startTime = null,
) {
  return {
    pageURL: catalog.pageURL,
    title: catalog.title,
    year: catalog.year ?? "",
    folderTitles: path.map((n) => n.title),
    voiceTitle: voice?.title ?? "",
    qualityHeight: quality.height,
    format: settings.format,
    seriesFolders: settings.seriesFolders,
    startTime,
  };
}
/** Where «Продолжить» starts, or null: never watched, only just started, or finished. */
export function resumePoint(item) {
  const { playbackPosition: position, playbackDuration: duration } = item;
  if (!Number.isFinite(position) || position <= 5) return null;
  return duration > 0 && position >= duration * 0.95 ? null : position;
}
export function filterItems(items, mode, query = "", watched = "all") {
  return items.filter(
    (i) =>
      (mode === "all" ||
        (mode === "online"
          ? i.status === "streamed"
          : mode === "history"
            ? finished(i)
            : !finished(i))) &&
      (watched === "all" || Boolean(i.watched) === (watched === "yes")) &&
      `${i.movieName ?? i.spec?.title ?? ""} ${(i.spec?.folderTitles ?? []).join(" ")} ${i.errorMessage ?? ""}`
        .toLocaleLowerCase("ru")
        .includes(query.toLocaleLowerCase("ru")),
  );
}

export function groupItems(items, mode) {
  const key = (item) =>
    mode === "title"
      ? (item.spec?.title ?? item.movieName ?? "")
      : (item.downloadedDate ?? item.lastPlayedDate ?? "").slice(0, 10);
  if (mode === "none") return items;
  const groups = new Map();
  for (const item of items) {
    const k = key(item);
    if (!groups.has(k)) groups.set(k, []);
    groups.get(k).push(item);
  }
  return [...groups.entries()]
    .sort((a, b) =>
      mode === "date"
        ? b[0].localeCompare(a[0])
        : a[0].localeCompare(b[0], "ru"),
    )
    .flatMap(([, entries]) => entries);
}
