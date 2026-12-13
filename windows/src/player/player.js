import Hls from "hls.js";
import { startupPosition, startupDuration, startupText } from "./startup.js";
import { parseSubtitles, preferredSubtitle } from "../core/subtitles.js";
import { time } from "../renderer/model.js";
import { createLoader, Prefetcher } from "./loader.js";
import { WatchTransport } from './watch-transport.js';
import { hlsConfig, HlsRecovery, STREAM_FAILURE } from './hls-policy.js';
import { watchReadiness, bufferedRanges, FragmentSpeed } from './watch-readiness.js';
import { startPosition, needsInitialSeek } from './start-position.js';
import { installWatchDialog, presenceText } from '../renderer/watch-dialog.js';
import { humanMessage } from '../core/watch-invite.js';
const api = window.rezka,
  $ = (id) => document.getElementById(id),
  video = $("video");
for (const type of ["error", "unhandledrejection"])
  window.addEventListener(type, (event) => {
    const reason = event.error ?? event.reason ?? event;
    api.rendererError({ message: String(reason?.message ?? reason), stack: String(reason?.stack ?? "") }).catch(() => {});
  });
let config,
  prefs = {},
  hls,
  prefetch = null,
  recovery,
  sourceGeneration = 0,
  cues = [],
  tracks = [],
  subtitleGeneration = 0,
  saveTimer,
  refreshUsed = false,
  hintReady = false,
  openReported = false,
  fragmentSpeed = new FragmentSpeed(),
  saving = false,
  closing = false,
  resumePosition = 0,
  resumePending = false,
  mediaReady = false,
  drag = null,
  externalId = null,
  seekTarget = null,
  watchState = { status: "idle" },
  statusTimer = null,
  idleTimer = null;
