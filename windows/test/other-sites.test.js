import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import {
  Provider,
  PlayerlessPageError,
  metadata,
  cardName,
  similarMedia,
  isBotCheck,
} from "../src/core/provider.js";
import { decodeText } from "../src/core/http.js";

// Kinogo mirrors, KinoBar and HDrezka clones (go.hdrezka.pro): cards with another
// player, cards behind a robot check, cards in windows-1251.
const fixtures = new URL("../../Tests/RezkaloadCoreTests/Fixtures/", import.meta.url);
const fixture = (name) => readFile(new URL(name, fixtures), "utf8");
const kinogo = "https://kz.kinogo.ai/filmy/6962-chelovek-pauk-4-novyj-den.html";
const kinogoCard = `
  <html><head><title>Человек Паук 4: Новый день 2026 смотреть онлайн бесплатно на киного</title>
  <meta property="og:title" content="Человек Паук 4: Новый день 2026 смотреть онлайн бесплатно на киного"></head><body>
  <h1>Человек Паук 4: Новый день (2026)</h1>
  <span style="font-style: italic;">Spider-Man: Brand New Day</span>
  <div class="r-1"><div class="rl-1">Название:</div><div class="rl-3">Spider-Man: Brand New Day</div></div>
  <div class="r-1"><div class="rl-1">Год выпуска:</div><div class="rl-2"><a href="/2026/">2026</a></div></div>
  <iframe src="https://api.datavex.ws/embed/movie/90039"></iframe></body></html>`;
const cloneCard = `
  <html><head><title>Симпсоны The Simpsons (1989) смотреть онлайн</title>
  <meta property="og:title" content="Симпсоны"></head><body>
  <h1 itemprop="name">Симпсоны 38 сезон 11 серия</h1>
  <div class="pmovie__original-title" itemprop="alternateName">The Simpsons</div>
  <div class="pmovie__year"><span>США</span><span>1989</span><span>22 мин.</span></div>
  <iframe src="https://api.datavex.ws/embed/movie/358?host=kinogo.cc"></iframe>
  <a href="#"><span id="dle-captcha"><img src="/engine/modules/antibot/antibot.php"></span></a></body></html>`;
const result = (title, info, path) => ({
  url: `https://act.hdrezka.inc/filmy/${path}.html`,
  title,
  info,
});
function playerless(html, url = kinogo) {
  try {
    // Exercise the lookup metadata used after an embed is unavailable.
    metadata(html, url, { allowCollaps: false });
  } catch (error) {
    if (error instanceof PlayerlessPageError) return error;
    throw error;
  }
  return null;
}

test("a kinogo card gives its name, year and original name", () => {
  const page = playerless(kinogoCard);
  assert.equal(page.title, "Человек Паук 4: Новый день");
  assert.equal(page.year, "2026");
  assert.equal(page.originalTitle, "Spider-Man: Brand New Day");
  assert.deepEqual(page.titles, ["Человек Паук 4: Новый день"]);
  assert.equal(page.removed, false);
});

test("a clone card drops the episode from its name", () => {
  const page = playerless(cloneCard, "https://go.hdrezka.pro/45045-simpsony-simpsons-1989.html");
  assert.equal(page.title, "Симпсоны");
  assert.equal(page.year, "1989");
  assert.equal(page.originalTitle, "The Simpsons");
});

test("a missing foreign name is not a name; a Cinemar card shows its name without the year", () => {
  const page = playerless(`
    <h1>Битва моторов (2026)</h1><div>Год выпуска: <a>2026</a></div>
    <div>Зарубежное название: <span>Отсутствует</span></div><iframe src="https://api.datavex.ws/embed/movie/1"></iframe>`);
  assert.equal(page.title, "Битва моторов");
  assert.equal(page.originalTitle, "");
  const catalog = metadata(
    '<h1>Битва моторов (2026)</h1><iframe data-src="https://cinemar.cc/embed/118774/x"></iframe>',
    kinogo,
  );
  assert.equal(catalog.title, "Битва моторов");
  assert.equal(catalog.year, "2026");
});

test("card names lose what sites add to them", () => {
  assert.equal(cardName("Айда! 1 сезон 7 серия"), "Айда!");
  assert.equal(cardName("Человек Паук 4: Новый день 2026 смотреть онлайн бесплатно"), "Человек Паук 4: Новый день");
  assert.equal(cardName("Клан Сопрано (1999-2007)"), "Клан Сопрано");
  assert.equal(cardName("1917"), "1917");
});

test("a close name with the same year matches only when it is the only one", () => {
  const results = [
    result("Человек-паук: Новый день", "2026, фантастика", "116338-novyy-den"),
    result("Человек-паук: Вдали от дома", "2019, фантастика", "40809-vdali"),
  ];
  assert.equal(
    similarMedia("Человек Паук 4: Новый день", "2026", results)?.url,
    "https://act.hdrezka.inc/filmy/116338-novyy-den.html",
  );
  assert.equal(similarMedia("Человек Паук 4: Новый день", "2025", results), null);
  assert.equal(similarMedia("Человек Паук 4: Новый день", "", results), null);
  // A one-word name is too vague to be a part of another.
  assert.equal(similarMedia("Симпсоны", "2007", [result("Симпсоны в кино", "2007, мультфильм", "2104")]), null);
  const twins = [...results, result("Новый день: Человек-паук", "2026, драма", "1")];
  assert.equal(similarMedia("Человек Паук 4: Новый день", "2026", twins), null);
});

