import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { DownloadQueue } from "../src/core/queue.js";
import { HTTPClient } from "../src/core/http.js";

test(
  "burst of twice the maximum video slots stays within global requests and finishes every file",
  { timeout: 30_000 },
  async () => {
    const root = await mkdtemp(path.join(tmpdir(), "rezkaload-burst-"));
    const segment = await readFile(
      new URL(
        "../../Tests/RezkaloadCoreTests/Fixtures/sample.ts",
        import.meta.url,
      ),
    );
    let inFlight = 0,
      peakRequests = 0,
      peakVideos = 0;
    const http = new HTTPClient({
      requestLimit: 32,
      fetch: async (url, { signal }) => {
        if (String(url).endsWith(".m3u8"))
          return new Response(
            "#EXTM3U\n#EXT-X-TARGETDURATION:2\n" +
              Array.from(
                { length: 12 },
                (_, i) => `#EXTINF:2,\nseg${i}.ts\n`,
              ).join("") +
              "#EXT-X-ENDLIST\n",
          );
        inFlight++;
        peakRequests = Math.max(peakRequests, inFlight);
        try {
          await new Promise((resolve, reject) => {
            const timer = setTimeout(resolve, 50);
            signal.addEventListener(
              "abort",
              () => {
                clearTimeout(timer);
                reject(signal.reason);
              },
              { once: true },
            );
          });
          return new Response(segment, {
            headers: {
              "Content-Type": "video/mp2t",
              "Content-Length": String(segment.length),
            },
          });
        } finally {
          inFlight--;
        }
      },
    });
    const provider = {
      http,
      mirrors: new Map(),
      catalog: async (pageURL) => ({ pageURL, directURL: pageURL, nodes: [] }),
      source: async (catalog) => ({
        qualities: [{ url: catalog.pageURL, height: 0, bandwidth: 0 }],
        referer: catalog.pageURL,
        subtitles: [],
      }),
    };
    const queue = new DownloadQueue({
      dataDir: path.join(root, "state"),
      defaultDirectory: path.join(root, "videos"),
      provider,
    });
    try {
      await queue.init();
      await queue.updateSettings({
        concurrentDownloads: 4,
        parallelism: 16,
        format: "ts",
        notifications: false,
      });
      const done = new Promise((resolve, reject) => {
        queue.on("change", (snapshot) => {
          peakVideos = Math.max(
            peakVideos,
            snapshot.items.filter((i) => i.status === "downloading").length,
          );
          const failed = snapshot.items.find((i) => i.status === "failed");
          if (failed) reject(new Error(failed.errorMessage));
          if (
            snapshot.items.length === 8 &&
            snapshot.items.every((i) => i.status === "completed")
          )
            resolve();
        });
      });
      await queue.enqueue(
        Array.from({ length: 8 }, (_, i) => ({
          pageURL: `https://fixture.test/video${i}/media.m3u8`,
          title: `Видео ${i}`,
          folderTitles: [],
          format: "ts",
          seriesFolders: false,
        })),
      );
      await done;
      assert.ok(peakVideos <= 4, `active videos ${peakVideos}`);
      assert.ok(peakVideos >= 2, "the test exercised parallel video downloads");
      assert.ok(peakRequests <= 32, `requests ${peakRequests}`);
      assert.ok(
        peakRequests >= 16,
        `the test exercised the request budget (${peakRequests})`,
      );
      for (const item of queue.snapshot().items) {
        const output = await readFile(item.filePath);
        assert.equal(output.length, segment.length * 12);
        assert.deepEqual(output, Buffer.concat(Array(12).fill(segment)));
      }
      console.log(
        `Synthetic burst: videos=${peakVideos}, requests=${peakRequests}, RSS=${Math.round(process.memoryUsage().rss / 1048576)} MiB`,
      );
    } finally {
      await queue.shutdown();
      await rm(root, { recursive: true, force: true });
    }
  },
);
