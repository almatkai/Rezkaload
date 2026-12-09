import { readdir } from "node:fs/promises";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import path from "node:path";

const root = fileURLToPath(new URL("../", import.meta.url));
async function check(folder) {
  for (const item of await readdir(folder, { withFileTypes: true })) {
    const name = path.join(folder, item.name);
    if (item.isDirectory()) await check(name);
    else if (/\.(js|cjs|mjs)$/.test(name)) {
      const result = spawnSync(process.execPath, ["--check", name], {
        stdio: "inherit",
      });
      if (result.status !== 0) process.exit(result.status || 1);
    }
  }
}
await check(path.join(root, "src"));
await check(path.join(root, "scripts"));
console.log("Синтаксис проверен");
