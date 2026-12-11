import test from "node:test";
import assert from "node:assert/strict";
import {
  mkdtemp,
  readFile,
  writeFile,
  rm,
  readdir,
  stat,
} from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { HTTPClient } from "../src/core/http.js";
import { HLSDownloader } from "../src/core/hls.js";
import { DownloadQueue } from "../src/core/queue.js";
import { remux } from "../src/core/remux.js";
import { delay } from "../src/core/util.js";

const fixture = new URL(
  "../../Tests/RezkaloadCoreTests/Fixtures/sample.ts",
  import.meta.url,
);
const sample = await readFile(fixture);
function playlist(count = 6, prefix = "") {
  return (
    "#EXTM3U\n" +
    Array.from(
      { length: count },
      (_, i) => `#EXTINF:6,\n${prefix}seg-${i}.ts`,
    ).join("\n") +
    "\n#EXT-X-ENDLIST"
  );
}
function fixtureFetch({ count = 6, latency = 2, fault, firstDelay = 0 } = {}) {
  const calls = [],
    stats = { active: 0, max: 0, calls };
  return {
    stats,
    fetch: async (url, options) => {
      calls.push(url);
      if (url.endsWith(".vtt"))
        return new Response("WEBVTT\n\n00:00:01.000 --> 00:00:10.000\nHello");
      if (url.includes(".m3u8")) return new Response(playlist(count));
      const index = Number(/seg-(\d+)/.exec(url)?.[1] || 0);
      const failure = fault?.(url, options, calls);
      if (failure) return new Response("failure", { status: failure });
      stats.active++;
      stats.max = Math.max(stats.max, stats.active);
      try {
        await delay(
          index === 0 && firstDelay ? firstDelay : latency,
          options.signal,
        );
        return new Response(sample);
      } finally {
        stats.active--;
      }
    },
  };
}
const queues = new Set();
async function temp(t) {
  const directory = await mkdtemp(path.join(os.tmpdir(), "rezka-download-"));
  t.after(async () => {
    for (const queue of queues)
      if (queue.dataDir.startsWith(directory + path.sep)) {
        await queue.shutdown();
        queues.delete(queue);
      }
    await rm(directory, { recursive: true, force: true });
  });
  return directory;
}
function until(queue, predicate, timeout = 5000) {
  if (predicate(queue.snapshot())) return Promise.resolve(queue.snapshot());
  return new Promise((resolve, reject) => {
    const cleanup = () => {
      clearTimeout(timer);
      clearInterval(poll);
      queue.off("change", changed);
    };
    const changed = (snapshot) => {
      if (predicate(snapshot)) {
        cleanup();
        resolve(snapshot);
      }
    };
    const timer = setTimeout(() => {
      cleanup();
      reject(
        new Error(
          "Queue condition timed out: " +
            JSON.stringify(queue.snapshot().items),
        ),
      );
    }, timeout);
    // Lifecycle assertions inspect the durable checkpoint, not the now-coalesced UI feed.
    const poll = setInterval(() => changed(queue.snapshot()), 2);
    queue.on("change", changed);
  });
}
async function queueFixture(t, options = {}) {
  const directory = options.directory ?? (await temp(t)),
    fixture = fixtureFetch(options);
  const http = new HTTPClient({ fetch: fixture.fetch, retryDelay: 1 });
  const queue = new DownloadQueue({
    dataDir: path.join(directory, "data"),
    defaultDirectory: path.join(directory, "out"),
    http,
    ...options.queue,
  });
  queues.add(queue);
  await queue.init();
  return { directory, queue, ...fixture };
}
const spec = (title = "Film") => ({
  pageURL: "https://cdn.test/master.m3u8",
  title,
  folderTitles: [],
  voiceTitle: null,
  qualityHeight: 0,
  format: "ts",
  seriesFolders: false,
});

