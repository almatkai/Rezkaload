import { installWatchDialog, mediaSummary } from './watch-dialog.js';
import { humanMessage } from '../core/watch-invite.js';
import { reconcileRows } from './queue-rows.js';
import {
  statuses,
  finished,
  bytes,
  time,
  hierarchy,
  episodes,
  preferredQuality,
  makeSpec,
  filterItems,
  resumePoint,
  groupItems,
} from "./model.js";
const api = window.rezka,
  $ = (id) => document.getElementById(id);
let state = { items: [], settings: {} },
  selected = new Set(),
  catalog = null,
  source = null,
  path = [],
  voice = null,
  quality = null,
  generation = 0,
  sourceGeneration = 0,
  searchSite = "https://lv.hdrezka.inc",
  batchOptions = [],
  lastResults = null,
  preferredHeight = 1080;
const el = (tag, text, cls) => {
  const n = document.createElement(tag);
  if (text != null) n.textContent = String(text);
  if (cls) n.className = cls;
  return n;
};
function error(err, target = "error") {
  const n = $(target);
  n.textContent = err?.message ?? String(err ?? "");
  n.hidden = !n.textContent;
}
function button(label, action, cls) {
  const n = el("button", label, cls);
  n.type = "button";
  n.onclick = () => busy(n, action);
  return n;
}
async function busy(n, action) {
  n.disabled = true;
  try {
    error("");
    await action();
  } catch (e) {
    error(e);
  } finally {
    if (n.isConnected) n.disabled = false;
  }
}
function labelSelect(label, options, value, onchange) {
  const wrap = el("label", label),
    select = el("select");
  select.setAttribute("aria-label", label);
  for (const o of options) {
    const option = el("option", o.label);
    option.value = o.value;
    select.append(option);
  }
  select.value = value ?? "";
  select.onchange = () => onchange(select.value);
  wrap.append(select);
  return wrap;
}
function currentSpec(start = null) {
  if (!catalog || !quality) throw Error("Выберите доступное качество");
  return {
    ...makeSpec(catalog, path, voice, quality, state.settings, start),
    subtitles: state.settings.subtitles !== false,
  };
}
function showDetail(title) {
  $("detail").hidden = false;
  $("detail-heading").textContent = title;
}
function closeDetail() {
  generation++;
  sourceGeneration++;
  api.cancelCatalog().catch(() => {});
  catalog = null;
  source = null;
  $("detail").hidden = true;
  $("detail-body").replaceChildren();
}
$("close-detail").onclick = closeDetail;
$("query").oninput = () => {
  $("find").textContent = /^https?:\/\//i.test($("query").value.trim())
    ? "Открыть"
    : "Найти";
};
function renderResults() {
  showDetail("Результаты поиска");
  const body = $("detail-body");
  body.replaceChildren();
  if (!lastResults?.length)
    body.append(el("p", "Ничего не найдено. Попробуйте другое название."));
  for (const r of lastResults ?? []) {
    const row = el("div", null, "result");
    if (r.posterURL) {
      const img = el("img");
      img.src = r.posterURL;
      img.alt = "";
      row.append(img);
    }
    row.append(
      button([r.title, r.year].filter(Boolean).join(" · "), () =>
        loadCatalog(r.url ?? r.pageURL, true),
      ),
    );
    body.append(row);
  }
}
function backToResults() {
  generation++;
  sourceGeneration++;
  api.cancelCatalog().catch(() => {});
  catalog = null;
  source = null;
  renderResults();
}
$("search").onsubmit = async (e) => {
  e.preventDefault();
  const value = $("query").value.trim();
  if (!value) return;
  try {
    localStorage.setItem("lastQuery", value);
  } catch {}
  if (/^https?:\/\//i.test(value)) return loadCatalog(value);
  const gen = ++generation;
  sourceGeneration++;
  catalog = null;
  source = null;
  lastResults = null;
  api.cancelCatalog().catch(() => {});
  showDetail("Результаты поиска");
  $("detail-body").replaceChildren(el("p", "Поиск…"));
  await busy($("find"), async () => {
    const results = await api.search(value, searchSite);
    if (gen !== generation) return;
    lastResults = results;
    renderResults();
  });
};
async function loadCatalog(url, fromSearch = false) {
  if (!fromSearch) lastResults = null;
  const gen = ++generation;
  sourceGeneration++;
  catalog = null;
  source = null;
  showDetail("Карточка видео");
  $("detail-body").replaceChildren(el("p", "Открываем видео…"));
  try {
    const c = await api.catalog(url, searchSite);
    if (gen !== generation) return;
    catalog = c;
    renderOffer(lastWatch);
    source = null;
    path = [];
    voice = null;
    quality = null;
    searchSite = new URL(c.pageURL).origin;
    try {
      localStorage.setItem("searchSite", searchSite);
    } catch {}
    renderCatalog();
    await resolveSource();
  } catch (e) {
    if (gen === generation) {
      $("detail-body").replaceChildren(el("p", e.message, "error"));
      error(e);
    }
  }
}
function renderCatalog() {
  if (!catalog) return;
  const body = $("detail-body");
  body.replaceChildren();
  if (lastResults) body.append(button("К результатам поиска", backToResults));
  const head = el("div", null, "catalog-head");
  if (catalog.posterURL) {
    const img = el("img", null, "poster");
    img.src = catalog.posterURL;
    img.alt = `Постер: ${catalog.title}`;
    head.append(img);
  }
  const meta = el("div", null, "catalog-meta");
  meta.append(
    el("h3", catalog.title),
    el(
      "p",
      [catalog.originalTitle, catalog.year].filter(Boolean).join(" · "),
      "muted",
    ),
  );
  head.append(meta);
  body.append(head);
  if (catalog.foundFor)
    body.append(
      el(
        "p",
        `Ссылка вела на ${new URL(catalog.foundFor).hostname}: там нет видео или его плеер не поддерживается, поэтому фильм открыт с ${new URL(catalog.pageURL).hostname}.`,
        "muted",
      ),
    );
  if (catalog.description) body.append(el("p", catalog.description));
  const selectors = el("div", null, "selectors");
  const h = hierarchy(
    catalog.nodes,
    path.map((n) => n.id),
  );
  path = h.path;
  h.levels.forEach((level, index) =>
    selectors.append(
      labelSelect(
        index === 0 ? "Сезон / группа" : index === 1 ? "Серия" : "Группа",
        level.choices.map((n) => ({ value: n.id, label: n.title })),
        level.node.id,
        (value) => {
          path = path.slice(0, index);
          path.push(level.choices.find((n) => n.id === value));
          source = null;
          quality = null;
          renderCatalog();
          resolveSource();
        },
      ),
    ),
  );
  voice =
    h.voices.find((n) => n.id === voice?.id) ??
    h.voices.find((n) => n.title === voice?.title) ??
    h.voices[0];
  if (h.voices.length)
    selectors.append(
      labelSelect(
        "Озвучка",
        h.voices.map((n) => ({ value: n.id, label: n.title })),
        voice?.id,
        (value) => {
          voice = h.voices.find((n) => n.id === value);
          source = null;
          quality = null;
          renderCatalog();
          resolveSource();
        },
      ),
    );
  if (source?.qualities?.length) {
    quality =
      source.qualities.find((q) => q.url === quality?.url) ??
      preferredQuality(source.qualities, preferredHeight);
    selectors.append(
      labelSelect(
        "Качество",
        source.qualities.map((q, i) => ({
          value: String(i),
          label: q.height ? `${q.height}p` : "Исходное",
        })),
        String(source.qualities.indexOf(quality)),
        (index) => {
          quality = source.qualities[Number(index)];
          preferredHeight = quality.height;
        },
      ),
    );
  } else
    selectors.append(
      el(
        "p",
        source ? "Нет доступного качества" : "Получаем источник…",
        "muted",
      ),
    );
  body.append(selectors);
  const actions = el("div", null, "toolbar");
  const watch = button("Смотреть", () => api.play(currentSpec()), "primary");
  const save = button("Скачать видео", () => api.enqueue([currentSpec()]));
  watch.disabled = save.disabled = !quality;
  actions.append(watch, save);
  if (episodes(catalog.nodes).some((e) => e.path.length))
    actions.append(button("Несколько серий…", openBatch));
  body.append(
    actions,
    el(
      "p",
      state.settings.directory
        ? "Папка: " + state.settings.directory
        : "Выберите папку загрузок в настройках.",
      "muted",
    ),
  );
}
async function resolveSource() {
  const gen = ++sourceGeneration;
  try {
    const s = await api.source(
      voice?.id ?? null,
      path.map((n) => n.title),
    );
    if (gen !== sourceGeneration || !catalog) return;
    source = s;
    quality = null;
    renderCatalog();
  } catch (e) {
    if (gen === sourceGeneration) {
      error(e);
      $("detail-body").append(el("p", e.message, "error"));
    }
  }
}
function openBatch() {
  batchOptions = episodes(catalog.nodes).filter((e) => e.path.length);
  const body = $("batch-body");
  body.replaceChildren();
  const voiceTitles = [
    ...new Set(batchOptions.flatMap((e) => e.voices.map((v) => v.title))),
  ];
  body.append(
    labelSelect(
      "Озвучка",
      voiceTitles.map((v) => ({ value: v, label: v })),
      voice?.title,
      () => {},
    ),
  );
  const heights = [2160, 1440, 1080, 720, 480, 360];
  body.append(
    labelSelect(
      "Предпочтительное качество",
      heights.map((h) => ({ value: String(h), label: `${h}p` })),
      String(quality?.height ?? 1080),
      () => {},
    ),
  );
  body.append(
    el(
      "p",
      "Если выбранное качество недоступно, будет использовано ближайшее ниже. Серии без выбранной озвучки не добавляются.",
      "muted",
    ),
  );
  const all = el("label"),
    allBox = el("input");
  allBox.type = "checkbox";
  allBox.checked = true;
  all.append(allBox, document.createTextNode(" Выбрать все"));
  allBox.onchange = () =>
    body
      .querySelectorAll("input[data-episode]")
      .forEach((n) => (n.checked = allBox.checked));
  body.append(all);
  let group = "";
  batchOptions.forEach((episode, index) => {
    const next = episode.path
      .slice(0, -1)
      .map((n) => n.title)
      .join(" / ");
    if (next !== group) {
      body.append(el("h3", next));
      group = next;
    }
    const label = el("label"),
      input = el("input");
    input.type = "checkbox";
    input.checked = true;
    input.dataset.episode = index;
    label.append(
      input,
      document.createTextNode(" " + episode.path.at(-1).title),
    );
    body.append(label);
  });
  error("", "batch-error");
  $("batch").showModal();
}
$("batch-save").onclick = () =>
  busy($("batch-save"), async () => {
    try {
      const selects = $("batch-body").querySelectorAll("select");
      const title = selects[0].value,
        height = Number(selects[1].value);
      const chosen = [
        ...$("batch-body").querySelectorAll("input[data-episode]:checked"),
      ].map((n) => batchOptions[Number(n.dataset.episode)]);
      const valid = chosen.filter((e) =>
        e.voices.some((v) => v.title === title),
      );
      if (!valid.length) throw Error("Выберите серии с доступной озвучкой");
      await api.enqueue(
        valid.map((e) => ({
          ...makeSpec(
            catalog,
            e.path,
            e.voices.find((v) => v.title === title),
            { height },
            state.settings,
          ),
          subtitles: state.settings.subtitles !== false,
        })),
      );
      $("batch").close();
      if (valid.length !== chosen.length)
        error(
          `Добавлено ${valid.length}; без выбранной озвучки пропущено ${chosen.length - valid.length}.`,
        );
    } catch (e) {
      error(e, "batch-error");
    }
  });
function visible() {
  return filterItems(
    state.items,
    $("mode").value,
    $("filter").value,
    $("watched-filter").value,
  );
}
const queueRows = new Map();
function renderQueue() {
  const body = $("items"), nodes = [];
  const live = new Set(state.items.map(item => item.id));
  for (const id of queueRows.keys()) if (!live.has(id)) queueRows.delete(id);
  const items = groupItems(visible(), $("group").value);
  selected = new Set(
    [...selected].filter((id) => state.items.some((i) => i.id === id)),
  );
  $("counts").textContent =
    `${state.items.filter((i) => !finished(i)).length} в очереди · ${state.items.filter((i) => i.status === "completed").length} готово · ${state.items.filter((i) => i.status === "streamed").length} онлайн`;
  if (!items.length)
    nodes.push(
      el(
        "p",
        state.items.length
          ? "Нет записей с выбранным фильтром."
          : "Вставьте ссылку или найдите фильм, чтобы начать загрузку.",
        "empty",
      ),
    );
  let lastGroup = "";
  for (const item of items) {
    const group =
      $("group").value === "title"
        ? item.spec?.title
        : $("group").value === "date"
          ? (item.downloadedDate ?? item.lastPlayedDate)
            ? new Date(
                item.downloadedDate ?? item.lastPlayedDate,
              ).toLocaleDateString("ru-RU")
            : "Без даты"
          : "";
    if (group && group !== lastGroup) {
      nodes.push(el("h3", group));
      lastGroup = group;
    }
    const signature = JSON.stringify([item, selected.has(item.id), $("group").value, group]);
    const cached = queueRows.get(item.id);
    if (cached?.signature === signature) { nodes.push(cached.row); continue; }
    const row = el("article", null, "item");
    row.dataset.id = item.id;
    const top = el("div", null, "item-top");
    const check = el("input");
    check.type = "checkbox";
    check.checked = selected.has(item.id);
    check.setAttribute(
      "aria-label",
      "Выбрать " + (item.movieName ?? item.spec?.title ?? "видео"),
    );
    check.onchange = () => {
      if (check.checked) selected.add(item.id);
      else selected.delete(item.id);
      renderSelection();
    };
    const name = el("div", null, "item-title");
    name.append(
      el("strong", item.movieName ?? item.spec?.title ?? "Видео"),
      el(
        "span",
        [
          ...(item.spec?.folderTitles ?? []),
          item.spec?.voiceTitle,
          item.spec?.qualityHeight ? `${item.spec.qualityHeight}p` : null,
        ]
          .filter(Boolean)
          .join(" · "),
        "muted",
      ),
    );
    const watched = el("label"),
      w = el("input");
    w.type = "checkbox";
    w.checked = Boolean(item.watched);
    w.onchange = () =>
      busy(w, () => api.queueAction("watched", [item.id], w.checked));
    watched.append(w, document.createTextNode(" Просмотрено"));
    top.append(check, name, watched);
    row.append(top);
    const metrics = el("div", null, "metrics");
    metrics.append(el("span", statuses[item.status] ?? item.status));
    if (item.stage && item.status === "downloading")
      metrics.append(el("span", item.stage));
    // An online film has no file: what matters is where the viewer stopped.
    if (item.status !== "streamed")
      metrics.append(
        el(
          "span",
          `${bytes(item.bytesDone ?? 0)} / ${bytes(item.estimatedBytes)}`,
        ),
      );
    const resumeAt = resumePoint(item);
    if (resumeAt !== null)
      metrics.append(
        el(
          "span",
          `Смотрели до ${time(resumeAt)}${item.playbackDuration > 0 ? ` из ${time(item.playbackDuration)}` : ""}`,
        ),
      );
    if (item.speed > 0) metrics.append(el("span", bytes(item.speed) + "/с"));
    if (item.remainingSeconds > 0)
      metrics.append(el("span", "Осталось " + time(item.remainingSeconds)));
    row.append(metrics);
    if (["downloading", "paused", "queued"].includes(item.status)) {
      const p = el("progress");
      p.max = 1;
      p.value = Math.min(1, Math.max(0, item.progress ?? 0));
      p.setAttribute("aria-label", "Прогресс загрузки");
      row.append(p);
    }
    if (item.errorMessage) row.append(el("p", item.errorMessage, "error"));
    if (item.note) row.append(el("p", item.note, "muted"));
    if (item.recovery)
      row.append(
        el(
          "p",
          item.recovery === "restartRequired"
            ? "Невозможно продолжить. Загрузка начнётся заново."
            : "Источник недоступен. Попробуйте открыть ссылку снова.",
          "error",
        ),
      );
    const actions = el("div", null, "toolbar");
    const action = (label, key, value) =>
      actions.append(
        button(label, () => api.queueAction(key, [item.id], value)),
      );
    if (["downloading", "queued"].includes(item.status))
      action("Пауза", "pause");
    if (["paused", "failed", "cancelled"].includes(item.status))
      action(
        item.recovery === "restartRequired" ? "Скачать заново" : "Продолжить",
        "resume",
      );
    if (["downloading", "queued", "paused"].includes(item.status)) {
      action("Остановить", "stop");
      action("Приоритет", "prioritize");
      action("Выше", "move", -1);
      action("Ниже", "move", 1);
      actions.append(
        labelSelect(
          "Потоки",
          [
            { value: "", label: "По умолчанию" },
            ...Array.from({ length: 16 }, (_, i) => ({
              value: String(i + 1),
              label: String(i + 1),
            })),
          ],
          item.parallelism == null ? "" : String(item.parallelism),
          (v) =>
            api
              .queueAction("setParallelism", [item.id], v ? Number(v) : null)
              .catch(error),
        ),
      );
    }
    if (item.status === "completed") {
      actions.append(
        button(resumeAt === null ? "Смотреть" : "Продолжить", () =>
          api.play(item.id),
        ),
        button("Показать в папке", () => api.reveal(item.id)),
      );
    } else if (item.spec)
      actions.append(
        button(
          item.status === "streamed" && resumeAt !== null
            ? "Продолжить"
            : "Смотреть онлайн",
          () => api.play(item.id),
        ),
      );
    if (item.spec && ['streamed', 'completed'].includes(item.status))
      actions.append(button('Смотреть вместе', async () => {
        try {
          const result = await api.watchShare(item.id);
          if (result?.needsPartner) watchDialog.open();
        } catch (error) { throw Error(humanMessage(error)); }
      }));
    actions.append(button("Удалить", () => api.remove([item.id])));
    row.append(actions);
    queueRows.set(item.id, { signature, row });
    nodes.push(row);
  }
  reconcileRows(body, nodes);
  renderSelection();
  $("clear-history").disabled = !state.items.some(finished);
  $("cache").textContent = state.cacheWarning
    ? `Кеш недоступен: ${state.cacheWarning}`
    : `Кеш временных файлов: ${bytes(state.cacheBytes)}`;
  if (state.warning) $("cache").textContent += " · " + state.warning;
  renderUpdates();
}
function renderSelection() {
  document
    .querySelectorAll("[data-multi],#remove")
    .forEach((n) => (n.disabled = !selected.size));
  $("select-all").checked =
    visible().length > 0 && visible().every((i) => selected.has(i.id));
  $("select-all").indeterminate = selected.size > 0 && !$("select-all").checked;
}
$("select-all").onchange = () => {
  for (const i of visible())
    if ($("select-all").checked) selected.add(i.id);
    else selected.delete(i.id);
  renderQueue();
};
for (const id of ["mode", "filter", "watched-filter", "group"])
  $(id).addEventListener(id === "filter" ? "input" : "change", renderQueue);
for (const b of document.querySelectorAll("[data-multi]"))
  b.onclick = () =>
    busy(b, () => api.queueAction(b.dataset.multi, [...selected], true));
$("remove").onclick = () => busy($("remove"), () => api.remove([...selected]));
$("clear-history").onclick = () =>
  busy($("clear-history"), () => api.clearHistory());
$("open-local").onclick = () => busy($("open-local"), () => api.openLocal());
function openSettings() {
  const form = $("settings-form");
  for (const key of [
    "concurrentDownloads",
    "parallelism",
    "format",
    "seriesFolders",
    "subtitles",
    "notifications",
    "autoUpdates",
  ]) {
    const n = form.elements[key];
    if (n.type === "checkbox") n.checked = state.settings[key] !== false;
    else n.value = state.settings[key] ?? (key === "format" ? "mp4" : 1);
  }
  $("directory").textContent = state.settings.directory ?? "Не выбрана";
  error("", "settings-error");
  renderUpdates();
  $("logs-path").textContent = "";
  api.logs().then((info) => ($("logs-path").textContent = info.directory)).catch(() => {});
  $("settings").showModal();
}
$("logs-open").onclick = async () => {
  try { await api.logs("open"); } catch (e) { error(e, "settings-error"); }
};
$("logs-copy").onclick = async () => {
  try {
    const info = await api.logs();
    await navigator.clipboard.writeText(info.directory);
    $("logs-copy").textContent = "Скопировано";
    setTimeout(() => ($("logs-copy").textContent = "Скопировать путь"), 1500);
  } catch (e) { error(e, "settings-error"); }
};
for (const type of ["error", "unhandledrejection"])
  window.addEventListener(type, (event) => {
    const reason = event.error ?? event.reason ?? event;
    api.rendererError({ message: String(reason?.message ?? reason), stack: String(reason?.stack ?? "") }).catch(() => {});
  });
$("settings-open").onclick = openSettings;
$("directory-choose").onclick = () =>
  busy($("directory-choose"), async () => {
    const dir = await api.chooseDirectory();
    if (dir) $("directory").textContent = dir;
  });
$("settings-form").onsubmit = async (e) => {
  e.preventDefault();
  const form = e.target;
  const patch = {};
  for (const key of ["concurrentDownloads", "parallelism"])
    patch[key] = Number(form.elements[key].value);
  patch.format = form.elements.format.value;
  for (const key of [
    "seriesFolders",
    "subtitles",
    "notifications",
    "autoUpdates",
  ])
    patch[key] = form.elements[key].checked;
  try {
    state = await api.settings(patch);
    $("settings").close();
    renderQueue();
  } catch (e) {
    error(e, "settings-error");
  }
};
let updateBannerDismissed = "";
const updateBannerKey = (u) =>
  u.status === "downloading" ? "downloading" : u.status + ":" + (u.message ?? "");
function renderUpdates() {
  const u = state.update ?? {};
  const labels = {
    idle: "Обновления ещё не проверялись",
    checking: "Проверяем…",
    available: "Доступна версия",
    current: "Установлена последняя версия",
    downloading: "Скачиваем…",
    downloaded: "Обновление готово к установке",
    error: "Не удалось обновить",
  };
  $("update-state").textContent = [labels[u.status] ?? "", u.message]
    .filter(Boolean)
    .join(" · ");
  $("update-download").hidden = u.status !== "available";
  $("update-install").hidden = u.status !== "downloaded";
  // Main-window notice, so an update found by the background check is actually seen.
  const shown = ["available", "downloading", "downloaded"].includes(u.status);
  const key = updateBannerKey(u);
  $("update-banner").hidden = !shown || updateBannerDismissed === key;
  if (shown) {
    $("update-banner-title").textContent =
      u.status === "downloaded"
        ? "Обновление скачано"
        : `Доступна новая версия${u.status === "available" && u.message ? " " + u.message : ""}`;
    $("update-banner-meta").textContent =
      u.status === "downloading"
        ? `Скачиваем… ${u.message ?? ""}`.trim()
        : u.status === "downloaded"
          ? "Приложение перезапустится; загрузки продолжатся после перезапуска."
          : "Обновление скачивается из релиза на GitHub и проверяется по контрольной сумме.";
    $("update-banner-download").hidden = u.status !== "available";
    $("update-banner-install").hidden = u.status !== "downloaded";
  }
}
$("update-banner-dismiss").onclick = () => {
  const u = state.update ?? {};
  updateBannerDismissed = updateBannerKey(u);
  $("update-banner").hidden = true;
};
for (const [button, action] of [
  ["update-banner-download", "download"],
  ["update-banner-install", "install"],
])
  $(button).onclick = () =>
    busy($(button), async () => {
      try {
        await api.update(action);
      } catch (e) {
        error(e);
      }
    });
for (const action of ["check", "download", "install", "releases"])
  $("update-" + action).onclick = () =>
    busy($("update-" + action), async () => {
      try {
        await api.update(action);
      } catch (e) {
        error(e, "settings-error");
      }
    });
document.addEventListener("keydown", (e) => {
  if (e.ctrlKey && e.key.toLowerCase() === "l") {
    e.preventDefault();
    $("query").focus();
    $("query").select();
  }
  if (e.ctrlKey && e.key.toLowerCase() === "o") {
    e.preventDefault();
    api.openLocal().catch(error);
  }
  if (e.ctrlKey && e.key === ",") {
    e.preventDefault();
    openSettings();
  }
});
const watchDialog = installWatchDialog(api, $('watch-open'), { presence: $('watch-presence') });
// v2 offer card: what the partner is watching, first in the window. Opens only on «Подключиться».
let offerBusy = false;
function samePage(a, b) {
  const clean = (value) => String(value ?? '').replace(/[?#].*$/, '').replace(/\/+$/, '');
  return Boolean(a && b) && clean(a) === clean(b);
}
function renderOffer(watch) {
  const offer = watch?.offer;
  $('watch-offer').hidden = !offer;
  if (!offer) return;
  const media = offer.media;
  const who = `${offer.hostName || 'Собеседник'} смотрит`;
  $('offer-title').textContent = `${who} «${media.title}»`;
  $('offer-meta').textContent = mediaSummary(media);
  const poster = media.kind === 'catalog' && catalog?.posterURL && samePage(catalog.pageURL, media.pageURL) ? catalog.posterURL : '';
  $('offer-poster').hidden = !poster;
  if (poster && $('offer-poster').getAttribute('src') !== poster) $('offer-poster').src = poster;
  const message = offer.error ? humanMessage(offer.error) : '';
  $('offer-error').textContent = message;
  $('offer-error').hidden = !message;
  const accept = $('offer-accept');
  accept.textContent = offer.opening ? 'Открываем…' : message ? 'Повторить'
    : media.kind === 'local' ? 'Выбрать свою копию…' : 'Подключиться';
  accept.title = media.kind === 'local' ? 'Сам файл не передаётся. Нужна копия с тем же содержимым.' : '';
  accept.disabled = offerBusy || offer.opening;
}
// The room's film stays at the top of the library while its player is open.
function renderSession(watch) {
  const session = watch?.session;
  $('watch-session').hidden = !session;
  if (!session) return;
  $('session-title').textContent = session.title;
  const people = session.others.length ? `Вместе с ${session.others.join(', ')}` : 'В комнате';
  $('session-meta').textContent = session.paused ? `${people} · на паузе` : people;
  $('session-time').textContent = time(session.position);
}
$('session-open').onclick = async () => {
  try { error(''); await api.watchAccept(); }
  catch (e) { error(humanMessage(e)); }
};
let lastWatch = null;
$('offer-accept').onclick = async () => {
  offerBusy = true; renderOffer(lastWatch);
  try { error(''); await api.watchAccept(); }
  catch (e) { error(humanMessage(e)); }
  finally { offerBusy = false; renderOffer(lastWatch); }
};
$('offer-dismiss').onclick = () => api.watchDismiss().catch((e) => error(humanMessage(e)));
api.watchState().then((w) => { lastWatch = w; renderOffer(w); renderSession(w); }).catch(() => {});
api.subscribe((next) => {
  if (next.watch) { lastWatch = next.watch; renderOffer(next.watch); renderSession(next.watch); }
  // Watch updates are partial; they must not erase queue/settings state.
  if (!next.items) return;
  state = { ...state, ...next };
  renderQueue();
});
api
  .snapshot()
  .then((next) => {
    state = next;
    renderQueue();
  })
  .catch(error);

try {
  const saved = localStorage.getItem("searchSite");
  if (saved && /^https?:$/.test(new URL(saved).protocol))
    searchSite = new URL(saved).origin;
  $("query").value = localStorage.getItem("lastQuery") ?? "";
  $("query").oninput();
} catch {}
