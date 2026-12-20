import { BrowserWindow, session } from "electron";
import { isBotCheck } from "./core/provider.js";

// Opens a card page in Chromium when its site lets only browsers in (a Cloudflare
// challenge, AntiBot on kinogo mirrors). The window stays hidden while the check
// passes by itself and is shown when the site wants a click from the user. Its
// cookies are kept, so the next page of the site usually opens at once.
const PARTITION = "persist:rezka-browser";
const HIDDEN_FOR = 4000;
const SHOWN_FOR = 180000;
let prepared = false;

function prepare() {
  if (prepared) return;
  prepared = true;
  const pages = session.fromPartition(PARTITION);
  pages.setPermissionRequestHandler((_contents, _permission, allow) => allow(false));
  pages.setPermissionCheckHandler(() => false);
  pages.on("will-download", (event) => event.preventDefault());
  // Electron's user agent names Electron and the app; sites read it as a bot.
  pages.setUserAgent(
    pages.getUserAgent().replace(/\s(?:Electron|rezkaload[\w-]*)\/\S+/gi, ""),
  );
}

const delay = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

export async function browserPage(url, { signal, parent } = {}) {
  prepare();
  const host = new URL(url).hostname;
  const win = new BrowserWindow({
    width: 980,
    height: 720,
    show: false,
    skipTaskbar: true,
    autoHideMenuBar: true,
    title: `${host} просит подтвердить, что вы не робот`,
    parent: parent && !parent.isDestroyed() ? parent : undefined,
    webPreferences: {
      partition: PARTITION,
      contextIsolation: true,
      sandbox: true,
      nodeIntegration: false,
      webviewTag: false,
      backgroundThrottling: false,
    },
  });
  const contents = win.webContents;
  contents.setAudioMuted(true);
  contents.setWindowOpenHandler(() => ({ action: "deny" }));
  contents.on("will-attach-webview", (event) => event.preventDefault());
  // The page's own title would replace the one that says why the window is open.
  win.on("page-title-updated", (event) => event.preventDefault());
  let closed = false;
  win.on("closed", () => (closed = true));
  contents.loadURL(url).catch(() => {
    /* Error pages and aborted redirects are judged by the poll below. */
  });
  const started = Date.now();
  let shown = false;
  try {
    while (true) {
      await delay(500);
      if (signal?.aborted) throw signal.reason ?? new DOMException("Aborted", "AbortError");
      if (closed)
        throw new Error(`Проверка на сайте ${host} не пройдена: окно закрыто.`);
      if (!contents.isLoading()) {
        const current = contents.getURL();
        const html = await contents
          .executeJavaScript("document.documentElement.outerHTML", true)
          .catch(() => "");
        if (/^https?:/.test(current) && html.length > 512 && !isBotCheck(html, 503))
          return { url: current, text: html };
      }
      const waited = Date.now() - started;
      if (!shown && waited >= HIDDEN_FOR) {
        shown = true;
        win.setSkipTaskbar(false);
        win.center();
        win.show();
        win.focus();
      }
      if (waited >= HIDDEN_FOR + SHOWN_FOR)
        throw new Error(`Сайт ${host} так и не открылся после проверки «не робот».`);
    }
  } finally {
    if (!win.isDestroyed()) win.destroy();
  }
}
