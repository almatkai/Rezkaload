import test from "node:test";
import assert from "node:assert/strict";
import { readFile, stat } from "node:fs/promises";
import { spawnSync } from "node:child_process";
import ffmpeg from "ffmpeg-static";

test("packaged FFmpeg can remux the production TS fixture with video and audio", async () => {
  assert.ok(ffmpeg, "FFmpeg binary available for this platform");
  const { mkdtemp, rm } = await import("node:fs/promises");
  const { tmpdir } = await import("node:os");
  const path = await import("node:path");
  const folder = await mkdtemp(path.join(tmpdir(), "rezkaload-remux-"));
  try {
    const source = new URL(
      "../../Tests/RezkaloadCoreTests/Fixtures/sample.ts",
      import.meta.url,
    );
    const { fileURLToPath } = await import("node:url");
    const output = path.join(folder, "проверка.mp4");
    const result = spawnSync(
      ffmpeg,
      [
        "-nostdin",
        "-v",
        "error",
        "-i",
        fileURLToPath(source),
        "-map",
        "0:v:0",
        "-map",
        "0:a:0?",
        "-c",
        "copy",
        "-movflags",
        "+faststart",
        "-n",
        output,
      ],
      { encoding: "utf8", timeout: 30_000 },
    );
    assert.equal(result.status, 0, result.stderr);
    assert.ok((await stat(output)).size > 1000);
    const probe = spawnSync(
      ffmpeg,
      ["-nostdin", "-i", output, "-f", "null", "-"],
      { encoding: "utf8", timeout: 30_000 },
    );
    assert.equal(probe.status, 0, probe.stderr);
    assert.match(probe.stderr, /Video:/);
    assert.match(probe.stderr, /Audio:/);
  } finally {
    await rm(folder, { recursive: true, force: true });
  }
});

test("installer retains user data and never publishes as a side effect of building", async () => {
  const pkg = JSON.parse(
    await readFile(new URL("../package.json", import.meta.url), "utf8"),
  );
  assert.equal(pkg.build.nsis.deleteAppDataOnUninstall, false);
  assert.match(pkg.scripts["dist:win"], /--publish never/);
  assert.ok(pkg.build.asarUnpack.includes("node_modules/ffmpeg-static/**"));
});
