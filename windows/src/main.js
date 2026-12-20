import {
  app,
  BrowserWindow,
  dialog,
  ipcMain,
  protocol,
  shell,
  Notification,
  Menu,
  screen,
  safeStorage,
  powerMonitor,
} from "electron";
import { createReadStream } from "node:fs";
import net from "node:net";
import os from "node:os";
import { readFile, writeFile, rename, mkdir, stat } from "node:fs/promises";
import { Readable } from "node:stream";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { randomUUID, createHash } from "node:crypto";
import ffmpegPath from "ffmpeg-static";
import updater from "electron-updater";
import { Provider } from "./core/provider.js";
import { HTTPClient } from "./core/http.js";
import { chromiumFetch } from "./page-fetch.js";
import { browserPage } from "./page-browser.js";
import { DownloadQueue } from "./core/queue.js";
import { findSidecars } from "./core/subtitles.js";
import { WatchSession, localFingerprint } from "./core/watch-session.js";
import * as watchWire from "./core/watch-protocol.js";
import { PartnerLink } from "./core/watch-partner.js";
import { readInvite, InviteError } from "./core/watch-invite.js";
import { WatchLog } from "./core/watch-log.js";
import { SyncLog } from "./core/sync-log.js";
import { ErrorLog, describeError } from "./core/error-log.js";
import { shareDescriptor, resolveOfferedSource, claimHintFallback, sameCatalog, waitForConnection, playlistPath } from './core/watch-source.js';

import { watching, offerFrom, ViewingReport } from './core/watch-presence.js';
import { SourceCache, OfferPreparation, historySource, selectQuality, claimStoredFallback, autoStart, cacheInterval } from './core/watch-speed.js';
import { streamManifest } from './core/stream-manifest.js';

const sourceCache = new SourceCache(), offerPreparation = new OfferPreparation(), autoStarted = new Set(), viewingReport = new ViewingReport();
if (process.env.REZKALOAD_DATA_DIR)
  app.setPath("userData", path.resolve(process.env.REZKALOAD_DATA_DIR));
// Windows promotes <video> to a DirectComposition overlay plane. The page under it then stops
// being presented: the panel stays invisible over the video until a resize forces a redraw,
// and after a resize the plane keeps its old size and position. Disabling only the video
// overlays was not enough on every GPU, so DirectComposition is off entirely and the video
// is composited into the page like any other element (decoding stays hardware-accelerated).
if (process.platform === "win32") {
  app.commandLine.appendSwitch("disable-direct-composition");
  app.commandLine.appendSwitch("disable-direct-composition-video-overlays");
}
protocol.registerSchemesAsPrivileged([
  {
    scheme: "rezka-media",
    privileges: {
      standard: true,
      secure: true,
      supportFetchAPI: true,
      stream: true,
    },
  },
]);
const root = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "../dist",
);
const provider = new Provider({
  pages: new HTTPClient({ fetch: chromiumFetch }),
  // Sites behind a robot check open in a browser window that shows itself only when
  // the site wants a click (see page-browser.js).
  browser: (url, { signal } = {}) => browserPage(url, { signal, parent: main }),
});
const windows = new Map(),
  files = new Map(),
  players = new Map(),
  externalOpens = new Map(),
  jobs = new Map();
let cacheTimer,
  cacheRefreshing = false;
let queue,
  main,
  quitting = false,
  prefs = {
    positions: {},
    player: {
      speed: 1,
      subtitleLanguage: "",
      subtitleOffset: 0,
      subtitleX: 50,
      subtitleY: 85,
    },
  },
  prefsWrite = Promise.resolve();
