import { readdir, stat, readFile, writeFile } from "node:fs/promises";
import { createHash } from "node:crypto";
import { createReadStream } from "node:fs";
import { fileURLToPath } from "node:url";
import path from "node:path";

const root = fileURLToPath(new URL("../", import.meta.url));
const folder = path.join(root, "release");
const pkg = JSON.parse(await readFile(path.join(root, "package.json"), "utf8"));
const name = `Rezkaload-${pkg.version}-Windows-x64-Setup.exe`;
const info = await stat(path.join(folder, name));
// Product download budget, not a measured memory limit. Electron + bundled FFmpeg must fit.
if (info.size > 400 * 1024 * 1024)
  throw new Error("Установщик превысил бюджет скачивания 400 MiB");
const hash = createHash("sha256");
for await (const chunk of createReadStream(path.join(folder, name)))
  hash.update(chunk);
await writeFile(
  path.join(folder, `${name}.sha256`),
  `${hash.digest("hex")}  ${name}\n`,
);
const files = (await readdir(folder)).filter((f) =>
  /\.(exe|sha256|yml|blockmap)$/.test(f),
);
console.log(files.join("\n"));
