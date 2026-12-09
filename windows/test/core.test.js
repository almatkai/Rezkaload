import test from "node:test";
import assert from "node:assert/strict";
import { readFile, mkdtemp, writeFile, rm, mkdir } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import {
  Provider,
  metadata,
  catalogNodes,
  decodeCatalog,
  jsonArgument,
  searchResults,
} from "../src/core/provider.js";
import {
  parseMedia,
  parseQualities,
  attributes,
  playlistFingerprint,
  segmentAt,
} from "../src/core/hls.js";
import { HTTPClient, HTTPStatusError } from "../src/core/http.js";
import {
  resolveVoice,
  chooseQuality,
  batchSpecs,
  episodePaths,
  outputLocation,
  playbackResume,
} from "../src/core/planning.js";
import {
  parseSubtitles,
  toSRT,
  subtitleTracks,
  findSidecars,
  decodeSubtitles,
  preferredSubtitle,
} from "../src/core/subtitles.js";
import {
  safeFilename,
  webURL,
  publish,
  Semaphore,
  atomicJSON,
} from "../src/core/util.js";

const fixtures = new URL(
  "../../Tests/RezkaloadCoreTests/Fixtures/",
  import.meta.url,
);
const fixture = (name) => readFile(new URL(name, fixtures), "utf8");
const base = "https://cdn.example/path/media.m3u8";
const media =
  "#EXTM3U\n#EXTINF:6,\nseg-1.ts\n#EXTINF:2,\nseg-2.ts\n#EXT-X-ENDLIST";
const response = (value, options = {}) => new Response(value, options);
async function temp(t) {
  const dir = await mkdtemp(path.join(os.tmpdir(), "rezka-core-"));
  t.after(() => rm(dir, { recursive: true, force: true }));
  return dir;
}

test("real movie metadata and codec contain all actual voices", async () => {
  const catalog = metadata(await fixture("movie-page.html"), base);
  assert.equal(catalog.title, "Шёпот за окном");
  assert.equal(catalog.originalTitle, "The Whisper Man");
  assert.equal(catalog.year, "2026");
  assert.ok(catalog.posterURL);
  const nodes = catalogNodes(await fixture("movie-embed.html"));
  assert.equal(nodes.length, 6);
  assert.equal(nodes.at(-1).title, "English (Original)");
  assert.ok(
    nodes.every((node) => !node.folder && !node.title.includes("<img")),
  );
  assert.equal(decodeCatalog("#235W10="), "[]");
  assert.throws(() => decodeCatalog("#2xxinvalid"));
  assert.throws(() =>
    catalogNodes('Cinemar({"file":[{"id":"1","title":"bad"}]})'),
  );
  assert.throws(() => jsonArgument('Cinemar({"a":1'));
  assert.deepEqual(
    jsonArgument('Cinemar({"a":"escaped \\" }","nested":{"v":1}})'),
    { a: 'escaped " }', nested: { v: 1 } },
  );
});

test("complete real series tree, title-based refresh resolution and batches", async () => {
  const nodes = catalogNodes(await fixture("series-embed.html"));
  assert.equal(nodes.length, 8);
  assert.equal(nodes.flatMap((node) => node.folder).length, 73);
  assert.equal(
    nodes.flatMap((node) => node.folder).flatMap((node) => node.folder).length,
    219,
  );
  const paths = episodePaths(nodes);
  assert.equal(paths.length, 73);
  const catalog = {
    pageURL: base,
    title: "Игра престолов",
    year: "2011",
    nodes,
  };
  const specs = batchSpecs(catalog, {
    voiceTitle: paths[0].at(-1).folder[0].title,
    paths: paths.slice(0, 3),
  });
  assert.equal(specs.length, 3);
  assert.ok(resolveVoice(catalog, specs[0]).data);
  assert.throws(
    () => resolveVoice(catalog, { ...specs[0], folderTitles: ["Missing"] }),
    /больше нет/,
  );
  assert.throws(
    () => resolveVoice(catalog, { ...specs[0], voiceTitle: "Missing" }),
    /недоступна/,
  );
  assert.deepEqual(outputLocation(specs[0]), {
    folders: ["Игра престолов", "Сезон 01"],
    name: "S01E01",
  });
  assert.equal(
    chooseQuality([{ height: 1080 }, { height: 480 }, { height: 720 }], 900)
      .height,
    720,
  );
  assert.equal(
    chooseQuality([{ height: 1080 }, { height: 480 }], 240).height,
    480,
  );
});

