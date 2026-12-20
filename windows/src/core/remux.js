import { spawn } from "node:child_process";
import { stat, rm } from "node:fs/promises";
import path from "node:path";
import { CoreError, checkAbort, abortError } from "./util.js";

export function remuxArguments(source, destination, { audio, format = "mp4", duration } = {}) {
  if (![source, destination, ...(audio ? [audio] : [])].every((file) =>
    typeof file === "string" && path.isAbsolute(file) && !file.includes("\0")))
    throw new CoreError("FFmpeg принимает только локальные файлы.");
  if (!["mp4", "ts"].includes(format)) throw new CoreError("Некорректный формат видео.");
  const input = (file) => ["-protocol_whitelist", "file", "-f", "mpegts", "-i", file];
  const audioEnd = Number.isFinite(duration) && duration > 0 ? `+gte(pts*tb,${duration})` : "";
  return [
    "-hide_banner", "-loglevel", "error", "-nostdin", "-n",
    ...(audio ? ["-copyts", "-start_at_zero"] : []),
    ...input(source),
    // The media tracks use the same MPEG-TS clock. Preserve their relative
    // timestamps, then drop audio outside the selected video window. An output
    // seek here could drop the first video GOP (its DTS precedes its PTS).
    ...(audio ? ["-isync", "0", ...input(audio)] : []),
    "-map", "0:v:0", "-map", audio ? "1:a:0" : "0:a?", "-c", "copy",
    ...(audio ? ["-bsf:a", `noise=drop='lt(pts*tb,0)${audioEnd}'`, "-abort_on", "empty_output_stream"] : []),
    ...(format === "mp4" ? ["-movflags", "+faststart"] : []),
    "-progress", "pipe:1", "-f", format === "mp4" ? "mp4" : "mpegts", destination,
  ];
}

export async function remux(
  source,
  destination,
  {
    ffmpegPath,
    signal,
    duration,
    audio,
    format = "mp4",
    onProgress = () => {},
    maxBytes = 128 * 1024 ** 3,
    timeout = 3600000,
  } = {},
) {
  checkAbort(signal);
  if (!ffmpegPath || !path.isAbsolute(ffmpegPath))
    throw new CoreError(audio
      ? "FFmpeg не найден в комплекте приложения. Без него нельзя объединить видео и звук."
      : "FFmpeg не найден в комплекте приложения. Видео можно сохранить в TS.");
  const label = format.toUpperCase();
  const args = remuxArguments(source, destination, { audio, format, duration });
  let child,
    timer,
    monitor,
    killTimer,
    failure,
    stderr = "",
    progressTail = "";
  const terminate = (error) => {
    failure ??= error;
    if (!child || child.exitCode !== null) return;
    child.kill("SIGTERM");
    killTimer ??= setTimeout(() => child.kill("SIGKILL"), 2000);
  };
  const aborted = () => terminate(signal.reason ?? abortError());
  try {
    await new Promise((resolve, reject) => {
      child = spawn(ffmpegPath, args, {
        shell: false,
        windowsHide: true,
        stdio: ["ignore", "pipe", "pipe"],
      });
      child.on("error", (error) => {
        failure ??= new CoreError("Не удалось запустить FFmpeg.", {
          cause: error,
        });
      });
      child.stderr.on("data", (chunk) => {
        stderr = (stderr + chunk.toString("utf8")).slice(-32768);
      });
      child.stdout.on("data", (chunk) => {
        progressTail = (progressTail + chunk.toString("utf8")).slice(-8192);
        const lines = progressTail.split("\n");
        progressTail = lines.pop();
        for (const line of lines) {
          const match = /^out_time_us=(\d+)$/.exec(line.trim());
          if (match && duration > 0)
            onProgress(Math.min(1, Number(match[1]) / 1000000 / duration));
        }
      });
      child.on("close", (code) =>
        failure
          ? reject(failure)
          : code === 0
            ? resolve()
            : reject(
                new CoreError(
                  `FFmpeg не смог создать ${label} (${code}). ${stderr.trim().slice(-1000)}`,
                ),
              ),
      );
      signal?.addEventListener("abort", aborted, { once: true });
      if (signal?.aborted) aborted();
      timer = setTimeout(
        () => terminate(new CoreError(`Превышено время обработки ${label}.`)),
        timeout,
      );
      let checking = false;
      monitor = setInterval(async () => {
        if (checking) return;
        checking = true;
        try {
          if ((await stat(destination)).size > maxBytes)
            terminate(new CoreError(`${label} превышает бюджет размера файла.`));
        } catch (error) {
          if (error.code !== "ENOENT") terminate(error);
        } finally {
          checking = false;
        }
      }, 500);
    });
    checkAbort(signal);
    const info = await stat(destination);
    if (!info.size || info.size > maxBytes)
      throw new CoreError("FFmpeg создал пустой или слишком большой файл.");
    return destination;
  } catch (error) {
    await rm(destination, { force: true });
    throw error;
  } finally {
    clearTimeout(timer);
    clearTimeout(killTimer);
    clearInterval(monitor);
    signal?.removeEventListener("abort", aborted);
  }
}
