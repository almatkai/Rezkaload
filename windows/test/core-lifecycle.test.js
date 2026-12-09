import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, readFile, rm, stat } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { DownloadQueue } from "../src/core/queue.js";
import { HLSDownloader } from "../src/core/hls.js";
import { HTTPClient } from "../src/core/http.js";
import { delay } from "../src/core/util.js";

const sample = await readFile(
  new URL("../../Tests/RezkaloadCoreTests/Fixtures/sample.ts", import.meta.url),
);
const playlist = (count) =>
  "#EXTM3U\n" +
  Array.from(
    { length: count },
    (_, index) => `#EXTINF:6,\nseg-${index}.ts`,
  ).join("\n") +
  "\n#EXT-X-ENDLIST";
const spec = {
  pageURL: "https://cdn.test/master.m3u8",
  title: "Lifecycle",
  folderTitles: [],
  qualityHeight: 0,
  format: "mp4",
  seriesFolders: false,
};
function until(queue, predicate) {
  if (predicate(queue.snapshot())) return Promise.resolve();
  return new Promise((resolve, reject) => {
    const changed = (snapshot) => {
      if (predicate(snapshot)) {
        clearTimeout(timer);
        queue.off("change", changed);
        resolve();
      }
    };
    const timer = setTimeout(() => {
      queue.off("change", changed);
      reject(new Error("Queue timeout"));
    }, 5000);
    queue.on("change", changed);
  });
}

test("lowering request budget changes next refill without cancelling already fetched data", async (t) => {
  const directory = await mkdtemp(path.join(os.tmpdir(), "rezka-budget-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  let value = 4,
    active = 0,
    violation = false,
    launchedAfterChange = 0;
  const http = new HTTPClient({
    fetch: async (url, { signal }) => {
      if (url.endsWith("m3u8")) return new Response(playlist(10));
      if (value === 1) {
        launchedAfterChange++;
        if (active >= 1) violation = true;
      }
      active++;
      try {
        await delay(url.includes("seg-0") ? 1 : 15, signal);
        return new Response(sample);
      } finally {
        active--;
      }
    },
  });
  await new HLSDownloader({ http }).download({
    quality: { url: spec.pageURL },
    referer: spec.pageURL,
    partial: path.join(directory, "partial"),
    scratchDirectory: path.join(directory, "scratch"),
    requestBudget: () => value,
    onProgress: async (progress) => {
      if (progress.segmentsDone === 1) value = 1;
    },
  });
  assert.equal(violation, false);
  assert.ok(launchedAfterChange > 0);
  assert.equal(active, 0);
});

test("pause during remux keeps full checkpoint and resumes without downloading segments again", async (t) => {
  const directory = await mkdtemp(path.join(os.tmpdir(), "rezka-remux-pause-"));
  let queue;
  t.after(async () => {
    await queue?.shutdown();
    await rm(directory, { recursive: true, force: true });
  });
  let segments = 0,
    remuxes = 0;
  const http = new HTTPClient({
    fetch: async (url) => {
      if (url.endsWith("m3u8")) return new Response(playlist(2));
      segments++;
      return new Response(sample);
    },
  });
  queue = new DownloadQueue({
    dataDir: path.join(directory, "data"),
    defaultDirectory: path.join(directory, "out"),
    http,
    remuxer: async (_source, _target, { signal }) => {
      remuxes++;
      if (remuxes === 1) await delay(1000, signal);
      throw new Error("Use TS fallback");
    },
  });
  await queue.init();
  const [item] = await queue.enqueue([spec]);
  await until(queue, (snapshot) => snapshot.items[0].stage === "Создание MP4");
  await queue.pause(item.id);
  const paused = queue.snapshot().items[0];
  assert.equal(paused.status, "paused");
  assert.equal(paused.resume.segmentsDone, 2);
  assert.equal(
    (await stat(queue.files(paused).partial)).size,
    2 * sample.length,
  );
  const previous = segments;
  await queue.resume(item.id);
  await until(queue, (snapshot) => snapshot.items[0].status === "completed");
  assert.equal(segments, previous);
  assert.ok(queue.snapshot().items[0].filePath.endsWith(".ts"));
});

test("403 refresh has a strict once limit, leaving a resumable restart-required error", async (t) => {
  const directory = await mkdtemp(
    path.join(os.tmpdir(), "rezka-refresh-once-"),
  );
  let queue;
  t.after(async () => {
    await queue?.shutdown();
    await rm(directory, { recursive: true, force: true });
  });
  let catalogs = 0;
  const http = new HTTPClient({
    fetch: async (url) =>
      url.endsWith("m3u8")
        ? new Response(playlist(1))
        : new Response("expired", { status: 403 }),
  });
  queue = new DownloadQueue({
    dataDir: path.join(directory, "data"),
    defaultDirectory: path.join(directory, "out"),
    http,
  });
  const original = queue.provider.catalog.bind(queue.provider);
  queue.provider.catalog = async (...args) => {
    catalogs++;
    return original(...args);
  };
  await queue.init();
  await queue.enqueue([spec]);
  await until(queue, (snapshot) => snapshot.items[0].status === "failed");
  assert.equal(catalogs, 2);
  assert.equal(queue.snapshot().items[0].recovery, "restartRequired");
  assert.equal(queue.snapshot().items[0].filePath, null);
});