test("metadata handles lazy iframes, entities, graphs and rejects lookalike hosts", () => {
  const html = `<script type='application/ld+json'>{"@graph":[{"@type":"Movie","name":"Film","alternateName":"Original","dateCreated":"2020-01-01","image":"/poster.jpg","video":{"embedUrl":"https://cinemar.cc/embed/2/x"}}]}</script><h1>Фильм &amp; &#x41;</h1><iframe data-src='//cinemar.cc/embed/2/x?one=1&amp;two=2'></iframe>`;
  const result = metadata(html, base);
  assert.equal(result.title, "Фильм & A");
  assert.equal(result.posterURL, "https://cdn.example/poster.jpg");
  assert.ok(result.embedURL.endsWith("one=1&two=2"));
  assert.throws(() =>
    metadata(`<iframe src='https://cinemar.cc.evil.test/x'></iframe>`, base),
  );
});

test("real search fixture extracts catalog cards without executing source scripts", async () => {
  const results = searchResults(
    await fixture("search-page.html"),
    "https://example.com/search/",
  );
  assert.ok(results.length >= 2);
  assert.ok(
    results.every(
      (result) => result.title && result.url.startsWith("https://"),
    ),
  );
  assert.ok(results.some((result) => result.posterURL));
});

test("actual master/media fixtures: qualities, duration, fingerprint and exact segment boundaries", async () => {
  const qualities = parseQualities(await fixture("master.m3u8"), base);
  assert.deepEqual(
    qualities.map((q) => q.height),
    [1080, 720, 480, 360, 240],
  );
  assert.equal(qualities[1].bandwidth, 2692000);
  assert.equal(
    qualities[1].url,
    "https://cdn.example/path/720.mp4:hls:manifest-v1-a4.m3u8",
  );
  assert.equal(
    attributes('#EXT-X-STREAM-INF:BANDWIDTH=42,CODECS="avc1.4d,aac"').CODECS,
    "avc1.4d,aac",
  );
  const playlist = parseMedia(await fixture("media.m3u8"), base);
  assert.equal(playlist.segments.length, 617);
  assert.ok(Math.abs(playlist.duration - 3697.173) < 0.001);
  assert.deepEqual(segmentAt(parseMedia(media, base), 7), {
    index: 1,
    start: 6,
  });
  const modified = playlist.segments.map((segment) => ({
    ...segment,
    url: `https://other.test/new-token/${new URL(segment.url).pathname.split("/").pop()}?token=changed`,
  }));
  assert.equal(playlistFingerprint(modified), playlist.fingerprint);
  modified[0].duration++;
  assert.notEqual(playlistFingerprint(modified), playlist.fingerprint);
});

test("strict unsupported/truncated/live playlists fail terminally instead of saving silent video", () => {
  for (const tag of [
    '#EXT-X-KEY:METHOD=AES-128,URI="key"',
    '#EXT-X-MAP:URI="init.mp4"',
    "#EXT-X-BYTERANGE:20@0",
    "#EXT-X-DISCONTINUITY",
    "#EXT-X-GAP",
    '#EXT-X-PART:DURATION=1,URI="a"',
    '#EXT-X-DEFINE:NAME="x",VALUE="v"',
  ]) {
    assert.throws(
      () =>
        parseMedia(`#EXTM3U\n${tag}\n#EXTINF:6,\nseg.ts\n#EXT-X-ENDLIST`, base),
      (error) => error.recovery === "unavailable",
    );
  }
  for (const text of [
    "#EXTM3U\n#EXTINF:6,\nseg.ts",
    "#EXTM3U\n#EXTINF:NaN,\nseg.ts\n#EXT-X-ENDLIST",
    "#EXTM3U\n#EXTINF:6,\n#EXT-X-ENDLIST",
    "#EXTM3U\nseg.ts\n#EXT-X-ENDLIST",
    media + "\nextra.ts",
  ])
    assert.throws(() => parseMedia(text, base));
  assert.throws(() =>
    parseQualities(
      '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=12,AUDIO="separate"\nstream.m3u8',
      base,
    ),
  );
  assert.throws(() => parseQualities("<html>Error</html>", base));
});

test("HTTP(S) URL validation, Windows filenames, and collision-safe publication", async (t) => {
  for (const url of [
    "file:///etc/passwd",
    "https://user:pass@example.com/a",
    "javascript:alert(1)",
  ])
    assert.throws(() => webURL(url));
  for (const name of ["CON", "con.mp4", "LPT1", "NUL"])
    assert.ok(safeFilename(name).startsWith("_"));
  assert.equal(safeFilename("a. "), "a");
  assert.ok(Buffer.byteLength(safeFilename("🎬".repeat(100))) <= 180);
  assert.ok(!safeFilename("../a:b\\c").includes("/"));
  const dir = await temp(t);
  const partial = path.join(dir, "partial");
  await writeFile(partial, "new");
  await writeFile(path.join(dir, "Film.ts"), "old");
  const file = await publish(partial, dir, "Film", "ts");
  assert.equal(path.basename(file), "Film (2).ts");
  assert.equal(await readFile(path.join(dir, "Film.ts"), "utf8"), "old");
  assert.equal(await readFile(file, "utf8"), "new");
  const state = path.join(dir, "state.json");
  await writeFile(state, "previous");
  await assert.rejects(atomicJSON(state, { excessive: "data" }, 2), /бюджет/);
  assert.equal(await readFile(state, "utf8"), "previous");
});

