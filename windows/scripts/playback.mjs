import { _electron as electron } from "playwright-core";
import { mkdtemp, rm, writeFile, mkdir } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";
import assert from "node:assert/strict";
import ffmpeg from "ffmpeg-static";
// A cold Windows runner (Defender scanning a fresh electron.exe) can need well over 30 s.
const launchTimeout = Number(process.env.REZKALOAD_LAUNCH_TIMEOUT) || 30_000;

const root = fileURLToPath(new URL("../", import.meta.url));

// No trailing separator: on Windows `"C:\\app\\"` escapes the closing quote and Electron gets a bad path.

const appDir = path.resolve(root);
const temp = await mkdtemp(path.join(tmpdir(), "rezkaload-playback-"));
const videoFile = path.join(temp, "Видео для проверки.mp4");
const sample = fileURLToPath(
  new URL("../../Tests/RezkaloadCoreTests/Fixtures/sample.ts", import.meta.url),
);
let app;
try {
  const generated = spawnSync(
    ffmpeg,
    [
      "-nostdin",
      "-v",
      "error",
      "-stream_loop",
      "-1",
      "-i",
      sample,
      "-t",
      "12",
      "-map",
      "0:v:0",
      "-map",
      "0:a:0?",
      "-c",
      "copy",
      "-movflags",
      "+faststart",
      videoFile,
    ],
    { encoding: "utf8", timeout: 30_000 },
  );
  assert.equal(generated.status, 0, generated.stderr);
  await writeFile(
    path.join(temp, ".Видео для проверки.eng.srt"),
    "1\n00:00:00,000 --> 00:00:11,500\nSubtitle playback verification\n",
  );
  const env = {
    ...process.env,
    REZKALOAD_DATA_DIR: path.join(temp, "profile"),
    REZKALOAD_SMOKE: "1",
  };
  delete env.ELECTRON_RUN_AS_NODE;
  app = await electron.launch({ args: [appDir], env, timeout: launchTimeout });
  const main = await app.firstWindow();
  await main.getByRole("button", { name: /Открыть видео/ }).waitFor();
  // The native picker is replaced only in this isolated test process, with a generated fixture.
  await app.evaluate(({ dialog }, filename) => {
    dialog.showOpenDialog = async () => ({
      canceled: false,
      filePaths: [filename],
    });
  }, videoFile);
  const nextWindow = app.waitForEvent("window");
  await main.getByRole("button", { name: /Открыть видео/ }).click();
  const player = await nextWindow;
  const errors = [];
  player.on("pageerror", (error) => errors.push(error.message));
  await player.locator("video").waitFor();
  await player.waitForFunction(
    () => {
      const v = document.querySelector("video");
      return v.readyState >= 2 && v.duration > 8;
    },
    undefined,
    { timeout: 20_000 },
  );
  const media = await player.locator("video").evaluate(async (v) => {
    v.muted = true;
    await v.play();
    return { duration: v.duration, width: v.videoWidth, height: v.videoHeight };
  });
  assert.ok(media.width > 0 && media.height > 0, "decoded video dimensions");
  await player.waitForFunction(
    () => document.querySelector("video").currentTime > 0.15,
  );
  await player.locator("video").evaluate((v) => {
    v.pause();
    v.currentTime = 6;
  });
  await player.waitForFunction(
    () => Math.abs(document.querySelector("video").currentTime - 6) < 0.5,
  );
  const tracks = await player.evaluate(() => window.rezka.playerInit());
  assert.equal(tracks.local, true);
  assert.ok(tracks.subtitles.length > 0, "local sidecar discovered");
  const subtitle = await player.evaluate(
    (url) => window.rezka.subtitleText(url),
    tracks.subtitles[0].url,
  );
  assert.match(subtitle, /Subtitle playback verification/);
  // Regression: the panel must come back on every pointer move, not only the first time.
  const controlsShown = () =>
    player.waitForFunction(() => {
      const c = getComputedStyle(document.querySelector("#controls"));
      return !document.body.classList.contains("idle") && c.display !== "none" && c.visibility === "visible" && Number(c.opacity) > 0.99;
    }, undefined, { timeout: 2_000 });
  // The tiny fixture cannot keep decoding for seconds here, so report "playing" to the idle
  // logic directly; this covers the hide/show cycle and the CSS state, not decoding.
  await player.locator("video").evaluate((v) =>
    Object.defineProperty(v, "paused", { configurable: true, get: () => false }),
  );
  for (let round = 0; round < 2; round++) {
    await player.waitForFunction(
      () => document.body.classList.contains("idle") &&
        getComputedStyle(document.querySelector("#controls")).display === "none",
      undefined,
      { timeout: 6_000 },
    );
    await player.mouse.move(100 + round * 20, 100);
    await player.mouse.move(120 + round * 20, 110);
    await controlsShown();
  }
  await player.locator("video").evaluate((v) => delete v.paused);
  // The floating panel hides while playing; a pointer move shows it, as for a user.
  await player.mouse.move(40, 40);
  await player.mouse.move(60, 60);
  await player.locator("#gear").click();
  await player.locator("#tracks").selectOption("0");
  await player
    .locator("#subtitle")
    .getByText("Subtitle playback verification")
    .waitFor();
  await player.locator("#offset").fill("10");
  await player.waitForFunction(
    () => document.getElementById("subtitle").textContent === "",
  );
  await player.locator("#offset").fill("0");
  await player
    .locator("#subtitle")
    .getByText("Subtitle playback verification")
    .waitFor();
  await player.locator("#speed").selectOption("1.5");
  assert.equal(
    await player.locator("video").evaluate((v) => v.playbackRate),
    1.5,
  );
  await player.locator("#mini").click();
  await player.waitForFunction(() => document.body.classList.contains("mini"));
  const miniBounds = await app.evaluate(({ BrowserWindow }) =>
    BrowserWindow.getAllWindows()
      .find((w) => w.getTitle().includes("Видео для проверки"))
      .getBounds(),
  );
  assert.ok(
    miniBounds.width <= 600 && miniBounds.height <= 400,
    "mini-player is compact",
  );
  await player.locator("#mini").click();
  assert.deepEqual(errors, []);
  assert.equal(
    (await main.evaluate(() => window.rezka.snapshot())).items.length,
    0,
    "opening local video does not enqueue it",
  );
  if (process.env.REZKALOAD_SCREENSHOTS) {
    await mkdir(process.env.REZKALOAD_SCREENSHOTS, { recursive: true });
    await player.screenshot({
      path: path.join(process.env.REZKALOAD_SCREENSHOTS, "player.png"),
    });
  }
  await player.close();
  const reopenedWindow = app.waitForEvent("window");
  await main.getByRole("button", { name: /Открыть видео/ }).click();
  const reopened = await reopenedWindow;
  await reopened.locator("#resume-yes").waitFor();
  const restored = await reopened.evaluate(() => window.rezka.playerInit());
  assert.ok(
    restored.position >= 5.5 && restored.position <= 6.5,
    `saved position ${restored.position}`,
  );
  console.log(
    `Playback smoke: local video ${media.width}×${media.height}, seek, subtitles/offset, speed, mini-player, saved position and isolated history passed`,
  );
} finally {
  await app?.close();
  await rm(temp, { recursive: true, force: true });
}
