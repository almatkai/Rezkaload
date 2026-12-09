import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rm, mkdir, readFile, readdir, copyFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawnSync } from 'node:child_process';

// Opt-in GUI acceptance: npm run build && REZKALOAD_WATCH_ELECTRON=1 node --test test/watch-electron.test.js
// The only listening socket is the watch server on loopback port 0. Provider HTTP
// is injected in isolated test processes (as in scripts/online.mjs), never production.
test('watch Electron two-client fixture-HLS: native main IPC, catalog auto-open, transports and binding', {
  skip: process.env.REZKALOAD_WATCH_ELECTRON !== '1', timeout: 90000,
}, async () => {
  const { _electron: electron } = await import('playwright-core');
  const { default: ffmpeg } = await import('ffmpeg-static');
  const { createWatchServer } = await import('../../watch-server/server.js');
  const root = fileURLToPath(new URL('../', import.meta.url));
  const temp = await mkdtemp(path.join(tmpdir(), 'rezka-watch-electron-'));
  const instance = createWatchServer({ host: '127.0.0.1', port: 0 });
  const apps = [], errors = [];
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
    const address = await instance.listen(), endpoint = `ws://127.0.0.1:${address.port}`;
    const mains = [];
    for (const index of [0, 1]) {
      const env = { ...process.env, REZKALOAD_DATA_DIR: path.join(temp, `profile${index}`), REZKALOAD_SMOKE: '1' };
      delete env.ELECTRON_RUN_AS_NODE;
      const app = await electron.launch({ args: [root], env, timeout: 30000 }); apps.push(app);
      app.on('window', win => win.on('pageerror', e => errors.push(e.message)));
      const main = await app.firstWindow(); mains.push(main);
      await main.locator('#watch-open').waitFor();
      await app.evaluate(async (_electron, data) => {
        const require = process.getBuiltinModule('module').createRequire(data.module);
        const { HTTPClient } = require(data.module);
        const fake = async (value, options = {}) => {
          const url = new URL(value);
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
      await main.evaluate(() => { window.__watch = null; window.rezka.subscribe(s => { if (s.watch) window.__watch = s.watch; }); });
    }
    const [hostMain, guestMain] = mains;
    const spec = { pageURL: 'https://fixture.test/series.html', title: 'Тестовый фильм', year: '2024', folderTitles: ['Сезон 1', 'Серия 2'], voiceTitle: 'English', qualityHeight: 1080, format: 'mp4' };
    const opened = apps[0].waitForEvent('window');
    await hostMain.evaluate(spec => window.rezka.play(spec), spec);
    const hostPlayer = await opened;
    await hostPlayer.waitForFunction(() => document.querySelector('video')?.readyState >= 3);
    await hostMain.locator('#watch-open').click();
    await hostMain.locator('.watch-dialog [name=endpoint]').fill(endpoint);
    await hostMain.locator('.watch-dialog [name=name]').fill('Создатель');
    await hostMain.getByRole('button', { name: 'Создать комнату', exact: true }).click();
    await hostMain.waitForFunction(() => window.__watch?.status === 'connected');
    const room = await hostMain.evaluate(() => window.rezka.watchState());
    assert.ok(!JSON.stringify(room).includes('resumeToken'));
    assert.match(await hostMain.locator('.watch-dialog [data-code]').textContent(), /^[0-9A-Z]{4}-[0-9A-Z]{4}-[0-9A-Z]{4}$/);
    await guestMain.locator('#watch-open').click();
    await guestMain.getByLabel('Приглашение или адрес', { exact: true }).evaluate((input, invite) => {
      const clipboardData = new DataTransfer(); clipboardData.setData('text', invite);
      input.dispatchEvent(new ClipboardEvent('paste', { clipboardData, bubbles: true, cancelable: true }));
    }, `${endpoint}\n${room.code}`);
    assert.equal(await guestMain.locator('.watch-dialog [name=endpoint]').inputValue(), endpoint + '/ws');
    assert.equal((await guestMain.locator('.watch-dialog [name=code]').inputValue()).replaceAll('-', ''), room.code);
    await guestMain.locator('.watch-dialog [name=name]').fill('Гость');
    await guestMain.getByRole('button', { name: 'Подключиться', exact: true }).click();
    await hostMain.waitForFunction(() => window.__watch?.peers.length === 2);
    const guestOpened = apps[1].waitForEvent('window');
    await hostMain.getByRole('button', { name: 'Показать текущее видео обоим', exact: true }).click();
    const guestPlayer = await guestOpened;
    await guestPlayer.waitForFunction(() => document.querySelector('video')?.readyState >= 3);
    for (const main of mains) await main.waitForFunction(() => window.__watch?.peers.length === 2 && window.__watch.peers.every(p => p.ready && !p.buffering));
    for (const player of [hostPlayer, guestPlayer]) {
      const init = await player.evaluate(() => window.rezka.playerInit());
      assert.equal(init.watch.bound, true);
      assert.deepEqual(init.watch.media.folderTitles, ['Сезон 1', 'Серия 2']);
      assert.equal(init.watch.media.voiceTitle, 'English');
      assert.ok(!JSON.stringify(init.watch).includes('resumeToken'));
      await player.locator('video').evaluate(v => { v.muted = true; });
    }
    // Simulate different provider cuts: the actual duration observer path must
    // surface a warning in UI and withhold readiness, then recover when matched.
    await guestPlayer.locator('video').evaluate(v => {
      const duration = v.duration;
      Object.defineProperty(v, 'duration', { configurable: true, get: () => duration + 3 });
      v.dispatchEvent(new Event('durationchange'));
    });
    await guestMain.waitForFunction(() => window.__watch?.sourceError.includes('больше чем на 2 с'));
    assert.equal((await guestMain.evaluate(() => window.rezka.watchState())).peers.find(p => !p.isHost).ready, false);
    await guestPlayer.locator('video').evaluate(v => { delete v.duration; v.dispatchEvent(new Event('durationchange')); });
    for (const main of mains) await main.waitForFunction(() => !window.__watch?.sourceError && window.__watch?.peers.every(p => p.ready));
    const stale = await hostPlayer.evaluate(async () => {
      const s = await window.rezka.watchState();
      try { await window.rezka.watchControl({ action: 'seek', position: 8, epoch: s.epoch - 1, revision: s.state.revision }); return ''; }
      catch (e) { return e.message; }
    });
    assert.match(stale, /Состояние обновилось/);
    await hostPlayer.locator('#toggle').click();
    for (const player of [hostPlayer, guestPlayer]) await player.waitForFunction(() => !document.querySelector('video').paused && document.querySelector('video').currentTime > .4);
    await guestPlayer.locator('#toggle').click();
    for (const player of [hostPlayer, guestPlayer]) await player.waitForFunction(() => document.querySelector('video').paused);
    await hostPlayer.locator('#seek').evaluate(input => { input.value = '5'; input.dispatchEvent(new Event('change')); });
    for (const player of [hostPlayer, guestPlayer]) await player.waitForFunction(() => {
      const v = document.querySelector('video'); return v.paused && !v.seeking && v.readyState >= 3 && Math.abs(v.currentTime - 5) < .12;
    });
    await guestPlayer.locator('#speed').selectOption('1.5');
    for (const player of [hostPlayer, guestPlayer]) await player.waitForFunction(() => document.querySelector('video').playbackRate === 1.5);
    await hostPlayer.evaluate(() => document.activeElement?.blur());
    await hostPlayer.keyboard.press('Space');
    for (const player of [hostPlayer, guestPlayer]) await player.waitForFunction(() => !document.querySelector('video').paused && document.querySelector('video').currentTime > 5.4);
    // Opening another player unbinds AND pauses the old one; the replacement is
    // not silently shared, even for the host.
    const replaced = apps[0].waitForEvent('window');
    await hostMain.evaluate(spec => window.rezka.play(spec), spec);
    const replacement = await replaced;
    await replacement.waitForFunction(() => document.querySelector('video')?.readyState >= 3);
    await hostPlayer.waitForFunction(() => document.querySelector('video').paused);
    assert.equal((await hostPlayer.evaluate(() => window.rezka.watchState())).bound, false);
    assert.equal((await replacement.evaluate(() => window.rezka.watchState())).bound, false);
    await guestPlayer.waitForFunction(() => document.querySelector('video').paused);
    await hostMain.waitForFunction(() => window.__watch?.state.paused && window.__watch.peers.some(p => !p.ready));
    // Local-file flow: native picker grants stay local, a wrong guest copy never
    // becomes ready, and a matching copy is hashed independently in guest main.
    const local = path.join(temp, 'Своя копия.mp4'), wrong = path.join(temp, 'Другое видео.mp4'), guestCopy = path.join(temp, 'Гостевая копия.mp4');
    for (const [target, length] of [[local, '20'], [wrong, '6']]) {
      const remuxed = spawnSync(ffmpeg, ['-nostdin', '-v', 'error', '-i', path.join(hls, 'media.m3u8'), '-t', length, '-c', 'copy', '-movflags', '+faststart', target], { encoding: 'utf8', timeout: 30000 });
      assert.equal(remuxed.status, 0, remuxed.stderr);
    }
    await copyFile(local, guestCopy);
    const pick = (app, file) => app.evaluate(({ dialog }, file) => {
      dialog.showOpenDialog = async () => ({ canceled: false, filePaths: [file] });
    }, file);
    await pick(apps[0], local);
    const hostLocalOpened = apps[0].waitForEvent('window');
    await hostMain.evaluate(() => window.rezka.openLocal());
    const hostLocal = await hostLocalOpened;
    await hostLocal.waitForFunction(() => document.querySelector('video')?.readyState >= 3);
    await hostMain.evaluate(() => window.rezka.watchShare());
    await guestMain.waitForFunction(() => window.__watch?.media?.kind === 'local');
    await pick(apps[1], wrong);
    const wrongOpened = apps[1].waitForEvent('window');
    await guestMain.evaluate(() => window.rezka.watchLocal());
    const wrongPlayer = await wrongOpened;
    await wrongPlayer.waitForFunction(() => document.querySelector('video')?.readyState >= 3);
    await guestMain.waitForFunction(() => window.__watch?.sourceError.includes('Файл не совпадает'));
    assert.equal((await guestMain.evaluate(() => window.rezka.watchState())).peers.find(p => !p.isHost).ready, false);
    await pick(apps[1], guestCopy);
    const guestLocalOpened = apps[1].waitForEvent('window');
    await guestMain.evaluate(() => window.rezka.watchLocal());
    const guestLocal = await guestLocalOpened;
    await guestLocal.waitForFunction(() => document.querySelector('video')?.readyState >= 3);
    for (const main of mains) await main.waitForFunction(() => window.__watch?.peers.length === 2 && window.__watch.peers.every(p => p.ready && !p.buffering));
    const localState = await guestMain.evaluate(() => window.rezka.watchState());
    assert.deepEqual(Object.keys(localState.media).sort(), ['duration', 'fingerprint', 'kind', 'title']);
    assert.equal(localState.sourceError, '');
    for (const player of [hostLocal, guestLocal]) await player.locator('video').evaluate(v => { v.muted = true; });
    await hostLocal.locator('#toggle').click();
    for (const player of [hostLocal, guestLocal]) await player.waitForFunction(() => !document.querySelector('video').paused && document.querySelector('video').currentTime > .3);
    await guestLocal.locator('#toggle').click();
    for (const player of [hostLocal, guestLocal]) await player.waitForFunction(() => document.querySelector('video').paused);
    const persisted = JSON.parse(await readFile(path.join(temp, 'profile0/player.json'), 'utf8'));
    assert.deepEqual(persisted.watch, { endpoint: endpoint + '/ws', name: 'Создатель' });
    assert.ok(!JSON.stringify(persisted).includes(room.code));
    assert.ok(!JSON.stringify(persisted).includes('resumeToken'));
    // A guest provider failure is visible, does not mark that participant ready,
    // and never falls back to the host's private/temporary CDN URL.
    await apps[1].evaluate(async (_electron, module) => {
      const require = process.getBuiltinModule('module').createRequire(module);
      const { Provider } = require(module);
      Provider.prototype.catalog = async () => { throw Error('Fixture source unavailable'); };
    }, path.join(root, 'src/core/provider.js'));
    const finalOpened = apps[0].waitForEvent('window');
    await hostMain.evaluate(spec => window.rezka.play(spec), spec);
    const finalPlayer = await finalOpened;
    await finalPlayer.waitForFunction(() => document.querySelector('video')?.readyState >= 3);
    await hostMain.evaluate(() => window.rezka.watchShare());
    await guestMain.waitForFunction(() => window.__watch?.media?.kind === 'catalog' && !!window.__watch.sourceError);
    assert.match(await guestMain.locator('.watch-dialog [data-error]').textContent(), /Не удалось открыть источник/);
    const failed = await guestMain.evaluate(() => window.rezka.watchState());
    assert.equal(failed.peers.find(p => !p.isHost).ready, false);
    assert.equal(failed.state.paused, true);
    assert.deepEqual(errors, []);
  } finally {
    for (const app of apps.reverse()) await app.close();
    await instance.close();
    await rm(temp, { recursive: true, force: true });
  }
});
