const fs = require('node:fs');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const { createHash } = require('node:crypto');

const extensions = ['mp3', 'm4a', 'wav', 'flac', 'aac', 'ogg', 'aiff'];

async function scanAudio(roots, signal, progress) {
  const files = [];
  const failures = [];
  const candidates = new Set();
  async function visit(filename, selected) {
    if (signal.aborted) return;
    try {
      const entry = await fs.promises.lstat(filename);
      if (entry.isSymbolicLink()) return;
      if (entry.isDirectory()) {
        const names = await fs.promises.readdir(filename);
        names.sort((a, b) => a.localeCompare(b, 'zh-CN', { numeric: true }));
        for (const name of names) {
          if (signal.aborted) return;
          if (!name.startsWith('.')) await visit(path.join(filename, name), false);
        }
      } else if (entry.isFile() && extensions.includes(path.extname(filename).slice(1).toLowerCase())) {
        candidates.add(filename);
      } else if (selected) failures.push(filename);
    } catch { failures.push(filename); }
  }

  for (const root of roots) await visit(root, true);
  let count = 0;
  for (const filename of candidates) {
    if (signal.aborted) break;
    progress({ count: ++count, total: candidates.size, name: path.basename(filename) });
    try {
      const hash = createHash('sha256');
      let size = 0;
      for await (const chunk of fs.createReadStream(filename, { signal })) {
        hash.update(chunk);
        size += chunk.length;
      }
      if (!size) throw Error('Empty file');
      files.push({ url: pathToFileURL(filename).href, digest: hash.digest('hex'), title: path.parse(filename).name });
    } catch {
      if (!signal.aborted) failures.push(filename);
    }
  }
  return { files, failures };
}

module.exports = { extensions, scanAudio };
