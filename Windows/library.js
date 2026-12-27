// Keep the v1 library readable by existing installations. Playback checkpoints
// are small and versioned so a stale queue cannot refer to newly renumbered IDs.
function createLibraryStore(storage, notify) {
  const key = 'muse-windows-state-v1';
  const previous = key + '-previous';
  const playback = key + '-playback';
  let locked = false;
  let revision = null;
  let lastPlayback = '';
  let warned = false;

  function decode(raw) {
    const state = JSON.parse(raw);
    if (!Array.isArray(state?.tracks) || !Array.isArray(state.mixes) || !state.mixes.length) return null;
    const validID = id => Number.isSafeInteger(id) && id >= 0 && id < state.tracks.length;
    if (!state.tracks.every((track, i) => track?.id === i && typeof track.title === 'string' &&
        typeof track.artist === 'string' && ['示例', '本地', 'B 站'].includes(track.kind) &&
        (track.kind === '示例' || typeof track.url === 'string'))) return null;
    if (!state.mixes.every(list => typeof list?.name === 'string' &&
        Array.isArray(list.ids) && list.ids.every(validID))) return null;
    return state;
  }

  function restore() {
    let saved;
    try {
      const raw = storage.getItem(key);
      if (raw === null) return null;
      saved = decode(raw);
      if (!saved) throw Error('Invalid library');
    } catch {
      locked = true;
      notify('资料库无法读取，已暂停写入。可在「关于与设置」恢复上一版。');
      return null;
    }
    revision = saved.revision ?? null;
    try {
      const checkpoint = JSON.parse(storage.getItem(playback));
      if (revision && checkpoint?.revision === revision) {
        for (const field of ['current', 'pos', 'order', 'recent', 'shuffled', 'repeat', 'volume', 'previousVolume', 'duration']) {
          if (field in checkpoint) saved[field] = checkpoint[field];
        }
      }
    } catch { /* A damaged checkpoint does not invalidate the library. */ }
    const validID = id => Number.isSafeInteger(id) && id >= 0 && id < saved.tracks.length;
    for (const field of ['favorites', 'recent', 'order']) {
      saved[field] = Array.isArray(saved[field]) ? saved[field].filter(validID) : [];
    }
    if (saved.current !== null && !validID(saved.current)) {
      saved.current = saved.order[0] ?? saved.tracks[0]?.id ?? null;
      saved.pos = 0;
    } else if (saved.current !== null && Number.isFinite(saved.duration) && saved.duration > 0) {
      saved.tracks[saved.current].d = saved.duration;
    }
    if (!Number.isFinite(saved.pos)) saved.pos = 0;
    return saved;
  }

  function persist(state) {
    if (locked) {
      notify('资料库只读，请先在「关于与设置」恢复上一版。');
      return false;
    }
    let lastBackup;
    let rotated = false;
    try {
      const prior = storage.getItem(key);
      const next = crypto.randomUUID();
      const encoded = JSON.stringify({ ...state, revision: next });
      if (prior !== null) {
        lastBackup = storage.getItem(previous);
        storage.setItem(previous, prior);
        rotated = true;
      }
      storage.setItem(key, encoded);
      revision = next;
      lastPlayback = '';
      return true;
    } catch {
      if (rotated) {
        try {
          if (lastBackup === null) storage.removeItem(previous);
          else storage.setItem(previous, lastBackup);
        } catch { /* The last good primary is still intact. */ }
      }
      notify('资料库保存失败，请检查可用空间。');
      return false;
    }
  }

  function checkpoint(state) {
    if (locked) return;
    if (!revision) {
      persist(state);
      return;
    }
    const { current, pos, order, recent, shuffled, repeat, volume, previousVolume } = state;
    const data = JSON.stringify({ revision, current, pos, order, recent, shuffled, repeat, volume, previousVolume,
      duration: state.tracks[current]?.d });
    if (data === lastPlayback) return;
    try {
      storage.setItem(playback, data);
      lastPlayback = data;
      warned = false;
    } catch {
      if (!warned) notify('无法保存播放进度，请检查可用空间。');
      warned = true;
    }
  }

  function recover() {
    try {
      const raw = storage.getItem(previous);
      const saved = decode(raw);
      if (!saved) return false;
      const old = storage.getItem(key);
      if (locked && old !== null) storage.setItem(key + '-unreadable', old);
      storage.setItem(key, raw);
      locked = false;
      revision = saved.revision ?? null;
      return true;
    } catch { return false; }
  }

  return { restore, persist, checkpoint, recover, get locked() { return locked; } };
}