let startup = null, loading = true, frameReady = false, initResolved = false;
let startupTimer = null, frameCallback = null, startupRevision = 0;
let queuedPosition = null, queuedPlay = false;
function displayPosition() {
  return seekTarget ?? queuedPosition ?? (resumePending ? resumePosition : !frameReady
    ? startupPosition(watchState.bound ? watchState : startup?.watch, startup?.position ?? config?.position ?? 0)
    : video.currentTime);
}
function renderStartup() {
  const duration = startupDuration(video.duration) ?? startupDuration(config?.duration) ?? startupDuration(startup?.duration);
  const position = displayPosition();
  $('current').textContent = startup || config ? time(position) : '--:--';
  $('duration').textContent = duration == null ? '--:--' : time(duration);
  $('seek').max = String(duration ?? Math.max(1, position));
  if (seekTarget == null) $('seek').value = String(position);
  $('seek').disabled = duration == null || (!initResolved && startup?.watch?.bound === true);
  $('seek').style.visibility = duration == null ? 'hidden' : '';
  document.body.classList.toggle('loading', loading);
  if (!loading) {
    clearTimeout(startupTimer); startupTimer = null;
    $('startup').classList.remove('visible');
    return;
  }
  const label = startupText(startup?.phase);
  if ($('startup-text').textContent !== label) $('startup-text').textContent = label;
  const inRoom = watchState.bound || startup?.watch?.bound;
  const context = queuedPosition != null ? 'Переход к' : inRoom ? 'Позиция комнаты ·' : 'Продолжение с';
  const detail = !frameReady && position > 0 ? `${context} ${time(position)}` : '';
  if ($('startup-detail').textContent !== detail) $('startup-detail').textContent = detail;
  if (!$('error').hidden) {
    clearTimeout(startupTimer); startupTimer = null;
    $('startup').classList.remove('visible');
  } else if (!startupTimer && !$('startup').classList.contains('visible')) {
    startupTimer = setTimeout(() => {
      startupTimer = null;
      if (loading && $('error').hidden) $('startup').classList.add('visible');
    }, 300);
  }
}
function buffering(phase = 'buffer') {
  loading = true;
  startup = { ...startup, phase };
  document.body.classList.remove('idle');
  renderStartup();
}
function observeFrame() {
  const generation = sourceGeneration;
  if (!loading) return;
  const ready = () => {
    if (generation !== sourceGeneration || !loading || video.readyState < 2 || video.seeking || video.error) return;
    frameReady = true;
    loading = false;
    renderStartup();
    renderPlaying();
  };
  if (video.requestVideoFrameCallback && frameCallback == null) {
    frameCallback = video.requestVideoFrameCallback(() => {
      frameCallback = null;
      ready();
    });
  }
  // A paused seek may present its only frame before Chromium fires seeked.
  // HAVE_CURRENT_DATA plus a paint cycle covers that case without waiting for play.
  if ((!video.requestVideoFrameCallback || video.paused) && video.readyState >= 2 && !video.seeking)
    requestAnimationFrame(() => requestAnimationFrame(ready));
}
for (const event of ['loadeddata', 'playing', 'canplay', 'seeked']) video.addEventListener(event, observeFrame);
for (const event of ['waiting', 'stalled']) video.addEventListener(event, () => {
  if (!video.ended && !video.error && (event !== 'stalled' || !video.paused && video.readyState < 3)) { buffering(); observeFrame(); }
});
setInterval(() => { if (loading) renderStartup(); }, 250);
const IDLE_MS = 3000;
function error(e) {
  $("error").textContent = e ? humanMessage(e) : "";
  $("error").hidden = !$("error").textContent;
  if (loading) renderStartup();
}
// Room status plaque (top right): visible with the controls, or 3 s after it changes.
function showStatus(value) {
  const node = $("watch-status");
  if (node.textContent === value && !node.hidden) return;
  node.textContent = value;
  node.hidden = !value;
  node.classList.remove("faded");
  clearTimeout(statusTimer);
  statusTimer = setTimeout(() => {
    if (document.body.classList.contains("idle")) node.classList.add("faded");
  }, 3000);
}
const transport = new WatchTransport({ video, api, onError: error, onStatus: showStatus, fastNetwork: () => fragmentSpeed.fast, log: event => {
  if (event.event === 'ready' && event.ready) hintReady = true;
  api.watchLog(event).catch(() => {});
} });
video.addEventListener('playing', () => {
  if (transport.roomMode) api.watchLog({ event: 'start' }).catch(() => {});
});
for (const event of ['playing', 'canplay']) video.addEventListener(event, () => {
  if (!config || transport.roomMode || openReported) return;
  openReported = true; hintReady = true;
  api.watchLog({ event: 'open' }).catch(() => {});
});
const watchDialog = installWatchDialog(api, $('watch-open'));
async function action(fn) {
  try {
    error("");
    return await fn();
  } catch (e) {
    error(e);
  }
}
function title(value) {
  document.title = value + " — Rezkaload";
}
// Subtitles keep the saved position but are lifted above the panel while it is visible.
function renderPosition() {
  const node = $("subtitle"), stage = $("stage").getBoundingClientRect();
  node.style.left = (prefs.subtitleX ?? 50) + "%";
  let top = (stage.height * (prefs.subtitleY ?? 85)) / 100;
  if (!drag && !document.body.classList.contains("idle") && node.textContent) {
    const limit = $("controls").getBoundingClientRect().top - stage.top - 10;
    const half = node.offsetHeight / 2;
    if (top + half > limit) top = Math.max(half, limit - half);
  }
  node.style.top = top + "px";
}
function renderCues() {
  const t = video.currentTime - Number(prefs.subtitleOffset ?? 0);
  const text = cues
    .filter((c) => c.start <= t && c.end > t)
    .map((c) => c.text)
    .join("\n");
  if ($("subtitle").textContent !== text) {
    $("subtitle").textContent = text;
    renderPosition();
  }
}
async function save() {
  if (!config || saving || !frameReady) return;
  saving = true;
  try {
    await api.playerSave(
      resumePending
        ? resumePosition
        : Number.isFinite(video.currentTime)
          ? video.currentTime
          : 0,
      Number.isFinite(video.duration) ? video.duration : 0,
      prefs,
    );
  } catch (e) {
    if (!closing) error(e);
  } finally {
    saving = false;
  }
}
async function selectTrack(index) {
  const gen = ++subtitleGeneration;
  cues = [];
  renderCues();
  if (index === "") {
    prefs.subtitleLanguage = "off";
    await save();
    return;
  }
  const track = tracks[Number(index)];
  if (!track) return;
  try {
    const text = await api.subtitleText(track.url);
    if (gen !== subtitleGeneration) return;
    cues = parseSubtitles(text);
    prefs.subtitleLanguage = track.code ?? track.label;
    $("language").value = prefs.subtitleLanguage;
    renderCues();
    await save();
  } catch (e) {
    if (gen === subtitleGeneration) error(e);
  }
}
function trackLanguage(label) {
  const value = String(label).toLowerCase();
  for (const [re, code] of [
    [/рус|russ|\bru\b/, "ru"],
    [/англ|engl|\ben\b/, "en"],
    [/укра|ukra|\buk\b/, "uk"],
    [/каза|kaza|\bkk\b/, "kk"],
    [/фран|fren|\bfr\b/, "fr"],
    [/неме|germ|\bde\b/, "de"],
  ])
    if (re.test(value)) return code;
  return "";
}
function renderTracks() {
  tracks = tracks.map((t) => ({
    ...t,
    code: t.code || trackLanguage(t.label),
  }));
  const select = $("tracks");
  select.replaceChildren();
  const off = document.createElement("option");
  off.value = "";
  off.textContent = "Выкл.";
  select.append(off);
  tracks.forEach((t, i) => {
    const o = document.createElement("option");
    o.value = String(i);
    o.textContent = t.label;
    select.append(o);
  });
}
function pickPreferred() {
  if (prefs.subtitleLanguage === "off") {
    $("tracks").value = "";
    return;
  }
  const preferred = preferredSubtitle(
    tracks,
    prefs.subtitleLanguage,
    navigator.languages,
  );
  if (preferred) {
    $("tracks").value = String(tracks.indexOf(preferred));
    selectTrack($("tracks").value);
  }
}
// HLS errors go to watch.log (room playback) and, when fatal, to errors.log, so a slow or
// failed start can be explained afterwards. Repeats of the same error are written once per 5 s.
let lastHlsError = { key: '', at: 0 };
function reportHlsError(data, code) {
  const key = `${data.type}/${data.details}/${data.fatal}`, now = performance.now();
  if (key === lastHlsError.key && now - lastHlsError.at < 5000) return;
  lastHlsError = { key, at: now };
  const status = Number.isFinite(Number(code)) && Number(code) > 0 ? Number(code) : null;
  const frag = data.frag && typeof data.frag.sn === 'number' ? data.frag : null;
  transport.log({ event: 'hls-error', type: String(data.type ?? ''), details: String(data.details ?? ''), fatal: Boolean(data.fatal),
    status, sn: frag?.sn ?? null, at: frag ? Math.round(frag.start * 10) / 10 : null, position: Math.round(video.currentTime * 10) / 10 });
  if (data.fatal) api.rendererError({ message: `HLS ${data.type}/${data.details}${status ? ` (HTTP ${status})` : ''}${frag ? `, фрагмент ${frag.sn} с ${Math.round(frag.start)} с` : ''}, позиция ${Math.round(video.currentTime)} с${data.error?.message ? `: ${data.error.message}` : ''}` }).catch(() => {});
}
// A seek that has not landed in 10 s gets its loading restarted at the target: hls.js otherwise
// waits out each hung request (45 s) and its retries while the room waits for this player.
let seekWatch = null;
video.addEventListener('seeking', () => {
  clearTimeout(seekWatch);
  seekWatch = setTimeout(function stuck() {
    if (!hls || !video.seeking || transport.recovering || closing) return;
    transport.log({ event: 'seek-stuck', position: Math.round(video.currentTime * 10) / 10, ready: video.readyState });
    hls.stopLoad(); hls.startLoad(video.currentTime);
    seekWatch = setTimeout(stuck, 15000);
  }, 10000);
});
video.addEventListener('seeked', () => clearTimeout(seekWatch));
function begin(url, position = 0, autoplay = false) {
  const generation = ++sourceGeneration;
  if (frameCallback != null) video.cancelVideoFrameCallback?.(frameCallback);
  frameCallback = null;
  startup = { ...startup, position: startupPosition(transport.snapshot, position) };
  frameReady = false; error(''); buffering();
  position = startPosition(transport.snapshot, position);
  fragmentSpeed = new FragmentSpeed();
  recovery?.dispose(); recovery = null;
  prefetch?.reset(); prefetch = null;
  if (hls) {
    hls.destroy();
    hls = null;
  }
  video.pause();
  video.removeAttribute("src");
  video.load();
  transport.setRecovering(false);
  mediaReady = false;
  observeFrame();
  if (config.local || config.direct) {
    video.src = url;
    video.load();
    if (config.direct && (config.hint || config.stored)) video.addEventListener('error', async () => {
      if (generation !== sourceGeneration || hintReady || refreshUsed || closing) return;
      refreshUsed = true;
      transport.setRecovering(true);
      try {
        buffering('refresh');
        const refreshed = await api.playerRefresh();
        if (generation !== sourceGeneration || closing) return;
        config = { ...config, ...refreshed };
        tracks = config.subtitles ?? []; renderTracks(); pickPreferred();
        begin(config.url, mediaReady && video.currentTime > 0 ? video.currentTime : position, true);
      } catch {
        if (generation !== sourceGeneration || closing) return;
        transport.setRecovering(false); transport.failed(); error(new Error(STREAM_FAILURE));
      }
    }, { once: true });
  } else if (Hls.isSupported()) {
    prefetch = new Prefetcher(api);
    // HLS may round a fragment lookup forward by its tolerance. Include the frame
    // at the bookmark even near a boundary, or a paused seek can wait forever.
    const loadFrom = Math.max(0, position - Hls.DefaultConfig.maxFragLookUpTolerance);
    hls = new Hls({ ...hlsConfig(Hls.DefaultConfig), startPosition: loadFrom,
      loader: createLoader(api, prefetch, (duration, ms) => {
        fragmentSpeed.add(duration, ms);
        // A fragment that takes longer than the video it holds is why the picture waits.
        if (ms > 5000 && generation === sourceGeneration) transport.log({ event: 'slow-fragment', ms: Math.round(ms), seconds: Math.round(duration * 10) / 10 });
      }) });
    prefetch.attach(hls);
    let recoveryReadiness = {}, refreshing = false;
    recovery = new HlsRecovery({
      hls, url,
      position: () => video.currentTime,
      onRecovering: (value, failed) => {
        if (value) { recoveryReadiness = {}; buffering(); observeFrame(); }
        else error('');
        transport.setRecovering(value, failed);
      },
      onFailure: failure => { transport.failed(); error(failure); },
      hasRecovered: () => {
        recoveryReadiness = watchReadiness(recoveryReadiness, {
          playable: video.readyState >= 3 && !video.error && !video.seeking,
          position: video.currentTime, duration: video.duration, ranges: bufferedRanges(video), now: performance.now(), fast: fragmentSpeed.fast,
        });
        return recoveryReadiness.ready;
      },
    });
    hls.on(Hls.Events.ERROR, (_event, data) => {
      if (generation !== sourceGeneration || refreshing) return;
      const code = data.response?.code ?? data.error?.code;
      reportHlsError(data, code);
      const hintFailure = (config.hint || config.stored) && !hintReady && (data.fatal || Number(code) >= 400);
      if ((hintFailure || code === 403 || code === 410) && !refreshUsed) {
        refreshUsed = true; refreshing = true;
        const pos = mediaReady && video.currentTime > 0 ? video.currentTime : position;
        recovery.dispose();
        hls.stopLoad(); transport.setRecovering(true);
        (async () => {
          try {
            buffering('refresh');
            const refreshed = await api.playerRefresh();
            if (generation !== sourceGeneration || closing) return;
            config = { ...config, ...refreshed };
            tracks = config.subtitles ?? [];
            renderTracks(); pickPreferred();
            begin(config.url, pos, true);
          } catch {
            if (generation !== sourceGeneration || closing) return;
            transport.setRecovering(false); transport.failed(); error(new Error(STREAM_FAILURE));
          }
        })();
        return;
      }
      recovery.handle(data);
    });
    hls.loadSource(url);
    hls.attachMedia(video);
  } else
    error(
      new Error(
        "HLS не поддерживается этим устройством. Скачайте видео для внешнего плеера.",
      ),
    );
  const loaded = () => {
    if (generation !== sourceGeneration) return;
    mediaReady = true;
    const explicit = queuedPosition != null;
    position = queuedPosition ?? position;
    queuedPosition = null;
    if (!transport.roomMode && (explicit || position > 0) && Number.isFinite(video.duration)) {
      const target = Math.min(position, Math.max(0, video.duration - 1));
      if (explicit || needsInitialSeek(video.currentTime, target)) video.currentTime = target;
    }
    if ((queuedPlay || autoplay && !resumePending) && !transport.roomMode)
      transport.dispatch({ action: 'play' }).catch(error);
    queuedPlay = false;
    transport.tick();
  };
  video.addEventListener("loadedmetadata", loaded, { once: true });
}
// A click during the URL lookup must survive loadedmetadata, which would
// otherwise restore the original bookmark on top of the user's choice.
async function seekTo(position) {
  if (transport.roomMode) return transport.dispatch({ action: 'seek', position });
  if (!initResolved && startup?.watch?.bound) return;
  resumePending = false;
  $('resume').hidden = true;
  if (!mediaReady) {
    queuedPosition = position;
    renderStartup();
    return;
  }
  if (!frameReady) startup = { ...startup, position };
  await transport.dispatch({ action: 'seek', position });
}
function seekBy(delta) {
  const base = displayPosition();
  const duration = startupDuration(video.duration) ?? startupDuration(startup?.duration) ?? base + Math.abs(delta);
  return action(() => seekTo(Math.max(0, Math.min(duration, base + delta))));
}
function setLabel(id, label, hint = label) {
  $(id).setAttribute("aria-label", label);
  $(id).title = hint;
}
// Playback state never reveals a hidden panel by itself (sync corrections and remote play are not
// user input); a pause does, because the paused player always shows its controls.
let shownPlaying = null;
function renderPlaying() {
  const playing = loading && watchState.bound ? watchState.state?.paused === false : queuedPlay || transport.intendsToPlay;
  $("toggle").classList.toggle("playing", playing);
  setLabel("toggle", playing ? "Пауза" : "Воспроизвести", (playing ? "Пауза" : "Воспроизвести") + " (пробел)");
  if (playing === shownPlaying) return;
  shownPlaying = playing;
  if (playing) scheduleHide();
  else wake();
}
function renderClock() {
  renderStartup();
}
async function togglePlayback() {
  if (!initResolved && startup?.watch?.bound) return;
  if (resumePending) await seekTo(resumePosition);
  if (!mediaReady && !transport.roomMode) {
    queuedPlay = !queuedPlay;
    renderPlaying();
    return;
  }
  if (loading && watchState.bound && watchState.state?.paused) return transport.dispatch({ action: 'play' });
  return transport.toggle();
}
$('toggle').onclick = () => action(togglePlayback);
$('back').onclick = () => seekBy(-10);
$('forward').onclick = () => seekBy(10);
let suppressClick = false;
let clickTimer = null;
video.onclick = () => {
  if (suppressClick) { suppressClick = false; return; }
  // Wait briefly so a double click (fullscreen) does not also toggle play/pause.
  clearTimeout(clickTimer);
  clickTimer = setTimeout(() => { clickTimer = null; action(togglePlayback); }, 220);
};
video.ondblclick = () => {
  clearTimeout(clickTimer);
  clickTimer = null;
  action(() => toggleFullscreen());
};
video.onplay = renderPlaying;
video.onended = () => {
  resumePending = false;
  save();
};
video.onpause = () => {
  renderPlaying();
  save();
};
video.ontimeupdate = () => {
  renderClock();
  renderCues();
};
video.ondurationchange = () => {
  renderClock();
};
video.onerror = () => {
  // hls.js owns MSE errors and its bounded media/network recovery, including the banner.
  if (hls) return;
  if (config?.direct && (config.hint || config.stored) && !hintReady && !refreshUsed) return;
  transport.failed();
  error(new Error(config?.local
    ? 'Не удалось декодировать этот файл. Кодеки TS/MKV могут не поддерживаться встроенным плеером. Откройте файл во внешнем плеере.'
    : 'Не удалось воспроизвести видео. Попробуйте открыть его повторно.'));
};
$('seek').oninput = () => {
  if (transport.roomMode) { seekTarget = Number($('seek').value); renderClock(); }
  else {
    const position = Number($('seek').value);
    action(() => seekTo(position));
  }
};
$('seek').onchange = () => {
  const position = seekTarget ?? Number($('seek').value);
  seekTarget = null;
  return action(async () => {
    if (transport.roomMode) await transport.dispatch({ action: 'seek', position });
    await save();
  });
};
$('seek').addEventListener('pointercancel', () => { seekTarget = null; });
$("volume").oninput = () => {
  video.volume = Number($("volume").value);
  video.muted = false;
};
function toggleMute() {
  video.muted = !video.muted;
  if (!video.muted && video.volume === 0) video.volume = 0.5;
}
$("mute").onclick = toggleMute;
video.onvolumechange = () => {
  const muted = video.muted || video.volume === 0;
  $("mute").classList.toggle("muted", muted);
  setLabel("mute", muted ? "Включить звук" : "Выключить звук", (muted ? "Включить звук" : "Выключить звук") + " (M)");
  $("volume").value = String(video.muted ? 0 : video.volume);
};
$('speed').onchange = () => action(async () => {
  const rate = Number($('speed').value);
  await transport.dispatch({ action: 'rate', rate });
  if (!transport.roomMode) { prefs.speed = rate; await save(); }
});
async function toggleFullscreen() {
  renderFullscreen(await api.playerWindow("fullscreen"));
}
function renderFullscreen(full) {
  $("fullscreen").classList.toggle("full", full);
  setLabel("fullscreen", full ? "Выйти из полного экрана" : "Полный экран", (full ? "Выйти из полного экрана" : "Полный экран") + " (F)");
}
$("fullscreen").onclick = () => action(toggleFullscreen);
$("mini").onclick = () =>
  action(async () => {
    const mini = await api.playerWindow("mini");
    document.body.classList.toggle("mini", mini);
    setLabel("mini", mini ? "Обычный размер" : "Мини-плеер", mini ? "Вернуть обычный размер" : "Мини-плеер поверх окон");
    renderFullscreen(false);
    requestAnimationFrame(renderPosition);
  });
