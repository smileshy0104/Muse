const fs = require('node:fs');
const path = require('node:path');
const { pathToFileURL, fileURLToPath } = require('node:url');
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

// Only local library rows can supply paths. Portable archives supply digests only.
async function verifyLocalAudio(tracks, archive) {
  const wanted = new Set();
  for (const list of archive.playlists) {
    for (const item of list.tracks) {
      if (/^[a-f0-9]{64}$/.test(item.audioDigest)) wanted.add(item.audioDigest);
    }
  }
  const verified = new Map();
  if (!wanted.size) return verified;
  for (const track of tracks) {
    if (track.kind !== '本地' || !track.url || (track.digest && !wanted.has(track.digest))) continue;
    try {
      const url = new URL(track.url);
      if (url.protocol !== 'file:' || url.host) continue;
      const filename = fileURLToPath(url);
      if (!extensions.includes(path.extname(filename).slice(1).toLowerCase())) continue;
      const digest = await fingerprint(filename);
      if (wanted.has(digest)) verified.set(track.url, digest);
    } catch { /* Missing files remain ineligible for automatic links. */ }
  }
  return verified;
}

async function verifyScan(scanned, selected) {
  if (!Array.isArray(selected) || !selected.length || selected.length > scanned.size) return false;
  try {
    for (const { url, digest } of selected) {
      const filename = scanned.get(url);
      if (!filename || await fingerprint(filename) !== digest) return false;
    }
    return true;
  } catch { return false; }
}

module.exports = { extensions, scanAudio, verifyLocalAudio, verifyScan };
