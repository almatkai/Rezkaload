import { build } from "esbuild";
import { mkdir, readdir, copyFile, rm, stat, readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import path from "node:path";

const root = fileURLToPath(new URL("../", import.meta.url));
const out = path.join(root, "dist");
await rm(out, { recursive: true, force: true });
await mkdir(out, { recursive: true });
for (const folder of ["renderer", "player"]) {
  for (const name of await readdir(path.join(root, "src", folder))) {
    if (/\.(html|css)$/.test(name))
      await copyFile(
        path.join(root, "src", folder, name),
        path.join(out, name),
      );
  }
}
await build({
  entryPoints: {
    app: path.join(root, "src/renderer/app.js"),
    player: path.join(root, "src/player/player.js"),
  },
  outdir: out,
  bundle: true,
  platform: "browser",
  target: "chrome144",
  format: "iife",
  minify: true,
  sourcemap: false,
  legalComments: "eof",
  external: ["node:*"],
});
// Distribution budget for the local interface; prevents accidentally bundling media or Node dependencies.
for (const name of await readdir(out)) {
  const info = await stat(path.join(out, name));
  if (info.size > 16 * 1024 * 1024)
    throw new Error(`Превышен бюджет интерфейса 16 MiB: ${name}`);
  if (
    name.endsWith(".js") &&
    /["']node:[^"']+["']/.test(await readFile(path.join(out, name), "utf8"))
  ) {
    throw new Error(`В браузерный bundle попал Node.js API: ${name}`);
  }
}
console.log("Интерфейс собран в windows/dist");
