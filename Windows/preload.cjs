const { contextBridge, ipcRenderer } = require("electron");
contextBridge.exposeInMainWorld("museWindows", {
  platform: "windows",
  pickAudioFiles: () => ipcRenderer.invoke("muse:pick-audio"),
  readAudio: (url, first, last) => ipcRenderer.invoke("muse:audio", url, first, last),
  resolveShort: url => ipcRenderer.invoke("muse:resolve-short", url),
  captions: url => ipcRenderer.invoke('muse:captions', url),
  captionLogin: () => ipcRenderer.invoke('muse:caption-login'),
  exportBackup: payload => ipcRenderer.invoke("muse:export-backup", payload),
  importBackup: () => ipcRenderer.invoke("muse:import-backup"),
  onCommand: callback => ipcRenderer.on("muse:command", (_event, command) => callback(command))
});
