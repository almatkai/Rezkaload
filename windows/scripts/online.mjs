import { _electron as electron } from "playwright-core";
import { mkdtemp, rm, mkdir, readFile, readdir, stat } from "node:fs/promises";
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
const temp = await mkdtemp(path.join(tmpdir(), "rezkaload-online-"));
let app;
try {
  const hls = path.join(temp, "hls");
  await mkdir(hls);
  const sample = fileURLToPath(
    new URL(
      "../../Tests/RezkaloadCoreTests/Fixtures/sample.ts",
      import.meta.url,
    ),
  );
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
      // Re-encode the loop so each two-second segment begins with a decodable keyframe.
      "-c:v", "libx264", "-preset", "ultrafast", "-g", "48",
      "-keyint_min", "48", "-sc_threshold", "0", "-c:a", "aac",
      "-f",
      "hls",
      "-hls_time",
      "2",
      "-hls_playlist_type",
      "vod",
      "-hls_segment_filename",
      path.join(hls, "seg%03d.ts"),
      path.join(hls, "media.m3u8"),
    ],
    { encoding: "utf8", timeout: 30_000 },
  );
  assert.equal(generated.status, 0, generated.stderr);
  const files = {};
  for (const name of await readdir(hls))
    files[name] = (await readFile(path.join(hls, name))).toString("base64");
  const fixtures = fileURLToPath(
    new URL("../../Tests/RezkaloadCoreTests/Fixtures/", import.meta.url),
  );
  const page = await readFile(path.join(fixtures, "movie-page.html"), "utf8");
  const embed = await readFile(path.join(fixtures, "movie-embed.html"), "utf8");
  const env = {
    ...process.env,
    REZKALOAD_DATA_DIR: path.join(temp, "profile"),
    REZKALOAD_SMOKE: "1",
  };
  delete env.ELECTRON_RUN_AS_NODE;
  app = await electron.launch({ args: [appDir], env, timeout: launchTimeout });
  const main = await app.firstWindow();
  await main.getByRole("button", { name: /Настройки/ }).waitFor();
  // Transport injection is confined to this test process. No server listens,
  // no external source is requested, and the production app has no fixture mode.
  await app.evaluate(
    async ({ dialog }, data) => {
      const require = process
        .getBuiltinModule("module")
        .createRequire(data.module);
      const { HTTPClient } = require(data.module);
      let seriesMode = false;
      globalThis.__rezkaloadTestRequests = [];
      const fake = async (value, options = {}) => {
        const url = new URL(value);
        if (url.pathname === '/media.m3u8' && globalThis.__holdProbe) {
          const probe = globalThis.__holdProbe;
          globalThis.__holdProbe = null;
          await probe;
          return new Response('Expired', { status: 403 });
        }
        if (url.hostname === 'fixture.test' && globalThis.__holdLookup) await globalThis.__holdLookup;
        if (url.pathname.endsWith('.ts') && globalThis.__holdFragment) {
          await globalThis.__holdFragment;
        }
        let body,
          mime = "text/plain";
        if (url.pathname === "/search/") {
          body =
            '<div class="postItem"><div class="postTitle"><a href="https://fixture.test/movie.html">Тестовый фильм</a></div></div>';
          mime = "text/html";
        } else if (url.pathname.endsWith("/api/playlist/load")) {
          globalThis.__rezkaloadTestRequests.push(options.body);
          body = JSON.stringify({
            success: true,
            data: {
              file: "https://media.fixture.test/master.m3u8",
              duration: 12,
              subtitle: "[English]https://media.fixture.test/eng.vtt",
            },
          });
          mime = "application/json";
        } else if (url.hostname === "fixture.test") {
          seriesMode = url.pathname === "/series.html";
          body = data.page;
          mime = "text/html";
        } else if (
          url.hostname === "cinemar.cc" ||
          url.hostname.endsWith(".cinemar.cc")
        ) {
          body = seriesMode
            ? "Cinemar(" +
              JSON.stringify({
                file: [
                  {
                    id: "season",
                    title: "Сезон 1",
                    folder: [1, 2].map((n) => ({
                      id: "ep" + n,
                      title: "Серия " + n,
                      folder: [
                        {
                          id: "same-voice-id",
                          title: "English",
                          data: "episode-" + n,
                        },
                      ],
                    })),
                  },
                ],
              }) +
              ");"
            : data.embed;
          mime = "text/html";
        } else if (url.pathname === "/master.m3u8")
          body =
            "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=200000,RESOLUTION=64x48\nmedia.m3u8\n";
        else if (url.pathname === "/eng.vtt")
          body =
            "WEBVTT\n\n00:00:00.000 --> 00:00:11.500\nOnline subtitle verified\n";
        else if (data.files[url.pathname.slice(1)]) {
          body = Buffer.from(data.files[url.pathname.slice(1)], "base64");
          mime = url.pathname.endsWith(".ts")
            ? "video/mp2t"
            : "application/vnd.apple.mpegurl";
        } else return new Response("Not found", { status: 404 });
        if (options.signal?.aborted) throw options.signal.reason;
        const response = new Response(body, {
          headers: { "Content-Type": mime },
        });
        Object.defineProperty(response, "url", { value: url.href });
        return response;
      };
      globalThis.fetch = fake;
      const original = HTTPClient.prototype.read;
      HTTPClient.prototype.read = function (...args) {
        this.fetch = fake;
        return original.apply(this, args);
      };
      dialog.showOpenDialog = async () => ({
        canceled: false,
        filePaths: [data.output],
      });
    },
    {
      module: path.join(root, "src/core/http.js"),
      page,
      embed,
      files,
      output: path.join(temp, "downloads"),
    },
  );
  await main.evaluate(() => window.rezka.chooseDirectory());
  await main.locator("#query").fill("Тестовый фильм");
  await main.locator("#find").click();
  await main
    .getByRole("button", { name: "Тестовый фильм", exact: true })
    .click();
  await main.getByRole("button", { name: "К результатам поиска" }).click();
  await main
    .getByRole("button", { name: "Тестовый фильм", exact: true })
    .click();
  const watch = main.getByRole("button", { name: "Смотреть", exact: true });
  await watch.waitFor();
  await main.waitForFunction(() =>
    [...document.querySelectorAll("button")].some(
      (b) => b.textContent === "Смотреть" && !b.disabled,
    ),
  );
  const opened = app.waitForEvent("window");
  await watch.click();
  const player = await opened;
  const errors = [];
  player.on("pageerror", (error) => errors.push(error.message));
  await player.locator("video").waitFor();
  await player.waitForFunction(
    () => document.querySelector("video").readyState >= 2,
    undefined,
    { timeout: 20_000 },
  );
  await player.locator("video").evaluate(async (video) => {
    video.muted = true;
    await video.play();
  });
  await player.waitForFunction(
    () => document.querySelector("video").currentTime > 0.15,
  );
  // The floating panel hides while playing; a pointer move shows it, as for a user.
  await player.mouse.move(40, 40);
  await player.mouse.move(60, 60);
  await player.locator("#gear").click();
  await player.locator("#tracks").selectOption("0");
  await player
    .locator("#subtitle")
    .getByText("Online subtitle verified")
    .waitFor();
  await player.locator("video").evaluate((v) => {
    v.pause();
    v.currentTime = 3;
  });
  await main.evaluate(() => {
    window.__testSnapshot = null;
    window.rezka.subscribe((value) => {
      window.__testSnapshot = value;
    });
  });
  await player.locator("#download").click();
  await main.waitForFunction(
    () =>
      window.__testSnapshot?.items.some(
        (i) => i.status === "completed" && i.sidecars.length > 0,
      ),
    undefined,
    { timeout: 30_000 },
  );
  const snapshot = await main.evaluate(() => window.rezka.snapshot());
  const online = snapshot.items.find((i) => i.status === "streamed"),
    completed = snapshot.items.find((i) => i.status === "completed");
  assert.ok(
    online && completed,
    `stream history and completed download coexist: ${JSON.stringify(snapshot.items.map((i) => ({ status: i.status, error: i.errorMessage })))}`,
  );
  assert.ok((await stat(completed.filePath)).size > 1000);
  assert.ok(
    completed.sidecars.length > 0,
    "subtitles saved next to downloaded clip",
  );
  assert.ok(completed.actualStart >= 0 && completed.actualStart <= 3);
  // Hold each network stage independently. The window must be usable even
  // before the stored URL is checked and the fallback catalog lookup finishes.
  await player.evaluate(() => window.rezka.playerSave(8, 12, {}));
  await app.evaluate(() => {
    globalThis.__holdProbe = new Promise(resolve => { globalThis.__releaseProbe = resolve; });
    globalThis.__holdLookup = new Promise(resolve => { globalThis.__releaseLookup = resolve; });
    globalThis.__holdFragment = new Promise(resolve => { globalThis.__releaseFragment = resolve; });
  });
  const nextPlayer = app.waitForEvent('window', { timeout: 5000 });
  const opening = main.evaluate(id => window.rezka.play(id), online.id);
  const resuming = await nextPlayer;
  resuming.on('pageerror', error => errors.push(error.message));
  const checkStage = async label => {
    await resuming.locator('#startup').getByText(label, { exact: true }).waitFor({ timeout: 4000 });
    assert.equal(await resuming.locator('#current').textContent(), '00:08');
    assert.equal(Number(await resuming.locator('#seek').inputValue()), 8);
    assert.equal(await resuming.locator('#duration').textContent(), '00:12');
  };
  await checkStage('Проверяем ссылку…');
  await app.evaluate(() => globalThis.__releaseProbe());
  await checkStage('Обновляем ссылку…');
  if (process.env.REZKALOAD_SCREENSHOTS) {
    await mkdir(process.env.REZKALOAD_SCREENSHOTS, { recursive: true });
    await resuming.screenshot({ path: path.join(process.env.REZKALOAD_SCREENSHOTS, 'startup.png') });
  }
  await app.evaluate(() => globalThis.__releaseLookup());
  await opening;
  await checkStage('Загрузка видео…');
  await app.evaluate(() => globalThis.__releaseFragment());
  await resuming.waitForFunction(() => document.querySelector('video').readyState >= 2, undefined, { timeout: 8000 });
  await resuming.locator('#startup').waitFor({ state: 'hidden', timeout: 3000 });
  assert.equal(await resuming.locator('#current').textContent(), '00:08');
  await resuming.locator('#resume-yes').click();
  await resuming.waitForFunction(() => {
    const video = document.querySelector('video');
    return !video.paused && video.currentTime > 8.1 && video.currentTime < 10;
  }, undefined, {timeout: 5000});
  await resuming.close();
  // Closing a pending lookup must not resurrect the window or reset history.
  await app.evaluate(() => {
    globalThis.__holdProbe = new Promise(resolve => { globalThis.__releaseProbe = resolve; });
  });
  const pendingWindow = app.waitForEvent('window', { timeout: 5000 });
  const pendingOpen = main.evaluate(id => window.rezka.play(id), online.id);
  const pending = await pendingWindow;
  await pending.locator('#startup').getByText('Проверяем ссылку…').waitFor({timeout: 4000});
  await pending.close();
  await app.evaluate(() => globalThis.__releaseProbe());
  await pendingOpen;
  const history = (await main.evaluate(() => window.rezka.snapshot())).items.find(i => i.id === online.id);
  assert.ok(history.playbackPosition >= 8, 'pending window left the bookmark intact');
  assert.deepEqual(errors, []);
  await main.locator("#query").fill("https://fixture.test/series.html");
  await main.locator("#find").click();
  await main.getByLabel("Серия", { exact: true }).waitFor();
  await main.getByLabel("Серия", { exact: true }).selectOption("ep2");
  await main.waitForFunction(() =>
    [...document.querySelectorAll("button")].some(
      (b) => b.textContent === "Смотреть" && !b.disabled,
    ),
  );
  const requested = await app.evaluate(() =>
    globalThis.__rezkaloadTestRequests.at(-1),
  );
  assert.equal(
    JSON.parse(requested),
    "episode-2",
    "duplicate voice IDs resolve within the selected episode",
  );
  assert.equal(
    await main.getByLabel("Озвучка", { exact: true }).inputValue(),
    "same-voice-id",
  );
  console.log(
    "Online fixture smoke: search/back, HLS/subtitles, clipped MP4, history and episode-scoped source selection passed",
  );
} finally {
  await app?.close();
  await rm(temp, { recursive: true, force: true });
}