// Gear popover.
function openMenu(open) {
  $("menu").hidden = !open;
  $("gear").setAttribute("aria-expanded", String(open));
  wake();
}
function closeMenu() {
  if ($("menu").hidden) return false;
  openMenu(false);
  return true;
}
$("gear").onclick = () => openMenu($("menu").hidden);
document.addEventListener("pointerdown", (e) => {
  if (!$("menu").hidden && !e.target.closest("#menu, #gear")) {
    openMenu(false);
    suppressClick = e.target === video; // Dismissing the menu is not a play/pause click.
  }
});
// Mouse clicks must not leave focus on panel buttons: Space stays play/pause.
for (const node of document.querySelectorAll("#controls .bar button"))
  node.addEventListener("mousedown", (e) => e.preventDefault());
// Auto-hide: the panel and the cursor are removed after 3 s without real input, playing or
// paused (a paused room used to pin the panel on screen forever).
// Chromium sends synthetic pointermove events when the layout under a still cursor changes
// (the panel disappearing, subtitles moving, fullscreen, the window moving), so a move counts
// only when the cursor changed position inside the window.
function shouldStayVisible() {
  return loading || !$("menu").hidden || drag || seekTarget != null ||
    document.querySelector("dialog[open]") ||
    // The panel hides only when the pointer is away from it: it used to vanish from
    // under a cursor resting on a button, and the button could not be pressed.
    $("controls").matches(":hover") ||
    $("controls").contains(document.activeElement) && document.activeElement !== document.body && document.activeElement.matches(":focus-visible");
}
function setIdle(idle) {
  if (loading) idle = false;
  if (document.body.classList.contains("idle") === idle) return;
  document.body.classList.toggle("idle", idle);
  $("watch-status").classList.toggle("faded", idle);
  renderPosition();
}
// (Re)starts the 3 s countdown without revealing a hidden panel.
function scheduleHide() {
  clearTimeout(idleTimer);
  idleTimer = setTimeout(function hide() {
    if (shouldStayVisible()) { idleTimer = setTimeout(hide, IDLE_MS); return; }
    setIdle(true);
  }, IDLE_MS);
}
function wake() {
  setIdle(false);
  scheduleHide();
}
let lastPointer = null;
function pointerMoved(e) {
  // Chromium repeats pointermove after layout changes under a still cursor (the panel
  // hiding, subtitles moving); those events report zero movement. Their client
  // coordinates can still change by rounding, so only real movement may reveal the
  // panel — and a real move must never be swallowed by coincidentally equal pixels.
  const hasMovement = Number.isFinite(e.movementX) && Number.isFinite(e.movementY);
  if (hasMovement) {
    if (e.movementX === 0 && e.movementY === 0) return;
  } else {
    const last = lastPointer;
    lastPointer = { x: e.clientX, y: e.clientY };
    if (last && last.x === e.clientX && last.y === e.clientY) return;
  }
  wake();
}
document.addEventListener("pointermove", pointerMoved, { passive: true });
document.addEventListener("pointerrawupdate", pointerMoved, { passive: true });
document.addEventListener("mousemove", pointerMoved, { passive: true });
for (const event of ["pointerdown", "wheel", "keydown"]) document.addEventListener(event, wake, { passive: true });
document.documentElement.addEventListener("pointerenter", (e) => {
  if (e.pointerType && e.pointerType !== "mouse") return;
  lastPointer = null;
  wake();
}, { passive: true });
document.documentElement.addEventListener("mouseleave", () => { lastPointer = null; if (!shouldStayVisible()) setIdle(true); });
window.addEventListener("focus", () => wake());
// Windows can stop delivering pointer events to a video window (fullscreen, the
// always-on-top mini player). While the panel is hidden, poll the real cursor: if it
// moved inside this window, reveal the panel as if the event had arrived.
let polledCursor = null;
setInterval(async () => {
  if (!document.body.classList.contains("idle")) { polledCursor = null; return; }
  let point;
  try { point = await api.cursorPoint(); } catch { return; }
  if (!point || !point.inside) { polledCursor = null; return; }
  const previous = polledCursor;
  polledCursor = point;
  if (previous && (previous.x !== point.x || previous.y !== point.y)) wake();
}, 200);
window.addEventListener("resize", () => renderPosition());
$("tracks").onchange = () => selectTrack($("tracks").value);
$("subtitle-file").onclick = () =>
  action(async () => {
    const track = await api.subtitleFile();
    if (!track) return;
    tracks.push(track);
    renderTracks();
    $("tracks").value = String(tracks.length - 1);
    await selectTrack($("tracks").value);
  });
