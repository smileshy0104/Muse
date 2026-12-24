const { app, BrowserWindow, dialog, globalShortcut, ipcMain, Menu, nativeImage, shell, Tray } = require("electron");
const fs = require("node:fs");
const path = require("node:path");
const rendererPath = path.join(__dirname, "renderer", "Muse.html");
let mainWindow;
let tray;
let isQuitting = false;
function sendCommand(command) {
  if (mainWindow && !mainWindow.isDestroyed()) {
    mainWindow.show();
    mainWindow.webContents.send("muse:command", command);
  }
}
function createWindow() {
  mainWindow = new BrowserWindow({ width: 1180, height: 800, minWidth: 900, minHeight: 600, backgroundColor: "#fdfdfd", show: false, autoHideMenuBar: true, webPreferences: { preload: path.join(__dirname, "preload.cjs"), contextIsolation: true, nodeIntegration: false, sandbox: true } });
  mainWindow.once("ready-to-show", () => mainWindow.show());
  mainWindow.on("close", event => { if (!isQuitting) { event.preventDefault(); mainWindow.hide(); } });
  mainWindow.on("closed", () => { mainWindow = undefined; });
  mainWindow.webContents.setWindowOpenHandler(({ url }) => { if (/^https?:/i.test(url)) shell.openExternal(url); return { action: "deny" }; });
  mainWindow.loadFile(rendererPath);
}
function installTray() {
  tray = new Tray(nativeImage.createEmpty());
  tray.setToolTip("Muse");
  tray.setContextMenu(Menu.buildFromTemplate([
    { label: "显示 Muse", click: () => { mainWindow?.show(); mainWindow?.focus(); } },
    { type: "separator" },
    { label: "播放 / 暂停", click: () => sendCommand("toggle") },
    { label: "上一首", click: () => sendCommand("prev") },
    { label: "下一首", click: () => sendCommand("next") },
    { type: "separator" },
    { label: "退出 Muse", click: () => { isQuitting = true; app.quit(); } }
  ]));
  tray.on("double-click", () => { mainWindow?.show(); mainWindow?.focus(); });
}
ipcMain.handle("muse:pick-audio", async () => {
  const result = await dialog.showOpenDialog(mainWindow, { title: "选择音乐文件", properties: ["openFile", "multiSelections"], filters: [{ name: "音频文件", extensions: ["mp3", "m4a", "wav", "flac", "aac", "ogg", "aiff"] }] });
  return result.canceled ? [] : result.filePaths;
});
ipcMain.handle("muse:read-file", async (_event, filePath) => {
  if (typeof filePath !== "string" || !path.isAbsolute(filePath)) return null;
  try { const stat = await fs.promises.stat(filePath); if (!stat.isFile() || stat.size > 128 * 1024 * 1024) return null; return (await fs.promises.readFile(filePath)).toString("base64"); } catch { return null; }
});
ipcMain.handle("muse:export-backup", async (_event, payload) => {
  const result = await dialog.showSaveDialog(mainWindow, { title: "导出 Muse 资料库备份", defaultPath: "Muse-Library.muse.json", filters: [{ name: "Muse 备份", extensions: ["json"] }] });
  if (result.canceled || !result.filePath) return false;
  try { await fs.promises.writeFile(result.filePath, JSON.stringify(payload, null, 2), "utf8"); return true; } catch { return false; }
});
ipcMain.handle("muse:import-backup", async () => {
  const result = await dialog.showOpenDialog(mainWindow, { title: "导入 Muse 资料库备份", properties: ["openFile"], filters: [{ name: "Muse 备份", extensions: ["json"] }] });
  if (result.canceled || !result.filePaths[0]) return null;
  try { return JSON.parse(await fs.promises.readFile(result.filePaths[0], "utf8")); } catch { return null; }
});
app.whenReady().then(() => {
  createWindow();
  installTray();
  for (const [accelerator, command] of [["MediaPlayPause", "toggle"], ["MediaPreviousTrack", "prev"], ["MediaNextTrack", "next"]]) globalShortcut.register(accelerator, () => sendCommand(command));
  app.on("activate", () => { if (!mainWindow) createWindow(); else mainWindow.show(); });
});
app.on("before-quit", () => { isQuitting = true; globalShortcut.unregisterAll(); tray?.destroy(); });
app.on("window-all-closed", () => { if (process.platform !== "darwin" && isQuitting) app.quit(); });
