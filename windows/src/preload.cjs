const { contextBridge, ipcRenderer } = require("electron");
const methods = [
  "snapshot",
  "search",
  "catalog",
  "source",
  "cancelCatalog",
  "enqueue",
  "queueAction",
  "chooseDirectory",
  "settings",
  "openLocal",
  "play",
  "reveal",
  "remove",
  "clearHistory",
  "playerStartup",
  "playerInit",
  "playerRequest",
  "playerCancel",
  "playerRefresh",
  "subtitleFile",
  "subtitleText",
  "playerSave",
  "playerWindow",
  "cursorPoint",
  "playerExternal",
  "playerDownload",
  "update",
  "watchState",
  "watchDialogOpened",
  "watchConnect",
  "watchLeave",
  "watchClose",
  "watchShare",
  "watchControl",
  "watchReady",
  "watchLog",
  "watchLocal",
  "watchJoin",
  "watchAccept",
  "watchDismiss",
  "watchDetach",
  "watchForget",
  "watchReconnect",
  "logs",
  "rendererError",
];
// Electron wraps handler errors as "Error invoking remote method 'rezka:x': Error: …".
// Only the handler's own (already user-facing) message may reach the interface.
const clean = (error) =>
  new Error(
    String(error?.message ?? error ?? "")
      .replace(/^Error invoking remote method '[^']*':\s*/, "")
      .replace(/^(?:[A-Za-z]*Error:\s*)+/, "")
      .trim() || "Не удалось выполнить действие",
  );
const api = Object.fromEntries(
  methods.map((name) => [
    name,
    (...args) =>
      ipcRenderer.invoke(`rezka:${name}`, ...args).catch((error) => {
        throw clean(error);
      }),
  ]),
);
api.subscribe = (listener) => {
  if (typeof listener !== "function") throw new TypeError("Listener required");
  const wrapped = (_event, value) => listener(value);
  ipcRenderer.on("rezka:change", wrapped);
  return () => ipcRenderer.removeListener("rezka:change", wrapped);
};
api.onPlayerClose = (listener) => {
  const wrapped = () => listener();
  ipcRenderer.on("rezka:player-close", wrapped);
  return () => ipcRenderer.removeListener("rezka:player-close", wrapped);
};
contextBridge.exposeInMainWorld("rezka", Object.freeze(api));