test("bounded sliding-window disk download writes ordered bytes and fsynced checkpoints", async (t) => {
  const directory = await temp(t),
    fixture = fixtureFetch({ count: 20, firstDelay: 20 });
  const http = new HTTPClient({ fetch: fixture.fetch, requestLimit: 3 });
  const downloader = new HLSDownloader({ http });
  const partial = path.join(directory, "partial"),
    scratchDirectory = path.join(directory, "scratch");
  let checkpoints = 0;
  const result = await downloader.download({
    quality: { url: "https://cdn.test/master.m3u8" },
    referer: "https://embed.test/",
    partial,
    scratchDirectory,
    parallelism: 3,
    onProgress: async (progress) => {
      checkpoints++;
      assert.equal((await stat(partial)).size, progress.resume.bytesDone);
    },
  });
  assert.equal(result.bytesDone, sample.length * 20);
  assert.equal(fixture.stats.max, 3);
  assert.equal(checkpoints, 21);
  assert.deepEqual(
    await readFile(partial),
    Buffer.concat(Array(20).fill(sample)),
  );
  await assert.rejects(stat(scratchDirectory), { code: "ENOENT" });
});

test("resume uses unchanged names/durations and truncates uncheckpointed tail; changed playlist restarts", async (t) => {
  const directory = await temp(t);
  let checkpoint;
  const fixture = fixtureFetch({ count: 6 });
  const downloader = new HLSDownloader({
    http: new HTTPClient({ fetch: fixture.fetch }),
  });
  const partial = path.join(directory, "partial"),
    scratchDirectory = path.join(directory, "scratch"),
    quality = { url: "https://cdn.test/master.m3u8" };
  const controller = new AbortController();
  await assert.rejects(
    downloader.download({
      quality,
      referer: quality.url,
      partial,
      scratchDirectory,
      parallelism: 1,
      signal: controller.signal,
      onProgress: async (progress) => {
        checkpoint = progress.resume;
        if (progress.segmentsDone === 2) controller.abort();
      },
    }),
  );
  assert.equal(checkpoint.segmentsDone, 2);
  await writeFile(
    partial,
    Buffer.concat([sample, sample, Buffer.from("uncheckpointed")]),
  );
  fixture.stats.calls.length = 0;
  await downloader.download({
    quality: { url: "https://other.test/new/master.m3u8?token=new" },
    referer: quality.url,
    partial,
    scratchDirectory,
    resume: checkpoint,
    parallelism: 1,
  });
  assert.ok(!fixture.stats.calls.some((url) => /seg-[01]\.ts/.test(url)));
  assert.deepEqual(
    await readFile(partial),
    Buffer.concat(Array(6).fill(sample)),
  );
  fixture.stats.calls.length = 0;
  await downloader.download({
    quality,
    referer: quality.url,
    partial,
    scratchDirectory,
    resume: { ...checkpoint, fingerprint: "changed" },
    parallelism: 1,
  });
  assert.ok(fixture.stats.calls.some((url) => /seg-0\.ts/.test(url)));
  assert.equal((await stat(partial)).size, 6 * sample.length);
});

test("strict segment validation and total-video size budgets prevent successful publication", async (t) => {
  const directory = await temp(t),
    partial = path.join(directory, "partial"),
    scratchDirectory = path.join(directory, "scratch");
  const fixture = fixtureFetch({ count: 2 });
  const limited = new HLSDownloader({
    http: new HTTPClient({ fetch: fixture.fetch }),
    maxVideoBytes: sample.length + 1,
  });
  await assert.rejects(
    limited.download({
      quality: { url: "https://cdn.test/master.m3u8" },
      referer: "https://cdn.test/",
      partial,
      scratchDirectory,
    }),
    /бюджет/,
  );
  const fake = new HLSDownloader({
    http: new HTTPClient({
      fetch: async (url) =>
        new Response(
          url.endsWith("m3u8") ? playlist(1) : "<html>denied</html>",
        ),
    }),
  });
  await assert.rejects(
    fake.download({
      quality: { url: "https://cdn.test/master.m3u8" },
      referer: "https://cdn.test/",
      partial,
      scratchDirectory,
    }),
    /MPEG-TS/,
  );
});

