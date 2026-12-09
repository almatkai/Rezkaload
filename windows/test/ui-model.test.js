import test from "node:test";
import assert from "node:assert/strict";
import {
  hierarchy,
  episodes,
  preferredQuality,
  makeSpec,
  filterItems,
  bytes,
  time,
  groupItems,
} from "../src/renderer/model.js";
import { createLoader } from "../src/player/loader.js";

test("arbitrary-depth catalog selects valid descendants after switching ancestor", () => {
  const voice = { id: "v", title: "Русский", data: "payload" };
  const tree = [
    {
      id: "season",
      title: "Сезон",
      folder: [
        {
          id: "part",
          title: "Часть",
          folder: [{ id: "episode", title: "Серия", folder: [voice] }],
        },
      ],
    },
  ];
  const actual = hierarchy(tree, ["removed", "removed"]);
  assert.deepEqual(
    actual.path.map((n) => n.id),
    ["season", "part", "episode"],
  );
  assert.deepEqual(actual.voices, [voice]);
  assert.deepEqual(
    episodes(tree).map((e) => e.path.map((n) => n.title)),
    [["Сезон", "Часть", "Серия"]],
  );
  assert.equal(episodes(tree)[0].voices[0].data, "payload");
});
test("quality fallback uses closest lower quality, or lowest if every quality is higher", () => {
  const qualities = [{ height: 1080 }, { height: 360 }, { height: 720 }];
  assert.equal(preferredQuality(qualities, 900).height, 720);
  assert.equal(preferredQuality(qualities, 240).height, 360);
  assert.equal(preferredQuality([], 1080), undefined);
});
test("durable spec stores names and optional clipping position without ephemeral URLs", () => {
  const spec = makeSpec(
    { pageURL: "https://example.org/movie", title: "Фильм" },
    [{ title: "Серия 2", id: "temporary" }],
    { title: "Русский", data: "token" },
    { height: 720, url: "https://cdn.org/expiring" },
    { format: "mp4", seriesFolders: true },
  );
  assert.deepEqual(spec.folderTitles, ["Серия 2"]);
  assert.equal(spec.startTime, null);
  assert.equal(spec.voiceTitle, "Русский");
  assert.equal("url" in spec, false);
});
test("history filters combine terminal status, Russian search and independent watched state", () => {
  const items = [
    { id: "a", status: "downloading", movieName: "Фильм", watched: false },
    {
      id: "b",
      status: "streamed",
      movieName: "Сериал",
      spec: { folderTitles: ["Серия 2"] },
      watched: true,
    },
    { id: "c", status: "completed", movieName: "Сериал", watched: false },
  ];
  assert.deepEqual(
    filterItems(items, "history", "СЕРИЯ", "yes").map((i) => i.id),
    ["b"],
  );
  assert.deepEqual(
    filterItems(items, "active").map((i) => i.id),
    ["a"],
  );
  assert.equal(bytes(null), "—");
  assert.equal(time(3661), "1:01:01");
});
test("IPC loader preserves binary ranges and emits measured completed stats", async () => {
  const calls = [];
  const data = new Uint8Array([0, 128, 255]).buffer;
  const Loader = createLoader({
    playerRequest: async (...args) => {
      calls.push(args);
      return { data, url: "https://cdn.org/segment" };
    },
    playerCancel: async () => {},
  });
  const loader = new Loader();
  await new Promise((resolve, reject) =>
    loader.load(
      {
        url: "https://cdn.org/segment",
        responseType: "arraybuffer",
        rangeStart: 4,
        rangeEnd: 7,
      },
      { timeout: 1000 },
      {
        onSuccess(response, stats) {
          try {
            assert.deepEqual([...new Uint8Array(response.data)], [0, 128, 255]);
            assert.equal(stats.loaded, 3);
            assert.equal(calls[0][2], "bytes=4-6");
            resolve();
          } catch (e) {
            reject(e);
          }
        },
        onError: reject,
        onTimeout: () => reject(Error("unexpected timeout")),
      },
    ),
  );
  loader.destroy();
});
test("IPC loader cancellation aborts main request and ignores late completion", async () => {
  let complete;
  let cancelled = 0;
  let succeeded = 0;
  const Loader = createLoader({
    playerRequest: () => new Promise((resolve) => (complete = resolve)),
    playerCancel: async () => {
      cancelled++;
    },
  });
  const loader = new Loader();
  loader.load(
    { url: "https://cdn.org/x" },
    { timeout: 1000 },
    {
      onSuccess: () => succeeded++,
      onError: () => assert.fail("late error"),
      onTimeout: () => assert.fail("timeout"),
    },
  );
  loader.abort();
  complete({ data: new ArrayBuffer(1), url: "https://cdn.org/x" });
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(cancelled, 1);
  assert.equal(succeeded, 0);
  assert.equal(loader.stats.aborted, true);
});

test("history grouping keeps each title contiguous and dates newest first", () => {
  const items = [
    { id: 1, spec: { title: "А" }, downloadedDate: "2026-01-01" },
    { id: 2, spec: { title: "Б" }, downloadedDate: "2026-03-01" },
    { id: 3, spec: { title: "А" }, lastPlayedDate: "2026-02-01" },
  ];
  assert.deepEqual(
    groupItems(items, "title").map((i) => i.id),
    [1, 3, 2],
  );
  assert.deepEqual(
    groupItems(items, "date").map((i) => i.id),
    [2, 3, 1],
  );
});
