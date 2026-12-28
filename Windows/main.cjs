const { app, BrowserWindow, dialog, globalShortcut, ipcMain, Menu, nativeImage, session, shell, Tray } = require("electron");
const fs = require("node:fs");
const path = require("node:path");
const { fileURLToPath } = require("node:url");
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
  tray = new Tray(nativeImage.createFromPath(path.join(__dirname, "renderer", "tray.png")));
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
const { libraryFiles } = require('./library-files.cjs');
const accessLibrary = libraryFiles(path.join(app.getPath('userData'), 'MuseLibrary'));
ipcMain.on('muse:library', (event, operation, name, value) => {
  if (event.senderFrame !== mainWindow?.webContents.mainFrame) { event.returnValue = null; return; }
  try { event.returnValue = { value: accessLibrary(operation, name, value) }; }
  catch { event.returnValue = null; }
});
const { extensions, scanAudio, verifyLocalAudio, verifyScan } = require('./audio-import.cjs');
let audioScan;
let failedPaths = [];
let lastScan = new Map();
ipcMain.handle('muse:scan-audio', async (event, source, dropped) => {
  if (event.senderFrame !== mainWindow?.webContents.mainFrame || audioScan) return null;
  const controller = new AbortController();
  audioScan = controller;
  try {
    let paths;
    if (source === 'drop') paths = dropped;
    else if (source === 'retry') {
      paths = [...failedPaths, ...(dropped || []).map(url => lastScan.get(url)).filter(Boolean)];
    }
    else {
      const directory = source === 'folder';
      const result = await dialog.showOpenDialog(mainWindow, {
        title: directory ? '选择音乐文件夹' : '选择音乐文件',
        properties: source === 'attach' ? ['openFile'] : [directory ? 'openDirectory' : 'openFile', 'multiSelections'],
        filters: directory ? [] : [{ name: '音频文件', extensions }]
      });
      if (result.canceled) return null;
      paths = result.filePaths;
    }
    if (!paths?.length) return null;
    const result = await scanAudio(paths, controller.signal, progress => {
      if (!event.sender.isDestroyed()) event.sender.send('muse:scan-progress', progress);
    });
    if (controller.signal.aborted) return null;
    failedPaths = result.failures;
    if (source !== 'retry') lastScan = new Map();
    for (const file of result.files) lastScan.set(file.url, fileURLToPath(file.url));
    return { files: result.files, failures: failedPaths.map(filename => path.basename(filename)) };
  } finally {
    audioScan = null;
  }
});
ipcMain.handle('muse:verify-scan', async (event, selected) => {
  if (event.senderFrame !== mainWindow?.webContents.mainFrame || audioScan) return false;
  return verifyScan(lastScan, selected);
});
ipcMain.on('muse:cancel-scan', event => {
  if (event.senderFrame === mainWindow?.webContents.mainFrame) audioScan?.abort();
});

async function resolveShort(address) {
  const short = new URL(address);
  if (short.origin !== 'https://b23.tv' || !/^\/[A-Za-z0-9_-]+\/?$/.test(short.pathname)) return null;
  const response = await fetch(short.origin + short.pathname, { redirect: 'manual', signal: AbortSignal.timeout(6000) });
  await response.body?.cancel();
  const target = new URL(response.headers.get('location'));
  return ['www.bilibili.com', 'm.bilibili.com', 'bilibili.com'].includes(target.hostname) ? target.href : null;
}
ipcMain.handle("muse:resolve-short", async (event, address) => {
  if (event.senderFrame !== mainWindow?.webContents.mainFrame) return null;
  return resolveShort(address);
});

// Only the official login window and the fixed subtitle metadata URL share this in-memory partition.
const captionSession = () => session.fromPartition('muse-captions');
let loginWindow;
ipcMain.handle('muse:caption-login', async event => {
  if (event.senderFrame !== mainWindow?.webContents.mainFrame) return;
  if (loginWindow) { loginWindow.focus(); return; }
  const win = new BrowserWindow({ parent: mainWindow, modal: true, width: 950, height: 650,
    title: 'B 站字幕登录 · 登录后关闭此窗口', autoHideMenuBar: true,
    webPreferences: { session: captionSession(), contextIsolation: true, nodeIntegration: false, sandbox: true } });
  loginWindow = win;
  win.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
  win.on('page-title-updated', event => event.preventDefault());
  function checkLoginPage(event) {
    if (event.isMainFrame && new URL(event.url).origin !== 'https://passport.bilibili.com') event.preventDefault();
  }
  win.webContents.on('will-navigate', checkLoginPage);
  win.webContents.on('will-redirect', checkLoginPage);
  const closed = new Promise(resolve => win.once('closed', () => { loginWindow = null; resolve(); }));
  try { await win.loadURL('https://passport.bilibili.com/login'); }
  catch (error) {
    if (!win.isDestroyed()) win.close();
    throw error;
  }
  await closed;
});