test("download from position uses actual segment offset and subtitle shift", async (t) => {
  const { queue, stats } = await queueFixture(t, { count: 3 });
  queue.provider.source = async () => ({
    qualities: [{ url: "https://cdn.test/master.m3u8", height: 0 }],
    referer: "https://cdn.test/",
    duration: 18,
    subtitles: [{ label: "English", url: "https://cdn.test/eng.vtt" }],
  });
  const [item] = await queue.enqueue([{ ...spec(), startTime: 7 }]);
  await until(
    queue,
    (snapshot) =>
      snapshot.items[0]?.status === "completed" &&
      snapshot.items[0].sidecars.length === 1,
  );
  await until(queue, () => queue.active.size === 0);
  const completed = queue.snapshot().items[0];
  assert.equal(completed.id, item.id);
  assert.equal(completed.actualStart, 6);
  assert.equal(completed.playbackDuration, 12);
  assert.ok(!stats.calls.some((url) => /seg-0\.ts/.test(url)));
  assert.equal((await stat(completed.filePath)).size, 2 * sample.length);
  const srt = await readFile(completed.sidecars[0], "utf8");
  assert.ok(srt.includes("00:00:00,000 --> 00:00:04,000"));
});

test("pause, stop and app relaunch retain checkpoint, cancelled item resumes rather than restarts", async (t) => {
  const { queue, stats } = await queueFixture(t, { count: 10, latency: 10 });
  await queue.updateSettings({ parallelism: 1 });
  const [item] = await queue.enqueue([spec()]);
  await until(queue, (snapshot) => snapshot.items[0].resume?.segmentsDone >= 2);
  await queue.stop(item.id);
  const stopped = queue.snapshot().items[0];
  assert.equal(stopped.status, "cancelled");
  assert.ok(stopped.resume.segmentsDone >= 2);
  const expectedStart = stopped.resume.segmentsDone;
  assert.equal(stats.active, 0);
  stats.calls.length = 0;
  await queue.resume(item.id);
  await until(queue, (snapshot) => snapshot.items[0].status === "completed");
  assert.ok(
    !stats.calls.some((url) =>
      new RegExp(`seg-${expectedStart - 1}\\.ts`).test(url),
    ),
  );
  await queue.savePlayback(item.id, 20, 60);
  assert.equal(queue.snapshot().items[0].playbackPosition, 20);
  await queue.savePlayback(item.id, 59, 60);
  assert.equal(queue.snapshot().items[0].watched, true);
  assert.equal(queue.snapshot().items[0].playbackPosition, 0);
});

test("shutdown active work automatically resumes on init while explicit paused work stays paused", async (t) => {
  const { queue, directory } = await queueFixture(t, {
    count: 12,
    latency: 10,
  });
  await queue.updateSettings({ concurrentDownloads: 1, parallelism: 1 });
  const items = await queue.enqueue([spec("Active"), spec("Paused")]);
  await queue.pause(items[1].id);
  await until(queue, (snapshot) => snapshot.items[0].resume?.segmentsDone >= 1);
  await queue.shutdown();
  const stored = JSON.parse(
    await readFile(path.join(directory, "data", "queue.json"), "utf8"),
  );
  assert.equal(stored.items[0].status, "queued");
  assert.equal(stored.items[1].status, "paused");
  const fixture = fixtureFetch({ count: 12 });
  const reopened = new DownloadQueue({
    dataDir: path.join(directory, "data"),
    defaultDirectory: path.join(directory, "out"),
    http: new HTTPClient({ fetch: fixture.fetch }),
  });
  queues.add(reopened);
  await reopened.init();
  await until(reopened, (snapshot) => snapshot.items[0].status === "completed");
  assert.equal(reopened.snapshot().items[1].status, "paused");
  assert.ok(!fixture.stats.calls.some((url) => /seg-0\.ts/.test(url)));
});

