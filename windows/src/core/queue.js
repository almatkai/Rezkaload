import { EventEmitter } from "node:events";
import { readFile, mkdir, rm, access, lstat, open } from "node:fs/promises";
import path from "node:path";
import { randomUUID } from "node:crypto";
import { Provider } from "./provider.js";
import { HTTPClient } from "./http.js";
import { HLSDownloader } from "./hls.js";
import { remux } from "./remux.js";
import {
  normalizeSpec,
  resolveVoice,
  chooseQuality,
  displayName,
  outputLocation,
  clock,
  TransferMeter,
} from "./planning.js";
import { toSRT, decodeSubtitles } from "./subtitles.js";
import {
  CoreError,
  abortError,
  checkAbort,
  clamp,
  atomicJSON,
  directoryUsage,
  sizeOf,
  publish,
  safeFilename,
  webURL,
} from "./util.js";

const STATUSES = new Set([
  "queued",
  "downloading",
  "paused",
  "completed",
  "failed",
  "cancelled",
  "streamed",
]);
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const FINISHED = new Set(["completed", "failed", "cancelled", "streamed"]);
const clone = (value) => structuredClone(value);
function absoluteDirectory(value) {
  if (
    typeof value !== "string" ||
    !path.isAbsolute(value) ||
    value.includes("\0")
  )
    throw new CoreError("Выберите абсолютный путь папки сохранения.");
  return path.resolve(value);
}
function settingsPatch(patch, old) {
  if (!patch || typeof patch !== "object" || Array.isArray(patch))
    throw new CoreError("Некорректные настройки.");
  const next = { ...old };
  const known = new Set([
    "directory",
    "concurrentDownloads",
    "parallelism",
    "format",
    "seriesFolders",
    "notifications",
    "autoUpdates",
    "subtitles",
  ]);
  for (const key of Object.keys(patch)) {
    if (!known.has(key)) throw new CoreError(`Неизвестная настройка: ${key}`);
    const value = patch[key];
    if (key === "directory") next[key] = absoluteDirectory(value);
    else if (key === "concurrentDownloads" || key === "parallelism") {
      if (!Number.isFinite(value))
        throw new CoreError("Некорректное число потоков.");
      next[key] = clamp(value, 1, key === "concurrentDownloads" ? 4 : 16);
    } else if (key === "format") {
      if (!["mp4", "ts"].includes(value))
        throw new CoreError("Выберите MP4 или TS.");
      next[key] = value;
    } else {
      if (typeof value !== "boolean")
        throw new CoreError("Некорректное значение настройки.");
      next[key] = value;
    }
  }
  return next;
}