test("HTTP limits declared and streaming bodies, rejects partial video, bounded temporary retries", async (t) => {
  const dir = await temp(t);
  const destination = path.join(dir, "segment");
  const oversized = new HTTPClient({
    fetch: async () => response("x", { headers: { "content-length": "100" } }),
    documentLimit: 10,
  });
  await assert.rejects(oversized.document(base), /бюджет/);
  const streaming = new HTTPClient({
    fetch: async () => response("x".repeat(11)),
    documentLimit: 10,
  });
  await assert.rejects(streaming.document(base), /бюджет/);
  const partial = new HTTPClient({
    fetch: async () => response("abc", { status: 206 }),
    retryDelay: 1,
  });
  await assert.rejects(
    partial.segment(base, destination),
    (error) => error.status === 206,
  );
  let calls = 0;
  const retry = new HTTPClient({
    fetch: async () => {
      calls++;
      return response("busy", { status: 503 });
    },
    retryDelay: 1,
  });
  await assert.rejects(retry.segment(base, destination), HTTPStatusError);
  assert.equal(calls, 3);
  calls = 0;
  const missing = new HTTPClient({
    fetch: async () => {
      calls++;
      return response("missing", { status: 404 });
    },
    retryDelay: 1,
  });
  await assert.rejects(missing.segment(base, destination));
  assert.equal(calls, 1);
});

test("manual redirects validate every destination and apply POST redirect semantics", async () => {
  const methods = [];
  let count = 0;
  const http = new HTTPClient({
    fetch: async (url, options) => {
      methods.push(options.method);
      return count++
        ? response("done")
        : response("", { status: 302, headers: { location: "/next" } });
    },
  });
  const document = await http.document(base, { body: "opaque" });
  assert.equal(document.url, "https://cdn.example/next");
  assert.deepEqual(methods, ["POST", "GET"]);
  const bad = new HTTPClient({
    fetch: async () =>
      response("", { status: 302, headers: { location: "file:///bad" } }),
  });
  await assert.rejects(bad.document(base), /HTTP/);
  count = 0;
  const loop = new HTTPClient({
    fetch: async () => {
      count++;
      return response("", { status: 302, headers: { location: "/again" } });
    },
  });
  await assert.rejects(loop.document(base));
  assert.equal(count, 9);
});

test("HTTP session preserves redirect cookies while enforcing domain, path and Secure scope", async () => {
  const requests = [];
  const http = new HTTPClient({
    fetch: async (url, options) => {
      requests.push({ url, cookie: options.headers.Cookie || "" });
      if (requests.length === 1) {
        const headers = new Headers({
          location: "https://b.example.com/private/next",
        });
        for (const cookie of [
          "host=one; Path=/",
          "shared=two; Domain=example.com; Path=/",
          "secure=three; Domain=example.com; Path=/; Secure",
          "private=four; Domain=example.com; Path=/private",
          "evil=five; Domain=evil.test; Path=/",
          "suffix=six; Domain=com; Path=/",
        ])
          headers.append("set-cookie", cookie);
        return response("", { status: 302, headers });
      }
      if (requests.length === 2)
        return response("", {
          status: 302,
          headers: { location: "http://b.example.com/public/final" },
        });
      return response("done");
    },
  });
  await http.document("https://a.example.com/start");
  assert.equal(requests[0].cookie, "");
  assert.ok(requests[1].cookie.includes("shared=two"));
  assert.ok(requests[1].cookie.includes("secure=three"));
  assert.ok(requests[1].cookie.includes("private=four"));
  assert.ok(!requests[1].cookie.includes("host=one"));
  assert.ok(!requests[1].cookie.includes("evil="));
  assert.ok(!requests[1].cookie.includes("suffix="));
  assert.equal(requests[2].cookie, "shared=two");
  const shared = new HTTPClient({
    cookieJar: http.cookieJar,
    fetch: async (_url, options) => {
      assert.ok(options.headers.Cookie.includes("host=one"));
      return response("done");
    },
  });
  await shared.document("https://a.example.com/another");
});

