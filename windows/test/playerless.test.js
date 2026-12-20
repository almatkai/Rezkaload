import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import {
  Provider,
  PlayerlessPageError,
  metadata,
  sameMedia,
} from "../src/core/provider.js";

// Cards from HDrezka look-alikes (ag.hdrezka-best.site) carry the description but
// no player: a banner says the right holder had the video removed.
const fixtures = new URL("../../Tests/RezkaloadCoreTests/Fixtures/", import.meta.url);
const fixture = (name) => readFile(new URL(name, fixtures), "utf8");
const lookalike =
  "https://ag.hdrezka-best.site/films/1-fantasy/76146-chelovek-pauk-novyj-den-2026.html";
const removedCard = (title) => `
  <h1>${title}</h1>
  <iframe width="700" height="400" data-src="https://www.youtube.com/embed/xbZikQXM6QY?autoplay=1"></iframe>
  <div class="fsubtext">Плеер также доступен на телефоне и планшете.</div>
  <div><center><img itemprop="image" title="Заблокировано по просьбе правообладателя" src="/templates/rezka/images/block.png"><center></div>`;
const card = (title, info, url) => `
  <div class="postItem" data-id="1"><div class="postItem-title">
    <h2 class="postTitle"><a href="${url}" title="${title}">${title}</a></h2>
    <span class="misc">${info}</span></div></div>`;
const result = (title, info, path) => ({
  url: `https://act.hdrezka.inc/filmy/${path}.html`,
  title,
  info,
});

test("removed card names the film without the year in the title", () => {
  assert.throws(
    () => metadata(removedCard("Гарри Поттер и философский камень (2001)"), lookalike),
    (error) =>
      error instanceof PlayerlessPageError &&
      error.title === "Гарри Поттер и философский камень" &&
      error.year === "2001" &&
      error.removed === true &&
      error.message ===
        "Сайт убрал это видео по просьбе правообладателя. Вставьте карточку фильма/сериала с HDrezka или прямую ссылку .m3u8.",
  );
  assert.throws(
    () => metadata("<h1>Film</h1><iframe src='https://cinemar.cc.evil.test/a'></iframe>", lookalike),
    (error) => error instanceof PlayerlessPageError && !error.removed && error.year === "",
  );
});

test("same title and year picks the film among sequels and a same-named series", () => {
  const results = [
    result("Гарри Поттер и Тайная комната", "2002, фэнтези", "16242-tajnaja-komnata"),
    result("Гарри Поттер и философский камень", "2026, фэнтези, драма", "116426-serial"),
    result("Гарри Поттер и философский камень", "2001, семейный, фэнтези", "23114-filosofskij-kamen"),
  ];
  assert.equal(
    sameMedia("Гарри Поттер и философский камень", "2001", results)?.url,
    "https://act.hdrezka.inc/filmy/23114-filosofskij-kamen.html",
  );
  assert.ok(sameMedia("елки 2", "2011", [result("Ёлки — 2", "2011, комедия", "elki-2")]));
});

test("a lone title one year off matches; another film or an ambiguous title does not", () => {
  const dune = [result("Дюна", "2021, фантастика", "dune"), result("Дюна", "1984, фантастика", "dune-1984")];
  assert.equal(sameMedia("Дюна", "2020", dune)?.url, "https://act.hdrezka.inc/filmy/dune.html");
  assert.equal(sameMedia("Дюна", "2000", dune), null);
  assert.equal(sameMedia("Дюна: Часть вторая", "2024", dune), null);
  assert.ok(sameMedia("Дюна", "", dune.slice(0, 1)));
  assert.equal(sameMedia("Дюна", "", dune), null);
});

test("each name of a double title is looked up and messages say what was found", () => {
  const missing = new PlayerlessPageError({ title: "Чикаго в огне / Пожарные Чикаго", year: "2012", removed: true });
  assert.deepEqual(missing.titles, ["Чикаго в огне", "Пожарные Чикаго"]);
  const film = new PlayerlessPageError({ title: "Гарри Поттер и философский камень", year: "2001", removed: true });
  assert.equal(
    film.lookedUp("act.hdrezka.inc", false).message,
    "Сайт убрал это видео по просьбе правообладателя. На act.hdrezka.inc «Гарри Поттер и философский камень» (2001) тоже не нашёлся. Попробуйте найти его по названию.",
  );
  assert.equal(
    film.lookedUp("act.hdrezka.inc", true).message,
    "Сайт убрал это видео по просьбе правообладателя. На act.hdrezka.inc «Гарри Поттер и философский камень» (2001) есть, но тоже без видео: смотреть его сейчас негде.",
  );
});

/** A fake web: the look-alike card, the working site's search and card, and the player. */
async function web(pages) {
  const requested = [];
  const fetch = async (input) => {
    const url = String(input instanceof Request ? input.url : input);
    requested.push(url);
    const key = Object.keys(pages).find((prefix) => url.startsWith(prefix));
    if (!key) return new Response("not found", { status: 404 });
    return new Response(pages[key], { headers: { "content-type": "text/html; charset=utf-8" } });
  };
  return { provider: new Provider({ fetch }), requested };
}

test("a look-alike card opens the same film from the search site", async () => {
  const found = "https://act.hdrezka.inc/filmy/116338-chelovek-pauk-novyy-den.html";
  const { provider, requested } = await web({
    [lookalike]: removedCard("Человек-паук: Новый день (2026)"),
    "https://act.hdrezka.inc/search/": card("Человек-паук: Новый день", "2026, фантастика, боевик", found),
    [found]: await fixture("movie-page.html"),
    "https://cinemar.cc/": await fixture("movie-embed.html"),
  });
  const catalog = await provider.catalog(lookalike, { fallbackSite: "https://act.hdrezka.inc" });
  assert.equal(catalog.pageURL, found);
  assert.equal(catalog.foundFor, lookalike);
  assert.equal(catalog.nodes.length, 6);
  assert.ok(requested.some((url) => url.includes("/search/") && url.includes("q=")));
});

test("without a search site, or when the film is missing or playerless there, the error says so", async () => {
  const empty = await web({
    [lookalike]: removedCard("Клан Сопрано (1999)"),
    "https://act.hdrezka.inc/search/": card("Клан", "2020, драма", "https://act.hdrezka.inc/serialy/70311-klan.html"),
  });
  await assert.rejects(empty.provider.catalog(lookalike), /Вставьте карточку/);
  await assert.rejects(
    empty.provider.catalog(lookalike, { fallbackSite: "https://act.hdrezka.inc" }),
    /На act\.hdrezka\.inc «Клан Сопрано» \(1999\) тоже не нашёлся/,
  );
  const trailerOnly = "https://act.hdrezka.inc/filmy/23114-garri-potter-i-filosofskij-kamen.html";
  const bare = await web({
    [lookalike]: removedCard("Гарри Поттер и философский камень (2001)"),
    "https://act.hdrezka.inc/search/": card("Гарри Поттер и философский камень", "2001, фэнтези", trailerOnly),
    [trailerOnly]: "<h1>Гарри Поттер и философский камень</h1><iframe src='https://www.youtube.com/embed/x'></iframe>",
  });
  await assert.rejects(
    bare.provider.catalog(lookalike, { fallbackSite: "https://act.hdrezka.inc" }),
    /есть, но тоже без видео/,
  );
});
