import { open, mkdir, rm } from "node:fs/promises";
import path from "node:path";
import { createHash } from "node:crypto";
import { HTTPClient } from "./http.js";
import { CoreError, checkAbort, clamp, sizeOf } from "./util.js";

const unsupported = (message) =>
  new CoreError(message, { recovery: "unavailable" });
function lines(text) {
  const result = String(text)
    .replace(/^\uFEFF/, "")
    .split(/\r?\n|\r/)
    .map((v) => v.trim())
    .filter(Boolean);
  if (result[0] !== "#EXTM3U")
    throw unsupported("Сервер не вернул HLS-плейлист.");
  return result;
}
function uri(value, base) {
  const url = new URL(value, base);
  if (
    !["https:", "http:"].includes(url.protocol) ||
    url.username ||
    url.password
  )
    throw unsupported("Неподдерживаемый адрес сегмента HLS.");
  return url.href;
}
export function attributes(line) {
  const result = {};
  for (const match of line
    .slice(line.indexOf(":") + 1)
    .matchAll(/([A-Z0-9-]+)=("[^"]*"|[^,]*)/g))
    result[match[1]] = match[2].replace(/^"|"$/g, "");
  return result;
}
export function parseQualities(text, base, { audio } = {}) {
  const content = lines(text);
  const separate = audio !== undefined;
  const missingAudio = () => unsupported("Выбранная аудиодорожка HLS недоступна.");
  if (!content.some((line) => line.startsWith("#EXT-X-STREAM-INF:"))) {
    if (separate) throw missingAudio();
    parseMedia(text, base);
    return [{ url: uri(base), width: 0, height: 0, bandwidth: 0 }];
  }
  let pending = null, group;
  const renditions = [];
  const result = [];
  for (const line of content) {
    if (
      /^#EXT-X-(SESSION-KEY|I-FRAMES-ONLY|DEFINE|CONTENT-STEERING):?/.test(line)
    )
      throw unsupported("Неподдерживаемый формат master HLS.");
    if (separate && line.startsWith("#EXT-X-MEDIA:")) {
      const track = attributes(line);
      if (track.TYPE === "AUDIO") renditions.push(track);
    } else if (line.startsWith("#EXT-X-STREAM-INF:")) {
      if (pending)
        throw unsupported("В master-плейлисте пропущена ссылка на качество.");
      pending = attributes(line);
      if (pending.VIDEO || (!separate && pending.AUDIO))
        throw unsupported(
          "HLS с отдельным аудио/видео пока не поддерживается.",
        );
    } else if (!line.startsWith("#")) {
      if (!pending) throw unsupported("Некорректный master-плейлист.");
      const attributes = pending;
      pending = null;
      if (separate) {
        if (!attributes.AUDIO) continue;
        group ??= attributes.AUDIO;
        if (attributes.AUDIO !== group) continue;
      }
      const dimensions = /^(\d+)x(\d+)$/.exec(attributes.RESOLUTION || "0x0");
      const bandwidth = Number(attributes.BANDWIDTH || 0);
      if (!dimensions || !Number.isSafeInteger(bandwidth) || bandwidth < 0)
        throw unsupported("Некорректные параметры качества HLS.");
      result.push({
        url: uri(line, base),
        width: Number(dimensions[1]),
        height: Number(dimensions[2]),
        bandwidth,
        ...(separate && attributes.CODECS ? { codecs: attributes.CODECS } : {}),
      });
    }
  }
  if (pending || !result.length)
    throw unsupported("В плеере не найдены качества видео.");
  result.sort((a, b) => b.height - a.height || b.bandwidth - a.bandwidth);
  if (!separate) return result;
  const rendition = renditions.find((track) => {
    const number = /(\d+)$/.exec(track.NAME ?? "")?.[1];
    return track["GROUP-ID"] === group && number !== undefined && Number(number) === audio && track.URI;
  });
  if (!rendition) throw missingAudio();
  const audioURL = uri(rendition.URI, base);
  const seen = new Set();
  return result.flatMap((quality) => {
    const resolution = `${quality.width}x${quality.height}`;
    if (seen.has(resolution)) return [];
    seen.add(resolution);
    return [{ ...quality, audioURL }];
  });
}
export function parseMedia(text, base) {
  const content = lines(text);
  if (!content.includes("#EXT-X-ENDLIST"))
    throw unsupported(
      "Прямые эфиры и незавершённые HLS-плейлисты не поддерживаются.",
    );
  let duration = null,
    ended = false;
  const segments = [];
  for (const line of content.slice(1)) {
    if (ended) throw unsupported("Данные после конца HLS-плейлиста.");
    if (line.startsWith("#EXT-X-KEY:") && attributes(line).METHOD !== "NONE")
      throw unsupported("Зашифрованный HLS/DRM не поддерживается.");
    if (
      /^#EXT-X-(?:MAP:|BYTERANGE:|DISCONTINUITY(?:$|:|-)|GAP(?:$|:)|STREAM-INF:|I-FRAMES-ONLY|PART(?:$|:|-)|PRELOAD-HINT:|SKIP:|DEFINE:|SESSION-KEY:)/.test(
        line,
      )
    )
      throw unsupported(
        "Этот формат HLS требует отдельной обработки и не поддерживается.",
      );
    if (line === "#EXT-X-ENDLIST") {
      ended = true;
      continue;
    }
    if (line.startsWith("#EXTINF:")) {
      const value = Number(line.slice(8).split(",")[0]);
      if (duration !== null || !Number.isFinite(value) || value <= 0)
        throw unsupported("Некорректная длительность сегмента HLS.");
      duration = value;
    } else if (!line.startsWith("#")) {
      if (duration === null)
        throw unsupported("В HLS пропущена длительность сегмента.");
      segments.push({ url: uri(line, base), duration });
      duration = null;
    }
  }
  if (duration !== null || !segments.length || segments.length > 100000)
    throw unsupported(
      "HLS-плейлист пуст, слишком велик или получен не полностью.",
    );
  const total = segments.reduce((sum, segment) => sum + segment.duration, 0);
  if (!Number.isFinite(total))
    throw unsupported("Некорректная длительность HLS.");
  return {
    segments,
    duration: total,
    fingerprint: playlistFingerprint(segments),
  };
}
export function playlistFingerprint(segments) {
  // Do not include volatile CDN host, directory tokens or signed query strings.
  const hash = createHash("sha256");
  for (const segment of segments)
    hash.update(
      `${new URL(segment.url).pathname.split("/").pop()}|${segment.duration};`,
    );
  return `${segments.length}-${hash.digest("hex")}`;
}
export function segmentAt(playlist, time = 0) {
  let start = 0;
  for (let index = 0; index < playlist.segments.length; index++) {
    if (time < start + playlist.segments[index].duration)
      return { index, start };
    start += playlist.segments[index].duration;
  }
  return {
    index: playlist.segments.length - 1,
    start: start - playlist.segments.at(-1).duration,
  };
}
export async function validateTransportStream(file) {
  const handle = await open(file, "r");
  try {
    const buffer = Buffer.alloc(564);
    const { bytesRead } = await handle.read(buffer);
    const size = (await handle.stat()).size;
    if (
      bytesRead < 376 ||
      buffer[0] !== 0x47 ||
      buffer[188] !== 0x47 ||
      size % 188 !== 0
    )
      throw unsupported(
        "Сегмент не является MPEG-TS видео. Файл не сохранён как завершённый.",
      );
  } finally {
    await handle.close();
  }
}
async function append(source, writer, limit) {
  const reader = await open(source, "r");
  const buffer = Buffer.alloc(1024 * 1024);
  let total = 0;
  try {
    while (true) {
      const { bytesRead } = await reader.read(buffer);
      if (!bytesRead) break;
      total += bytesRead;
      if (total > limit)
        throw unsupported("Видео превышает бюджет размера файла.");
      let offset = 0;
      while (offset < bytesRead)
        offset += (await writer.write(buffer, offset, bytesRead - offset))
          .bytesWritten;
    }
    return total;
  } finally {
    await reader.close();
  }
}
export class HLSDownloader {
  constructor({
    http = new HTTPClient(),
    maxVideoBytes = 128 * 1024 ** 3,
  } = {}) {
    this.http = http;
    this.maxVideoBytes = maxVideoBytes;
  }
  async playlist(url, { referer, signal }) {
    const document = await this.http.document(url, { referer, signal });
    return parseMedia(document.text, document.url);
  }
  async downloadTracks({ quality, audioPartial, audioResume, onProgress = async () => {}, ...options }) {
    // Find the actual video boundary before downloading. Audio segments may have
    // entirely different durations: keep the segment covering that boundary.
    const video = await this.playlist(quality.url, options);
    const audio = await this.playlist(quality.audioURL, options);
    const { start } = segmentAt(video, options.startTime || 0);
    const audioStart = segmentAt(audio, start).start;
    const audioDuration = audio.duration - audioStart;
    const totalDuration = video.duration - start + audioDuration;
    const result = await this.download({
      ...options,
      partial: audioPartial,
      playlist: audio,
      resume: audioResume,
      startTime: start,
      onProgress: (progress) => onProgress({
        ...progress,
        track: "audio",
        actualStart: start,
        bytesDone: (options.resume?.bytesDone ?? 0) + progress.bytesDone,
        estimatedBytes: null,
        progress: progress.durationDone / totalDuration,
      }),
    });
    return this.download({
      ...options,
      playlist: video,
      maxBytes: this.maxVideoBytes - result.bytesDone,
      onProgress: (progress) => onProgress({
        ...progress,
        bytesDone: result.bytesDone + progress.bytesDone,
        estimatedBytes: progress.estimatedBytes === null ? null : result.bytesDone + progress.estimatedBytes,
        progress: Math.min(1, (audioDuration + progress.durationDone) / totalDuration),
      }),
    });
  }
  async download({
    quality,
    referer,
    partial,
    scratchDirectory,
    resume = null,
    parallelism = 4,
    requestBudget,
    startTime = 0,
    signal,
    maxBytes = this.maxVideoBytes,
    playlist,
    onProgress = async () => {},
  }) {
    playlist ??= await this.playlist(quality.url, { referer, signal });
    const first = segmentAt(playlist, Math.max(0, startTime || 0));
    const totalDuration = playlist.duration - first.start;
    await mkdir(path.dirname(partial), { recursive: true });
    await mkdir(scratchDirectory, { recursive: true });
    let start = first.index,
      bytesDone = 0;
    const existing = await sizeOf(partial);
    if (
      resume &&
      resume.fingerprint === playlist.fingerprint &&
      (resume.firstIndex ?? first.index) === first.index &&
      Number.isInteger(resume.segmentsDone) &&
      resume.segmentsDone >= first.index &&
      resume.segmentsDone <= playlist.segments.length &&
      Number.isSafeInteger(resume.bytesDone) &&
      resume.bytesDone >= 0 &&
      resume.bytesDone <= maxBytes &&
      existing >= resume.bytesDone &&
      existing !== null
    ) {
      start = resume.segmentsDone;
      bytesDone = resume.bytesDone;
    }
    const writer = await open(partial, bytesDone ? "r+" : "w", 0o600);
    const controller = new AbortController();
    const combined = signal
      ? AbortSignal.any([signal, controller.signal])
      : controller.signal;
    const running = new Map(),
      ready = new Map();
    let next = start,
      appended = start,
      durationDone = playlist.segments
        .slice(first.index, start)
        .reduce((sum, s) => sum + s.duration, 0);
    const budget = () =>
      clamp(
        typeof requestBudget === "function"
          ? requestBudget()
          : (requestBudget?.value ?? parallelism),
        1,
        16,
      );
    // Flushing the growing partial after every 2-second segment is what made Windows downloads
    // crawl: NTFS FlushFileBuffers costs milliseconds each and the append loop is serial. The
    // checkpoint itself can still be logical (the file is written before it is reported); if a
    // power loss leaves fewer bytes than the checkpoint, resume detects that and starts over.
    // Sync every few seconds, and once more before returning.
    const SYNC_INTERVAL_MS = 4000;
    let syncedAt = performance.now();
    const report = async (force = false) => {
      if (force || performance.now() - syncedAt >= SYNC_INTERVAL_MS) {
        await writer.sync();
        syncedAt = performance.now();
      }
      await onProgress({
        segmentsDone: appended,
        segmentCount: playlist.segments.length,
        bytesDone,
        durationDone,
        totalDuration,
        actualStart: first.start,
        progress: Math.min(1, durationDone / totalDuration),
        estimatedBytes:
          durationDone > 0
            ? Math.round((bytesDone / durationDone) * totalDuration)
            : null,
        resume: {
          fingerprint: playlist.fingerprint,
          firstIndex: first.index,
          segmentsDone: appended,
          bytesDone,
        },
      });
    };
    try {
      await writer.truncate(bytesDone);
      // Explicit position avoids r+ restarting at zero after truncate.
      let position = bytesDone;
      const positionedWriter = {
        write: async (buffer, offset, length) => {
          const result = await writer.write(buffer, offset, length, position);
          position += result.bytesWritten;
          return result;
        },
      };
      await report();
      const launch = () => {
        const limit = budget();
        while (
          running.size < limit &&
          next < playlist.segments.length &&
          next < appended + limit * 3
        ) {
          const index = next++,
            target = path.join(scratchDirectory, `${index}.ts`);
          // Catch inside each promise: cancellation/failure always drains all
          // requests before deleting scratch or permitting a restart of the job.
          const task = (async () => {
            try {
              await this.http.segment(playlist.segments[index].url, target, {
                referer,
                signal: combined,
              });
              await validateTransportStream(target);
              return { index, target };
            } catch (error) {
              return { index, error };
            }
          })();
          running.set(index, task);
        }
      };
      launch();
      while (running.size) {
        checkAbort(combined);
        const result = await Promise.race(running.values());
        running.delete(result.index);
        if (result.error) throw result.error;
        ready.set(result.index, result.target);
        while (ready.has(appended)) {
          checkAbort(combined);
          const file = ready.get(appended);
          bytesDone += await append(
            file,
            positionedWriter,
            maxBytes - bytesDone,
          );
          await rm(file);
          ready.delete(appended);
          durationDone += playlist.segments[appended].duration;
          appended++;
          await report();
        }
        launch();
      }
      checkAbort(combined);
      await writer.sync();
      return { ...playlist, actualStart: first.start, bytesDone };
    } finally {
      controller.abort();
      await Promise.allSettled(running.values());
      try {
        await writer.close();
      } finally {
        await rm(scratchDirectory, { recursive: true, force: true });
      }
    }
  }
}
export const HLSParser = {
  attributes,
  qualities: parseQualities,
  media: parseMedia,
};