test("priority preempts queued competition only after cancellation drains, live budgets reduce requests", async (t) => {
  const { queue, stats } = await queueFixture(t, { count: 12, latency: 12 });
  await queue.updateSettings({ concurrentDownloads: 1, parallelism: 2 });
  const [first, second] = await queue.enqueue([
    spec("First"),
    spec("Priority"),
  ]);
  await until(queue, (snapshot) => snapshot.items[0].resume?.segmentsDone >= 2);
  await queue.setParallelism(first.id, 1);
  assert.equal(queue.snapshot().items[0].parallelism, 1);
  await queue.prioritize(second.id);
  assert.equal(queue.snapshot().items[0].id, second.id);
  assert.equal(
    queue.snapshot().items.find((item) => item.id === first.id).status,
    "queued",
  );
  await until(queue, (snapshot) =>
    snapshot.items.every((item) => item.status === "completed"),
  );
  assert.ok(stats.max <= 2);
  assert.ok(
    queue.snapshot().items[0].downloadedDate <=
      queue.snapshot().items[1].downloadedDate,
  );
});

test("403 refreshes catalog exactly once and starts from zero, 404 never masquerades as EOF", async (t) => {
  let fail = true,
    refreshes = 0;
  const { queue, stats } = await queueFixture(t, {
    count: 4,
    fault: (url) => (fail && url.includes("seg-1") ? 403 : null),
  });
  const original = queue.provider.catalog.bind(queue.provider);
  queue.provider.catalog = async (...args) => {
    refreshes++;
    if (refreshes === 2) fail = false;
    return original(...args);
  };
  await queue.updateSettings({ parallelism: 1 });
  await queue.enqueue([spec()]);
  await until(queue, (snapshot) => snapshot.items[0].status === "completed");
  assert.equal(refreshes, 2);
  assert.equal(stats.calls.filter((url) => url.includes("seg-0")).length, 2);
  const broken = await queueFixture(t, {
    count: 2,
    fault: (url) => (url.includes("seg-1") ? 404 : null),
  });
  await broken.queue.enqueue([spec()]);
  await until(
    broken.queue,
    (snapshot) => snapshot.items[0].status === "failed",
  );
  assert.equal(broken.queue.snapshot().items[0].filePath, null);
  assert.ok(broken.queue.snapshot().items[0].errorMessage.includes("404"));
});

test("remux failure preserves good TS, collision no-overwrite and failed subtitles do not destroy video", async (t) => {
  const { queue } = await queueFixture(t, {
    count: 2,
    queue: {
      remuxer: async () => {
        throw new Error("remux fault");
      },
    },
  });
  const warnings = [];
  queue.on("warning", (text) => warnings.push(text));
  const original = queue.provider.source.bind(queue.provider);
  queue.provider.source = async (...args) => ({
    ...(await original(...args)),
    subtitles: [{ label: "Bad", url: "https://cdn.test/empty.vtt" }],
  });
  queue.http.fetch = async (url, options) =>
    url.endsWith(".vtt")
      ? new Response("not subtitles")
      : fixtureFetch({ count: 2 }).fetch(url, options);
  await queue.enqueue([
    { ...spec(), format: "mp4" },
    { ...spec(), format: "mp4" },
  ]);
  await until(
    queue,
    (snapshot) =>
      snapshot.items.every((item) => item.status === "completed") &&
      queue.active.size === 0,
  );
  const items = queue.snapshot().items;
  assert.notEqual(items[0].filePath, items[1].filePath);
  assert.ok(items.every((item) => item.filePath.endsWith(".ts")));
  assert.ok(warnings.some((text) => text.includes("remux fault")));
  assert.ok(warnings.some((text) => text.includes("Субтитры")));
  assert.equal((await readFile(items[0].filePath)).length, 2 * sample.length);
});

