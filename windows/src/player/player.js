import Hls from "hls.js";
import { parseSubtitles, preferredSubtitle } from "../core/subtitles.js";
import { time } from "../renderer/model.js";
import { createLoader } from "./loader.js";
import { WatchTransport } from './watch-transport.js';
import { installWatchDialog } from '../renderer/watch-dialog.js';
const api = window.rezka,
  $ = (id) => document.getElementById(id),
  video = $("video");
let config,
  prefs = {},
  hls,
  cues = [],
  tracks = [],
  subtitleGeneration = 0,
  saveTimer,
  refreshUsed = false,
  saving = false,
  closing = false,
  resumePosition = 0,
  resumePending = false,
  mediaReady = false,
  drag = null,
  externalId = null,
  seekTarget = null;
function error(e) {
  $("error").textContent = e?.message ?? String(e ?? "");
  $("error").hidden = !$("error").textContent;
}
const transport = new WatchTransport({ video, api, onError: error, onStatus: value => {
  $('watch-status').textContent = value;
  $('watch-status').hidden = !value;
} });
installWatchDialog(api, $('watch-open'));
async function action(fn) {
  try {
    error("");
    return await fn();
  } catch (e) {
    error(e);
  }
}
function title(value) {
  $("title").textContent = value;
  document.title = value + " — Rezkaload";
}
function renderPosition() {
  $("subtitle").style.left = prefs.subtitleX + "%";
  $("subtitle").style.top = prefs.subtitleY + "%";
}
function renderCues() {
  const t = video.currentTime - Number(prefs.subtitleOffset ?? 0);
  $("subtitle").textContent = cues
    .filter((c) => c.start <= t && c.end > t)
    .map((c) => c.text)
    .join("\n");
}
async function save() {
  if (!config || saving || (!mediaReady && !closing)) return;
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
  off.textContent = "Выключены";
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
function begin(url, position = 0, autoplay = false) {
  if (hls) {
    hls.destroy();
    hls = null;
  }
  video.pause();
  video.removeAttribute("src");
  video.load();
  mediaReady = false;
  if (config.local) {
    video.src = url;
    video.load();
  } else if (Hls.isSupported()) {
    hls = new Hls({
      loader: createLoader(api),
      enableWorker: false,
      maxBufferLength: 30,
      maxMaxBufferLength: 60,
      maxBufferSize: 32 * 1024 * 1024,
      manifestLoadingMaxRetry: 1,
      levelLoadingMaxRetry: 1,
      fragLoadingMaxRetry: 2,
    });
    hls.on(Hls.Events.ERROR, (_event, data) => {
      const code = data.response?.code ?? data.error?.code;
      if ((code === 403 || code === 410) && !refreshUsed) {
        refreshUsed = true;
        const pos = video.currentTime;
        hls.stopLoad();
        action(async () => {
          const refreshed = await api.playerRefresh();
          config = { ...config, ...refreshed };
          tracks = config.subtitles ?? [];
          renderTracks();
          pickPreferred();
          begin(config.url, pos, true);
        });
        return;
      }
      if (data.fatal) {
        transport.failed();
        error(
          new Error(
            data.error?.message ??
              "Не удалось воспроизвести поток. Откройте видео повторно или скачайте его.",
          ),
        );
        hls.stopLoad();
      }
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
    mediaReady = true;
    if (!transport.roomMode && position > 0 && Number.isFinite(video.duration))
      video.currentTime = Math.min(position, Math.max(0, video.duration - 1));
    if (autoplay && !transport.roomMode) transport.dispatch({ action: 'play' }).catch(error);
    transport.tick();
  };
  video.addEventListener("loadedmetadata", loaded, { once: true });
}
$('toggle').onclick = () => action(() => transport.toggle());
video.onclick = () => action(() => transport.toggle());
video.ondblclick = () => action(() => api.playerWindow("fullscreen"));
video.onplay = () => {
  $("toggle").textContent = "Пауза";
};
video.onended = () => {
  resumePending = false;
  save();
};
video.onpause = () => {
  $("toggle").textContent = "Воспроизвести";
  save();
};
video.ontimeupdate = () => {
  if (seekTarget == null) $('seek').value = String(video.currentTime);
  $('clock').textContent = `${time(seekTarget ?? video.currentTime)} / ${time(video.duration)}`;
  renderCues();
};
video.ondurationchange = () => {
  $("seek").max = String(Number.isFinite(video.duration) ? video.duration : 0);
};
video.onerror = () => {
  transport.failed();
  error(new Error(config?.local
    ? 'Не удалось декодировать этот файл. Кодеки TS/MKV могут не поддерживаться встроенным плеером. Откройте файл во внешнем плеере.'
    : 'Не удалось воспроизвести видео. Попробуйте открыть его повторно.'));
};
$('seek').oninput = () => {
  if (transport.roomMode) seekTarget = Number($('seek').value);
  else action(() => transport.dispatch({ action: 'seek', position: Number($('seek').value) }));
};
$('seek').onchange = () => action(async () => {
  const position = seekTarget ?? Number($('seek').value);
  seekTarget = null;
  if (transport.roomMode) await transport.dispatch({ action: 'seek', position });
  await save();
});
$('seek').addEventListener('pointercancel', () => { seekTarget = null; });
$("volume").oninput = () => {
  video.volume = Number($("volume").value);
  video.muted = false;
};
$("mute").onclick = () => {
  video.muted = !video.muted;
};
video.onvolumechange = () => {
  $("mute").textContent = video.muted ? "Включить звук" : "Без звука";
  $("volume").value = String(video.volume);
};
$('speed').onchange = () => action(async () => {
  const rate = Number($('speed').value);
  await transport.dispatch({ action: 'rate', rate });
  if (!transport.roomMode) { prefs.speed = rate; await save(); }
});
$("fullscreen").onclick = () =>
  action(async () => {
    $("fullscreen").textContent = (await api.playerWindow("fullscreen"))
      ? "Выйти из полного экрана"
      : "Полный экран";
  });
$("mini").onclick = () =>
  action(async () => {
    const mini = await api.playerWindow("mini");
    document.body.classList.toggle("mini", mini);
    $("mini").textContent = mini ? "Обычный размер" : "Мини-плеер";
  });
$("more").onclick = () => {
  $("extras").hidden = !$("extras").hidden;
};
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
  prefs.subtitleX = 50;
  prefs.subtitleY = 85;
  renderPosition();
  save();
};
$("subtitle").onpointerdown = (e) => {
  drag = true;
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
for (const [id, position] of [['resume-yes', () => resumePosition], ['resume-no', () => 0]])
  $(id).onclick = () => action(async () => {
    resumePending = false; $('resume').hidden = true;
    await transport.dispatch({ action: 'seek', position: position() });
    await transport.dispatch({ action: 'play' });
  });
document.addEventListener("keydown", (e) => {
  if (e.target.matches("input,select,textarea,button") || document.querySelector('dialog[open]')) return;
  const k = e.key.toLowerCase();
  if (
    [
      " ",
      "arrowleft",
      "arrowright",
      "arrowup",
      "arrowdown",
      "f",
      "escape",
    ].includes(k)
  )
    e.preventDefault();
  if (k === ' ') action(() => transport.toggle());
  if (k === 'arrowleft' || k === 'arrowright')
    action(() => transport.dispatch({ action: 'seek', position: Math.max(0, Math.min(
      Number.isFinite(video.duration) ? video.duration : video.currentTime + 10,
      video.currentTime + (k === 'arrowleft' ? -10 : 10),
    )) }));
  if (k === "arrowup") video.volume = Math.min(1, video.volume + 0.05);
  if (k === "arrowdown") video.volume = Math.max(0, video.volume - 0.05);
  if (k === "f") action(() => api.playerWindow("fullscreen"));
  if (k === "escape") action(() => api.playerWindow("escape"));
});
window.addEventListener("beforeunload", () => {
  closing = true;
  clearInterval(saveTimer);
  transport.dispose();
  save();
  if (hls) hls.destroy();
});
api.subscribe((state) => {
  if (state.watch) {
    transport.update(state.watch);
    if (transport.roomMode) { resumePending = false; $('resume').hidden = true; }
    if (state.watch.bound && state.watch.state) $('speed').value = String(state.watch.state.rate);
    else if (!transport.roomMode && prefs.speed) $('speed').value = String(prefs.speed);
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
api
  .playerInit()
  .then((value) => {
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
    transport.update(config.watch ?? { status: 'idle' });
    $("external").textContent = config.local
      ? "Открыть во внешнем плеере"
      : "Скачать и открыть во внешнем плеере";
    $("external").title = config.local
      ? ""
      : "Видео будет скачано и открыто в системном плеере";
    $("download").hidden = !config.canDownload;
    resumePosition = config.position ?? 0;
    resumePending = !transport.roomMode && resumePosition > 5;
    begin(config.url);
    if (resumePending) {
      $("resume-label").textContent =
        "Продолжить с " + time(resumePosition) + "?";
      $("resume").hidden = false;
    }
    saveTimer = setInterval(save, 5000);
  })
  .catch(error);