// errors.log (and watch.log) live in %APPDATA%\\Rezkaload\\logs; Settings shows the folder.
let errorLog = null;
const logError = (scope, message, details) => {
  try { errorLog ??= new ErrorLog(app.getPath('logs')); errorLog.write(scope, message, details); } catch { /* diagnostics only */ }
};
process.on('uncaughtException', (error) => logError('crash', describeError(error)));
process.on('unhandledRejection', (error) => logError('unhandled', describeError(error)));
// Parallel plain TCP connects: the first port in order that accepts wins.
function probePorts(host, ports, timeout = 2500) {
  const target = host.replace(/^\[|\]$/g, '');
  return Promise.all(ports.map((port) => new Promise((resolve) => {
    const socket = net.connect({ host: target, port });
    const done = (ok) => { socket.destroy(); resolve(ok ? port : null); };
    socket.setTimeout(timeout, () => done(false));
    socket.once('connect', () => done(true));
    socket.once('error', () => done(false));
  }))).then((found) => found.find(Boolean) ?? null);
}
// One session per application. Credentials remain inside WatchSession in main.
const watch = new WatchSession({ probe: probePorts });
// v2: the remembered partner reconnects quietly in the background.
const partnerLink = new PartnerLink({ session: watch });
let activePlayer = null, watchPlayer = null, pendingShare = null, pendingJoin = null;
let watchMediaKey = '', watchSourceError = '', watchResolve = null;
let offerDismissed = '', offerOpening = false, partnerNote = '';
let watchTiming = null;
const hintFallbackEpochs = new Set();
const WATCH_SOURCE_ERROR = 'Не удалось открыть источник. Проверьте интернет и нажмите «Повторить».';
function partnerView() {
  return { ...partnerLink.view(), note: partnerNote };
}
// The offer card: a film someone else is watching right now and no local player shows.
// Never auto-opens a player.
function offerView() {
  const s = watch.snapshot();
  if (s.status !== 'connected' || !s.media || !watchMediaKey) return null;
  if (watchPlayer !== null && players.has(watchPlayer)) return null;
  if (offerDismissed === watchMediaKey) return null;
  const sender = offerFrom(s);
  if (!sender) return null;
  return { key: watchMediaKey, media: s.media,
    hostName: sender.name, opening: offerOpening, error: watchSourceError };
}
// A film that a room is showing belongs in the library even while its player is open:
// the row says who is watching with you and reopens the window instead of streaming twice.
function sessionView() {
  const s = watch.snapshot();
  if (s.status !== 'connected' || !s.media) return null;
  if (watchPlayer === null || !players.has(watchPlayer)) return null;
  const state = s.state, now = Date.now() + (s.clockOffset || 0);
  const position = state ? state.position + (state.paused ? 0 : Math.max(0, now - state.at) / 1000 * state.rate) : 0;
  const others = s.peers.filter(p => p.id !== s.participantId && watching(p)).map(p => p.name);
  return { title: s.media.title, kind: s.media.kind, isHost: s.isHost, others,
    paused: state ? state.paused : true, position };
}
function watchView(owner) {
  return { ...watch.snapshot(), bound: owner === watchPlayer && watchPlayer !== null,
    sourceError: watchSourceError, currentTitle: players.get(activePlayer)?.title ?? '',
    partner: partnerView(), offer: offerView(), session: sessionView(),
    preferences: { endpoint: prefs.watch?.endpoint ?? '', name: prefs.watch?.name ?? '' } };
}
// The room keeps a film only while somebody has it open. Every change of the bound player or of
// an accepted offer ends in broadcastWatch(), so the report is made there.
function reportViewing() {
  const s = watch.snapshot();
  if (s.status !== 'connected' || !s.media) {
    viewingReport.reset();
    return;
  }
  if (watchMediaKey !== `${s.code}:${s.epoch}`) return; // A new film is not bound to its player yet.
  const open = offerOpening || watchPlayer !== null && players.has(watchPlayer);
  const value = viewingReport.next(s, open);
  if (value === null) return;
  logWatch('session', { event: 'viewing', open: value });
  try { watch.viewing(value); } catch { viewingReport.reset(); /* transport close owns recovery */ }
}
function broadcastWatch() {
  reportViewing();
  for (const [id, entry] of windows) {
    if (entry.win.isDestroyed() || entry.win.webContents.isDestroyed()) continue;
    // Follow a moving room, including seeks made during a slow URL lookup.
    const change = entry.startup?.watchKey ? { startup: startupView(id) } : { watch: watchView(id) };
    entry.win.webContents.send('rezka:change', change);
  }
}
function unbindWatchPlayer() {
  const previous = watchPlayer, s = watch.snapshot();
  watchPlayer = null;
  if (previous !== null && s.status === 'connected' && s.media) {
    try { watch.ready({ epoch: s.epoch, barrier: s.barrier, ready: false, buffering: false }); } catch { /* transport close owns recovery */ }
  }
}
function activatePlayer(id) {
  offerPreparation.cancel();
  activePlayer = id;
  unbindWatchPlayer(); // Pause the room too, not just the previously bound window.
  broadcastWatch();
}
function bindWatchPlayer(id) {
  if (!players.has(id)) return;
  watchPlayer = id;
  activePlayer = id;
  watchSourceError = '';
  broadcastWatch();
}
function sourceErrorText(error) {
  const message = String(error?.message ?? '');
  // Provider errors in Russian are already user-facing; anything else is internal.
  return /[а-яё]/iu.test(message) && !/Некорректн/u.test(message)
    ? `Не удалось открыть источник: ${message.replace(/\.$/u, '')}. Нажмите «Повторить».` : WATCH_SOURCE_ERROR;
}
function persistPartner(partner) {
  if (!safeStorage.isEncryptionAvailable()) {
    delete prefs.watchPartner;
    partnerNote = 'Собеседник не сохранён: шифрование Windows недоступно. После перезапуска приглашение придётся вставить снова.';
  } else {
    prefs.watchPartner = { hostName: partner.hostName, endpoint: partner.endpoint, name: partner.name,
      code: safeStorage.encryptString(partner.code).toString('base64') };
    partnerNote = '';
  }
  persistPrefs().catch(() => {});
}
function loadPartner() {
  const saved = prefs.watchPartner;
  if (!saved) return null;
  try {
    if (!safeStorage.isEncryptionAvailable()) throw Error('unavailable');
    const code = watchWire.roomCode(safeStorage.decryptString(Buffer.from(saved.code, 'base64')));
    return { hostName: watchWire.boundedText(saved.hostName, 80), endpoint: watchWire.endpoint(saved.endpoint),
      name: watchWire.boundedText(saved.name, 80), code };
  } catch {
    delete prefs.watchPartner;
    persistPrefs().catch(() => {});
    partnerNote = 'Не удалось прочитать сохранённого собеседника. Вставьте приглашение заново.';
    return null;
  }
}
partnerLink.on('partner', partner => persistPartner(partner));
partnerLink.on('change', () => broadcastWatch());
let watchLog = null, syncLog = null, lastLoggedWatch = '';
const logSync = (event) => {
  try { syncLog ??= new SyncLog(app.getPath('logs')); syncLog.event(event, { title: watch.snapshot().media?.title ?? '' }); } catch { /* diagnostics only */ }
};
const logWatch = (source, event) => {
  try { watchLog ??= new WatchLog(app.getPath('logs')); watchLog.write(source, event); } catch { /* diagnostics only */ }
};
watch.on('diagnostic', (event) => {
  logWatch('session', event);
  if (event.event === 'connect-failed')
    logError('watch', `Нет соединения с ${event.host}:${event.port} (${event.phase}, попытка ${event.attempt + 1}): ${event.reason}`);
  else if (event.event === 'port-probe')
    logError('watch', event.found ? `Комната найдена на порту ${event.found} вместо ${event.from}` : `Порты 47631–47640 на ${event.host} не отвечают`);
});
// The host restarted on another port: remember the working address for the next launch.
watch.on('endpoint', (endpoint) => {
  if (pendingJoin) pendingJoin.endpoint = endpoint;
  if (partnerLink.active && partnerLink.partner) { partnerLink.partner.endpoint = endpoint; persistPartner(partnerLink.partner); }
  if (prefs.watch) { prefs.watch = { ...prefs.watch, endpoint }; persistPrefs().catch(() => {}); }
});
watch.on('change', (s) => {
  const summary = `${s.status}|${s.errorCode}|${s.peers.map(p => `${p.isHost ? 'h' : 'g'}${+p.connected}${+p.ready}${+p.buffering}`).join(',')}`;
  if (summary !== lastLoggedWatch) {
    lastLoggedWatch = summary;
    if (s.status === 'error') logError('watch', `Ошибка совместного просмотра (${s.errorCode || 'error'}): ${s.error}`);
    logWatch('session', { event: 'session', status: s.status, error: s.errorCode || null, peers: s.peers.map(p => `${p.isHost ? 'host' : 'guest'}:${p.connected ? 'on' : 'off'}${p.ready ? '+ready' : ''}${p.buffering ? '+buffering' : ''}`).join(' '), offsetMs: Math.round(s.clockOffset) });
  }
  if (pendingJoin && s.status === 'connected') {
    const join = pendingJoin; pendingJoin = null;
    const host = s.peers.find(peer => peer.isHost && peer.id !== s.participantId);
    if (!s.isHost && host) {
      const partner = { ...join, hostName: host.name };
      persistPartner(partner);
      partnerLink.adopt(partner);
    }
  } else if (pendingJoin && ['idle', 'closed', 'error'].includes(s.status)) pendingJoin = null;
  if (s.status !== 'connected') {
    offerPreparation.cancel();
    watchResolve?.abort(); watchResolve = null; offerOpening = false;
  }
  if (['idle', 'closed', 'error'].includes(s.status)) {
    watchResolve?.abort(); watchResolve = null;
    watchMediaKey = ''; watchPlayer = null; pendingShare = null; watchSourceError = ''; offerOpening = false;
  } else if (s.status === 'connected' && !s.media) {
    // v2 media null («Смотреть одному»): hide the offer and unbind any synced player.
    if (watchMediaKey) {
      watchResolve?.abort(); watchResolve = null;
      offerPreparation.cancel();
      watchMediaKey = ''; watchPlayer = null; watchSourceError = ''; offerOpening = false;
    }
  } else if (s.status === 'connected' && s.media) {
    const key = `${s.code}:${s.epoch}`;
    if (key !== watchMediaKey) {
      watchMediaKey = key;
      offerPreparation.cancel();
      watchResolve?.abort(); watchResolve = null;
      watchPlayer = null; watchSourceError = ''; offerOpening = false;
      const shared = pendingShare; pendingShare = null;
      watchTiming = null;
      hintFallbackEpochs.clear();
      // Coming back to one's own film must not resume it for a partner who paused.
      if (s.mediaBy === s.participantId) autoStarted.add(key);
      if (s.mediaBy === s.participantId && shared && players.has(shared)) bindWatchPlayer(shared);
      else if (s.mediaBy !== s.participantId) {
        // A film already downloaded here stays one row: no second «Онлайн» entry for it.
        const downloaded = s.media.kind === 'catalog' && queue.items.some(entry => entry.status === 'completed' && sameCatalog(entry.spec, s.media));
        if (s.media.kind === 'catalog' && !downloaded) {
          // No provider requests here: preserve the normal history identity and bookmark.
          queue.recordStream({ ...s.media, format: 'mp4' }, s.media.stream ?? {}).catch(() => {
            if (watchMediaKey === key) { watchSourceError = 'Не удалось сохранить фильм в истории.'; broadcastWatch(); }
          });
        }
        if (s.media.kind === 'catalog') {
          const existing = [...players].find(([, p]) => sameCatalog(p.spec, s.media));
          if (existing) bindWatchPlayer(existing[0]);
        }
        if (watchPlayer === null) {
          logWatch('session', { event: 'offer' });
          if (s.media.kind === 'catalog' && offerDismissed !== key) prepareOffer(s.media, key).catch(() => {});
        }
      }
    }
  }
  broadcastWatch();
});
function prepareOffer(media, key, onPhase) {
  return offerPreparation.get(key, async (signal, phase) => {
    const checking = media.stream && !hintFallbackEpochs.has(key);
    phase(checking ? 'check' : 'search');
    const started = Date.now();
    try {
      const result = await resolveOfferedSource(provider.http, media, () => {
        if (checking) phase('refresh');
        return resolve(media, signal, true);
      },
        { signal, validateURL: webURL, skipHint: hintFallbackEpochs.has(key), log: event => logWatch('session', event) });
      logWatch('session', { event: 'prepare', ok: true, hint: Boolean(result.hint), ms: Date.now() - started });
      return result;
    } catch (error) {
      logWatch('session', { event: 'prepare', ok: false, hint: false, ms: Date.now() - started });
      throw error;
    }
  }, onPhase);
}
function startAccepted(key) {
  if (key !== watchMediaKey) return;
  autoStart(watch.snapshot(), key, autoStarted, command => watch.control(command));
}
// «Подключиться» on the offer card: open the same card/episode/voice via our own provider.
async function acceptOffer(owner) {
  const s = watch.snapshot(), key = watchMediaKey;
  if (s.status !== 'connected' || !s.media || !key) throw Error('Собеседник сейчас ничего не показывает');
  if (watchPlayer !== null && players.has(watchPlayer)) {
    const win = windows.get(watchPlayer)?.win;
    if (win && !win.isDestroyed()) { if (win.isMinimized()) win.restore(); win.focus(); }
    return;
  }
  if (offerOpening) return;
  watchTiming = { key, accepted: Date.now(), ready: false, started: false };
  logWatch('session', { event: 'accept' });
  if (s.media.kind === 'local') { await chooseLocalCopy(owner); return; }
  watchResolve?.abort();
  const controller = watchResolve = new AbortController();
  offerOpening = true; watchSourceError = ''; offerDismissed = '';
  broadcastWatch();
  try {
    const id = await streamPlayer({ ...s.media, format: 'mp4' }, { controller, watchKey: key });
    if (id) startAccepted(key);
  } catch (error) {
    if (!controller.signal.aborted && watchMediaKey === key) watchSourceError = sourceErrorText(error);
  } finally {
    if (watchResolve === controller) { watchResolve = null; offerOpening = false; }
    broadcastWatch();
  }
}
async function chooseLocalCopy(owner) {
  const s = watch.snapshot();
  if (s.status !== 'connected' || s.media?.kind !== 'local') throw Error('Собеседник не выбрал локальный файл');
  const result = await dialog.showOpenDialog(windows.get(owner).win, {
    title: 'Выберите свою копию видео', properties: ['openFile'],
    filters: [{ name: 'Видео', extensions: ['mp4','mkv','webm','ts','mov','m4v'] }],
  });
  if (result.canceled || watch.snapshot().code !== s.code || watch.snapshot().epoch !== s.epoch) return;
  const id = await localPlayer(result.filePaths[0], null, { watchKey: watchMediaKey });
  if (id && watch.snapshot().code === s.code && watch.snapshot().epoch === s.epoch) {
    bindWatchPlayer(id);
    startAccepted(watchMediaKey);
    if (watchTiming?.key === watchMediaKey) logWatch('session', { event: 'player-open', msSinceAccept: Date.now() - watchTiming.accepted });
  }
}
let updateState = { status: "idle", message: "" };
const autoUpdater = updater.autoUpdater;
const MAX_BINARY = 32 * 1024 * 1024;
function text(value, max = 4096) {
  if (typeof value !== "string" || value.length > max)
    throw Error("Некорректный текст");
  return value;
}
function number(value, min, max) {
  if (
    typeof value !== "number" ||
    !Number.isFinite(value) ||
    value < min ||
    value > max
  )
    throw Error("Некорректное число");
  return value;
}
function webURL(value) {
  const u = new URL(text(value, 16384));
  if (
    !["https:", "http:"].includes(u.protocol) ||
    u.username ||
    u.password ||
    !u.hostname
  )
    throw Error("Разрешены только HTTP/HTTPS ссылки");
  if (
    /^(localhost|.*\.localhost|.*\.local|0(?:\.|$)|10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|\[)/i.test(
      u.hostname,
    )
  )
    throw Error("Локальные сетевые адреса запрещены");
  return u.href;
}
function send(value) {
  for (const w of windows.values())
    if (!w.win.isDestroyed() && !w.win.webContents.isDestroyed()) w.win.webContents.send("rezka:change", value);
}
function state() {
  return { ...queue.snapshot(), update: updateState };
}
function persistPrefs() {
  const data = JSON.stringify(prefs);
  prefsWrite = prefsWrite
    .catch(() => {})
    .then(async () => {
      const p = path.join(app.getPath("userData"), "player.json");
      await writeFile(p + ".tmp", data);
      await rename(p + ".tmp", p);
    });
  return prefsWrite;
}
function allowed(e, roles) {
  const entry = windows.get(e.sender.id);
  if (
    !entry ||
    !roles.includes(entry.role) ||
    e.senderFrame !== e.sender.mainFrame ||
    e.senderFrame.url !== entry.url
  )
    throw Error("Недоверенный отправитель");
  return entry;
}
function handle(name, roles, fn) {
  ipcMain.handle(`rezka:${name}`, async (e, ...args) => {
    allowed(e, roles);
    try {
      return await fn(e, ...args);
    } catch (err) {
      throw Error(err.message || "Не удалось выполнить действие");
    }
  });
}
function secureWindow(role, options = {}) {
  const win = new BrowserWindow({
    width: 1180,
    height: 780,
    minWidth: 820,
    minHeight: 680,
    title: "Rezkaload",
    ...options,
    webPreferences: {
      preload: path.join(
        path.dirname(fileURLToPath(import.meta.url)),
        "preload.cjs",
      ),
      contextIsolation: true,
      sandbox: true,
      nodeIntegration: false,
      webSecurity: true,
      webviewTag: false,
    },
  });
  const windowId = win.webContents.id;
  const filename = role === "main" ? "index.html" : "player.html";
  windows.set(win.webContents.id, {
    role,
    win,
    url: pathToFileURL(path.join(root, filename)).href,
  });
  win.webContents.setWindowOpenHandler(() => ({ action: "deny" }));
  win.webContents.on("will-navigate", (event) => event.preventDefault());
  win.webContents.on("will-attach-webview", (event) => event.preventDefault());
  const rememberGeometry = () => {
    const p = players.get(windowId);
    if (!p?.mini) return;
    clearTimeout(p.geometryTimer);
    p.geometryTimer = setTimeout(() => {
      if (!win.isDestroyed()) {
        prefs.miniBounds = win.getBounds();
        persistPrefs().catch(() => {});
      }
    }, 300);
  };
  win.on("move", rememberGeometry);
  win.on("resize", rememberGeometry);
  win.on("close", (event) => {
    const p = players.get(windowId);
    if (p && !p.closing && !quitting) {
      event.preventDefault();
      win.webContents.send("rezka:player-close");
      if (!p.closeTimer)
        p.closeTimer = setTimeout(() => {
          p.closing = true;
          if (!win.isDestroyed()) win.close();
        }, 5000);
    }
  });
  win.on("closed", () => {
    const startup = windows.get(windowId)?.startup;
    windows.delete(windowId);
    startup?.controller.abort();
    sourceCache.delete(windowId);
    const p = players.get(windowId);
    if (p) {
      clearTimeout(p.geometryTimer);
      clearTimeout(p.closeTimer);
      for (const c of p.requests.values()) c.abort();
    }
    players.delete(windowId);
    if (watchPlayer === windowId) unbindWatchPlayer();
    if (activePlayer === windowId) activePlayer = null;
    broadcastWatch();
    for (const [id, owner] of externalOpens)
      if (owner === windowId) externalOpens.delete(id);
    for (const [token, f] of files)
      if (f.owner === windowId) files.delete(token);
  });
  win.loadFile(path.join(root, filename));
  return win;
}
function item(id) {
  const result = queue.snapshot().items.find((i) => i.id === text(id, 200));
  if (!result) throw Error("Запись не найдена");
  return result;
}
function grant(file, owner, mime) {
  const token = randomUUID();
  files.set(token, { file, owner, mime });
  return `rezka-media://local/${token}`;
}
async function localPlayer(file, entry, { watchKey } = {}) {
  const info = await stat(file);
  if (!info.isFile()) throw Error("Файл не найден");
  const key =
    entry?.id ?? `local:${createHash("sha256").update(file).digest("hex")}`;
  const sidecars = await findSidecars(file).catch(() => []);
  if (watchKey && watchKey !== watchMediaKey) return null;
  const win = secureWindow("player", {
    width: 1000,
    height: 680,
    minWidth: 420,
    minHeight: 300,
    backgroundColor: "#000000",
  });
  const subtitles = sidecars.map((track) => ({
    label: track.label,
    url: grant(track.path, win.webContents.id),
  }));
  players.set(win.webContents.id, {
    key,
    itemId: entry?.id,
    spec: entry?.spec,
    streamURL: entry?.url,
    streamReferer: entry?.referer,
    file,
    title: entry?.movieName ?? path.basename(file),
    url: grant(file, win.webContents.id),
    subtitles,
    requests: new Map(),
    position: entry?.playbackPosition ?? prefs.positions[key]?.position ?? 0,
    duration: entry?.playbackDuration ?? prefs.positions[key]?.duration,
  });
  activatePlayer(win.webContents.id);
  return win.webContents.id;
}
function specValidate(spec) {
  if (!spec || typeof spec !== "object") throw Error("Не задано видео");
  webURL(spec.pageURL);
  text(spec.title, 1000);
  if (spec.year != null) text(spec.year, 20);
  if (!Array.isArray(spec.folderTitles) || spec.folderTitles.length > 32)
    throw Error("Некорректная структура серий");
  spec.folderTitles.forEach((v) => text(v, 1000));
  text(spec.voiceTitle ?? "", 1000);
  number(spec.qualityHeight, 0, 16384);
  if (!["mp4", "ts"].includes(spec.format)) throw Error("Некорректный формат");
  if (spec.startTime != null) number(spec.startTime, 0, 6048000);
  return {
    pageURL: spec.pageURL,
    title: spec.title,
    year: spec.year ?? "",
    folderTitles: spec.folderTitles,
    voiceTitle: spec.voiceTitle ?? "",
    qualityHeight: spec.qualityHeight,
    format: spec.format,
    seriesFolders: Boolean(spec.seriesFolders),
    subtitles: spec.subtitles !== false,
    startTime: spec.startTime ?? null,
  };
}
// Refresh the catalog for a durable selection instead of trusting renderer-supplied stream URLs.
async function resolve(spec, signal, timing = false) {
  const started = Date.now();
  try {
  const catalog = await provider.catalog(webURL(spec.pageURL), { signal });
  let nodes = catalog.nodes;
  for (const title of spec.folderTitles) {
    const node = nodes.find(
      (n) => n.title === title && Array.isArray(n.folder),
    );
    if (!node) throw Error("Серия больше недоступна");
    nodes = node.folder;
  }
  const voice = nodes.find((n) => !n.folder && n.title === spec.voiceTitle);
  if (!catalog.directURL && !voice) throw Error("Озвучка больше недоступна");
  const source = await provider.source(catalog, voice, { signal });
  const quality = selectQuality(source, spec.qualityHeight);
  return { catalog, source, quality };
  } finally { if (timing) logWatch('session', { event: 'resolve', ms: Date.now() - started }); }
}
async function openHistory(entry) {
  return streamPlayer(entry.spec, { historyEntry: entry });
}
// A window can show the bookmark before a source exists. Only ready players go
// into players: file grants, media requests and sharing all assume a valid URL.
function startupView(id) {
  const startup = windows.get(id)?.startup;
  const p = players.get(id);
  if (!startup && !p) return null;
  const watchState = watchView(id);
  if (startup?.watchKey && startup.watchKey === watchMediaKey) watchState.bound = true;
  const room = watchState.bound && watchState.state;
  return {
    phase: startup?.phase ?? 'buffer',
    position: room ? watchWire.timeline(room, Date.now() + (watchState.clockOffset ?? 0)).position
      : startup?.position ?? p.position,
    duration: (room && (watchState.media?.stream?.duration ?? watchState.peers.find(peer => peer.duration)?.duration))
      || startup?.duration || p?.duration || null,
    watch: watchState,
  };
}
function playerManifest(quality, voiceTitle) {
  const text = streamManifest(quality, voiceTitle);
  return text === null ? null : {
    url: `rezka-media://hls/${randomUUID()}/master.m3u8`,
    data: new TextEncoder().encode(text).buffer,
  };
}
async function streamPlayer(spec, { controller = new AbortController(), watchKey, resolved, historyEntry } = {}) {
  const openedAt = Date.now();
  spec = specValidate(spec);
  const key = `stream:${createHash("sha256")
    .update(JSON.stringify([spec.pageURL, spec.folderTitles, spec.voiceTitle]))
    .digest("hex")}`;
  const previous = historyEntry ?? queue.items.find(i => i.status === 'streamed' && sameCatalog(i.spec, spec));
  const win = secureWindow("player", {
    width: 1000, height: 680, minWidth: 420, minHeight: 300, backgroundColor: "#000000",
  });
  const id = win.webContents.id, entry = windows.get(id);
  const { signal } = controller;
  const ready = Promise.withResolvers();
  const checking = historyEntry?.url || (watchKey && watch.snapshot().media?.stream);
  const startup = entry.startup = {
    controller, watchKey, ready: ready.promise,
    position: previous?.playbackPosition ?? prefs.positions[key]?.position ?? 0,
    duration: resolved?.source.duration ?? previous?.playbackDuration ?? prefs.positions[key]?.duration,
    phase: resolved ? 'buffer' : checking ? 'check' : 'search',
  };
  // A page closed from inside (or a crashed renderer) loses its webContents before the window
  // reports "closed"; that is a cancelled opening too, not an error for the main window.
  const gone = () => win.isDestroyed() || win.webContents.isDestroyed();
  const phase = value => {
    if (signal.aborted || gone() || entry.startup !== startup || startup.phase === value) return;
    startup.phase = value;
    win.webContents.send('rezka:change', { startup: startupView(id) });
  };
  const cancel = () => {
    if (watchKey && watchResolve === controller) offerPreparation.cancel();
    if (!win.isDestroyed()) win.destroy();
  };
  signal.addEventListener('abort', cancel, { once: true });
  try {
    if (watchKey) {
      const media = watch.snapshot().media;
      try { resolved = await prepareOffer(media, watchKey, phase); }
      catch (error) {
        signal.throwIfAborted();
        if (watchKey !== watchMediaKey || watch.snapshot().status !== 'connected') throw error;
        resolved = await prepareOffer(media, watchKey, phase);
      }
    } else if (historyEntry) {
      resolved = await historySource(provider.http, historyEntry, () => {
        if (historyEntry.url) phase('refresh');
        return resolve(spec, signal);
      }, { signal, validateURL: webURL });
    } else if (!resolved) {
      resolved = { ...await resolve(spec, signal), openSource: 'resolved' };
    }
    signal.throwIfAborted();
    const { source, quality } = resolved;
    const msToSource = Date.now() - openedAt;
    startup.duration = source.duration ?? startup.duration;
    phase('buffer');
    const manifest = playerManifest(quality, spec.voiceTitle);
    const history = await queue.recordStream(spec, { ...source, ...quality });
    signal.throwIfAborted();
    if (gone() || (watchKey && watchKey !== watchMediaKey)) return;
    players.set(id, {
      key, itemId: history.id, spec,
      title: [spec.title, ...spec.folderTitles, spec.voiceTitle].filter(Boolean).join(" — "),
      url: webURL(quality.url), manifest, referer: source.referer, subtitles: source.subtitles ?? [],
      duration: source.duration ?? history.playbackDuration,
      hintKey: resolved.hint ? watchKey : null,
      stored: Boolean(resolved.stored) || resolved.openSource === 'cached',
      openTiming: !watchKey ? { openedAt, msToSource, source: resolved.openSource ?? 'resolved' } : null,
      directToken: (resolved.hint || resolved.stored) && !playlistPath(quality.url) ? randomUUID() : null,
      firstReady: false, requests: new Map(), position: startup.position,
    });
    entry.startup = null;
    activatePlayer(id);
    if (watchKey) {
      bindWatchPlayer(id);
      if (watchTiming?.key === watchKey) logWatch('session', { event: 'player-open', msSinceAccept: Date.now() - watchTiming.accepted });
    }
    return id;
  } catch (error) {
    if (!signal.aborted && !gone()) throw error;
  } finally {
    signal.removeEventListener('abort', cancel);
    entry.startup = null;
    if (!players.has(id) && !win.isDestroyed()) win.destroy();
    ready.resolve();
  }
}
async function boundedFetch(
  url,
  { signal, referer, range, max = MAX_BINARY, idle = 0 } = {},
) {
  // `idle`: abort when the server sends nothing (no headers, no bytes) for that long, so a hung
  // CDN connection is retried in seconds instead of holding a seek for the whole 45 s.
  const stalled = new AbortController();
  let idleTimer = null;
  const alive = () => {
    if (!idle) return;
    clearTimeout(idleTimer);
    idleTimer = setTimeout(() => stalled.abort(new Error(`Сервер не отвечает ${Math.round(idle / 1000)} с`)), idle);
  };
  alive();
  signal = AbortSignal.any([...(signal ? [signal] : []), AbortSignal.timeout(45000), stalled.signal]);
  try { return await fetchBounded(url, { signal, referer, range, max, alive }); }
  catch (error) { throw stalled.signal.aborted ? stalled.signal.reason : error; }
  finally { clearTimeout(idleTimer); }
}
async function fetchBounded(url, { signal, referer, range, max, alive }) {
  let response;
  for (let i = 0; i < 6; i++) {
    const cookies = await provider.http.cookieJar?.getCookieString(webURL(url));
    response = await globalThis.fetch(webURL(url), {
      signal,
      redirect: "manual",
      credentials: "omit",
      headers: {
        "User-Agent":
          "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_4) AppleWebKit/605.1.15 Safari/605.1.15",
        ...(cookies ? { Cookie: cookies } : {}),
        ...(referer ? { Referer: webURL(referer) } : {}),
        ...(range ? { Range: range } : {}),
      },
    });
    alive();
    await provider.http.storeResponseCookies(response, webURL(url));
    if (response.status >= 300 && response.status < 400) {
      const next = response.headers.get("location");
      await response.body?.cancel();
      if (!next) throw Error("Некорректное перенаправление");
      url = new URL(next, url).href;
      continue;
    }
    break;
  }
  if (!response?.ok) {
    await response?.body?.cancel();
    throw Error(`Сервер вернул ${response?.status ?? "ошибку"}`);
  }
  if (Number(response.headers.get("content-length")) > max) {
    await response.body.cancel();
    throw Error("Превышен размер ответа");
  }
  const reader = response.body.getReader();
  let count = 0;
  const chunks = [];
  try {
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      alive();
      count += value.length;
      if (count > max) throw Error("Превышен размер ответа");
      chunks.push(Buffer.from(value));
    }
  } catch (error) {
    await reader.cancel();
    throw error;
  }
  const expected = Number(response.headers.get("content-length"));
  if (
    !count ||
    (expected > 0 &&
      !response.headers.get("content-encoding") &&
      count !== expected)
  )
    throw Error("Сервер вернул неполный ответ");
  return { bytes: Buffer.concat(chunks), url: response.url || url };
}
async function cachedPoster(url, owner, signal) {
  if (!url) return null;
  const directory = path.join(app.getPath("userData"), "posters");
  const file = path.join(
    directory,
    createHash("sha256").update(url).digest("hex"),
  );
  try {
    let data;
    try {
      const info = await stat(file);
      if (info.size > 2 * 1024 * 1024) throw Error("size");
      data = await readFile(file);
    } catch {
      const result = await boundedFetch(url, { signal, max: 2 * 1024 * 1024 });
      data = result.bytes;
      await mkdir(directory, { recursive: true });
      const entries = await import("node:fs/promises").then((fs) =>
        fs.readdir(directory),
      );
      // Limit both disk bytes and entry count. Re-fetching a poster can never grow this cache without bound.
      if (entries.length >= 128) {
        const fs = await import("node:fs/promises");
        const old = await Promise.all(
          entries.map(async (name) => ({
            name,
            mtime: (await fs.stat(path.join(directory, name))).mtimeMs,
          })),
        );
        old.sort((a, b) => a.mtime - b.mtime);
        for (const entry of old.slice(0, entries.length - 127))
          await fs.unlink(path.join(directory, entry.name));
      }
      await writeFile(file, data);
    }
    const mime =
      data[0] === 0xff && data[1] === 0xd8
        ? "image/jpeg"
        : data
              .subarray(0, 8)
              .equals(Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]))
          ? "image/png"
          : data.subarray(0, 3).toString() === "GIF"
            ? "image/gif"
            : data.subarray(8, 12).toString() === "WEBP"
              ? "image/webp"
              : null;
    return mime ? grant(file, owner, mime) : null;
  } catch {
    return null;
  }
}
function player(e) {
  const p = players.get(e.sender.id);
  if (!p) throw Error("Плеер закрыт");
  return p;
}
// Updates come only from the pinned GitHub release feed. electron-updater always checks the
// installer's SHA-512 from that release's latest.yml. Authenticode is verified as well once a
// publisher name is configured; until the installer is signed, updates are hash-checked only —
// the same trust as downloading the .exe from the release page by hand.
async function checkUpdaterConfig() {
  const config = await autoUpdater.configOnDisk.value;
  if (
    config.provider !== "github" ||
    config.owner !== "almatkai" ||
    config.repo !== "Rezkaload-updates"
  )
    throw Error("Неизвестный источник обновлений. Используйте страницу загрузок.");
  if (config.publisherName == null) return;
  const names = Array.isArray(config.publisherName)
    ? config.publisherName
    : [config.publisherName];
  if (
    !names.length ||
    names.some((name) => typeof name !== "string" || !name.trim()) ||
    typeof autoUpdater.verifyUpdateCodeSignature !== "function"
  )
    throw Error("Некорректная настройка подписи обновлений. Используйте страницу загрузок.");
}
function installIPC() {
  const roles = ['main', 'player'];
  handle('watchState', roles, (e) => watchView(e.sender.id));
  handle('watchDialogOpened', roles, () => { partnerLink.retryNow(); });
  const busyStatuses = ['connecting', 'connected', 'reconnecting'];
  // Leaving an offline/retrying partner link is implied by a fresh explicit connect.
  const releaseForConnect = () => {
    if (busyStatuses.includes(watch.snapshot().status)) {
      if (!partnerLink.active || partnerLink.online) throw Error('Сначала отключитесь от текущего совместного просмотра');
    }
    partnerLink.stop();
    if (watch.snapshot().status !== 'idle') watch.leave();
  };
  const humanName = (value) => {
    try { return watchWire.boundedText(value, 80); } catch { throw Error('Введите своё имя — его увидит собеседник'); }
  };
  // v2 primary flow: name + one invitation string.
  handle('watchJoin', roles, async (_e, options) => {
    const name = humanName(options?.name);
    let invite;
    try { invite = readInvite(options?.invite); }
    catch (error) { throw Error(error instanceof InviteError ? error.message : 'Проверьте приглашение'); }
    releaseForConnect();
    partnerNote = '';
    pendingJoin = { endpoint: invite.endpoint, name, code: invite.code };
    prefs.watch = { endpoint: invite.endpoint, name }; // Code only via safeStorage (partner).
    await persistPrefs();
    return watch.connect({ endpoint: invite.endpoint, name, code: invite.code });
  });
  // «Дополнительно»: an external WSS server, create or join by code. Not remembered as a partner.
  handle('watchConnect', roles, async (_e, options) => {
    let endpoint;
    try { endpoint = watchWire.endpoint(options?.endpoint); }
    catch { throw Error('Адрес сервера не распознан. Нужен wss://адрес или адрес Tailscale.'); }
    const name = humanName(options?.name);
    let code = null;
    if (options?.code) {
      try { code = watchWire.roomCode(options.code); }
      catch { throw Error('Код комнаты — 12 символов, например ABCD-EFGH-JKMN'); }
    }
    releaseForConnect();
    pendingJoin = null;
    const result = watch.connect({ endpoint, name, ...(code ? { code } : {}) });
    prefs.watch = { endpoint, name }; // Never persist room code or resume token here.
    await persistPrefs();
    return result;
  });
  handle('watchAccept', ['main'], (e) => acceptOffer(e.sender.id));
  handle('watchDismiss', ['main'], () => {
    offerDismissed = watchMediaKey;
    offerPreparation.cancel();
    watchResolve?.abort(); watchResolve = null; offerOpening = false;
    broadcastWatch();
  });
  // The sender takes their media out of the room; a receiver only detaches this window.
  handle('watchDetach', ['player'], (e) => {
    offerPreparation.cancel();
    const s = watch.snapshot();
    if (s.status === 'connected' && s.mediaBy === s.participantId && s.media && watchPlayer === e.sender.id) {
      watch.share(null);
      return;
    }
    if (watchPlayer === e.sender.id) {
      unbindWatchPlayer();
      offerDismissed = watchMediaKey;
    }
    broadcastWatch();
  });
  handle('watchForget', roles, async () => {
    partnerLink.forget();
    pendingJoin = null; partnerNote = '';
    delete prefs.watchPartner;
    await persistPrefs();
    watch.leave();
  });
  handle('watchReconnect', roles, () => {
    if (!partnerLink.partner) throw Error('Собеседник не сохранён');
    if (busyStatuses.includes(watch.snapshot().status) && !partnerLink.active) watch.leave();
    partnerLink.retryNow();
  });
  handle('watchLeave', roles, () => { partnerLink.stop(); pendingJoin = null; watch.leave(); });
  handle('watchClose', roles, () => watch.close());
  handle('watchShare', roles, async (e, selection) => {
    let id = windows.get(e.sender.id).role === 'player' ? e.sender.id : activePlayer;
    if (selection !== undefined) {
      if (windows.get(e.sender.id).role !== 'main') throw Error('Действие доступно в списке видео');
      const entry = item(text(selection, 128));
      if (!entry.spec || !['streamed', 'completed'].includes(entry.status)) throw Error('Видео недоступно для совместного просмотра');
      if (watch.snapshot().status !== 'connected' && !partnerLink.partner) return { needsPartner: true };
      // The room already shows this film: rejoin it instead of restarting it for both.
      const current = watch.snapshot();
      if (current.status === 'connected' && current.media?.kind === 'catalog' && sameCatalog(entry.spec, current.media)) {
        if (watchPlayer !== null && players.has(watchPlayer)) {
          const win = windows.get(watchPlayer)?.win;
          if (win && !win.isDestroyed()) { if (win.isMinimized()) win.restore(); win.focus(); }
          return;
        }
        if (offerFrom(current)) { offerDismissed = ''; await acceptOffer(e.sender.id); return; }
      }
      // Retry at the click, concurrently with opening the normal solo player.
      const connection = waitForConnection(watch, () => partnerLink.retryNow());
      const opened = entry.status === 'completed' && entry.filePath ? localPlayer(entry.filePath, entry) : openHistory(entry);
      [id] = await Promise.all([opened, connection]);
    }
    const s = watch.snapshot();
    if (s.status !== 'connected') throw Error('Нет связи с собеседником. Откройте «Смотреть вместе» и повторите попытку.');
    const p = players.get(id);
    if (!p) throw Error('Сначала откройте видео в плеере');
    let descriptor;
    if (p.spec) descriptor = shareDescriptor(p.file ? { ...p, url: p.streamURL, referer: p.streamReferer, subtitles: [] } : p);
    else if (p.file) {
      if (!(p.duration > 0)) throw Error('Дождитесь загрузки длительности видео');
      descriptor = watchWire.descriptor({ kind: 'local', title: p.title, duration: p.duration,
        fingerprint: await localFingerprint(p.file) });
    } else throw Error('Откройте карточку или одинаковые локальные файлы');
    if (watch.snapshot().code !== s.code || watch.snapshot().epoch !== s.epoch || !players.has(id)) return;
    pendingShare = id;
    logWatch('session', { event: 'share', kind: descriptor.kind, hint: Boolean(descriptor.stream) });
    try { watch.share(descriptor, Math.min(604800, p.position ?? 0)); } catch (error) { pendingShare = null; throw error; }
  });
  handle('watchControl', ['player'], (e, value) => {
    if (watchPlayer !== e.sender.id) throw Error('Это видео не связано с комнатой');
    const s = watch.snapshot();
    if (value?.epoch !== s.epoch)
      throw Error('Состояние обновилось. Повторите действие.');
    watch.control(value);
  });
  handle('watchLog', ['player'], (e, value) => {
    const p = player(e);
    if (value?.event === 'open') {
      p.firstReady = true;
      if (p.openTiming && !p.openTiming.logged && watchPlayer !== e.sender.id) {
        p.openTiming.logged = true;
        logWatch('player', { event: 'open', source: p.openTiming.source, msToSource: p.openTiming.msToSource,
          msToFirstFrame: Date.now() - p.openTiming.openedAt });
      }
      return;
    }
    if (watchPlayer !== e.sender.id) return;
    if (value?.event === 'start') {
      if (watchTiming?.key !== watchMediaKey || watchTiming.started) return;
      watchTiming.started = true;
      logWatch('player', { event: 'start', msSinceAccept: Date.now() - watchTiming.accepted });
    } else { logWatch('player', value); logSync(value); }
  });
  handle('watchReady', ['player'], async (e, value) => {
    const p = player(e);
    const r = watchWire.ready(value);
    if (r.duration != null) p.duration = r.duration;
    const s = watch.snapshot();
    if (watchPlayer !== e.sender.id || s.status !== 'connected' || !s.media || r.epoch !== s.epoch || r.barrier !== s.barrier) return;
    let validationError = '';
    const checked = r.ready && s.media.kind === 'local' || s.media.kind === 'catalog';
    if (r.ready && s.media.kind === 'local') {
      const fingerprint = p.file ? await localFingerprint(p.file) : '';
      if (!watchWire.localMatches(s.media, fingerprint, p.duration)) {
        r.ready = false;
        validationError = 'Файл не совпадает: выберите файл с тем же содержимым и длительностью (±0,5 с).';
      }
    } else if (s.media.kind === 'catalog' && s.peers.some(peer => peer.id !== s.participantId && peer.duration != null && Math.abs(peer.duration - p.duration) > 2)) {
      r.ready = false;
      validationError = 'Длительности видео отличаются больше чем на 2 с. Проверьте серию и озвучку.';
    }
    const latest = watch.snapshot();
    if (watchPlayer !== e.sender.id || latest.code !== s.code || latest.epoch !== s.epoch || latest.barrier !== s.barrier || latest.status !== 'connected') return;
    // Don't let a fingerprint result from an obsolete epoch mutate even the UI.
    const previousError = watchSourceError;
    if (validationError) watchSourceError = validationError;
    else if (checked && /^(Файл не совпадает|Длительности видео)/.test(watchSourceError)) watchSourceError = '';
    if (r.ready) {
      p.firstReady = true;
      if (watchTiming?.key === watchMediaKey && !watchTiming.ready) {
        watchTiming.ready = true;
        logWatch('session', { event: 'first-ready', msSinceAccept: Date.now() - watchTiming.accepted });
      }
    }
    watch.ready(r);
    if (watchSourceError !== previousError) broadcastWatch();
  });
  handle('watchLocal', roles, (e) => chooseLocalCopy(e.sender.id));
  handle("snapshot", ["main"], (e) => ({ ...state(), watch: watchView(e.sender.id) }));
  handle("cancelCatalog", ["main"], (e) => {
    for (const key of ["catalog", "source", "search"]) {
      jobs.get(`${e.sender.id}:${key}`)?.abort();
      jobs.delete(`${e.sender.id}:${key}`);
    }
  });
  const run = async (e, key, fn) => {
    const id = `${e.sender.id}:${key}`;
    jobs.get(id)?.abort();
    const c = new AbortController();
    jobs.set(id, c);
    try {
      return await fn(c.signal);
    } finally {
      if (jobs.get(id) === c) jobs.delete(id);
    }
  };
  handle("search", ["main"], (e, q, site) =>
    run(e, "search", async (signal) => {
      const results = await provider.search(text(q, 500), webURL(site), {
        signal,
      });
      const out = [];
      for (const r of results) {
        if (signal.aborted) throw Error("Поиск отменён");
        out.push({
          ...r,
          posterURL: await cachedPoster(r.posterURL, e.sender.id, signal),
        });
      }
      return out;
    }),
  );
  // Catalogs remain in main; renderer selects nodes by their IDs.
  const catalogs = new Map();
  handle("catalog", ["main"], async (e, url, site) =>
    run(e, "catalog", async (signal) => {
      sourceCache.delete(e.sender.id);
      const c = await provider.catalog(webURL(url), {
        signal,
        fallbackSite: site ? webURL(site) : null,
      });
      catalogs.set(e.sender.id, c);
      return {
        ...c,
        posterURL: await cachedPoster(c.posterURL, e.sender.id, signal),
      };
    }),
  );
  handle("source", ["main"], async (e, voiceId, folderTitles = []) =>
    run(e, "source", async (signal) => {
      const c = catalogs.get(e.sender.id);
      if (!c) throw Error("Сначала откройте карточку");
      if (!Array.isArray(folderTitles) || folderTitles.length > 32)
        throw Error("Некорректная структура серий");
      let nodes = c.nodes;
      for (const title of folderTitles) {
        text(title, 1000);
        const folder = nodes.find(
          (n) => n.title === title && Array.isArray(n.folder),
        );
        if (!folder) throw Error("Серия больше недоступна");
        nodes = folder.folder;
      }
      const voice = nodes.find(
        (n) => n.id === voiceId && !Array.isArray(n.folder),
      );
      if (!c.directURL && !voice) throw Error("Озвучка не найдена");
      const source = await provider.source(c, voice, { signal });
      signal.throwIfAborted();
      sourceCache.set(e.sender.id, { pageURL: c.pageURL, folderTitles, voiceTitle: voice?.title ?? '' }, source);
      return source;
    }),
  );
  handle("enqueue", ["main"], async (_e, specs) => {
    if (!Array.isArray(specs) || !specs.length || specs.length > 1000)
      throw Error("Выберите от 1 до 1000 видео");
    return queue.enqueue(specs.map(specValidate));
  });
  handle("queueAction", ["main"], async (_e, action, ids, value) => {
    if (!Array.isArray(ids) || ids.length > 1000)
      throw Error("Некорректный выбор");
    ids.forEach(item);
    if (action === "watched") return queue.markWatched(ids, Boolean(value));
    if (
      ![
        "pause",
        "resume",
        "stop",
        "prioritize",
        "move",
        "setParallelism",
      ].includes(action)
    )
      throw Error("Недоступное действие");
    if (action === "move") number(value, -1, 1);
    if (action === "setParallelism" && value !== null) number(value, 1, 16);
    for (const id of ids) await queue[action](id, value);
  });
  handle("logs", ["main"], async (_e, action) => {
    const directory = app.getPath("logs");
    if (action === "open") {
      await mkdir(directory, { recursive: true });
      const message = await shell.openPath(directory);
      if (message) throw Error(message);
    }
    return { directory, errors: path.join(directory, "errors.log"), watch: path.join(directory, "watch.log") };
  });
  handle("rendererError", ["main", "player"], (e, value) => {
    const text = typeof value?.message === "string" ? value.message.slice(0, 2000) : "unknown";
    const stack = typeof value?.stack === "string" ? value.stack.slice(0, 2000) : "";
    logError(windows.get(e.sender.id)?.role ?? "renderer", text + (stack ? `\n${stack}` : ""));
  });
  handle("chooseDirectory", ["main"], async () => {
    const r = await dialog.showOpenDialog(main, {
      properties: ["openDirectory", "createDirectory"],
      title: "Папка загрузок",
    });
    if (r.canceled) return null;
    await queue.updateSettings({ directory: r.filePaths[0] });
    return r.filePaths[0];
  });
  handle("settings", ["main"], async (_e, p) => {
    const patch = {};
    for (const key of ["concurrentDownloads", "parallelism"])
      if (key in p)
        patch[key] = number(p[key], 1, key === "parallelism" ? 16 : 4);
    for (const key of [
      "seriesFolders",
      "notifications",
      "autoUpdates",
      "subtitles",
    ])
      if (key in p) {
        if (typeof p[key] !== "boolean") throw Error("Некорректная настройка");
        patch[key] = p[key];
      }
    if ("format" in p) {
      if (!["mp4", "ts"].includes(p.format)) throw Error("Некорректный формат");
      patch.format = p.format;
    }
    await queue.updateSettings(patch);
    return state();
  });
  handle("remove", ["main"], async (_e, ids) => {
    if (!Array.isArray(ids) || !ids.length || ids.length > 1000)
      throw Error("Выберите записи");
    const chosen = ids.map(item);
    const hasFiles = chosen.some((i) => i.status === "completed" && i.filePath);
    const r = await dialog.showMessageBox(main, {
      type: "question",
      title: "Удаление записей",
      message: `Удалить записи: ${ids.length}?`,
      detail: hasFiles
        ? "Готовые видео можно оставить или переместить в Корзину."
        : "Загрузка будет остановлена, временные части будут удалены.",
      buttons: hasFiles
        ? ["Отмена", "Оставить файлы", "В Корзину вместе с файлами"]
        : ["Отмена", "Удалить"],
      cancelId: 0,
      defaultId: 0,
    });
    if (r.response === 0) return;
    await queue.remove(ids, {
      deleteFiles: hasFiles && r.response === 2,
      trash: (file) => shell.trashItem(file),
    });
  });
  handle("clearHistory", ["main"], async () => {
    const r = await dialog.showMessageBox(main, {
      type: "question",
      message: "Очистить завершённые записи?",
      detail: "Готовые файлы останутся на диске.",
      buttons: ["Отмена", "Очистить"],
      cancelId: 0,
      defaultId: 0,
    });
    if (r.response === 1) await queue.clearHistory();
  });
  handle("openLocal", ["main", "player"], async (e) => {
    const owner = windows.get(e.sender.id).win;
    const r = await dialog.showOpenDialog(owner, {
      title: "Открыть видео",
      properties: ["openFile"],
      filters: [
        {
          name: "Видео",
          extensions: ["mp4", "mkv", "webm", "ts", "mov", "m4v"],
        },
      ],
    });
    if (!r.canceled) await localPlayer(r.filePaths[0]);
  });
  handle("play", ["main"], async (e, selection) => {
    if (typeof selection === "string") {
      const i = item(selection);
      if (i.status === "completed" && i.filePath)
        return localPlayer(i.filePath, i);
      if (i.spec) return openHistory(i);
      throw Error("Видео недоступно");
    }
    const spec = specValidate(selection);
    return streamPlayer(spec, { resolved: sourceCache.get(e.sender.id, spec) });
  });
  handle("reveal", ["main"], async (_e, id) => {
    const i = item(id);
    if (i.status !== "completed" || !i.filePath)
      throw Error("Готовый файл не найден");
    shell.showItemInFolder(i.filePath);
  });
  handle("playerStartup", ["player"], (e) => startupView(e.sender.id));
  handle("playerInit", ["player"], async (e) => {
    const startup = windows.get(e.sender.id)?.startup;
    if (startup) await startup.ready;
    const p = player(e);
    return {
      title: p.title,
      url: p.directToken ? `rezka-media://remote/${p.directToken}` : p.manifest?.url ?? p.url,
      direct: Boolean(p.directToken),
      local: Boolean(p.file),
      hint: Boolean(p.hintKey),
      stored: Boolean(p.stored),
      subtitles: p.subtitles,
      position: p.position,
      duration: p.duration ?? null,
      preferences: prefs.player,
      canDownload: Boolean(p.spec),
      watch: watchView(e.sender.id),
    };
  });
  handle("playerRequest", ["player"], async (e, id, url, range) => {
    const p = player(e);
    text(id, 100);
    if (p.file) throw Error("Сетевые запросы недоступны для локального видео");
    if (p.manifest && url === p.manifest.url) return p.manifest;
    if (p.requests.has(id)) throw Error("Повторный идентификатор запроса");
    if (
      [...players.values()].reduce(
        (count, entry) => count + entry.requests.size,
        0,
      ) >= 12 // the player keeps the current fragment and 4 more loading in parallel
    )
      throw Error("Слишком много запросов");
    if (range && !/^bytes=\d+-\d*$/.test(range))
      throw Error("Некорректный диапазон");
    const c = new AbortController(), started = Date.now();
    const timer = setTimeout(() => c.abort(), 45000);
    p.requests.set(id, c);
    try {
      const r = await boundedFetch(url, {
        signal: c.signal,
        referer: p.referer,
        range,
        idle: 15000,
      });
      return {
        data: r.bytes.buffer.slice(
          r.bytes.byteOffset,
          r.bytes.byteOffset + r.bytes.byteLength,
        ),
        url: r.url,
      };
    } catch (error) {
      // A request the player cancelled (seek, close) is not a failure.
      if (!c.signal.aborted || Date.now() - started >= 45000) {
        let host = '';
        try { host = new URL(url).host; } catch {}
        logError('player', `Запрос видео не удался (${host}${range ? `, ${range}` : ''}, ${Date.now() - started} мс): ${describeError(error).split('\n')[0]}`);
      }
      throw error;
    } finally {
      clearTimeout(timer);
      p.requests.delete(id);
    }
  });
  handle("playerRefresh", ["player"], async (e) => {
    const p = player(e);
    if (!p.spec || p.refreshed || p.stored && !p.firstReady && !claimStoredFallback(p))
      throw Error("Источник необходимо открыть заново");
    p.refreshed = true;
    const storedFallback = p.stored && !p.firstReady;
    const key = p.hintKey;
    if (key && !claimHintFallback(p, watchMediaKey, hintFallbackEpochs)) throw Error('Источник необходимо открыть заново');
    const controller = key ? new AbortController() : null;
    if (controller) { watchResolve?.abort(); watchResolve = controller; }
    try {
      const { source, quality } = await resolve(p.spec, controller?.signal, Boolean(key));
      if (key && (key !== watchMediaKey || watchPlayer !== e.sender.id)) throw Error('Фильм в комнате изменился');
      p.url = webURL(quality.url);
      p.manifest = playerManifest(quality, p.spec.voiceTitle);
      p.referer = source.referer;
      p.subtitles = source.subtitles ?? [];
      p.hintKey = null; p.directToken = null; p.stored = false;
      await queue.recordStream(p.spec, { ...source, ...quality });
      if (p.openTiming) { p.openTiming.source = storedFallback ? 'fallback' : 'resolved'; p.openTiming.msToSource = Date.now() - p.openTiming.openedAt; }
      return { url: p.manifest?.url ?? p.url, subtitles: p.subtitles, hint: false, stored: false, direct: false };
    } catch (error) {
      if (key && key === watchMediaKey) {
        unbindWatchPlayer(); watchSourceError = sourceErrorText(error); offerDismissed = ''; broadcastWatch();
      }
      throw error;
    } finally { if (controller && watchResolve === controller) watchResolve = null; }
  });
  handle("playerCancel", ["player"], (e, id) =>
    player(e).requests.get(text(id, 100))?.abort(),
  );
  handle("subtitleFile", ["player"], async (e) => {
    const r = await dialog.showOpenDialog(windows.get(e.sender.id).win, {
      title: "Открыть субтитры",
      properties: ["openFile"],
      filters: [{ name: "Субтитры", extensions: ["srt", "vtt"] }],
    });
    return r.canceled
      ? null
      : {
          label: path.basename(r.filePaths[0]),
          url: grant(r.filePaths[0], e.sender.id),
        };
  });
  handle("subtitleText", ["player"], async (e, url) => {
    const p = player(e);
    let buffer;
    if (url.startsWith("rezka-media:")) {
      const token = new URL(url).pathname.slice(1);
      const f = files.get(token);
      if (!f || f.owner !== e.sender.id) throw Error("Нет доступа к файлу");
      const s = await stat(f.file);
      if (s.size > 4 * 1024 * 1024) throw Error("Субтитры слишком большие");
      buffer = await readFile(f.file);
    } else {
      if (!p.subtitles.some((t) => t.url === url))
        throw Error("Дорожка недоступна");
      buffer = (
        await boundedFetch(url, { referer: p.referer, max: 4 * 1024 * 1024 })
      ).bytes;
    }
    if (buffer[0] === 255 && buffer[1] === 254)
      return new TextDecoder("utf-16le").decode(buffer);
    if (buffer[0] === 254 && buffer[1] === 255)
      return new TextDecoder("utf-16be").decode(buffer);
    try {
      return new TextDecoder("utf-8", { fatal: true }).decode(buffer);
    } catch {
      return new TextDecoder("windows-1251").decode(buffer);
    }
  });
  handle(
    "playerSave",
    ["player"],
    async (e, position, duration, preferences) => {
      const p = player(e);
      number(position, 0, 6048000);
      number(duration, 0, 6048000);
      const originalPosition = position;
      if (duration > 0 && position >= duration * 0.95) position = 0;
      p.position = position;
      p.duration = duration;
      prefs.positions[p.key] = { position, duration, updated: Date.now() };
      const sorted = Object.entries(prefs.positions).sort(
        (a, b) => b[1].updated - a[1].updated,
      );
      prefs.positions = Object.fromEntries(sorted.slice(0, 1000));
      if (preferences) {
        for (const [k, min, max] of [
          ["speed", 0.25, 4],
          ["subtitleOffset", -3600, 3600],
          ["subtitleX", 0, 100],
          ["subtitleY", 0, 100],
        ])
          if (k in preferences)
            prefs.player[k] = number(preferences[k], min, max);
        if ("subtitleLanguage" in preferences)
          prefs.player.subtitleLanguage = text(
            preferences.subtitleLanguage,
            200,
          );
      }
      if (p.itemId)
        await queue.savePlayback(p.itemId, originalPosition, duration);
      await persistPrefs();
    },
  );
  // The panel's own events can go missing while the video window owns the screen.
  // This lets a hidden player notice a real cursor move without waiting for one.
  handle("cursorPoint", ["player"], (e) => {
    const win = windows.get(e.sender.id)?.win;
    if (!win || win.isDestroyed()) return null;
    const point = screen.getCursorScreenPoint(), b = win.getBounds();
    return { x: point.x, y: point.y,
      inside: point.x >= b.x && point.x < b.x + b.width && point.y >= b.y && point.y < b.y + b.height };
  });
  handle("playerWindow", ["player"], (e, action) => {
    const win = windows.get(e.sender.id).win;
    const p = player(e);
    if (action === "close") {
      p.closing = true;
      clearTimeout(p.closeTimer);
      win.close();
      return;
    }
    if (action === "fullscreen") {
      win.setFullScreen(!win.isFullScreen());
      return win.isFullScreen();
    }
    if (action === "escape") {
      win.setFullScreen(false);
      return false;
    }
    if (action === "mini") {
      if (!p.mini) {
        p.bounds = win.getBounds();
        win.setFullScreen(false);
        win.setAlwaysOnTop(true, "floating");
        win.setMinimumSize(360, 240);
        const saved = prefs.miniBounds;
        const display = screen.getDisplayMatching(
          saved ?? win.getBounds(),
        ).workArea;
        const bounds = {
          width: Math.max(360, Math.min(saved?.width ?? 480, display.width)),
          height: Math.max(240, Math.min(saved?.height ?? 320, display.height)),
        };
        bounds.x = Math.max(
          display.x,
          Math.min(
            saved?.x ?? win.getBounds().x,
            display.x + display.width - bounds.width,
          ),
        );
        bounds.y = Math.max(
          display.y,
          Math.min(
            saved?.y ?? win.getBounds().y,
            display.y + display.height - bounds.height,
          ),
        );
        win.setBounds(bounds);
        p.mini = true;
      } else {
        prefs.miniBounds = win.getBounds();
        clearTimeout(p.geometryTimer);
        p.mini = false;
        win.setAlwaysOnTop(false);
        if (p.bounds) win.setBounds(p.bounds);
        persistPrefs().catch(() => {});
      }
      return p.mini;
    }
    throw Error("Недоступное действие");
  });
  handle("playerExternal", ["player"], async (e) => {
    const p = player(e);
    if (p.file) {
      const error = await shell.openPath(p.file);
      if (error) throw Error(error);
      return { opened: true };
    }
    if (!p.spec) throw Error("Источник недоступен");
    if (p.externalId && externalOpens.has(p.externalId))
      return { queued: true, id: p.externalId };
    const [added] = await queue.enqueue([{ ...p.spec, startTime: null }]);
    p.externalId = added.id;
    externalOpens.set(added.id, e.sender.id);
    return { queued: true, id: added.id };
  });
  handle("playerDownload", ["player"], async (e, position) => {
    const p = player(e);
    if (!p.spec) throw Error("Локальный файл уже сохранён");
    number(position, 0, 6048000);
    await queue.enqueue([{ ...p.spec, startTime: position }]);
  });
  handle("update", ["main"], async (_e, action) => {
    if (action === "releases") {
      await shell.openExternal(
        "https://github.com/almatkai/Rezkaload-updates/releases",
      );
      return;
    }
    if (!["check", "download", "install"].includes(action))
      throw Error("Недоступное действие");
    if (!app.isPackaged || process.platform !== "win32")
      throw Error("Обновление доступно в установленной Windows-версии");
    await checkUpdaterConfig();
    if (action === "check") {
      await autoUpdater.checkForUpdates();
      return updateState;
    }
    if (action === "download") {
      await autoUpdater.downloadUpdate();
      return updateState;
    }
    if (updateState.status !== "downloaded")
      throw Error("Обновление ещё не скачано");
    await queue.shutdown();
    await persistPrefs();
    quitting = true;
    // Silent install: an update must replace the installed copy and restart, not open the
    // NSIS wizard (language, install directory, shortcuts) like a first-time setup.
    autoUpdater.quitAndInstall(true, true);
  });
}
async function start() {
  await mkdir(app.getPath("userData"), { recursive: true });
  try {
    prefs = {
      ...prefs,
      ...JSON.parse(
        await readFile(
          path.join(app.getPath("userData"), "player.json"),
          "utf8",
        ),
      ),
    };
  } catch {}
  queue = new DownloadQueue({
    dataDir: app.getPath("userData"),
    defaultDirectory: app.getPath("downloads"),
    provider,
    http: provider.http,
    ffmpegPath: ffmpegPath?.replace(/app\.asar([\\/])/, "app.asar.unpacked$1"),
  });
  await queue.init();
  logError('app', `Запуск Rezkaload ${app.getVersion()} (Electron ${process.versions.electron}, ${os.platform()} ${os.release()} ${os.arch()})`);
  queue.on("failed", (item, error) => logError('download', `${item.movieName ?? item.id}: ${describeError(error)}`));
  app.on('render-process-gone', (_e, contents, details) => logError('renderer', `Окно ${contents.id} аварийно закрылось: ${details.reason} (код ${details.exitCode})`));
  app.on('child-process-gone', (_e, details) => logError('process', `${details.type} завершился: ${details.reason} (код ${details.exitCode})`));
  for (const event of ['resume', 'unlock-screen']) powerMonitor.on(event, () => partnerLink.retryNow());
  queue.on("change", () => send(state()));
  queue.on("warning", (message) => send({ ...state(), warning: message }));
  queue.on("completed", (i) => {
    if (externalOpens.has(i.id)) {
      const owner = externalOpens.get(i.id);
      externalOpens.delete(i.id);
      if (windows.has(owner))
        shell
          .openPath(i.filePath)
          .then((message) => {
            if (message)
              windows
                .get(owner)
                ?.win.webContents.send("rezka:change", {
                  playerError: message,
                });
          })
          .catch((error) =>
            windows
              .get(owner)
              ?.win.webContents.send("rezka:change", {
                playerError: error.message,
              }),
          );
    }
    if (queue.snapshot().settings.notifications && Notification.isSupported())
      new Notification({
        title: "Видео скачано",
        body: i.movieName ?? i.spec?.title ?? "Rezkaload",
      }).show();
  });
  protocol.handle("rezka-media", async (request) => {
    try {
      const u = new URL(request.url);
      if (u.hostname === 'remote') {
        const p = [...players.values()].find(p => p.directToken && p.directToken === u.pathname.slice(1));
        if (!p || p.requests.size >= 4) return new Response(null, { status: 403 });
        const c = new AbortController(), id = randomUUID();
        p.requests.set(id, c);
        // An inactivity budget, not a whole-movie deadline. Stream without accumulating bytes.
        let timer;
        const arm = () => { clearTimeout(timer); timer = setTimeout(() => c.abort(), 45000); timer.unref?.(); };
        arm();
        const signal = AbortSignal.any([request.signal, c.signal]);
        let response, reader;
        const release = () => { clearTimeout(timer); p.requests.delete(id); };
        try {
          let url = webURL(p.url);
          const range = request.headers.get('range');
          if (range && !/^bytes=\d+-\d*$/.test(range)) throw Error('range');
          for (let hop = 0; ; hop++) {
            const cookies = await provider.http.cookieJar.getCookieString(url);
            response = await provider.http.fetch(url, { signal, redirect: 'manual', headers: {
              ...(cookies ? { Cookie: cookies } : {}), ...(p.referer ? { Referer: webURL(p.referer) } : {}),
              ...(range ? { Range: range } : {}),
            } });
            await provider.http.storeResponseCookies(response, url);
            if (![301, 302, 303, 307, 308].includes(response.status)) break;
            const next = response.headers.get('location'); await response.body?.cancel();
            if (!next || hop >= 5) throw Error('redirect');
            url = webURL(new URL(next, url).href);
          }
          if (![200, 206].includes(response.status) || !response.body) throw Error('source');
          const headers = new Headers();
          for (const name of ['content-type', 'content-length', 'content-range', 'accept-ranges'])
            if (response.headers.has(name)) headers.set(name, response.headers.get(name));
          reader = response.body.getReader();
          const body = new ReadableStream({
            async pull(controller) {
              try { const { done, value } = await reader.read(); if (done) { release(); controller.close(); } else { arm(); controller.enqueue(value); } }
              catch (error) { release(); controller.error(error); }
            },
            async cancel() { c.abort(); release(); await reader.cancel().catch(() => {}); },
          });
          return new Response(body, { status: response.status, headers });
        } catch { release(); await response?.body?.cancel().catch(() => {}); return new Response(null, { status: 502 }); }
      }
      const f = files.get(u.pathname.slice(1));
      if (u.hostname !== "local" || !f)
        return new Response(null, { status: 403 });
      const s = await stat(f.file);
      let start = 0,
        end = s.size - 1,
        status = 200;
      const range = request.headers.get("range");
      if (range) {
        const m = /^bytes=(\d*)-(\d*)$/.exec(range);
        if (!m || (!m[1] && !m[2]))
          return new Response(null, {
            status: 416,
            headers: { "Content-Range": `bytes */${s.size}` },
          });
        if (!m[1]) start = Math.max(0, s.size - Number(m[2]));
        else {
          start = Number(m[1]);
          if (m[2]) end = Math.min(end, Number(m[2]));
        }
        if (start > end || start >= s.size)
          return new Response(null, {
            status: 416,
            headers: { "Content-Range": `bytes */${s.size}` },
          });
        status = 206;
      }
      const ext = path.extname(f.file).toLowerCase();
      const mime =
        f.mime ??
        {
          ".mp4": "video/mp4",
          ".m4v": "video/mp4",
          ".webm": "video/webm",
          ".mov": "video/quicktime",
          ".ts": "video/mp2t",
          ".mkv": "video/x-matroska",
          ".vtt": "text/vtt",
          ".srt": "text/plain",
        }[ext] ??
        "application/octet-stream";
      const headers = {
        "Content-Type": mime,
        "Content-Length": String(end - start + 1),
        "Accept-Ranges": "bytes",
        "Cache-Control": "no-store",
      };
      if (status === 206)
        headers["Content-Range"] = `bytes ${start}-${end}/${s.size}`;
      return new Response(
        request.method === "HEAD"
          ? null
          : Readable.toWeb(createReadStream(f.file, { start, end })),
        { status, headers },
      );
    } catch {
      return new Response(null, { status: 404 });
    }
  });
  installIPC();
  Menu.setApplicationMenu(null);
  main = secureWindow("main");
  // v2: the remembered partner reconnects in the background; failures retry quietly.
  const partner = loadPartner();
  if (partner) partnerLink.start(partner);
  let lastCacheRefresh = Date.now();
  cacheTimer = setInterval(async () => {
    if (cacheRefreshing || quitting || Date.now() - lastCacheRefresh < cacheInterval(queue.items)) return;
    lastCacheRefresh = Date.now();
    cacheRefreshing = true;
    try {
      const previousBytes = queue.cacheBytes, previousWarning = queue.cacheWarning;
      await queue.refreshUsage();
      if (
        previousBytes !== queue.cacheBytes ||
        previousWarning !== queue.cacheWarning
      )
        send(state());
    } catch (error) {
      send({ ...state(), warning: error.message });
    } finally {
      cacheRefreshing = false;
    }
  }, 2000);
  autoUpdater.autoDownload = false;
  autoUpdater.autoInstallOnAppQuit = false;
  for (const [event, status] of [
    ["checking-for-update", "checking"],
    ["update-available", "available"],
    ["update-not-available", "current"],
    ["update-downloaded", "downloaded"],
  ])
    autoUpdater.on(event, (info) => {
      updateState = { status, message: info?.version ?? "" };
      send(state());
    });
  autoUpdater.on("download-progress", (info) => {
    updateState = {
      status: "downloading",
      message: `${Math.round(info.percent)}%`,
    };
    send(state());
  });
  autoUpdater.on("error", (error) => {
    updateState = { status: "error", message: error.message };
    send(state());
  });
  if (
    !process.env.REZKALOAD_SMOKE &&
    app.isPackaged &&
    process.platform === "win32" &&
    queue.snapshot().settings.autoUpdates
  ) {
    try {
      await checkUpdaterConfig();
      await autoUpdater.checkForUpdates();
    } catch (error) {
      updateState = { status: "error", message: error.message };
      send(state());
    }
  }
}
app
  .whenReady()
  .then(start)
  .catch((error) => {
    console.error("Rezkaload startup failed:", error);
    // Automated runs have nobody to dismiss a modal box; fail loudly instead of hanging.
    if (!process.env.REZKALOAD_SMOKE) dialog.showErrorBox("Rezkaload", error.message);
    app.exit(1);
  });
app.on("window-all-closed", () => app.quit());
app.on("before-quit", (event) => {
  if (quitting || !queue) return;
  event.preventDefault();
  quitting = true;
  clearInterval(cacheTimer);
  partnerLink.stop();
  watch.leave();
  watchResolve?.abort();
  Promise.all([queue.shutdown(), persistPrefs()])
    .then(() => app.quit())
    .catch((error) => {
      quitting = false;
      dialog.showErrorBox("Не удалось сохранить очередь", error.message);
    });
});