export class DownloadQueue extends EventEmitter {
  constructor({
    dataDir,
    defaultDirectory,
    ffmpegPath,
    provider,
    http,
    downloader,
    remuxer = remux,
    maxVideoBytes = 128 * 1024 ** 3,
  } = {}) {
    super();
    this.dataDir = absoluteDirectory(dataDir);
    this.cacheDir = path.join(this.dataDir, "cache");
    this.stateFile = path.join(this.dataDir, "queue.json");
    this.ffmpegPath = ffmpegPath;
    this.http = http ?? provider?.http ?? new HTTPClient();
    this.provider = provider ?? new Provider({ http: this.http });
    this.downloader =
      downloader ?? new HLSDownloader({ http: this.http, maxVideoBytes });
    this.remuxer = remuxer;
    this.maxVideoBytes = maxVideoBytes;
    this.settings = {
      directory: absoluteDirectory(defaultDirectory),
      concurrentDownloads: 2,
      parallelism: 4,
      format: "mp4",
      seriesFolders: true,
      notifications: true,
      autoUpdates: true,
      subtitles: true,
    };
    this.items = [];
    this.cacheBytes = 0;
    this.cacheWarning = null;
    this.active = new Map();
    this.initialized = false;
    this.closing = false;
    this.suspended = 0;
    this.saveChain = Promise.resolve();
    this.commandChain = Promise.resolve();
  }
  async init() {
    if (this.initialized) return this.snapshot();
    await mkdir(this.cacheDir, { recursive: true });
    try {
      const stateSize = await sizeOf(this.stateFile);
      if (stateSize > 16 * 1024 * 1024)
        throw new CoreError("Файл очереди превышает бюджет размера.");
      if (stateSize !== null) {
        const stored = JSON.parse(await readFile(this.stateFile, "utf8"));
        if (
          stored.version !== 1 ||
          !Array.isArray(stored.items) ||
          stored.items.length > 10000
        )
          throw new CoreError("Неподдерживаемый формат сохранённой очереди.");
        this.settings = settingsPatch(stored.settings || {}, this.settings);
        const ids = new Set();
        this.items = stored.items.map((item) => {
          if (
            !item ||
            !UUID.test(item.id) ||
            ids.has(item.id) ||
            !STATUSES.has(item.status)
          )
            throw new CoreError("Повреждённая запись очереди.");
          ids.add(item.id);
          item.spec = normalizeSpec(item.spec);
          item.directory = absoluteDirectory(item.directory);
          item.parallelism =
            item.parallelism == null ? null : clamp(item.parallelism, 1, 16);
          item.status = item.status === "downloading" ? "queued" : item.status;
          item.speed = null;
          item.remainingSeconds = null;
          item.stage =
            item.status === "paused"
              ? "Приостановлено после перезапуска"
              : item.stage;
          item.sidecars = Array.isArray(item.sidecars)
            ? item.sidecars.filter(
                (file) => typeof file === "string" && path.isAbsolute(file),
              )
            : [];
          return item;
        });
        for (const [host, mirror] of Object.entries(stored.mirrors || {})) {
          if (
            /^[a-z0-9.-]+$/i.test(host) &&
            typeof mirror === "string" &&
            /^[a-z0-9.-]+$/i.test(mirror)
          )
            this.provider.mirrors?.set(host, mirror);
        }
        for (const item of this.items) {
          if (
            item.status === "completed" &&
            (!item.filePath || (await sizeOf(item.filePath)) === null)
          ) {
            item.status = "failed";
            item.errorMessage = "Готовый файл больше не найден.";
            item.recovery = "restartRequired";
            item.filePath = null;
          }
          const files = this.files(item);
          const separate = Boolean(item.audioResume);
          for (const [field, file] of [["resume", files.partial], ["audioResume", files.audio]]) {
            if (!item[field]) continue;
            const size = await sizeOf(file);
            if (size === null || size < item[field].bytesDone) {
              item[field] = null;
              if (!separate) item.recovery = "restartRequired";
              item.note = separate ? "Часть временных данных недоступна и будет загружена заново."
                : "Временные данные недоступны. Загрузка начнётся заново.";
            }
          }
          // Scratch is never a checkpoint: only ordered, fsynced partial bytes
          // and the atomically saved resume object can survive a restart.
          await rm(this.files(item).scratch, { recursive: true, force: true });
        }
      }
    } catch (error) {
      // Never silently replace a corrupt/inaccessible history with an empty one.
      this.cacheWarning = `Не удалось прочитать очередь: ${error.message}`;
      this.emit("warning", this.cacheWarning);
      throw error;
    }
    this.initialized = true;
    await this.refreshUsage();
    await this.save();
    this.changed();
    this.pump();
    return this.snapshot();
  }
  snapshot() {
    return clone({
      items: this.items,
      settings: this.settings,
      cacheBytes: this.cacheBytes,
      cacheWarning: this.cacheWarning,
    });
  }
  changed(progress = false) {
    if (progress && Date.now() - (this.lastChange ?? 0) < 500) {
      if (!this.progressTimer) this.progressTimer = setTimeout(() => {
        this.progressTimer = null;
        this.changed();
      }, 500 - (Date.now() - this.lastChange));
      return;
    }
    clearTimeout(this.progressTimer);
    this.progressTimer = null;
    this.lastChange = Date.now();
    this.emit("change", this.snapshot());
  }
  warning(message) {
    this.emit("warning", message);
  }
  files(item) {
    const location = outputLocation(item.spec),
      directory = path.join(item.directory, ...location.folders);
    return {
      directory,
      name: location.name,
      partial: path.join(directory, `.rezkaload-${item.id}.ts.partial`),
      audio: path.join(directory, `.rezkaload-${item.id}.audio.ts.partial`),
      muxed: path.join(directory, `.rezkaload-${item.id}.${item.spec.format === "ts" ? "muxed.ts" : "mp4"}.partial`),
      scratch: path.join(this.cacheDir, item.id),
    };
  }
  save() {
    const state = {
      version: 1,
      items: clone(this.items),
      settings: clone(this.settings),
      mirrors: Object.fromEntries(this.provider.mirrors ?? []),
    };
    const pending = this.saveChain.then(() =>
      atomicJSON(this.stateFile, state),
    );
    this.saveChain = pending.catch(() => {});
    return pending;
  }
  command(operation) {
    const pending = this.commandChain.then(async () => {
      if (!this.initialized || this.closing)
        throw new CoreError("Очередь не готова или завершает работу.");
      this.suspended++;
      try {
        return await operation();
      } finally {
        this.suspended--;
        this.pump();
      }
    });
    this.commandChain = pending.catch(() => {});
    return pending;
  }
  item(id) {
    const item = this.items.find((entry) => entry.id === id);
    if (!item) throw new CoreError("Загрузка не найдена.");
    return item;
  }
  async refreshUsage() {
    try {
      let size = await directoryUsage(this.cacheDir);
      for (const item of this.items) {
        if (['completed', 'streamed'].includes(item.status)) continue;
        const files = this.files(item);
        for (const file of [files.partial, files.audio, files.muxed])
          size += (await sizeOf(file)) ?? 0;
      }
      this.cacheBytes = size;
      this.cacheWarning = null;
    } catch (error) {
      // A permission failure is not zero bytes. Preserve last successful value.
      this.cacheWarning = `Размер кеша недоступен: ${error.message}`;
    }
  }
  enqueue(specs, directory) {
    return this.command(async () => {
      if (
        !Array.isArray(specs) ||
        !specs.length ||
        this.items.length + specs.length > 10000
      )
        throw new CoreError("Выберите от 1 до 10000 видео.");
      const target = absoluteDirectory(directory ?? this.settings.directory);
      const normalized = specs.map((spec) =>
        normalizeSpec({
          format: this.settings.format,
          seriesFolders: this.settings.seriesFolders,
          subtitles: this.settings.subtitles,
          ...spec,
        }),
      );
      const added = normalized.map((spec) => ({
        id: randomUUID(),
        spec,
        movieName: displayName(spec),
        status: "queued",
        progress: 0,
        filePath: null,
        directory: target,
        stage: "В очереди",
        bytesDone: 0,
        estimatedBytes: null,
        speed: null,
        remainingSeconds: null,
        errorMessage: null,
        note: null,
        watched: false,
        parallelism: null,
        resume: null,
        recovery: null,
        playbackPosition: 0,
        playbackDuration: null,
        downloadedDate: null,
        sidecars: [],
      }));
      const previous = this.items;
      this.items = [...this.items, ...added];
      try {
        await this.save();
      } catch (error) {
        this.items = previous;
        throw error;
      }
      this.changed();
      return clone(added);
    });
  }
  recordStream(spec, source = {}) {
    return this.command(async () => {
      const sourceURL = source.url ? webURL(source.url) : null;
      const referer = source.referer ? webURL(source.referer) : null;
      const previous = [...this.items];
      const normalized = normalizeSpec({
        format: this.settings.format,
        seriesFolders: this.settings.seriesFolders,
        subtitles: this.settings.subtitles,
        ...spec,
      });
      const identity = (value) =>
        JSON.stringify([value.pageURL, value.folderTitles, value.voiceTitle]);
      let item = this.items.find(
        (entry) =>
          entry.status === "streamed" &&
          identity(entry.spec) === identity(normalized),
      );
      if (!item) {
        if (this.items.length >= 10000)
          throw new CoreError(
            "Достигнут лимит истории. Очистите старые записи.",
          );
        item = {
          id: randomUUID(),
          spec: normalized,
          movieName: displayName(normalized),
          status: "streamed",
          progress: 0,
          filePath: null,
          directory: this.settings.directory,
          stage: "Онлайн-просмотр",
          bytesDone: 0,
          estimatedBytes: null,
          speed: null,
          remainingSeconds: null,
          errorMessage: null,
          note: null,
          watched: false,
          parallelism: null,
          resume: null,
          recovery: null,
          playbackPosition: 0,
          playbackDuration: null,
          downloadedDate: null,
          sidecars: [],
        };
        this.items.unshift(item);
      } else {
        const index = this.items.indexOf(item);
        item = {
          ...item,
          spec: normalized,
          movieName: displayName(normalized),
        };
        this.items[index] = item;
      }
      if (source.audioURL) {
        // A cached one-URL hint would reopen the picture without the chosen voice.
        // Re-resolve both signed URLs together when this history row is opened.
        delete item.url;
        delete item.referer;
        delete item.subtitles;
      } else {
        if (sourceURL) item.url = sourceURL;
        if (referer) item.referer = referer;
        if (Array.isArray(source.subtitles)) item.subtitles = clone(source.subtitles);
      }
      if (Number.isFinite(source.duration) && source.duration > 0)
        item.playbackDuration = source.duration;
      item.lastPlayedDate = new Date().toISOString();
      try {
        await this.save();
      } catch (error) {
        this.items = previous;
        throw error;
      }
      this.changed();
      return clone(item);
    });
  }
  async interrupt(item, desired) {
    const job = this.active.get(item.id);
    // A published video is terminal even while optional subtitle requests drain.
    if (item.status !== "completed") item.status = desired;
    item.speed = null;
    item.remainingSeconds = null;
    if (job) {
      job.desired = desired;
      job.controller.abort(abortError());
      await job.promise;
    }
  }
  pause(id) {
    return this.command(async () => {
      const item = this.item(id);
      if (!["queued", "downloading"].includes(item.status)) return;
      await this.interrupt(item, "paused");
      if (item.status !== "completed") item.stage = "Приостановлено";
      await this.save();
      await this.refreshUsage();
      this.changed();
    });
  }
  resume(id) {
    return this.command(async () => {
      const item = this.item(id);
      if (!["paused", "failed", "cancelled"].includes(item.status)) return;
      if (item.recovery === "unavailable")
        throw new CoreError(
          "Серия или озвучка недоступна. Откройте карточку заново.",
        );
      if (item.recovery === "restartRequired") {
        await this.cleanup(item);
        item.resume = null;
        item.audioResume = null;
        item.progress = 0;
        item.bytesDone = 0;
      }
      item.status = "queued";
      item.stage = "В очереди";
      item.errorMessage = null;
      item.recovery = null;
      await this.save();
      this.changed();
    });
  }
  stop(id) {
    return this.command(async () => {
      const item = this.item(id);
      if (item.status === "completed" || item.status === "streamed") return;
      await this.interrupt(item, "cancelled");
      if (item.status !== "completed") item.stage = "Остановлено";
      // Stop is a durable, non-running state, not deletion. Keep its checkpoint;
      // only explicit removal/history cleanup discards this item's partial.
      await this.save();
      await this.refreshUsage();
      this.changed();
    });
  }
  prioritize(id) {
    return this.command(async () => {
      const item = this.item(id);
      if (["completed", "streamed"].includes(item.status)) return;
      if (item.recovery === "unavailable")
        throw new CoreError("Источник недоступен. Откройте карточку заново.");
      if (item.recovery === "restartRequired") {
        await this.cleanup(item);
        item.resume = null;
        item.audioResume = null;
        item.progress = 0;
        item.bytesDone = 0;
        item.recovery = null;
      }
      const wasActive = this.active.has(id);
      this.items.splice(this.items.indexOf(item), 1);
      this.items.unshift(item);
      if (!wasActive) {
        item.status = "queued";
        item.stage = "В очереди";
        item.errorMessage = null;
        if (this.active.size >= this.settings.concurrentDownloads) {
          const victim = [...this.items]
            .reverse()
            .find((entry) => entry.id !== id && this.active.has(entry.id));
          if (victim) {
            await this.interrupt(victim, "queued");
            victim.stage = "В очереди";
          }
        }
      }
      await this.save();
      this.changed();
    });
  }
  move(id, delta) {
    return this.command(async () => {
      const item = this.item(id),
        index = this.items.indexOf(item),
        target = clamp(
          index + Math.trunc(Number(delta) || 0),
          0,
          this.items.length - 1,
        );
      this.items.splice(index, 1);
      this.items.splice(target, 0, item);
      await this.save();
      this.changed();
    });
  }
  setParallelism(id, value) {
    return this.command(async () => {
      if (value !== null && !Number.isFinite(value))
        throw new CoreError("Некорректное число потоков.");
      this.item(id).parallelism = value === null ? null : clamp(value, 1, 16);
      await this.save();
      this.changed();
    });
  }
  markWatched(ids, value) {
    return this.command(async () => {
      if (!Array.isArray(ids) || typeof value !== "boolean")
        throw new CoreError("Некорректный выбор.");
      const selected = ids.map((id) => this.item(id));
      for (const item of selected) item.watched = value;
      await this.save();
      this.changed();
    });
  }
  async cleanup(item) {
    const files = this.files(item);
    await rm(files.scratch, { recursive: true, force: true });
    for (const file of [files.partial, files.audio, files.muxed])
      await rm(file, { force: true });
  }
  remove(ids, { deleteFiles = false, trash } = {}) {
    return this.command(async () => {
      if (!Array.isArray(ids)) throw new CoreError("Некорректный выбор.");
      const selected = [...new Set(ids)].map((id) => this.item(id));
      if (deleteFiles && typeof trash !== "function")
        throw new CoreError(
          "Удаление готовых файлов требует системной Корзины.",
        );
      for (const item of selected) {
        await this.interrupt(
          item,
          item.status === "completed" ? "completed" : "cancelled",
        );
        await this.cleanup(item);
        if (deleteFiles && item.filePath) {
          for (const file of [item.filePath, ...item.sidecars]) {
            // Never unlink completed media; main's trash callback is mandatory.
            try {
              await access(file);
            } catch (error) {
              if (error.code === "ENOENT") continue;
              throw error;
            }
            await trash(file);
          }
        }
        this.items.splice(this.items.indexOf(item), 1);
      }
      await this.save();
      await this.refreshUsage();
      this.changed();
    });
  }
  clearHistory() {
    return this.command(async () => {
      const removed = this.items.filter((item) => FINISHED.has(item.status));
      for (const item of removed) {
        await this.interrupt(item, item.status);
        await this.cleanup(item);
      }
      const ids = new Set(removed.map((item) => item.id));
      this.items = this.items.filter((item) => !ids.has(item.id));
      await this.save();
      await this.refreshUsage();
      this.changed();
    });
  }
  updateSettings(patch) {
    return this.command(async () => {
      this.settings = settingsPatch(patch, this.settings);
      const running = [...this.items]
        .reverse()
        .filter((item) => this.active.has(item.id));
      for (
        let excess = running.length - this.settings.concurrentDownloads,
          index = 0;
        excess > 0;
        excess--, index++
      ) {
        await this.interrupt(running[index], "queued");
        running[index].stage = "В очереди";
      }
      await this.save();
      this.changed();
      return clone(this.settings);
    });
  }
  savePlayback(id, position, duration) {
    return this.command(async () => {
      if (
        !Number.isFinite(position) ||
        position < 0 ||
        (duration != null && (!Number.isFinite(duration) || duration < 0))
      )
        throw new CoreError("Некорректная позиция просмотра.");
      const item = this.item(id);
      item.playbackPosition = position;
      item.playbackDuration = duration > 0 ? duration : item.playbackDuration;
      if (
        item.playbackDuration > 0 &&
        position >= item.playbackDuration * 0.95
      ) {
        item.watched = true;
        item.playbackPosition = 0;
      }
      await this.save();
      this.changed();
    });
  }
  pump() {
    if (!this.initialized || this.closing || this.suspended) return;
    while (this.active.size < this.settings.concurrentDownloads) {
      const item = this.items.find(
        (entry) => entry.status === "queued" && !this.active.has(entry.id),
      );
      if (!item) break;
      const job = {
        controller: new AbortController(),
        desired: null,
        promise: null,
      };
      item.status = "downloading";
      item.stage = "Обновление источника";
      item.errorMessage = null;
      this.active.set(item.id, job);
      job.promise = Promise.resolve()
        .then(() => this.run(item, job))
        .catch((error) =>
          this.warning(
            `Не удалось сохранить состояние загрузки: ${error.message}`,
          ),
        )
        .finally(() => {
          this.active.delete(item.id);
          this.pump();
        });
    }
    this.changed();
  }
  async run(item, job) {
    const signal = job.controller.signal,
      files = this.files(item),
      meter = new TransferMeter();
    let separateAudio = Boolean(item.audioResume);
    try {
      await this.save();
      checkAbort(signal);
      await mkdir(files.directory, { recursive: true });
      await rm(files.muxed, { force: true });
      let source, playlist;
      for (let refresh = 0; refresh < 2; refresh++) {
        checkAbort(signal);
        try {
          item.stage = "Обновление источника";
          this.changed();
          const catalog = await this.provider.catalog(item.spec.pageURL, {
            signal,
          });
          separateAudio ||= Boolean(catalog.collaps);
          const voice = resolveVoice(catalog, item.spec);
          source = await this.provider.source(catalog, voice, { signal });
          const quality = chooseQuality(
            source.qualities,
            item.spec.qualityHeight,
          );
          if (quality.height !== item.spec.qualityHeight && quality.height > 0)
            item.note = `Доступно ${quality.height}p вместо ${item.spec.qualityHeight}p.`;
          if (separateAudio && !quality.audioURL)
            throw new CoreError("Выбранная озвучка недоступна.", { recovery: "unavailable" });
          separateAudio = Boolean(quality.audioURL);
          item.stage = separateAudio ? "Загрузка звука" : "Загрузка";
          const transfer = {
            quality,
            referer: source.referer,
            partial: files.partial,
            scratchDirectory: files.scratch,
            resume: item.resume,
            requestBudget: () => item.parallelism ?? this.settings.parallelism,
            startTime: item.spec.startTime,
            signal,
            onProgress: async (progress) => {
              checkAbort(signal);
              item.progress = separateAudio ? Math.max(item.progress, progress.progress) : progress.progress;
              item.bytesDone = progress.bytesDone;
              item.estimatedBytes = progress.estimatedBytes;
              if (progress.track === "audio") item.audioResume = progress.resume;
              else {
                item.resume = progress.resume;
                item.stage = separateAudio ? "Загрузка видео" : "Загрузка";
              }
              item.actualStart = progress.actualStart;
              item.recovery = null;
              item.speed = meter.add(progress.bytesDone);
              item.remainingSeconds =
                item.speed > 0 && progress.estimatedBytes
                  ? Math.max(
                      0,
                      (progress.estimatedBytes - progress.bytesDone) /
                        item.speed,
                    )
                  : null;
              // The downloader flushes the partial before handing over a durable checkpoint.
              // Rewriting the queue file (write + flush + rename) for every 2-second segment is
              // pure overhead on Windows, so persist it a few times a minute.
              const now = performance.now();
              if (
                !this.lastProgressSave ||
                now - this.lastProgressSave >= 2500
              ) {
                this.lastProgressSave = now;
                await this.save();
              }
              if (!this.lastUsageCheck || now - this.lastUsageCheck >= 10000) {
                this.lastUsageCheck = now;
                await this.refreshUsage();
              }
              this.changed(true);
            },
          };
          playlist = separateAudio
            ? await this.downloader.downloadTracks({ ...transfer, audioPartial: files.audio, audioResume: item.audioResume })
            : await this.downloader.download(transfer);
          break;
        } catch (error) {
          checkAbort(signal);
          if (refresh || ![403, 410].includes(error.status ?? error.code))
            throw error;
          // A refresh reuses each track only if its playlist and first segment agree.
          if (separateAudio) item.note = "Ссылка устарела. Источник обновляется один раз.";
          else {
            item.note = "Ссылка устарела. Источник обновляется один раз с начала.";
            item.resume = null;
            item.progress = 0;
            item.bytesDone = 0;
            await this.cleanup(item);
          }
          await this.save();
        }
      }
      checkAbort(signal);
      if (item.spec.startTime != null)
        item.note = [
          item.note,
          `Файл начинается с ${clock(playlist.actualStart)} (граница сегмента).`,
        ]
          .filter(Boolean)
          .join(" ");
      let output = files.partial,
        extension = "ts";
      if (item.spec.format === "mp4" || separateAudio) {
        item.stage = separateAudio ? "Объединение видео и звука" : "Создание MP4";
        this.changed();
        try {
          await this.remuxer(files.partial, files.muxed, {
            ffmpegPath: this.ffmpegPath,
            signal,
            duration: playlist.duration - playlist.actualStart,
            format: item.spec.format,
            audio: separateAudio ? files.audio : undefined,
            maxBytes: this.maxVideoBytes,
            onProgress: () => this.changed(true),
          });
          checkAbort(signal);
          output = files.muxed;
          extension = item.spec.format;
        } catch (error) {
          checkAbort(signal);
          await rm(files.muxed, { force: true });
          if (separateAudio) throw error; // Never publish the silent picture as a fallback.
          item.note = `MP4 не создан: ${error.message} Видео сохранено в TS.`;
          this.warning(item.note);
        }
      }
      item.stage = "Сохранение";
      checkAbort(signal);
      item.filePath = await publish(
        output,
        files.directory,
        files.name,
        extension,
        (message) => {
          item.note = [item.note, message].filter(Boolean).join(" ");
          this.warning(message);
        },
        signal,
      );
      // Commit publication immediately. Once a complete file exists, interruption
      // must not mark it cancelled or delete it with temporary data.
      item.status = "completed";
      item.progress = 1;
      item.downloadedDate = new Date().toISOString();
      item.resume = null;
      item.audioResume = null;
      item.recovery = null;
      item.playbackDuration = playlist.duration - playlist.actualStart;
      item.speed = null;
      item.remainingSeconds = null;
      item.stage = "Готово";
      await this.save();
      this.changed();
      if (
        item.spec.subtitles &&
        this.settings.subtitles &&
        source.subtitles?.length &&
        !signal.aborted
      ) {
        try {
          await this.saveSubtitles(item, source, playlist.actualStart, signal);
        } catch (error) {
          if (!signal.aborted) {
            item.note = [item.note, `Субтитры не сохранены: ${error.message}`]
              .filter(Boolean)
              .join(" ");
            this.warning(item.note);
          }
        }
      }
      await this.cleanup(item);
      await this.save();
      this.emit("completed", clone(item));
    } catch (error) {
      if (item.filePath && item.status === "completed") {
        // A subtitle/state/cleanup failure never invalidates published media.
        if (!signal.aborted) {
          item.note = [item.note, `Видео сохранено; ${error.message}`]
            .filter(Boolean)
            .join(" ");
          this.warning(item.note);
        }
      } else if (signal.aborted) {
        item.status = job.desired ?? "paused";
        item.stage =
          item.status === "queued"
            ? "В очереди"
            : item.status === "cancelled"
              ? "Остановлено"
              : "Приостановлено";
      } else {
        item.status = "failed";
        item.stage = "Ошибка";
        item.errorMessage = error.message;
        this.emit("failed", item, error);
        item.recovery =
          error.recovery ??
          (!separateAudio && [403, 410].includes(error.status ?? error.code)
            ? "restartRequired"
            : null);
      }
      item.speed = null;
      item.remainingSeconds = null;
      await this.save();
    } finally {
      if (item.status === "completed") {
        try {
          await this.cleanup(item);
        } catch (error) {
          this.warning(
            `Видео сохранено, но временные файлы не удалены: ${error.message}`,
          );
        }
      }
      await this.refreshUsage();
      this.changed();
    }
  }
  async saveSubtitles(item, source, shift, signal) {
    const stem = path.basename(item.filePath, path.extname(item.filePath)),
      directory = path.dirname(item.filePath);
    let failures = [];
    for (const track of source.subtitles.slice(0, 32)) {
      checkAbort(signal);
      let temporary;
      try {
        const document = await this.http.document(track.url, {
          referer: source.referer,
          signal,
          limit: 4 * 1024 * 1024,
        });
        const text = toSRT(decodeSubtitles(document.data), shift);
        if (!text) throw new CoreError(`Пустые субтитры «${track.label}».`);
        if (Buffer.byteLength(text) > 4 * 1024 * 1024)
          throw new CoreError("Субтитры превышают бюджет размера.");
        const fileStem = path
          .basename(new URL(track.url).pathname)
          .replace(/\.[^.]+$/, "");
        const code = /^[a-z]{2,3}$/i.test(fileStem)
          ? fileStem.toLowerCase()
          : safeFilename(track.label);
        temporary = path.join(
          directory,
          `.rezkaload-${item.id}-${randomUUID()}.subtitle.partial`,
        );
        const handle = await open(temporary, "wx", 0o600);
        try {
          await handle.writeFile(text);
          await handle.sync();
        } finally {
          await handle.close();
        }
        checkAbort(signal);
        // Hidden sidecars match the existing macOS convention, and no existing
        // user-created subtitle is ever overwritten.
        const file = await publish(
          temporary,
          directory,
          `.${stem}.${code}`,
          "srt",
          (message) => this.warning(message),
          signal,
        );
        item.sidecars.push(file);
        await this.save();
      } catch (error) {
        checkAbort(signal);
        failures.push(error.message);
      } finally {
        if (temporary) await rm(temporary, { force: true });
      }
    }
    if (failures.length) throw new CoreError(failures.join(" "));
  }
  async shutdown() {
    await this.commandChain;
    // init() failure must never let app teardown replace a corrupt history.
    if (!this.initialized) return;
    if (this.closing) {
      await Promise.allSettled(
        [...this.active.values()].map((job) => job.promise),
      );
      await this.saveChain;
      return;
    }
    this.closing = true;
    for (const [id, job] of this.active) {
      job.desired =
        this.item(id).status === "completed" ? "completed" : "queued";
      job.controller.abort(abortError());
    }
    await Promise.allSettled(
      [...this.active.values()].map((job) => job.promise),
    );
    await this.save();
    await this.refreshUsage();
    this.changed();
  }
}