test("provider refresh flow posts opaque payload, referer, mirror fallback and source subtitles", async () => {
  const page = await fixture("movie-page.html"),
    embed = await fixture("movie-embed.html");
  const requests = [];
  const http = new HTTPClient({
    fetch: async (url, options) => {
      requests.push({ url, options });
      if (new URL(url).hostname === "lv.example.com")
        throw new TypeError("fetch failed", { cause: { code: "ENOTFOUND" } });
      if (url.includes("/api/playlist/load"))
        return response(
          JSON.stringify({
            success: true,
            data: { file: base, duration: 8, subtitle: "[Русский]/rus.vtt" },
          }),
        );
      if (url === base) return response(media);
      if (new URL(url).hostname === "cinemar.cc") return response(embed);
      return response(page);
    },
  });
  const provider = new Provider({ http });
  const catalog = await provider.catalog("https://lv.example.com/movie?q=1");
  assert.equal(catalog.pageURL, "https://example.com/movie?q=1");
  assert.equal(provider.mirrors.get("lv.example.com"), "example.com");
  const source = await provider.source(catalog, catalog.nodes[0]);
  assert.equal(source.duration, 8);
  assert.equal(source.subtitles[0].label, "Русский");
  const post = requests.find((request) =>
    request.url.includes("/api/playlist/load"),
  );
  assert.equal(JSON.parse(post.options.body), catalog.nodes[0].data);
  assert.equal(post.options.headers.Referer, catalog.embedURL);
  requests.length = 0;
  await provider.catalog("https://lv.example.com/movie?q=1");
  assert.equal(new URL(requests[0].url).hostname, "example.com");
});

test("mirror fallback never hides HTTP failures or cancellation", async () => {
  let calls = 0;
  const provider = new Provider({
    fetch: async () => {
      calls++;
      return response("denied", { status: 403 });
    },
  });
  await assert.rejects(provider.catalog("https://lv.example.com/movie"));
  assert.equal(calls, 1);
  const controller = new AbortController();
  controller.abort();
  await assert.rejects(
    provider
      .catalog(base, { signal: controller.signal })
      .then(() =>
        provider.source({ directURL: base, pageURL: base }, null, {
          signal: controller.signal,
        }),
      ),
  );
});

test("subtitle parser handles SRT/VTT, overlaps, formatting/entities and shift", () => {
  const text =
    "WEBVTT\n\nNOTE ignore --> invalid\n\n1\n00:00:01.000 --> 00:00:05.000 align:center\n<v voice><b>Hello</b> &amp; bye\n\n00:02,000 --> 00:03,500\n{\\an8}Second";
  const cues = parseSubtitles(text);
  assert.deepEqual(cues, [
    { start: 1, end: 5, text: "Hello & bye" },
    { start: 2, end: 3.5, text: "Second" },
  ]);
  const srt = toSRT(text, 2);
  assert.ok(srt.includes("00:00:00,000 --> 00:00:03,000"));
  assert.ok(!srt.includes("<b>"));
  assert.deepEqual(
    subtitleTracks(
      "[Русский]/rus.vtt,[English]https://cdn.test/eng.vtt,[Bad]file:///etc/a",
      base,
    ).map((track) => track.label),
    ["Русский", "English"],
  );
  assert.equal(decodeSubtitles(new Uint8Array([0xff, 0xfe, 0x41, 0x00])), "A");
  assert.equal(
    preferredSubtitle([{ code: "eng" }, { code: "rus" }], "ru-RU").code,
    "rus",
  );
  assert.equal(playbackResume(96, 100), null);
  assert.equal(playbackResume(40, 100), 40);
});

test("subtitle sidecars match exact video stem, hidden or visible", async (t) => {
  const dir = await temp(t);
  await mkdir(path.join(dir, "folder.srt"));
  for (const file of [
    "S01E01.ts",
    ".S01E01.rus.srt",
    "S01E01.eng.vtt",
    "S01E010.eng.srt",
    "S01E01.srt",
  ])
    await writeFile(path.join(dir, file), "");
  const options = await findSidecars(path.join(dir, "S01E01.ts"));
  assert.equal(options.length, 3);
  assert.ok(options.every((option) => !option.path.includes("S01E010")));
});

test("global request semaphore drains cancellation and hands off capacity", async () => {
  const slots = new Semaphore(1),
    release = await slots.acquire();
  const controller = new AbortController();
  const cancelled = slots.acquire(controller.signal);
  controller.abort();
  await assert.rejects(cancelled);
  release();
  const next = await slots.acquire();
  assert.equal(slots.active, 1);
  next();
  assert.equal(slots.active, 0);
});
