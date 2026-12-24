const { contextBridge, ipcRenderer } = require("electron");
contextBridge.exposeInMainWorld("museWindows", {
  platform: "windows",
  pickAudioFiles: () => ipcRenderer.invoke("muse:pick-audio"),
  readFile: filePath => ipcRenderer.invoke("muse:read-file", filePath),
  exportBackup: payload => ipcRenderer.invoke("muse:export-backup", payload),
  importBackup: () => ipcRenderer.invoke("muse:import-backup"),
  onCommand: callback => ipcRenderer.on("muse:command", (_event, command) => callback(command))
});
