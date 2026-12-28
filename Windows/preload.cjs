const { contextBridge, ipcRenderer, webUtils } = require("electron");
contextBridge.exposeInMainWorld("museWindows", {
  platform: "windows",
  libraryFile: (operation, name, value) => ipcRenderer.sendSync('muse:library', operation, name, value),
  scanAudio: (source, retryURLs) => {
    if (['files', 'folder', 'retry', 'attach'].includes(source)) return ipcRenderer.invoke('muse:scan-audio', source, retryURLs);
  },
  verifyScan: selected => ipcRenderer.invoke('muse:verify-scan', selected),
  cancelScan: () => ipcRenderer.send('muse:cancel-scan'),
  onProgress: callback => {
    ipcRenderer.on('muse:scan-progress', (_, data) => callback(data));
  },
  onDrop: callback => {
    window.addEventListener('dragover', event => {
      if (event.dataTransfer.types.includes('Files')) event.preventDefault();
    });
    window.addEventListener('drop', event => {
      event.preventDefault();
      if (!event.isTrusted) return;
      const paths = Array.from(event.dataTransfer.files, file => webUtils.getPathForFile(file)).filter(Boolean);
      if (paths.length && callback('start')) {
        ipcRenderer.invoke('muse:scan-audio', 'drop', paths)
          .then(result => callback('complete', result), () => callback('error'));
      }
    });
  },
  readAudio: (url, first, last) => ipcRenderer.invoke("muse:audio", url, first, last),
  resolveShort: url => ipcRenderer.invoke("muse:resolve-short", url),
  captions: url => ipcRenderer.invoke('muse:captions', url),
  captionLogin: () => ipcRenderer.invoke('muse:caption-login'),
  updates: () => ipcRenderer.invoke('muse:updates'),
  exportBackup: payload => ipcRenderer.invoke("muse:export-backup", payload),
  importBackup: () => ipcRenderer.invoke("muse:import-backup"),
  onCommand: callback => {
    ipcRenderer.on('muse:command', (_, command) => callback(command));
  }
});
