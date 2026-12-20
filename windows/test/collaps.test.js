import test from "node:test";
import assert from "node:assert/strict";
import { once } from "node:events";
import { mkdtemp, readFile, rm, stat, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { collapsCatalog } from "../src/core/collaps.js";
import { Provider, PlayerlessPageError, metadata } from "../src/core/provider.js";
import { HTTPClient } from "../src/core/http.js";
import { attributes, parseQualities } from "../src/core/hls.js";
import { DownloadQueue } from "../src/core/queue.js";
import { outputLocation, resolveVoice } from "../src/core/planning.js";
import { remuxArguments } from "../src/core/remux.js";
import { streamManifest } from "../src/core/stream-manifest.js";
import { resolveOfferedSource, shareDescriptor } from "../src/core/watch-source.js";

const embed = "https://api.datavex.ws/embed/kp/689";
const card = "https://go.hdrezka.pro/film.html";
const site = "https://act.hdrezka.inc";
const cinemat = "https://cinemar.cc/embed/1";
const masterURL = "https://cdn.test/master.m3u8?placeholder=yes";
const voice = "Рус. Дублированный";
const movie = `<script>
var lok = 1, randomName= "deadbeef";
function makePlayer(opts) { throw new Error('Not executed'); }
makePlayer({ blocked: false, title: "Название из плеера", poster: 'a,b}',
 source: { hls: ${JSON.stringify(masterURL)},
 audio: {"names":["${voice}","Повтор","Повтор","Повтор"],"order":[12,3,7,19]},
 cc: [{"url":"/ru.vtt","name":"Рус. полные - 1"}] },
 p2p: { tracker: function () { throw new Error('Not executed'); } }
});</script>`;
const blank = '<h1>Название из карточки (2001)</h1><iframe data-src="' + embed + '"></iframe>';
const master = `#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="rus0",DEFAULT=YES,URI="/wrong.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="rus12",URI="/a.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="def7",URI="/another.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="failover",NAME="rus12",URI="https://backup.test/a.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=8000,RESOLUTION=1280x720,AUDIO="audio0"

/720.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=9000,RESOLUTION=1280x720,AUDIO="failover"
https://backup.test/720.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=4000,CODECS="avc1.64001e,mp4a.40.2",RESOLUTION=640x360,AUDIO="audio0"
/v.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=3000,RESOLUTION=640x360,AUDIO="audio0"
/duplicate.m3u8`;

function providerFixture(pages) {
  const requests = [];
  const provider = new Provider({ fetch: async (url, options) => {
    requests.push({ url, ...options });
    const body = pages[new URL(url).origin + new URL(url).pathname];
    return body === undefined ? new Response("not found", { status: 404 }) : new Response(body);
  } });
  return { provider, requests };
}

test("Collaps movie detection, config and source: card metadata wins, voice uses order and no Origin", async () => {
  assert.equal(metadata(blank, card).embedURL, embed);
  assert.equal(metadata(blank + `<iframe src="${cinemat}"></iframe>`, card).embedURL, cinemat);
  for (const invalid of ["https://datavex.ws.evil.test/embed/1", "https://api.datavex.ws/other/1"]) {
    assert.throws(() => metadata(`<iframe src="${invalid}"></iframe>`, card), PlayerlessPageError);
  }
  const { provider, requests } = providerFixture({ [card]: blank, [embed]: movie, "https://cdn.test/master.m3u8": master });
  const catalog = await provider.catalog(card);
  assert.equal(catalog.title, "Название из карточки");
  assert.equal(catalog.year, "2001");
  assert.equal(catalog.collaps, true);
  assert.deepEqual(catalog.nodes.map(n => n.title), [voice, "Повтор", "Повтор (2)", "Повтор (3)"]);
  assert.equal(new Set(catalog.nodes.map(n => n.id)).size, 4);
  const source = await provider.source(catalog, catalog.nodes[0]);
  assert.deepEqual(source.qualities.map(q => [q.height, q.url, q.audioURL]), [
    [720, "https://cdn.test/720.m3u8", "https://cdn.test/a.m3u8"],
    [360, "https://cdn.test/v.m3u8", "https://cdn.test/a.m3u8"],
  ]);
  assert.deepEqual(source.subtitles, [{ url: "https://api.datavex.ws/ru.vtt", label: "Рус. полные - 1" }]);
  assert.equal(requests[1].headers.Referer, card);
  assert.equal(requests[2].url, `${masterURL}&deadbeef`);
  assert.equal(requests[2].method, "GET");
  assert.equal(requests[2].headers.Referer, embed);
  assert.equal(requests[2].headers.Origin, undefined);
  assert.equal((await provider.source(catalog, catalog.nodes[2])).qualities[0].audioURL, "https://cdn.test/another.m3u8");
  const direct = await provider.catalog(embed);
  assert.equal(direct.pageURL, embed);
  assert.equal(direct.title, "Название из плеера");
  assert.equal(requests.at(-1).headers.Referer, undefined);
});

test("Collaps series sorts seasons/episodes, skips blocked groups, and keeps stable folder titles", async () => {
  const episode = (n) => ({ episode: String(n), hls: masterURL, audio: { names: [voice], order: [12] }, duration: 1403 });
  const seasons = [
    { season: 8, episodes: [{ ...episode(1), blocked: true }] },
    { season: 3, episodes: [episode(11), episode(2)] },
    { season: 2, blocked: true, episodes: [episode(1)] },
    { season: 1, episodes: [episode(1), { episode: 2 }] },
  ];
  const html = `<title>Сериал (3 сезон) - 1 серия</title><script>makePlayer({playlist: { current: {season: 3},
    seasons: ${JSON.stringify(seasons)} }, p2p: {}});</script>`;
  const { provider } = providerFixture({ [embed]: html, "https://cdn.test/master.m3u8": master });
  const catalog = await provider.catalog(embed);
  assert.equal(catalog.title, "Сериал");
  assert.deepEqual(catalog.nodes.map(n => [n.title, n.folder.map(e => e.title)]), [
    ["Сезон 1", ["Серия 1"]], ["Сезон 3", ["Серия 2", "Серия 11"]],
  ]);
  const spec = { folderTitles: ["Сезон 3", "Серия 11"], title: catalog.title, voiceTitle: voice, seriesFolders: true };
  assert.equal(outputLocation(spec).name, "S03E11");
  assert.equal((await provider.source(catalog, resolveVoice(catalog, spec))).duration, 1403);
});

test("blocked, missing and unparseable Collaps embeds use existing playerless lookup", async () => {
  const found = `${site}/filmy/found.html`;
  const blocked = movie.replace("blocked: false", "blocked: true");
  assert.deepEqual(collapsCatalog(blocked, embed).nodes, []);
  for (const badEmbed of [blocked, '<script>makePlayer({source: broken});</script>', undefined]) {
    const { provider, requests } = providerFixture({
      [card]: blank, [embed]: badEmbed,
      [`${site}/search/`]: `<div class="postItem"><h2 class="postTitle"><a href="${found}">Название из карточки</a></h2><span class="misc">2001</span></div>`,
      [found]: `<h1>Название из карточки (2001)</h1><iframe src="${cinemat}"></iframe>`,
      [cinemat]: `Cinemar({"file":[{"id":"v","title":"Озвучка","data":{}}]})`,
    });
    await assert.rejects(provider.catalog(card), (error) => error instanceof PlayerlessPageError && error.removed === (badEmbed === blocked));
    assert.equal((await provider.catalog(card, { fallbackSite: site })).foundFor, card);
    assert.ok(requests.some((r) => r.url.startsWith(`${site}/search/`)));
  }
});

test("generic HLS still rejects separate tracks; synthetic player master selects only the requested voice", async () => {
  assert.throws(() => parseQualities(master, masterURL), /отдельным аудио/);
  assert.throws(() => parseQualities(master, masterURL, { audio: 1 }), /аудиодорожка/);
  const quality = parseQualities(master, masterURL, { audio: 7 })[1];
  const manifest = streamManifest(quality, 'Рус. "Озвучка"\n#EXT-X-KEY:METHOD=AES-128');
  const [, , media, stream, video, end] = manifest.split("\n");
  assert.equal(end, "");
  assert.deepEqual(attributes(media), { TYPE: "AUDIO", "GROUP-ID": "a", NAME: "Рус. ’Озвучка’ #EXT-X-KEY:METHOD=AES-128",
    DEFAULT: "YES", AUTOSELECT: "YES", URI: "https://cdn.test/another.m3u8" });
  assert.equal(attributes(stream).AUDIO, "a");
  assert.equal(attributes(stream).CODECS, "avc1.64001e,mp4a.40.2");
  assert.equal(video, "https://cdn.test/v.m3u8");
  assert.equal(streamManifest({ url: video }, voice), null);
  const spec = { pageURL: card, voiceTitle: voice, title: "Фильм", folderTitles: [], qualityHeight: 360 };
  assert.throws(() => shareDescriptor({ spec: { ...spec, pageURL: embed }, url: video, manifest }), /откройте карточку фильма/);
  const offered = shareDescriptor({ spec, url: video, manifest });
  assert.equal(offered.stream, undefined);
  assert.equal((await resolveOfferedSource(null, offered, () => ({ quality }))).quality.audioURL, quality.audioURL);
});

test("FFmpeg plan is local-only, maps two required streams, and handles MP4 and TS", () => {
  const file = (name) => path.join(os.tmpdir(), name);
  for (const format of ["mp4", "ts"]) {
    const args = remuxArguments(file("v.ts"), file("output"), { audio: file("a.ts"), format, duration: 20 });
    assert.deepEqual(args.flatMap((v, i) => v === "-i" ? [args[i + 1]] : []), [file("v.ts"), file("a.ts")]);
    assert.deepEqual(args.flatMap((v, i) => v === "-protocol_whitelist" ? [args[i + 1]] : []), ["file", "file"]);
    assert.deepEqual(args.flatMap((v, i) => v === "-map" ? [args[i + 1]] : []), ["0:v:0", "1:a:0"]);
    assert.equal(args.at(-2), format === "ts" ? "mpegts" : "mp4");
    assert.ok(args.includes("empty_output_stream"));
    assert.ok(args.includes("-isync"));
  }
  assert.throws(() => remuxArguments(file("v.ts"), file("output"), { audio: "https://cdn.test/a.m3u8" }), /локальные файлы/);
});

const sample = await readFile(new URL("../../Tests/RezkaloadCoreTests/Fixtures/sample.ts", import.meta.url));
const vod = (track, lengths) => "#EXTM3U\n" + lengths.map((duration, i) => `#EXTINF:${duration},\n${track}-${i}.ts`).join("\n") + "\n#EXT-X-ENDLIST";

async function downloadFixture(t, { fetchSegment = () => new Response(sample), remuxer } = {}) {
  const directory = await mkdtemp(path.join(os.tmpdir(), "rezka-collaps-"));
  const queues = [];
  t.after(async () => {
    for (const queue of queues) await queue.shutdown();
    await rm(directory, { recursive: true, force: true });
  });
  let resolutions = 0;
  const http = new HTTPClient({ fetch: async (url, options) => {
    assert.equal(options.headers.Origin, undefined);
    const pathname = new URL(url).pathname;
    if (pathname === "/v.m3u8") return new Response(vod("v", [6, 6, 6]));
    if (pathname === "/a.m3u8") return new Response(vod("a", [4, 4, 5, 5]));
    return fetchSegment(pathname, options);
  } });
  const provider = {
    http,
    catalog: async () => ({ directURL: embed, collaps: true }),
    source: async () => {
      resolutions++;
      return { qualities: [{ url: "https://cdn.test/v.m3u8", audioURL: "https://cdn.test/a.m3u8", height: 360 }], referer: embed };
    },
  };
  const launch = async () => {
    const queue = new DownloadQueue({ dataDir: path.join(directory, "profile"), defaultDirectory: directory, provider, remuxer });
    queues.push(queue);
    await queue.init();
    await queue.updateSettings({ parallelism: 1 });
    return queue;
  };
  return { launch, resolutions: () => resolutions };
}

const download = { pageURL: embed, title: "Фильм", qualityHeight: 360, format: "ts", startTime: 7 };

test("two-track queue keeps both checkpoints after pause/relaunch and retries expired video without redownloading audio", { timeout: 10000 }, async (t) => {
  const seen = [];
  let phase = "pause", audioPath;
  const reached = Promise.withResolvers();
  const { launch, resolutions } = await downloadFixture(t, {
    fetchSegment: (pathname, { signal }) => {
      seen.push(pathname);
      if (pathname === "/v-2.ts") {
        if (phase === "pause") {
          reached.resolve();
          return new Promise((_, reject) => signal.addEventListener("abort", () => reject(signal.reason), { once: true }));
        }
        if (phase === "refresh") { phase = "finish"; return new Response("expired", { status: 403 }); }
      }
      return new Response(sample);
    },
    remuxer: async (video, output, { audio, duration, format }) => {
      audioPath = audio;
      assert.equal(duration, 12);
      assert.equal(format, "ts");
      assert.equal((await stat(video)).size, sample.length * 2);
      assert.equal((await stat(audio)).size, sample.length * 3);
      await writeFile(output, "muxed result");
    },
  });
  const queue = await launch();
  const [item] = await queue.enqueue([download]);
  await reached.promise;
  await queue.pause(item.id);
  assert.equal(queue.item(item.id).resume.segmentsDone, 2);
  assert.equal(queue.item(item.id).audioResume.segmentsDone, 4);
  assert.equal(queue.item(item.id).audioResume.firstIndex, 1);
  assert.deepEqual(seen, ["/a-1.ts", "/a-2.ts", "/a-3.ts", "/v-1.ts", "/v-2.ts"]);
  await queue.shutdown();
  seen.length = 0;
  phase = "refresh";
  const reopened = await launch();
  assert.equal(reopened.item(item.id).status, "paused");
  const progress = [];
  reopened.on("change", (snapshot) => progress.push(snapshot.items[0].progress));
  const completed = once(reopened, "completed");
  await reopened.resume(item.id);
  const [finished] = await completed;
  assert.equal(resolutions(), 3);
  assert.deepEqual(seen, ["/v-2.ts", "/v-2.ts"]);
  assert.ok(progress.every((value, i) => i === 0 || value >= progress[i - 1]));
  assert.equal(finished.actualStart, 6);
  assert.equal(finished.audioResume, null);
  assert.equal(await readFile(finished.filePath, "utf8"), "muxed result");
  await assert.rejects(stat(audioPath), { code: "ENOENT" });
});

test("a failed two-track mux never publishes silent video; removing the job discards both partials", { timeout: 10000 }, async (t) => {
  const { launch } = await downloadFixture(t, { remuxer: async () => { throw new Error("Ошибка аудио"); } });
  const queue = await launch();
  const failed = once(queue, "failed");
  const [item] = await queue.enqueue([{ ...download, format: "mp4" }]);
  const [result] = await failed;
  assert.equal(result.filePath, null);
  assert.equal(result.status, "failed");
  const files = queue.files(item);
  assert.ok((await stat(files.partial)).size > 0);
  assert.ok((await stat(files.audio)).size > 0);
  await queue.remove([item.id]);
  for (const file of [files.partial, files.audio, files.muxed, files.scratch])
    await assert.rejects(stat(file), { code: "ENOENT" });
});
