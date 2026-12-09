import { spawn } from "node:child_process";
import { open } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import path from "node:path";

const root = fileURLToPath(new URL("../", import.meta.url));
const env = {
  ...process.env,
  npm_config_platform: "win32",
  npm_config_arch: "x64",
};
delete env.FFMPEG_BIN;
// A cross-build must ship a Windows PE executable, never the host's macOS/Linux FFmpeg.
await new Promise((resolve, reject) => {
  const child = spawn(
    process.execPath,
    [path.join(root, "node_modules/ffmpeg-static/install.js")],
    { env, stdio: "inherit" },
  );
  child.on("error", reject);
  child.on("exit", (code) =>
    code === 0
      ? resolve()
      : reject(new Error(`Установка Windows FFmpeg: ${code}`)),
  );
});
const file = await open(
  path.join(root, "node_modules/ffmpeg-static/ffmpeg.exe"),
  "r",
);
try {
  const buffer = Buffer.alloc(64);
  await file.read(buffer, 0, buffer.length, 0);
  if (buffer.toString("ascii", 0, 2) !== "MZ")
    throw new Error("В установщик попал FFmpeg другой платформы");
  const offset = buffer.readUInt32LE(60);
  if (offset > 1024 * 1024)
    throw new Error("Некорректный заголовок Windows FFmpeg");
  const pe = Buffer.alloc(6);
  await file.read(pe, 0, pe.length, offset);
  if (pe.toString("ascii", 0, 4) !== "PE\0\0" || pe.readUInt16LE(4) !== 0x8664)
    throw new Error("Требуется Windows x64 FFmpeg");
} finally {
  await file.close();
}
console.log("Windows x64 FFmpeg подготовлен");
