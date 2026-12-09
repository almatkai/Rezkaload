import { _electron as electron } from "playwright-core";
import { mkdtemp, rm, mkdir } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import assert from "node:assert/strict";
// A cold Windows runner (Defender scanning a fresh electron.exe) can need well over 30 s.
const launchTimeout = Number(process.env.REZKALOAD_LAUNCH_TIMEOUT) || 30_000;

const root = fileURLToPath(new URL("../", import.meta.url));

// No trailing separator: on Windows `"C:\\app\\"` escapes the closing quote and Electron gets a bad path.

const appDir = path.resolve(root);
const profile = await mkdtemp(path.join(tmpdir(), "rezkaload-smoke-"));
let app;
try {
  const env = {
    ...process.env,
    REZKALOAD_DATA_DIR: profile,
    REZKALOAD_SMOKE: "1",
  };
  delete env.ELECTRON_RUN_AS_NODE;
  app = await electron.launch({ args: [appDir], env, timeout: launchTimeout });
  const page = await app.firstWindow({ timeout: launchTimeout });
  const errors = [];
  page.on("pageerror", (error) => errors.push(error.message));
  await page.waitForLoadState("domcontentloaded");
  await page
    .getByRole("button", { name: /Настройки/ })
    .first()
    .waitFor();
  const content = await page.locator("body").innerText();
  assert.match(content, /Rezkaload|Загрузки|Очередь/);
  if (process.env.REZKALOAD_SCREENSHOTS) {
    await mkdir(process.env.REZKALOAD_SCREENSHOTS, { recursive: true });
    await page.screenshot({
      path: path.join(process.env.REZKALOAD_SCREENSHOTS, "window.png"),
    });
  }
  await page
    .getByRole("button", { name: /Настройки/ })
    .first()
    .click();
  await page
    .getByText(
      /Одновременные загрузки|Одновременно видео|Параллельные загрузки|Параллельные видео/,
    )
    .first()
    .waitFor();
  if (process.env.REZKALOAD_SCREENSHOTS)
    await page.screenshot({
      path: path.join(process.env.REZKALOAD_SCREENSHOTS, "settings.png"),
    });
  const isolation = await app.evaluate(({ BrowserWindow }) => {
    const prefs =
      BrowserWindow.getAllWindows()[0].webContents.getLastWebPreferences();
    return {
      sandbox: prefs.sandbox,
      contextIsolation: prefs.contextIsolation,
      nodeIntegration: prefs.nodeIntegration,
      webSecurity: prefs.webSecurity,
    };
  });
  assert.deepEqual(isolation, {
    sandbox: true,
    contextIsolation: true,
    nodeIntegration: false,
    webSecurity: true,
  });
  assert.equal(await page.evaluate(() => typeof window.require), "undefined");
  assert.deepEqual(errors, []);
  console.log(
    "Electron smoke: запуск, настройки и изоляция renderer проверены",
  );
} finally {
  await app?.close();
  await rm(profile, { recursive: true, force: true });
}
