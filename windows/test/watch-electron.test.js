import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rm, mkdir, readFile, readdir, copyFile, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawnSync } from 'node:child_process';
import { setTimeout as delay } from 'node:timers/promises';

// Opt-in GUI acceptance: npm run build && REZKALOAD_WATCH_ELECTRON=1 node --test test/watch-electron.test.js
// Optional: REZKALOAD_SCREENSHOTS=<dir> saves Electron capturePage() PNGs of the v2 UI.
// The only listening socket is the watch server on loopback port 0. Provider HTTP
// is injected in isolated test processes (as in scripts/online.mjs), never production.
test('watch v2 Electron: invite join, remembered partner, offer card → Подключиться, synced panel, media null, reconnect', {
  skip: process.env.REZKALOAD_WATCH_ELECTRON !== '1', timeout: 300000,
}, async () => {
  const { _electron: electron } = await import('playwright-core');
  const { default: ffmpeg } = await import('ffmpeg-static');
  const { createWatchServer } = await import('../../watch-server/server.js');
  const root = fileURLToPath(new URL('../', import.meta.url));
  // No trailing separator: on Windows `"C:\\app\\"` escapes the closing quote and Electron gets a bad path.
  const appDir = path.resolve(root);
  const temp = await mkdtemp(path.join(tmpdir(), 'rezka-watch-electron-'));
  const shots = process.env.REZKALOAD_SCREENSHOTS;
  const instance = createWatchServer({ host: '127.0.0.1', port: 0 });
  const apps = new Set(), errors = [];
  try {
    const hls = path.join(temp, 'hls'); await mkdir(hls);
    const sample = fileURLToPath(new URL('../../Tests/RezkaloadCoreTests/Fixtures/sample.ts', import.meta.url));
    const generated = spawnSync(ffmpeg, ['-nostdin', '-v', 'error', '-stream_loop', '-1', '-i', sample,
      '-t', '20', '-map', '0:v:0', '-map', '0:a:0?', '-c:v', 'libx264', '-preset', 'ultrafast', '-g', '48', '-keyint_min', '48', '-sc_threshold', '0', '-c:a', 'aac', '-f', 'hls', '-hls_time', '2',
      '-hls_playlist_type', 'vod', '-hls_segment_filename', path.join(hls, 'seg%03d.ts'), path.join(hls, 'media.m3u8')],
    { encoding: 'utf8', timeout: 30000 });
    assert.equal(generated.status, 0, generated.stderr);
    const files = {};
    for (const name of await readdir(hls)) files[name] = (await readFile(path.join(hls, name))).toString('base64');
    const pageHTML = await readFile(new URL('../../Tests/RezkaloadCoreTests/Fixtures/movie-page.html', import.meta.url), 'utf8');
    const srt = path.join(temp, 'subtitles.srt');
    await writeFile(srt, '1\n00:00:00,000 --> 00:00:30,000\nСубтитры остаются над панелью\n');
    const address = await instance.listen(), endpoint = `ws://127.0.0.1:${address.port}`;

    const fakeProvider = (app) => app.evaluate(async (_electron, data) => {
      const require = process.getBuiltinModule('module').createRequire(data.module);
      const { HTTPClient } = require(data.module);
      const fake = async (value, options = {}) => {
        const url = new URL(value);
        if (globalThis.__offlineMedia && url.hostname === 'media.fixture.test') return new Response('', { status: 503 });
        if (url.pathname.endsWith('.ts') && globalThis.__holdVideo) {
          globalThis.__firstChunk ??= url.pathname;
          await globalThis.__holdVideo;
        }
        let body, mime = 'text/plain';
        if (url.pathname.endsWith('/api/playlist/load')) {
          body = JSON.stringify({ success: true, data: { file: 'https://media.fixture.test/master.m3u8', duration: 20 } }); mime = 'application/json';
        } else if (url.hostname === 'fixture.test') { body = data.pageHTML; mime = 'text/html'; }
        else if (url.hostname === 'cinemar.cc' || url.hostname.endsWith('.cinemar.cc')) {
          body = 'Cinemar(' + JSON.stringify({ file: [{ id: 'season', title: 'Сезон 1', folder: [{ id: 'ep2', title: 'Серия 2', folder: [{ id: 'voice', title: 'English', data: 'episode-2' }] }] }] }) + ');'; mime = 'text/html';
        } else if (url.pathname === '/master.m3u8') {
          body = '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=200000,RESOLUTION=64x48\nmedia.m3u8\n';
        } else if (data.files[url.pathname.slice(1)]) {
          body = Buffer.from(data.files[url.pathname.slice(1)], 'base64'); mime = url.pathname.endsWith('.ts') ? 'video/mp2t' : 'application/vnd.apple.mpegurl';
        } else return new Response('Not found', { status: 404 });
        if (options.signal?.aborted) throw options.signal.reason;
        const response = new Response(body, { headers: { 'Content-Type': mime } });
        Object.defineProperty(response, 'url', { value: url.href }); return response;
      };
      globalThis.fetch = fake;
      const original = HTTPClient.prototype.read;
      HTTPClient.prototype.read = function (...args) { this.fetch = fake; return original.apply(this, args); };
    }, { module: path.join(root, 'src/core/http.js'), files, pageHTML });
    async function launch(profile) {
      const env = { ...process.env, REZKALOAD_DATA_DIR: path.join(temp, profile), REZKALOAD_SMOKE: '1' };
      delete env.ELECTRON_RUN_AS_NODE;
      const app = await electron.launch({ args: [appDir], env, timeout: 30000 }); apps.add(app);
      app.on('window', win => win.on('pageerror', e => errors.push(e.stack ?? e.message)));
      const main = await app.firstWindow();
      await main.locator('#watch-open').waitFor();
      await fakeProvider(app);
      await main.evaluate(() => { window.__watch = null; window.rezka.subscribe(s => { if (s.watch) window.__watch = s.watch; }); });
      return { app, main };
    }
    async function capture(app, page, name) {
      if (!shots) return;
      await mkdir(shots, { recursive: true });
      const title = await page.title();
      const png = await app.evaluate(async ({ BrowserWindow }, title) => {
        // Occluded windows are not repainted on macOS: bring the window forward and let it paint.
        const win = BrowserWindow.getAllWindows().find(w => w.getTitle() === title && !w.isDestroyed());
        win.show(); win.focus(); win.webContents.invalidate();
        await new Promise(resolve => setTimeout(resolve, 400));
        return (await win.webContents.capturePage(undefined, { stayAwake: true })).toPNG().toString('base64');
      }, title);
      await writeFile(path.join(shots, name), Buffer.from(png, 'base64'));
    }
    // The panel hides after 2.5 s of playback without movement; a pointer move shows it, as for a user.
    const wake = async (page) => { await page.mouse.move(300, 200); await page.mouse.move(320, 220); };
    const ready = (page) => page.waitForFunction(() => document.querySelector('video')?.readyState >= 3);
    const bothReady = (pages) => Promise.all(pages.map(main => main.waitForFunction(() => window.__watch?.peers.length === 2 && window.__watch.peers.every(p => p.ready && !p.buffering))));
    const muted = (page) => page.locator('video').evaluate(v => { v.muted = true; });

    let { app: hostApp, main: hostMain } = await launch('profile0');
    let { app: guestApp, main: guestMain } = await launch('profile1');
    const spec = { pageURL: 'https://fixture.test/series.html', title: 'Тестовый фильм', year: '2024', folderTitles: ['Сезон 1', 'Серия 2'], voiceTitle: 'English', qualityHeight: 1080, format: 'mp4' };
    const opened = hostApp.waitForEvent('window');
    await hostMain.evaluate(spec => window.rezka.play(spec), spec);
    const hostPlayer = await opened;
    await ready(hostPlayer);
    // Host: an own room on this computer lives under «Дополнительно».
    await hostMain.locator('#watch-open').click();
    await hostMain.locator('.watch-dialog summary').click();
    await hostMain.locator('.watch-dialog [name=endpoint]').fill(endpoint);
    await hostMain.locator('.watch-dialog [name=name]').fill('Создатель');
    await hostMain.getByRole('button', { name: 'Создать комнату', exact: true }).click();
    await hostMain.waitForFunction(() => window.__watch?.status === 'connected');
    const room = await hostMain.evaluate(() => window.rezka.watchState());
    assert.ok(!JSON.stringify(room).includes('resumeToken'));
    const code = room.code.match(/.{4}/g).join('-');
    const invite = `127.0.0.1:${address.port} ${code}`;
    await hostMain.locator('.watch-dialog [data-close]').click();

    // Guest: name + ONE invitation field. Human hints, never raw IPC errors.
    await guestMain.locator('#watch-open').click();
    const dialog = guestMain.locator('.watch-dialog');
    await dialog.locator('[name=name]').fill('Гость');
    await capture(guestApp, guestMain, 'join-dialog.png');
    await dialog.getByLabel('Приглашение', { exact: true }).fill(code);
    await dialog.getByRole('button', { name: 'Подключиться', exact: true }).click();
    assert.match(await dialog.locator('[data-form-error]').textContent(), /только код комнаты.*вся строка приглашения/);
    await dialog.getByLabel('Приглашение', { exact: true }).fill(`127.0.0.1:${address.port}`);
    await dialog.getByRole('button', { name: 'Подключиться', exact: true }).click();
    assert.match(await dialog.locator('[data-form-error]').textContent(), /только адрес/);
    await capture(guestApp, guestMain, 'join-dialog-hint.png');
    const raw = await guestMain.evaluate(async () => {
      const out = [];
      for (const value of [{ endpoint: 'garbage value', name: 'x' }, { endpoint: '127.0.0.1:1', name: 'x', code: '127.0.0.1:1 AAAA' }])
        try { await window.rezka.watchConnect(value); } catch (e) { out.push(e.message); }
      try { await window.rezka.watchJoin({ name: 'x', invite: 'ABCD-EFGH-JKMN' }); } catch (e) { out.push(e.message); }
      return out;
    });
    assert.equal(raw.length, 3);
    for (const message of raw) assert.doesNotMatch(message, /Error|invoking|rezka:|Некорректное сообщение/, message);
    // The user's original mistake: the whole invitation pasted into the code field is understood.
    await dialog.locator('summary').click();
    await dialog.locator('[name=code]').evaluate((input, text) => {
      const clipboardData = new DataTransfer(); clipboardData.setData('text', text);
      input.dispatchEvent(new ClipboardEvent('paste', { clipboardData, bubbles: true, cancelable: true }));
    }, `127.0.0.1:${address.port}\n${room.code}`);
    assert.equal(await dialog.getByLabel('Приглашение', { exact: true }).inputValue(), invite);
    assert.equal(await dialog.locator('[name=endpoint]').inputValue(), endpoint + '/ws');
    assert.equal(await dialog.locator('[name=code]').inputValue(), code);
    await dialog.locator('summary').click();
    await dialog.getByRole('button', { name: 'Подключиться', exact: true }).click();
    await hostMain.waitForFunction(() => window.__watch?.peers.length === 2);
    await guestMain.waitForFunction(() => window.__watch?.partner?.online && window.__watch.partner.hostName === 'Создатель');
    assert.equal(await guestMain.locator('#watch-presence').textContent(), 'Вместе с Создатель');
    assert.match(await dialog.locator('[data-partner]').innerText(), /Создатель\s*· в сети/);
    await dialog.locator('[data-close]').click();
    const saved = JSON.parse(await readFile(path.join(temp, 'profile1/player.json'), 'utf8'));
    assert.equal(saved.watchPartner.hostName, 'Создатель');
    assert.equal(saved.watchPartner.endpoint, endpoint + '/ws');
    assert.equal(saved.watchPartner.name, 'Гость');
    assert.ok(saved.watchPartner.code && !JSON.stringify(saved).includes(room.code) && !JSON.stringify(saved).includes(code),
      'room code is stored only through safeStorage');
    assert.ok(!JSON.stringify(saved).includes('resumeToken'));

    // Host shows the film: the guest gets an offer card FIRST, never an auto-opened player.
    await hostMain.evaluate(() => window.rezka.watchShare());
    await guestMain.locator('#watch-offer').waitFor();
    await delay(1000);
    assert.equal(guestApp.windows().length, 1, 'no player opens without «Подключиться»');
    assert.equal(await guestMain.locator('#offer-title').textContent(), 'Создатель смотрит «Тестовый фильм»');
    assert.equal(await guestMain.locator('#offer-meta').textContent(), '2024 · Сезон 1 · Серия 2 · English · 1080p');
    const order = await guestMain.evaluate(() => document.getElementById('watch-offer').compareDocumentPosition(document.getElementById('library')));
    assert.ok(order & 4, 'offer precedes «Загрузки»');
    await capture(guestApp, guestMain, 'offer-card.png');
    await guestMain.getByRole('button', { name: 'Не сейчас', exact: true }).click();
    await guestMain.locator('#watch-offer').waitFor({ state: 'hidden' });
    await hostPlayer.evaluate(() => window.rezka.playerSave(8, 20, {}));
    await guestApp.evaluate(() => {
      globalThis.__holdVideo = new Promise(resolve => { globalThis.__releaseVideo = resolve; });
    });
    await hostMain.evaluate(() => window.rezka.watchShare()); // media changes → offer again
    await guestMain.locator('#watch-offer').waitFor();
    const guestOpened = guestApp.waitForEvent('window');
    await guestMain.locator('#offer-accept').click();
    let guestPlayer = await guestOpened;
    await guestPlayer.locator('#startup').getByText('Позиция комнаты · 00:08').waitFor({ timeout: 5000 });
    assert.equal(await guestPlayer.locator('#current').textContent(), '00:08');
    assert.equal(Number(await guestPlayer.locator('#seek').inputValue()), 8);
    await capture(guestApp, guestPlayer, 'startup-room.png');
    await guestApp.evaluate(() => globalThis.__releaseVideo());
    await ready(guestPlayer);
    const firstChunk = await guestApp.evaluate(() => globalThis.__firstChunk);
    assert.match(firstChunk, /^\/seg00[34]\.ts$/, 'start near the room playhead, not at segment zero');
    await guestPlayer.locator('#startup').waitFor({ state: 'hidden', timeout: 5000 });
    await guestMain.locator('#watch-offer').waitFor({ state: 'hidden' });
    for (const main of [hostMain, guestMain]) await bothReady([main]);
    for (const player of [hostPlayer, guestPlayer]) {
      const init = await player.evaluate(() => window.rezka.playerInit());
      assert.equal(init.watch.bound, true);
      assert.deepEqual(init.watch.media.folderTitles, ['Сезон 1', 'Серия 2']);
      assert.equal(init.watch.media.voiceTitle, 'English');
      assert.ok(!JSON.stringify(init.watch).includes('resumeToken'));
      await muted(player);
    }
    // Different provider cuts: warning, not ready; recovers when matched.
    await guestPlayer.locator('video').evaluate(v => {
      const duration = v.duration;
      Object.defineProperty(v, 'duration', { configurable: true, get: () => duration + 3 });
      v.dispatchEvent(new Event('durationchange'));
    });
    await guestMain.waitForFunction(() => window.__watch?.sourceError.includes('больше чем на 2 с'));
    assert.equal((await guestMain.evaluate(() => window.rezka.watchState())).peers.find(p => !p.isHost).ready, false);
    await guestPlayer.locator('video').evaluate(v => { delete v.duration; v.dispatchEvent(new Event('durationchange')); });
    await bothReady([hostMain, guestMain]);
    await guestMain.waitForFunction(() => !window.__watch?.sourceError);
    // An old revision must reach the room; a different media epoch is still rejected.
    const oldRevision = await hostPlayer.evaluate(async () => {
      const s = await window.rezka.watchState();
      try { await window.rezka.watchControl({ action: 'seek', position: 0, epoch: s.epoch, revision: 0 }); return ''; }
      catch (e) { return e.message; }
    });
    assert.equal(oldRevision, '');
    // Auto-start may immediately replace the seek reason with play; the resulting
    // playhead, rather than a transient reason, is the observable outcome.
    await hostPlayer.waitForFunction(() => document.querySelector('video').currentTime < 2);
    await bothReady([hostMain, guestMain]);
    const stale = await hostPlayer.evaluate(async () => {
      const s = await window.rezka.watchState();
      try { await window.rezka.watchControl({ action: 'seek', position: 8, epoch: s.epoch - 1, revision: s.state.revision }); return ''; }
      catch (e) { return e.message; }
    });
    assert.equal(stale, 'Состояние обновилось. Повторите действие.');
    // Accepting an offer can auto-start playback. Establish the paused state that
    // the subtitle/panel checks and the following toggle explicitly exercise.
    await hostPlayer.evaluate(async () => {
      const s = await window.rezka.watchState();
      await window.rezka.watchControl({ action: 'pause', epoch: s.epoch, revision: s.state.revision });
    });
    for (const player of [hostPlayer, guestPlayer]) await player.waitForFunction(() => document.querySelector('video').paused);
    // Paused panel + subtitles lifted above it.
    await guestApp.evaluate(({ dialog }, file) => { dialog.showOpenDialog = async () => ({ canceled: false, filePaths: [file] }); }, srt);
    await wake(guestPlayer);
    await guestPlayer.locator('#gear').click();
    await guestPlayer.getByRole('button', { name: 'Открыть SRT/VTT…' }).click();
    await guestPlayer.locator('#subtitle').getByText('Субтитры остаются над панелью').waitFor();
    await guestPlayer.keyboard.press('Escape');
    await guestPlayer.locator('#menu').waitFor({ state: 'hidden' });
    // Subtitles at the saved 85 % would overlap the panel; they are lifted (animated) above it.
    await guestPlayer.waitForFunction(() => document.getElementById('subtitle').getBoundingClientRect().bottom <= document.getElementById('controls').getBoundingClientRect().top - 4, undefined, { timeout: 3000 });
    await capture(guestApp, guestPlayer, 'player-paused.png');
    // Panel buttons drive the room for both participants.
    await wake(hostPlayer);
    await hostPlayer.locator('#toggle').click();
    for (const player of [hostPlayer, guestPlayer]) await player.waitForFunction(() => !document.querySelector('video').paused && document.querySelector('video').currentTime > .4);
    await wake(guestPlayer);
    await capture(guestApp, guestPlayer, 'player-playing.png');
    assert.equal(await guestPlayer.locator('#toggle').getAttribute('aria-label'), 'Пауза');
    await guestPlayer.waitForFunction(() => document.body.classList.contains('idle'), undefined, { timeout: 6000 });
    await capture(guestApp, guestPlayer, 'player-playing-idle.png');
    // Hidden means removed, not transparent; a real move brings it back.
    assert.equal(await guestPlayer.locator('#controls').evaluate(node => getComputedStyle(node).display), 'none');
    await guestPlayer.mouse.move(340, 240);
    await guestPlayer.waitForFunction(() => !document.body.classList.contains('idle') && getComputedStyle(document.getElementById('controls')).display !== 'none');
    await wake(guestPlayer);
    await guestPlayer.locator('#toggle').click();
    for (const player of [hostPlayer, guestPlayer]) await player.waitForFunction(() => document.querySelector('video').paused);
    await hostPlayer.locator('#seek').evaluate(input => { input.value = '5'; input.dispatchEvent(new Event('change')); });
    for (const player of [hostPlayer, guestPlayer]) await player.waitForFunction(() => {
      const v = document.querySelector('video'); return v.paused && !v.seeking && v.readyState >= 3 && Math.abs(v.currentTime - 5) < .12;
    });
    await guestPlayer.locator('#forward').click();
    for (const player of [hostPlayer, guestPlayer]) await player.waitForFunction(() => {
      const v = document.querySelector('video'); return v.paused && !v.seeking && Math.abs(v.currentTime - 15) < .12;
    });
    await guestPlayer.locator('#back').click();
    for (const player of [hostPlayer, guestPlayer]) await player.waitForFunction(() => Math.abs(document.querySelector('video').currentTime - 5) < .12);
    await guestPlayer.locator('#gear').click();
    await guestPlayer.locator('#speed').selectOption('1.5');
    for (const player of [hostPlayer, guestPlayer]) await player.waitForFunction(() => document.querySelector('video').playbackRate === 1.5);
    assert.match(await guestPlayer.locator('#watch-presence').textContent(), /Вместе с Создатель/);
    assert.equal(await guestPlayer.locator('#watch-detach').textContent(), 'Выйти из совместного просмотра');
    await capture(guestApp, guestPlayer, 'player-gear.png');
    await guestPlayer.keyboard.press('Escape');
    await hostPlayer.evaluate(() => document.activeElement?.blur());
    await hostPlayer.keyboard.press('Space');
    for (const player of [hostPlayer, guestPlayer]) await player.waitForFunction(() => !document.querySelector('video').paused && document.querySelector('video').currentTime > 5.4);
    // Steady-state sync: sample both playheads, project them to one wall-clock instant and
    // require a median gap under 50 ms once the controller has converged.
    await new Promise(resolve => setTimeout(resolve, 2500));
    const playhead = player => player.evaluate(() => { const v = document.querySelector('video'); return { position: v.currentTime, rate: v.playbackRate, at: performance.timeOrigin + performance.now(), paused: v.paused }; });
    const gaps = [];
    for (let i = 0; i < 8; i++) {
      const [a, b] = await Promise.all([playhead(hostPlayer), playhead(guestPlayer)]);
      if (a.paused || b.paused) break;
      const at = Math.max(a.at, b.at);
      gaps.push(Math.abs((a.position + (at - a.at) / 1000 * a.rate) - (b.position + (at - b.at) / 1000 * b.rate)) * 1000);
      await new Promise(resolve => setTimeout(resolve, 300));
    }
    gaps.sort((x, y) => x - y);
    console.log(`watch sync gap ms: median ${gaps[gaps.length >> 1]?.toFixed(1)} max ${gaps.at(-1)?.toFixed(1)} (${gaps.length} samples)`);
    assert.ok(gaps.length >= 4, 'both players kept playing while sampled');
    assert.ok(gaps[gaps.length >> 1] < 50, `median sync gap ${gaps[gaps.length >> 1]} ms`);
    // Rejoin: the guest closes its player mid-film; the host keeps watching; reopening catches up to
    // the running room (lands ahead, waits, starts on the room's frame) without stopping the host.
    await wake(hostPlayer);
    await hostPlayer.locator('#gear').click();
    await hostPlayer.locator('#speed').selectOption('1');
    await hostPlayer.keyboard.press('Escape');
    await hostPlayer.locator('#seek').evaluate(input => { input.value = '1'; input.dispatchEvent(new Event('change')); });
    for (const player of [hostPlayer, guestPlayer]) await player.waitForFunction(() => { const v = document.querySelector('video'); return !v.paused && v.playbackRate > .9 && v.playbackRate < 1.1 && v.currentTime > 1.3; }, undefined, { timeout: 15000 });
    await guestPlayer.close();
    await delay(1500);
    const hostRunning = await hostPlayer.evaluate(() => { const v = document.querySelector('video'); return { paused: v.paused, time: v.currentTime }; });
    assert.equal(hostRunning.paused, false, 'the host keeps watching while the guest is away');
    await guestMain.locator('#offer-accept').waitFor();
    const rejoined = guestApp.waitForEvent('window');
    await guestMain.locator('#offer-accept').click();
    guestPlayer = await rejoined;
    await ready(guestPlayer); await muted(guestPlayer);
    await guestPlayer.waitForFunction(() => !document.querySelector('video').paused, undefined, { timeout: 20000 });
    assert.equal(await hostPlayer.evaluate(() => document.querySelector('video').paused), false, 'the rejoin never paused the host');
    await delay(1500);
    const rejoinGaps = [];
    for (let i = 0; i < 6; i++) {
      const [a, b] = await Promise.all([playhead(hostPlayer), playhead(guestPlayer)]);
      if (a.paused || b.paused) break;
      const at = Math.max(a.at, b.at);
      rejoinGaps.push(Math.abs((a.position + (at - a.at) / 1000 * a.rate) - (b.position + (at - b.at) / 1000 * b.rate)) * 1000);
      await delay(250);
    }
    rejoinGaps.sort((x, y) => x - y);
    console.log(`watch rejoin gap ms: median ${rejoinGaps[rejoinGaps.length >> 1]?.toFixed(1)} max ${rejoinGaps.at(-1)?.toFixed(1)} (${rejoinGaps.length} samples)`);
    assert.ok(rejoinGaps.length >= 3, 'both players kept playing after the rejoin');
    assert.ok(rejoinGaps[rejoinGaps.length >> 1] < 50, `median rejoin gap ${rejoinGaps[rejoinGaps.length >> 1]} ms`);
    // The test muted the video: M unmutes, M again mutes (local only, never sent to the room).
    // volumechange is dispatched asynchronously, so wait for the label instead of reading it at once.
    const muteLabel = label => guestPlayer.waitForFunction(value => document.querySelector('#mute').getAttribute('aria-label') === value, label, { timeout: 5000 });
    await guestPlayer.keyboard.press('KeyM');
    await muteLabel('Выключить звук');
    await guestPlayer.keyboard.press('KeyM');
    await muteLabel('Включить звук');
    // Opening another player unbinds and pauses the old one; the replacement plays solo, and the
    // guest keeps watching the room's video (a viewer who steps away never stops the others).
    const replaced = hostApp.waitForEvent('window');
    await hostMain.evaluate(spec => window.rezka.play(spec), { ...spec, pageURL: 'https://fixture.test/replacement.html' });
    const replacement = await replaced;
    await ready(replacement);
    await hostPlayer.waitForFunction(() => document.querySelector('video').paused);
    assert.equal((await hostPlayer.evaluate(() => window.rezka.watchState())).bound, false);
    assert.equal((await replacement.evaluate(() => window.rezka.watchState())).bound, false);
    await hostMain.waitForFunction(() => window.__watch?.state && !window.__watch.state.paused && window.__watch.peers.some(p => p.catchingUp));
    const guestState = await guestPlayer.evaluate(() => { const v = document.querySelector('video'); return { paused: v.paused, time: v.currentTime, duration: v.duration }; });
    assert.equal(guestState.paused, false);
    await guestPlayer.locator('video').evaluate(v => v.pause());
    await muted(replacement);
    await replacement.locator('video').evaluate(async v => { await v.play(); });
    await replacement.waitForFunction(() => document.querySelector('video').currentTime > .3);
    await replacement.locator('video').evaluate(v => v.pause());
    // The host shows the replacement; the guest's offer card replaces its old binding.
    await hostMain.evaluate(() => window.rezka.watchShare());
    await guestMain.locator('#watch-offer').waitFor();
    assert.equal((await guestPlayer.evaluate(() => window.rezka.watchState())).bound, false);
    const second = guestApp.waitForEvent('window');
    await guestMain.locator('#offer-accept').click();
    const guestPlayer2 = await second;
    await ready(guestPlayer2); await muted(guestPlayer2);
    await bothReady([hostMain, guestMain]);
    for (const player of [replacement, guestPlayer2]) await player.waitForFunction(() => !document.querySelector('video').paused);
    // v2 media null: host «Смотреть одному» → the guest player unbinds and stops syncing.
    await wake(replacement);
    await replacement.locator('#gear').click();
    assert.equal(await replacement.locator('#watch-detach').textContent(), 'Смотреть одному');
    await replacement.locator('#watch-detach').click();
    await guestMain.waitForFunction(() => window.__watch?.status === 'connected' && window.__watch.media === null && !window.__watch.offer);
    await guestPlayer2.waitForFunction(() => document.querySelector('video').paused);
    assert.equal((await guestPlayer2.evaluate(() => window.rezka.watchState())).bound, false);
    assert.equal(await guestMain.locator('#watch-offer').isHidden(), true);
    await guestPlayer2.waitForFunction(() => document.getElementById('watch-status').textContent === 'Совместный просмотр завершён');
    await wake(guestPlayer2);
    await guestPlayer2.locator('#toggle').click();
    await guestPlayer2.waitForFunction(() => !document.querySelector('video').paused, undefined, { timeout: 5000 });
    assert.equal((await hostMain.evaluate(() => window.rezka.watchState())).media, null);
    await guestPlayer2.locator('video').evaluate(v => v.pause());
    // Local-file flow: the offer asks for an own copy; a wrong copy never becomes ready.
    const local = path.join(temp, 'Своя копия.mp4'), wrong = path.join(temp, 'Другое видео.mp4'), guestCopy = path.join(temp, 'Гостевая копия.mp4');
    for (const [target, length] of [[local, '20'], [wrong, '6']]) {
      const remuxed = spawnSync(ffmpeg, ['-nostdin', '-v', 'error', '-i', path.join(hls, 'media.m3u8'), '-t', length, '-c', 'copy', '-movflags', '+faststart', target], { encoding: 'utf8', timeout: 30000 });
      assert.equal(remuxed.status, 0, remuxed.stderr);
    }
    await copyFile(local, guestCopy);
    const pick = (app, file) => app.evaluate(({ dialog }, file) => { dialog.showOpenDialog = async () => ({ canceled: false, filePaths: [file] }); }, file);
    await pick(hostApp, local);
    const hostLocalOpened = hostApp.waitForEvent('window');
    await hostMain.evaluate(() => window.rezka.openLocal());
    const hostLocal = await hostLocalOpened;
    await ready(hostLocal);
    await hostMain.evaluate(() => window.rezka.watchShare());
    await guestMain.waitForFunction(() => window.__watch?.offer?.media.kind === 'local');
    assert.equal(await guestMain.locator('#offer-accept').textContent(), 'Выбрать свою копию…');
    await pick(guestApp, wrong);
    const wrongOpened = guestApp.waitForEvent('window');
    await guestMain.locator('#offer-accept').click();
    const wrongPlayer = await wrongOpened;
    await ready(wrongPlayer);
    await guestMain.waitForFunction(() => window.__watch?.sourceError.includes('Файл не совпадает'));
    assert.equal((await guestMain.evaluate(() => window.rezka.watchState())).peers.find(p => !p.isHost).ready, false);
    await pick(guestApp, guestCopy);
    const guestLocalOpened = guestApp.waitForEvent('window');
    await guestMain.evaluate(() => window.rezka.watchLocal());
    const guestLocal = await guestLocalOpened;
    await ready(guestLocal);
    await bothReady([hostMain, guestMain]);
    const localState = await guestMain.evaluate(() => window.rezka.watchState());
    assert.deepEqual(Object.keys(localState.media).sort(), ['duration', 'fingerprint', 'kind', 'title']);
    assert.equal(localState.sourceError, '');
    for (const player of [hostLocal, guestLocal]) await muted(player);
    for (const player of [hostLocal, guestLocal]) await player.waitForFunction(() => !document.querySelector('video').paused && document.querySelector('video').currentTime > .3);
    await wake(guestLocal);
    await guestLocal.locator('#toggle').click();
    for (const player of [hostLocal, guestLocal]) await player.waitForFunction(() => document.querySelector('video').paused);
    const persisted = JSON.parse(await readFile(path.join(temp, 'profile0/player.json'), 'utf8'));
    assert.deepEqual(persisted.watch, { endpoint: endpoint + '/ws', name: 'Создатель' });
    assert.equal(persisted.watchPartner, undefined, 'an own room is not a remembered partner');
    assert.ok(!JSON.stringify(persisted).includes(room.code));
    // Guest source failure: visible in the offer card with «Повторить»; never the host's CDN URL.
    await guestApp.evaluate(async (_electron, module) => {
      const require = process.getBuiltinModule('module').createRequire(module);
      const { Provider } = require(module);
      globalThis.__offlineMedia = true;
      globalThis.__catalog = Provider.prototype.catalog;
      Provider.prototype.catalog = async () => { throw Error('Fixture source unavailable'); };
    }, path.join(root, 'src/core/provider.js'));
    const finalSpec = { ...spec, pageURL: 'https://fixture.test/final.html' };
    const finalOpened = hostApp.waitForEvent('window');
    await hostMain.evaluate(spec => window.rezka.play(spec), finalSpec);
    const finalPlayer = await finalOpened;
    await ready(finalPlayer); await muted(finalPlayer);
    await hostMain.evaluate(() => window.rezka.watchShare());
    await guestMain.waitForFunction(() => window.__watch?.offer?.media.kind === 'catalog');
    await guestMain.locator('#offer-accept').click();
    await guestMain.locator('#offer-error').waitFor();
    assert.equal(await guestMain.locator('#offer-error').textContent(), 'Не удалось открыть источник. Проверьте интернет и нажмите «Повторить».');
    assert.equal(await guestMain.locator('#offer-accept').textContent(), 'Повторить');
    const failed = await guestMain.evaluate(() => window.rezka.watchState());
    assert.equal(failed.peers.find(p => !p.isHost).ready, false);
    assert.equal(failed.state.paused, true);
    await capture(guestApp, guestMain, 'offer-card-error.png');
    await guestApp.evaluate(async (_electron, module) => {
      const require = process.getBuiltinModule('module').createRequire(module);
      globalThis.__offlineMedia = false;
      require(module).Provider.prototype.catalog = globalThis.__catalog;
    }, path.join(root, 'src/core/provider.js'));
    const retried = guestApp.waitForEvent('window');
    await guestMain.locator('#offer-accept').click();
    guestPlayer = await retried;
    await ready(guestPlayer);
    await bothReady([hostMain, guestMain]);

    await finalPlayer.waitForFunction(() => !document.querySelector('video').paused);
    await wake(finalPlayer);
    await finalPlayer.locator('#toggle').click();
    await guestPlayer.waitForFunction(() => document.querySelector('video').paused);
    // Save a resumable point below the end of the short fixture.
    await wake(finalPlayer);
    await finalPlayer.locator('#seek').evaluate(input => { input.value = '8'; input.dispatchEvent(new Event('change')); });
    for (const player of [finalPlayer, guestPlayer]) await player.waitForFunction(() => {
      const v = document.querySelector('video'); return !v.seeking && Math.abs(v.currentTime - 8) < .2;
    });

    // Close the guest window normally so the player saves its last frame before quitting.
    const guestData = path.join(temp, 'profile1');
    const guestClosed = guestPlayer.waitForEvent('close');
    const guestWindow = await guestApp.browserWindow(guestPlayer);
    await guestWindow.evaluate(win => win.close());
    await guestClosed;
    await hostMain.waitForFunction(() => window.__watch.media && window.__watch.peers.some(p => !p.isHost && p.viewing === false));
    const savedFilm = JSON.parse(await readFile(path.join(guestData, 'queue.json'), 'utf8')).items.find(i => i.spec.pageURL === finalSpec.pageURL);
    assert.ok(Math.abs(savedFilm.playbackPosition - 8) < .2, 'position on close: ' + savedFilm.playbackPosition);
    // Reopen while the host is still watching. A crash with an open player must
    // not leave the guest marked as watching after the next launch.
    const reopened = guestApp.waitForEvent('window');
    await guestMain.locator('#offer-accept').click();
    const reopenedPlayer = await reopened;
    // With this fixture the next HLS fragment starts at 8.125s. A seek to
    // 8s must have data on the near side of that boundary even while paused.
    await ready(reopenedPlayer);
    await reopenedPlayer.waitForFunction(() => {
      const v = document.querySelector('video');
      return v.paused && !v.seeking && Math.abs(v.currentTime - 8) < .1;
    });
    await bothReady([hostMain, guestMain]);
    // Guest crashes (no leave): its reservation stays disconnected. On the next start the
    // remembered partner reconnects by itself and the join replaces that reservation.
    const mark = await hostMain.evaluate(() => window.__watch.state.revision);
    guestApp.process().kill('SIGKILL');
    apps.delete(guestApp);
    // A crash only marks the viewer offline; the room state itself does not change for the host.
    await hostMain.waitForFunction(mark => window.__watch.state.revision === mark && window.__watch.peers.some(p => !p.isHost && !p.connected), mark);
    ({ app: guestApp, main: guestMain } = await launch('profile1'));
    await guestMain.waitForFunction(() => window.__watch?.partner?.online, undefined, { timeout: 15000 });
    await hostMain.waitForFunction(() => window.__watch.peers.length === 2 && window.__watch.peers.every(p => p.connected));
    assert.equal(await guestMain.locator('#watch-presence').textContent(), 'Вместе с Создатель');
    await guestMain.locator('#watch-offer').waitFor();
    assert.equal(guestApp.windows().length, 1, 'reconnect never auto-opens a player');

    // After restart the guest has no player. Closing the last host player removes
    // the offer, but keeps the guest's online film and progress across the restart.
    await finalPlayer.close();
    for (const main of [hostMain, guestMain]) {
      await main.waitForFunction(() => window.__watch?.status === 'connected' && window.__watch.media === null && !window.__watch.offer && !window.__watch.session);
      await main.locator('#watch-offer').waitFor({ state: 'hidden' });
      await main.locator('#watch-session').waitFor({ state: 'hidden' });
    }
    const online = (await guestMain.evaluate(() => window.rezka.snapshot())).items.filter(item => item.status === 'streamed' && item.spec?.pageURL === finalSpec.pageURL);
    assert.equal(online.length, 1, 'guest keeps one online film after both players close');
    assert.equal(online[0].playbackPosition, savedFilm.playbackPosition, 'bookmark survives restart');
    assert.ok(online[0].playbackDuration > 8, 'guest duration: ' + online[0].playbackDuration);
    assert.equal(await guestMain.locator('#mode').inputValue(), 'all');
    for (const key of ['title', 'year', 'folderTitles', 'voiceTitle', 'qualityHeight'])
      assert.deepEqual(online[0].spec[key], finalSpec[key], key);
    const onlineRow = guestMain.locator(`.item[data-id="${online[0].id}"]`);
    await onlineRow.getByText(/Смотрели до/).waitFor();
    await guestMain.locator('#mode').selectOption('online');
    await onlineRow.getByText('Онлайн-просмотр', { exact: true }).waitFor();
    const resumed = guestApp.waitForEvent('window');
    await onlineRow.getByRole('button', { name: 'Продолжить', exact: true }).click();
    const resumedPlayer = await resumed;
    await muted(resumedPlayer);
    await ready(resumedPlayer);
    assert.equal((await resumedPlayer.evaluate(() => window.rezka.playerInit())).position, savedFilm.playbackPosition);
    await resumedPlayer.locator('#resume-yes').click();
    await resumedPlayer.waitForFunction(position => {
      const video = document.querySelector('video');
      return !video.paused && video.currentTime > position + .2 && video.currentTime < position + 1.5;
    }, online[0].playbackPosition, { timeout: 8000 });
    assert.equal((await resumedPlayer.evaluate(() => window.rezka.watchState())).bound, false);
    await resumedPlayer.close();
    assert.equal(await guestMain.locator('#watch-offer').isHidden(), true);

    // Partner offline: quiet status, no popups; «Забыть собеседника» removes the data.
    const closed = createWatchServer({ host: '127.0.0.1', port: 0 });
    const dead = (await closed.listen()).port; await closed.close();
    const offlineData = path.join(temp, 'profile2'); await mkdir(offlineData);
    const copied = JSON.parse(await readFile(path.join(guestData, 'player.json'), 'utf8'));
    copied.watchPartner.endpoint = `ws://127.0.0.1:${dead}/ws`;
    await writeFile(path.join(offlineData, 'player.json'), JSON.stringify(copied));
    const offline = await launch('profile2');
    await offline.main.waitForFunction(() => window.__watch?.partner?.failures > 0);
    assert.equal(await offline.main.locator('#watch-presence').textContent(), 'Создатель не в сети');
    assert.equal(await offline.main.locator('#error').isHidden(), true, 'offline partner never raises an error popup');
    await capture(offline.app, offline.main, 'partner-offline-main.png');
    await offline.main.locator('#watch-open').click();
    const offlineDialog = offline.main.locator('.watch-dialog');
    assert.match(await offlineDialog.locator('[data-partner-hint]').textContent(), /Не удаётся подключиться к Создатель\. Проверьте, что Tailscale включён на обоих компьютерах/);
    await capture(offline.app, offline.main, 'partner-offline-dialog.png');
    await offlineDialog.getByRole('button', { name: 'Забыть собеседника', exact: true }).click();
    await offlineDialog.locator('[data-connect]').waitFor();
    await offline.main.waitForFunction(() => !window.__watch?.partner?.saved);
    assert.equal(JSON.parse(await readFile(path.join(offlineData, 'player.json'), 'utf8')).watchPartner, undefined);
    assert.equal(await offline.main.locator('#watch-presence').isHidden(), true);
    assert.deepEqual(errors, []);
  } finally {
    for (const app of [...apps].reverse()) await app.close().catch(() => {});
    await instance.close();
    await rm(temp, { recursive: true, force: true });
  }
});