$("language").onchange = () => {
  prefs.subtitleLanguage = $("language").value;
  pickPreferred();
  save();
};
$("offset").oninput = () => {
  const n = Number($("offset").value);
  if (!Number.isFinite(n) || Math.abs(n) > 3600) return;
  prefs.subtitleOffset = n;
  renderCues();
};
$("offset").onchange = save;
$("reset-position").onclick = () => {
  drag = null;
  prefs.subtitleX = 50;
  prefs.subtitleY = 85;
  renderPosition();
  save();
};
$("subtitle").onpointerdown = (e) => {
  drag = true;
  $("subtitle").classList.add("dragging");
  $("subtitle").setPointerCapture(e.pointerId);
};
$("subtitle").onpointermove = (e) => {
  if (!drag) return;
  const r = $("stage").getBoundingClientRect();
  prefs.subtitleX = Math.max(
    5,
    Math.min(95, ((e.clientX - r.left) / r.width) * 100),
  );
  prefs.subtitleY = Math.max(
    5,
    Math.min(95, ((e.clientY - r.top) / r.height) * 100),
  );
  renderPosition();
};
$("subtitle").onpointerup = () => {
  drag = null;
  $("subtitle").classList.remove("dragging");
  renderPosition();
  save();
};
$("external").onclick = () =>
  action(async () => {
    const result = await api.playerExternal();
    if (result?.queued) {
      externalId = result.id;
      $("external").textContent = "Скачивается для внешнего плеера";
      $("external").disabled = true;
    }
  });