async function readBody(response, limit) {
  const chunks = [];
  let size = 0;
  for await (const chunk of response.body) {
    size += chunk.length;
    if (size > limit) throw Error('Response too large');
    chunks.push(chunk);
  }
  return Buffer.concat(chunks);
}

async function captionJSON(url, authenticated = false) {
  const options = { redirect: 'error', cache: 'no-store', signal: AbortSignal.timeout(10000),
    headers: { Referer: 'https://www.bilibili.com/' } };
  const response = authenticated ? await captionSession().fetch(url, { ...options, credentials: 'include' })
    : await fetch(url, { ...options, credentials: 'omit' });
  if (response.status !== 200) {
    await response.body?.cancel();
    throw Error('Subtitle request failed');
  }
  return JSON.parse((await readBody(response, 4000000)).toString('utf8'));
}

function captionURL(address) {
  if (!address || !URL.canParse(address, 'https://subtitle.bilibili.com/')) return null;
  const url = new URL(address, 'https://subtitle.bilibili.com/');
  if (!['http:', 'https:'].includes(url.protocol) || url.username || url.port ||
      !(url.hostname === 'subtitle.bilibili.com' || url.hostname.endsWith('.hdslb.com')) ||
      !url.pathname.startsWith('/bfs/')) return null;
  url.protocol = 'https:';
  return url.href;
}

function captionRank(track) {
  const lang = String(track.lan || '').toLowerCase();
  const rank = ['zh-hans', 'zh-cn', 'zh', 'zh-hant', 'zh-tw', 'zh-hk'].indexOf(lang.replace(/^ai-/, ''));
  return (lang.startsWith('ai-') || track.ai_type > 0 ? 10 : 0) + (rank < 0 ? 6 : rank);
}

ipcMain.handle('muse:captions', async (event, address) => {
  if (event.senderFrame !== mainWindow?.webContents.mainFrame) throw Error('Invalid frame');
  let url = new URL(address);
  if (url.hostname === 'b23.tv') url = new URL(await resolveShort(address));
  const id = url.pathname.match(/^\/video\/(BV[A-Za-z0-9]{10}|av\d+)\/?$/)?.[1];
  if (!id || !['www.bilibili.com', 'm.bilibili.com', 'bilibili.com'].includes(url.hostname)) throw Error('Invalid video');
  const query = id.startsWith('av') ? 'aid=' + id.slice(2) : 'bvid=' + id;
  const page = Number(url.searchParams.get('p') || 1);
  const info = await captionJSON('https://api.bilibili.com/x/web-interface/view?' + query);
  const cid = info.data?.pages?.find(part => part.page === page)?.cid;
  if (info.code !== 0 || !Number.isSafeInteger(cid) || cid <= 0) throw Error('Invalid part');
  const player = await captionJSON('https://api.bilibili.com/x/player/v2?' + query + '&cid=' + cid, true);
  if (player.code === -101) return { status: 'login' };
  if (player.code !== 0 || !player.data || (player.data.cid && player.data.cid !== cid)) throw Error('Invalid response');
  const list = player.data.subtitle?.subtitles ?? [];
  const track = list.filter(item => captionURL(item.subtitle_url)).sort((a, b) => captionRank(a) - captionRank(b))[0];
  if (!track) {
    if (player.data.need_login_subtitle) return { status: 'login' };
    if (list.length || !player.data.subtitle) throw Error('Invalid subtitle');
    return { status: 'missing' };
  }
  const data = await captionJSON(captionURL(track.subtitle_url));
  if (!Array.isArray(data.body)) throw Error('Invalid subtitle');
  return { status: 'ready', label: track.lan_doc || track.lan || '字幕', start: Number(url.searchParams.get('t') || 0), body: data.body };
});
ipcMain.handle("muse:audio", async (event, address, first, last) => {
  if (event.senderFrame !== mainWindow?.webContents.mainFrame) throw Error("Invalid frame");
  const url = new URL(address);
  const metadata = url.hostname === 'api.bilibili.com' &&
    ['/x/web-interface/view', '/x/player/playurl'].includes(url.pathname);
  const segment = url.hostname.endsWith('.bilivideo.com') && Number.isSafeInteger(first) &&
    Number.isSafeInteger(last) && first >= 0 && last >= first && last - first < 1048576;
  if (url.protocol !== 'https:' || url.port || url.username || (!metadata && !segment)) {
    throw Error('Invalid audio resource');
  }
  const headers = { 'User-Agent': 'Muse/1.0', Referer: 'https://www.bilibili.com/' };
  if (segment) headers.Range = 'bytes=' + first + '-' + last;
  const response = await fetch(url.href, {
    headers, credentials: 'omit', redirect: 'error',
    cache: 'no-store', signal: AbortSignal.timeout(10000)
  });
  if (response.status !== (segment ? 206 : 200) ||
      (segment && !response.headers.get('content-range')?.startsWith('bytes ' + first + '-' + last + '/'))) {
    await response.body?.cancel();
    throw Error('Audio resource unavailable');
  }
  const limit = segment ? last - first + 1 : 2000000;
  return (await readBody(response, limit)).toString(segment ? 'base64' : 'utf8');
});
ipcMain.handle('muse:updates', async event => {
  if (event.senderFrame !== mainWindow?.webContents.mainFrame) throw Error('Invalid sender');
  const response = await fetch('https://api.github.com/repos/smileshy0104/Muse/releases?per_page=30', {
    redirect: 'error', credentials: 'omit', signal: AbortSignal.timeout(10000)
  });
  if (!response.ok) throw Error('Release check failed');
  const releases = JSON.parse((await readBody(response, 4000000)).toString('utf8'));
  return { current: app.getVersion(), releases: releases.map(({ tag_name, draft }) => ({ tag_name, draft })) };
});

