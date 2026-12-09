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
  "playerInit",
  "playerRequest",
  "playerCancel",
  "playerRefresh",
  "subtitleFile",
  "subtitleText",
  "playerSave",
  "playerWindow",
  "playerExternal",
  "playerDownload",
  "update",
  "watchState",
  "watchConnect",
  "watchLeave",
  "watchClose",
  "watchShare",
  "watchControl",
  "watchReady",
  "watchLocal",
];
const api = Object.fromEntries(
  methods.map((name) => [
    name,
    (...args) => ipcRenderer.invoke(`rezka:${name}`, ...args),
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