$("download").onclick = async () => {
  $("download").disabled = true;
  try {
    await api.playerDownload(video.currentTime);
    $("download").textContent = "Добавлено в очередь";
  } catch (e) {
    error(e);
  } finally {
    $("download").disabled = false;
  }
};
$("open-local").onclick = () => action(() => api.openLocal());
$("watch-detach").onclick = () => action(async () => {
  closeMenu();
  await api.watchDetach();
});
// The «Смотреть вместе» section of the gear menu: partner status and leaving the shared view.
function renderWatchMenu(s) {
  const text = presenceText(s);
  $("watch-presence").textContent = s.bound ? (s.state?.paused ? `${text} · на паузе` : text) : text;
  $("watch-presence").hidden = !text;
  $("watch-detach").hidden = !s.bound;
  $("watch-detach").textContent = s.mediaBy === s.participantId ? "Смотреть одному" : "Выйти из совместного просмотра";
}
for (const [id, position] of [['resume-yes', () => resumePosition], ['resume-no', () => 0]])
  $(id).onclick = () => action(async () => {
    await seekTo(position());
    if (mediaReady) await transport.dispatch({ action: 'play' });
    else { queuedPlay = true; renderPlaying(); }
  });
document.addEventListener("keydown", (e) => {
  if (document.querySelector('dialog[open]') || e.ctrlKey || e.metaKey || e.altKey) return;
  const k = e.key.toLowerCase();
  if (k === "escape") {
    e.preventDefault();
    if (!closeMenu()) action(() => api.playerWindow("escape").then(renderFullscreen));
    return;
  }
  // Text fields and selects keep their own keys; a focused button keeps Enter/Space.
  if (e.target.matches("input:not([type=range]),select,textarea")) return;
  if (e.target.matches("button") && (k === " " || k === "enter")) return;
  if (e.target.matches("input[type=range]") && k.startsWith("arrow")) return;
  if (![" ", "arrowleft", "arrowright", "arrowup", "arrowdown", "f", "m", "а", "ь"].includes(k)) return;
  e.preventDefault();
  wake();
  if (k === ' ') action(togglePlayback);
  if (k === 'arrowleft' || k === 'arrowright') seekBy(k === 'arrowleft' ? -10 : 10);
  if (k === "arrowup" || k === "arrowdown") {
    video.muted = false;
    video.volume = Math.max(0, Math.min(1, video.volume + (k === "arrowup" ? 0.05 : -0.05)));
  }
  if (k === "f" || k === "а") action(toggleFullscreen);
  if (k === "m" || k === "ь") toggleMute();
});
window.addEventListener("beforeunload", () => {
  closing = true;
  clearInterval(saveTimer);
  transport.dispose();
  save();
  ++sourceGeneration; recovery?.dispose();
  prefetch?.reset();
  if (hls) hls.destroy();
});
api.subscribe((state) => {
  if (state.startup && !initResolved) { ++startupRevision; startup = state.startup; renderStartup(); }
  if (state.watch) {
    const wasBound = watchState.bound;
    watchState = state.watch;
    if (startup && initResolved) startup = { ...startup, watch: state.watch };
    transport.update(state.watch);
    renderPlaying();
    renderWatchMenu(state.watch);
    if (wasBound && !state.watch.bound) showStatus("Совместный просмотр завершён");
    if (transport.roomMode) { resumePending = false; $('resume').hidden = true; }
    if (state.watch.bound && state.watch.state) $('speed').value = String(state.watch.state.rate);
    else if (!transport.roomMode && prefs.speed) $('speed').value = String(prefs.speed);
    renderStartup();
  }
  if (state.playerError) error(state.playerError);
  const external = state.items?.find((i) => i.id === externalId);
  if (external?.status === "failed") {
    $("external").disabled = false;
    $("external").textContent = "Скачать и открыть во внешнем плеере";
    error(external.errorMessage ?? "Не удалось скачать видео");
  }
  if (external?.status === "completed") {
    $("external").textContent = "Открыто во внешнем плеере";
  }
});
api.onPlayerClose(async () => {
  closing = true;
  clearInterval(saveTimer);
  while (saving) await new Promise((resolve) => setTimeout(resolve, 10));
  await save();
  await api.playerWindow("close");
});
renderStartup();
const initialStartupRevision = startupRevision;
const startupRequest = api.playerStartup();
Promise.resolve(startupRequest).then(value => {
  if (!initResolved && value && startupRevision === initialStartupRevision) { startup = value; renderStartup(); }
}).catch(error);
api
  .playerInit()
  .then((value) => {
    initResolved = true;
    config = value;
    prefs = {
      speed: 1,
      subtitleOffset: 0,
      subtitleX: 50,
      subtitleY: 85,
      ...value.preferences,
    };
    title(config.title);
    tracks = config.subtitles ?? [];
    renderTracks();
    pickPreferred();
    renderPosition();
    $("offset").value = String(prefs.subtitleOffset);
    $("language").value = prefs.subtitleLanguage ?? "";
    $("speed").value = String(prefs.speed);
    video.playbackRate = transport.soloRate = prefs.speed;
    watchState = watchState.bound ? watchState : config.watch ?? { status: 'idle' };
    if (startup) startup = { ...startup, watch: watchState };
    transport.update(watchState);
    renderWatchMenu(watchState);
    $("external").textContent = config.local
      ? "Открыть во внешнем плеере"
      : "Скачать и открыть во внешнем плеере";
    $("external").title = config.local
      ? ""
      : "Видео будет скачано и открыто в системном плеере";
    $("download").hidden = !config.canDownload;
    resumePosition = config.position ?? 0;
    resumePending = !transport.roomMode && queuedPosition == null && !queuedPlay && resumePosition > 5;
    begin(config.url, queuedPosition ?? resumePosition);
    renderPlaying();
    if (resumePending) {
      $("resume-label").textContent =
        "Продолжить с " + time(resumePosition) + "?";
      $("resume").hidden = false;
    }
    saveTimer = setInterval(save, 5000);
  })
  .catch(error);