function audioPath(address) {
  // Older imports stored Unicode and spaces without consistent URL encoding.
  try { return decodeURI(address).toLowerCase(); }
  catch { return address.toLowerCase(); }
}

function planAudioImport(tracks, files) {
  const local = tracks.filter(track => track.kind === '本地');
  const paths = new Set(local.map(track => audioPath(track.url)));
  const existing = new Map(local.filter(track => track.digest).map(track => [track.digest, track]));
  const seen = new Set();
  const candidates = [], replacements = [];
  let duplicates = 0;
  for (const file of files) {
    const path = audioPath(file.url);
    if (paths.has(path) || seen.has(file.digest)) {
      duplicates++;
      continue;
    }
    paths.add(path);
    seen.add(file.digest);
    const original = existing.get(file.digest);
    if (original) replacements.push({ original, file });
    else candidates.push(file);
  }
  return { candidates, replacements, duplicates };
}

function videoPosition(address, offset) {
  const url = new URL(address);
  const start = Number(offset ?? url.searchParams.get('t') ?? 0);
  const page = Number(url.searchParams.get('p') ?? 1);
  if (!['https:', 'http:'].includes(url.protocol) || url.port || url.username || url.password ||
      !Number.isSafeInteger(start) || start < 0 || !Number.isSafeInteger(page) || page < 1) throw Error('无效的视频位置');
  if (url.hostname === 'b23.tv' && /^\/[a-z0-9_-]+\/?$/i.test(url.pathname)) {
    return 'https://b23.tv/' + url.pathname.split('/')[1];
  }
  const match = url.pathname.match(/^\/video\/(BV[a-z0-9]{10}|av\d+)\/?$/i);
  if (!match || !['www.bilibili.com', 'm.bilibili.com', 'bilibili.com'].includes(url.hostname)) throw Error('无效的视频链接');
  return 'https://www.bilibili.com/video/' + match[1] + '/?p=' + page + '&t=' + start;
}

// Stage the entire merge first. No array from the current player may be mutated on failure.
function mergeVideoArchive(state, archive, validLyrics) {
  if (archive?.format !== 'Muse' || archive.version !== 1 || !Array.isArray(archive.playlists)) throw Error('无效的备份版本或格式');
  const next = { ...state, tracks: state.tracks.slice(), mixes: state.mixes.slice(),
    order: state.order.slice(), favorites: state.favorites.slice() };
  const lists = new Map(next.mixes.map((list, i) => [list.name, i]));
  const locations = new Map();
  let added = 0, duplicates = 0, skipped = 0;
  for (const list of archive.playlists) {
    if (!Array.isArray(list?.tracks)) throw Error('歌单格式无效');
    const name = typeof list.name === 'string' && list.name.trim() || '导入歌单';
    let index = lists.get(name);
    const ids = index === undefined ? [] : next.mixes[index].ids.slice();
    const known = locations.get(name) ?? new Set();
    if (!locations.has(name)) {
      for (const id of ids) {
        const track = next.tracks[id];
        if (track.kind === 'B 站') known.add(videoPosition(track.url, track.start));
      }
      locations.set(name, known);
    }
    const before = ids.length;
    for (const item of list.tracks) {
      const video = item?.source?.video;
      if (!video) { skipped++; continue; }
      const url = videoPosition(video._0 ?? video.url ?? video.link, video.start);
      const start = Number(video.start ?? new URL(url).searchParams.get('t') ?? 0);
      const end = video.end ?? null;
      if (end !== null && (!Number.isSafeInteger(end) || end <= start)) throw Error('无效的分曲时间');
      if (known.has(url)) { duplicates++; continue; }
      known.add(url);
      const id = next.tracks.length;
      const lyrics = validLyrics(item.lyrics) ? item.lyrics : undefined;
      next.tracks.push({ id, title: String(item.title || 'B 站视频'), artist: String(item.artist || 'B 站'),
        album: String(item.album || name), kind: 'B 站', c: 0, d: 0, url, lyrics, start, end });
      ids.push(id);
      next.order.push(id);
      if (item.liked) next.favorites.push(id);
      added++;
    }
    if (before === ids.length) continue;
    if (index === undefined) {
      index = next.mixes.length;
      lists.set(name, index);
      next.mixes.push({ name, tag: '导入资料库', c: 0, ids });
    } else next.mixes[index] = { ...next.mixes[index], ids };
  }
  return { next, added, duplicates, skipped };
}