test("robot checks are told from pages", () => {
  assert.ok(isBotCheck("<title>Just a moment...</title><script>window._cf_chl_opt = {}</script>", 403));
  assert.ok(isBotCheck('<div id=content>Loading...</div><script src="/antibot/static/peel.js"></script>', 404));
  assert.ok(isBotCheck('<h1 jstcache="0"></h1><div>ERR_NAME_NOT_RESOLVED</div>', 404));
  // DLE's comment captcha lives under /engine/modules/antibot/ on ordinary pages.
  assert.equal(isBotCheck(cloneCard, 200), false);
  assert.equal(isBotCheck(cloneCard, 404), false);
  assert.equal(isBotCheck("<h1>Страница не найдена</h1>", 404), false);
});

test("a windows-1251 page is decoded by its header or its meta tag", () => {
  // "Мстители" in windows-1251.
  const word = Buffer.from([0xcc, 0xf1, 0xf2, 0xe8, 0xf2, 0xe5, 0xeb, 0xe8]);
  const page = Buffer.concat([
    Buffer.from('<meta http-equiv="Content-Type" content="text/html; charset=windows-1251"><h1>'),
    word,
    Buffer.from("</h1>"),
  ]);
  assert.match(decodeText(page, "text/html"), /Мстители/);
  assert.match(decodeText(word, "text/html; charset=windows-1251"), /^Мстители$/);
  assert.equal(decodeText(Buffer.from("<h1>Дюна</h1>"), "text/html; charset=utf-8"), "<h1>Дюна</h1>");
});

/** A fake web: each page by its address prefix, with its status. */
function web(pages, browser = null) {
  const requested = [];
  const fetch = async (input) => {
    const url = String(input instanceof Request ? input.url : input);
    requested.push(url);
    const key = Object.keys(pages).find((prefix) => url.startsWith(prefix));
    if (!key) return new Response("not found", { status: 404 });
    const [status, body] = pages[key];
    return new Response(body, { status, headers: { "content-type": "text/html; charset=utf-8" } });
  };
  return { provider: new Provider({ fetch, browser }), requested };
}
const site = "https://act.hdrezka.inc";
const found = "https://act.hdrezka.inc/filmy/117839-shepot-za-oknom.html";
const searchCard = (title, info, url) => `
  <div class="postItem" data-id="1"><div class="postItem-title">
  <h2 class="postTitle"><a href="${url}">${title}</a></h2><span class="misc">${info}</span></div></div>`;
const challenge = "<title>Just a moment...</title><script>window._cf_chl_opt = {cType: 'managed'}</script>";

test("a card behind a robot check goes through the browser and is found by its original name", async () => {
  const card = `<h1>Шёпот (2026)</h1><div itemprop="alternateName">The Whisper Man</div>
    <iframe src="https://api.datavex.ws/embed/movie/1"></iframe>`;
  const browsed = [];
  const { provider, requested } = web(
    {
      [kinogo]: [403, challenge],
      "https://act.hdrezka.inc/search/": [200, searchCard("Шёпот за окном", "2026, триллер", found)],
      [found]: [200, await fixture("movie-page.html")],
      "https://cinemar.cc/": [200, await fixture("movie-embed.html")],
    },
    async (url) => {
      browsed.push(url);
      return { url, text: card };
    },
  );
  const catalog = await provider.catalog(kinogo, { fallbackSite: site });
  assert.equal(catalog.pageURL, found);
  assert.equal(catalog.foundFor, kinogo);
  assert.deepEqual(browsed, [kinogo]);
  assert.ok(requested.some((url) => url.includes("q=The+Whisper+Man")));
});

test("another film under the original name is not taken", async () => {
  const card = `<h1>Шёпот (2026)</h1><div itemprop="alternateName">Whispers</div>
    <iframe src="https://api.datavex.ws/embed/movie/1"></iframe>`;
  const { provider } = web({
    [kinogo]: [200, card],
    "https://act.hdrezka.inc/search/": [200, searchCard("Шёпот за окном", "2026, триллер", found)],
    [found]: [200, await fixture("movie-page.html")],
    "https://cinemar.cc/": [200, await fixture("movie-embed.html")],
  });
  await assert.rejects(
    provider.catalog(kinogo, { fallbackSite: site }),
    (error) => error instanceof PlayerlessPageError && error.elsewhere?.found === false,
  );
});

test("without a browser the robot check is named", async () => {
  const { provider } = web({
    [kinogo]: [404, '<div>Loading...</div><script src="/antibot/static/peel.js"></script>'],
  });
  await assert.rejects(
    provider.catalog(kinogo, { fallbackSite: site }),
    { message: "Сайт kz.kinogo.ai проверяет, что вы не робот, и не пускает приложение." },
  );
});
