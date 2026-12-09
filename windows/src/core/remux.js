import { spawn } from "node:child_process";
import { stat, rm } from "node:fs/promises";
import path from "node:path";
import { CoreError, checkAbort, abortError } from "./util.js";

export async function remux(
  source,
  destination,
  {
    ffmpegPath,
    signal,
    duration,
    onProgress = () => {},
    maxBytes = 128 * 1024 ** 3,
    timeout = 3600000,
  } = {},
) {
  checkAbort(signal);
  if (!ffmpegPath || !path.isAbsolute(ffmpegPath))
    throw new CoreError(
      "FFmpeg не найден в комплекте приложения. Видео можно сохранить в TS.",
    );
  // Only a local TS file is accepted. No remote URL or remote playlist reaches
  // FFmpeg; all network work remains under our bounded HTTP client.
  const args = [
    "-hide_banner",
    "-loglevel",
    "error",
    "-nostdin",
    "-n",
    "-protocol_whitelist",
    "file",
    "-f",
    "mpegts",
    "-i",
    source,
    "-map",
    "0:v:0",
    "-map",
    "0:a?",
    "-c",
    "copy",
    "-movflags",
    "+faststart",
    "-progress",
    "pipe:1",
    "-f",
    "mp4",
    destination,
  ];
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
                  `FFmpeg не смог создать MP4 (${code}). ${stderr.trim().slice(-1000)}`,
                ),
              ),
      );
      signal?.addEventListener("abort", aborted, { once: true });
      if (signal?.aborted) aborted();
      timer = setTimeout(
        () => terminate(new CoreError("Превышено время обработки MP4.")),
        timeout,
      );
      let checking = false;
      monitor = setInterval(async () => {
        if (checking) return;
        checking = true;
        try {
          if ((await stat(destination)).size > maxBytes)
            terminate(new CoreError("MP4 превышает бюджет размера файла."));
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
