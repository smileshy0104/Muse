const fs = require('node:fs');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const { createHash } = require('node:crypto');

const extensions = ['mp3', 'm4a', 'wav', 'flac', 'aac', 'ogg', 'aiff'];
const collator = new Intl.Collator('zh-CN', { numeric: true });
const digestCache = new Map();

function stamp(file) {
  return [file.dev, file.ino, file.size, file.mtimeNs, file.ctimeNs].join(':');
}

async function fingerprint(filename, signal) {
  const before = await fs.promises.lstat(filename, { bigint: true });
  if (!before.isFile() || !before.size) throw Error('Invalid audio file');
  const key = stamp(before);
  const cached = digestCache.get(filename);
  if (cached?.key === key) return cached.digest;
  const hash = createHash('sha256');
  let size = 0;
  for await (const chunk of fs.createReadStream(filename, { signal })) {
    hash.update(chunk);
    size += chunk.length;
  }
  const after = await fs.promises.lstat(filename, { bigint: true });
  if (BigInt(size) !== before.size || stamp(after) !== key) throw Error('Audio changed during scan');
  const digest = hash.digest('hex');
  if (digestCache.size >= 10000) digestCache.delete(digestCache.keys().next().value);
  digestCache.set(filename, { key, digest });
  return digest;
}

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
        names.sort(collator.compare);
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
      if (signal.aborted) break;
      const digest = await fingerprint(filename, signal);
      if (signal.aborted) break;
      files.push({ url: pathToFileURL(filename).href, digest, title: path.parse(filename).name });
    } catch {
      if (!signal.aborted) failures.push(filename);
    }
  }
  return { files, failures };
}

module.exports = { extensions, scanAudio };