ipcMain.handle("muse:export-backup", async (_event, payload) => {
  const result = await dialog.showSaveDialog(mainWindow, { title: "导出 Muse 资料库备份", defaultPath: "Muse-Library.muse.json", filters: [{ name: "Muse 备份", extensions: ["json"] }] });
  if (result.canceled || !result.filePath) return false;
  try { await fs.promises.writeFile(result.filePath, JSON.stringify(payload, null, 2), "utf8"); return true; } catch { return false; }
});
ipcMain.handle("muse:import-backup", async event => {
  if (event.senderFrame !== mainWindow?.webContents.mainFrame) return null;
  const result = await dialog.showOpenDialog(mainWindow, { title: "导入 Muse 资料库备份", properties: ["openFile"], filters: [{ name: "Muse 备份", extensions: ["json"] }] });
  if (result.canceled || !result.filePaths[0]) return null;
  if ((await fs.promises.stat(result.filePaths[0])).size > 128 * 1024 * 1024) throw Error('Backup too large');
  const archive = JSON.parse(await fs.promises.readFile(result.filePaths[0], 'utf8'));
  if (archive?.format !== 'Muse' || archive.version !== 1 || !Array.isArray(archive.playlists)) throw Error('Invalid backup');
  let local;
  try { local = JSON.parse(accessLibrary('read', 'library')); }
  catch { /* Recovery can start from a damaged index. */ }
  const verified = await verifyLocalAudio(Array.isArray(local?.tracks) ? local.tracks : [], archive);
  return { archive, verified: Array.from(verified) };
});
if (!app.requestSingleInstanceLock()) app.quit();
else app.whenReady().then(() => {
  app.on('second-instance', () => { mainWindow?.show(); mainWindow?.focus(); });
  createWindow();
  installTray();
  for (const [accelerator, command] of [["MediaPlayPause", "toggle"], ["MediaPreviousTrack", "prev"], ["MediaNextTrack", "next"]]) globalShortcut.register(accelerator, () => sendCommand(command));
  app.on("activate", () => { if (!mainWindow) createWindow(); else mainWindow.show(); });
});
app.on("before-quit", () => { isQuitting = true; globalShortcut.unregisterAll(); tray?.destroy(); });
app.on("window-all-closed", () => { if (process.platform !== "darwin" && isQuitting) app.quit(); });