test("remove drains requests and deletes only its own temporary files; clearHistory retains videos", async (t) => {
  const { queue, stats, directory } = await queueFixture(t, {
    count: 10,
    latency: 10,
  });
  await queue.updateSettings({ concurrentDownloads: 1, parallelism: 1 });
  const [first, second] = await queue.enqueue([spec("Remove"), spec("Retain")]);
  await until(queue, (snapshot) => snapshot.items[0].resume?.segmentsDone >= 1);
  const secondFiles = queue.files(queue.item(second.id));
  await queue.remove([first.id]);
  assert.equal(queue.snapshot().items.length, 1);
  assert.equal(queue.snapshot().items[0].id, second.id);
  await until(queue, (snapshot) => snapshot.items[0].status === "completed");
  const file = queue.snapshot().items[0].filePath;
  await queue.clearHistory();
  assert.equal(queue.snapshot().items.length, 0);
  assert.ok((await stat(file)).size > 0);
  assert.equal(stats.active, 0);
  assert.ok(
    !(await readdir(path.join(directory, "out"))).some((name) =>
      name.includes(first.id),
    ),
  );
  assert.ok(secondFiles.partial.includes(second.id));
});

test("finished-file deletion requires trash callback and never directly unlinks", async (t) => {
  const { queue } = await queueFixture(t, { count: 1 });
  const [item] = await queue.enqueue([spec()]);
  await until(queue, (snapshot) => snapshot.items[0].status === "completed");
  const file = queue.snapshot().items[0].filePath;
  await assert.rejects(
    queue.remove([item.id], { deleteFiles: true }),
    /Корзин/,
  );
  const trashed = [];
  await queue.remove([item.id], {
    deleteFiles: true,
    trash: async (value) => {
      trashed.push(value);
    },
  });
  assert.deepEqual(trashed, [file]);
  assert.ok((await stat(file)).size);
});

test("stream history is durable, quality-independent and preserves playback positions", async (t) => {
  const { queue, directory } = await queueFixture(t);
  const first = await queue.recordStream(spec(), {
    url: "https://cdn.test/low.m3u8",
    duration: 100,
  });
  await queue.savePlayback(first.id, 40, 100);
  const second = await queue.recordStream(
    { ...spec(), qualityHeight: 720 },
    { url: "https://cdn.test/high.m3u8", duration: 100 },
  );
  assert.equal(first.id, second.id);
  assert.equal(second.playbackPosition, 40);
  assert.equal(second.status, "streamed");
  await queue.shutdown();
  const saved = JSON.parse(
    await readFile(path.join(directory, "data", "queue.json"), "utf8"),
  );
  assert.equal(saved.items[0].playbackPosition, 40);
});

test("corrupt history is not silently replaced; setting validation clamps budgets", async (t) => {
  const { queue, directory } = await queueFixture(t);
  await queue.updateSettings({ concurrentDownloads: 50, parallelism: 99 });
  assert.equal(queue.snapshot().settings.concurrentDownloads, 4);
  assert.equal(queue.snapshot().settings.parallelism, 16);
  await assert.rejects(queue.updateSettings({ unknown: true }));
  await queue.shutdown();
  const file = path.join(directory, "data", "queue.json");
  await writeFile(file, "broken");
  const invalid = new DownloadQueue({
    dataDir: path.join(directory, "data"),
    defaultDirectory: path.join(directory, "out"),
  });
  await assert.rejects(invalid.init());
  await invalid.shutdown();
  assert.equal(await readFile(file, "utf8"), "broken");
});

test("real injected FFmpeg performs local remux with no shell, cancellation removes output", async (t) => {
  const ffmpegPath =
    process.env.REZKALOAD_TEST_FFMPEG || "/opt/homebrew/bin/ffmpeg";
  const check = spawnSync(ffmpegPath, ["-version"], {
    stdio: "ignore",
    shell: false,
  });
  if (check.status !== 0) {
    t.skip("No explicitly located test FFmpeg");
    return;
  }
  const directory = await temp(t),
    source = path.join(directory, "input ; no shell.ts"),
    destination = path.join(directory, "output.mp4.partial");
  await writeFile(source, sample);
  await remux(source, destination, { ffmpegPath, duration: 2 });
  const output = await readFile(destination);
  assert.equal(output.subarray(4, 8).toString(), "ftyp");
  const controller = new AbortController();
  controller.abort();
  await assert.rejects(
    remux(source, path.join(directory, "cancelled.mp4"), {
      ffmpegPath,
      signal: controller.signal,
    }),
  );
});
