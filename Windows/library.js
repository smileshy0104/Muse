// Keep the v1 library readable by existing installations. Playback checkpoints
// are small and versioned so a stale queue cannot refer to newly renumbered IDs.
function createLibraryStore(legacy, notify, libraryFile) {
  const key = 'muse-windows-state-v1';
  const previous = key + '-previous';
  const backups = [previous, previous + '-2', previous + '-3'];
  const playback = key + '-playback';
  const names = new Map([[key, 'library'], [previous, 'previous'], [playback, 'playback'], [key + '-unreadable', 'unreadable']]);
  names.set(backups[1], 'previous-2');
  names.set(backups[2], 'previous-3');
  function access(operation, id, value) {
    const result = libraryFile(operation, names.get(id), value);
    if (!result) throw Error('Library storage unavailable');
    return result.value;
  }
  const storage = libraryFile ? {
    getItem(id) { return access('read', id) ?? legacy.getItem(id); },
    setItem(id, value) { access('write', id, value); },
    removeItem(id) { access('remove', id); }
  } : legacy;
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
      notify('资料库无法读取，已暂停写入。可在「关于与设置」恢复或重建。');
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
      notify('资料库只读，请先在「关于与设置」恢复或重建。');
      return false;
    }
    const changed = [];
    try {
      const prior = storage.getItem(key);
      const next = crypto.randomUUID();
      const encoded = JSON.stringify({ ...state, revision: next });
      const history = backups.map(id => storage.getItem(id));
      for (let i = backups.length - 1; i >= 0; i--) {
        const value = i === 0 ? prior : history[i - 1];
        if (value === null || value === history[i]) continue;
        storage.setItem(backups[i], value);
        changed.push([backups[i], history[i]]);
      }
      storage.setItem(key, encoded);
      revision = next;
      lastPlayback = '';
      return true;
    } catch {
      for (const [id, raw] of changed.reverse()) {
        try {
          if (raw === null) storage.removeItem(id);
          else storage.setItem(id, raw);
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

  function backupOptions() {
    return backups.flatMap((id, index) => {
      try {
        const saved = decode(storage.getItem(id));
        return saved ? [{ index, tracks: saved.tracks.length, mixes: saved.mixes.length, revision: saved.revision }] : [];
      } catch { return []; }
    });
  }

  function recover(replacement, index = 0, revisionExpected) {
    if (replacement && !locked) return false;
    try {
      if (!Number.isInteger(index) || !backups[index]) return false;
      const saved = replacement || decode(storage.getItem(backups[index]));
      if (!saved || (revisionExpected && saved.revision !== revisionExpected)) return false;
      if (!locked) return persist(saved);
      const next = crypto.randomUUID();
      const raw = JSON.stringify({ ...saved, revision: next });
      if (!decode(raw)) return false;
      const old = storage.getItem(key);
      if (old !== null) storage.setItem(key + '-unreadable', old);
      storage.setItem(key, raw);
      locked = false;
      revision = next;
      lastPlayback = '';
      return true;
    } catch { return false; }
  }

  return { restore, persist, checkpoint, recover, backupOptions, get locked() { return locked; } };
}

function newestRelease(current, releases) {
  function parts(tag) {
    const match = /^v?(\d+)\.(\d+)\.(\d+)(?:-rc\.(\d+))?$/.exec(tag);
    if (!match) return null;
    const values = match.slice(1, 4).map(Number);
    values.push(match[4] ? Number(match[4]) : Number.MAX_SAFE_INTEGER);
    return values.every(Number.isSafeInteger) ? values : null;
  }
  let best = parts(current);
  if (!best) return null;
  let tag = null;
  for (const release of releases) {
    const candidate = parts(release.tag_name);
    if (!candidate || release.draft || (!current.includes('-rc.') && release.tag_name.includes('-rc.'))) continue;
    const difference = candidate.findIndex((value, i) => value !== best[i]);
    if (difference >= 0 && candidate[difference] > best[difference]) {
      tag = release.tag_name;
      best = candidate;
    }
  }
  return tag;
}

function audioPath(address) {
  // Older imports stored Unicode and spaces without consistent URL encoding.
  try { return decodeURI(address).toLowerCase(); }
  catch { return address.toLowerCase(); }
}

function planAudioImport(tracks, files) {
  const nameKey = title => title.normalize('NFKC').toLowerCase().trim();
  const paths = new Map(), digests = new Map(), pending = new Map();
  const missingByDigest = new Map();
  function remember(map, key, track) {
    map.set(key, map.has(key) ? null : track);
  }
  for (const track of tracks) {
    if (track.kind !== '本地') continue;
    if (track.url) {
      const path = audioPath(track.url);
      const shared = paths.get(path);
      if (!shared || !track.digest || shared.digest !== track.digest) remember(paths, path, track);
    }
    if (track.digest) {
      remember(digests, track.digest, track);
      if (!track.url) remember(missingByDigest, track.digest, track);
    } else if (!track.url) remember(pending, nameKey(track.title), track);
  }

  // Reserve unchanged files first. An occupied path alone is not proof that
  // its original song is still there (renames and swaps can occur together).
  const seenPaths = new Set(), seenDigests = new Set();
  const candidates = [], replacements = [], unmatched = [];
  let duplicates = 0, ambiguous = 0;
  for (const file of files) {
    const path = audioPath(file.url);
    if (seenPaths.has(path)) { duplicates++; continue; }
    seenPaths.add(path);
    const original = paths.get(path);
    if (!original || (original.digest && original.digest !== file.digest)) {
      unmatched.push(file);
      continue;
    }
    const missing = missingByDigest.get(file.digest);
    if (!seenDigests.has(file.digest) && missingByDigest.has(file.digest)) {
      if (missing) replacements.push({ original: missing, file, reason: '复用相同音频', shared: true });
      else ambiguous++;
    } else duplicates++;
    seenDigests.add(file.digest);
  }

  const remaining = [], matched = new Set();
  for (const file of unmatched) {
    if (seenDigests.has(file.digest)) { duplicates++; continue; }
    seenDigests.add(file.digest);
    if (!digests.has(file.digest)) {
      remaining.push(file);
      continue;
    }
    const original = missingByDigest.get(file.digest) ?? digests.get(file.digest);
    if (!original) {
      ambiguous++;
      candidates.push(file);
      continue;
    }
    matched.add(original);
    replacements.push({ original, file, reason: '文件内容一致' });
  }

  const byTitle = [], names = new Map();
  for (const file of remaining) {
    const original = paths.get(audioPath(file.url));
    if (original === null) {
      ambiguous++;
      candidates.push(file);
      continue;
    }
    if (original && !matched.has(original)) {
      replacements.push({ original, file, reason: '原路径内容已变化' });
      continue;
    }
    const name = nameKey(file.title);
    names.set(name, (names.get(name) || 0) + 1);
    byTitle.push(file);
  }
  for (const file of byTitle) {
    const name = nameKey(file.title);
    const original = pending.get(name);
    if (original && names.get(name) === 1) {
      replacements.push({ original, file, reason: '仅歌名匹配，请核对' });
    } else {
      if (pending.has(name)) ambiguous++;
      candidates.push(file);
    }
  }
  return { candidates, replacements, duplicates, ambiguous };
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

// A generated playlist needs the same identity across independent exports.
const looseListID = '4f51cf92-23b9-44fc-b323-24c833de1d6b';

function exportLibrary(state) {
  const included = new Set();
  const favorites = new Set(state.favorites);
  function encodeList(mix) {
    const list = { id: mix.archiveID, name: mix.name, tracks: [] };
    const linkedIDs = [];
    const trackOrder = [];
    for (const id of new Set(mix.ids)) {
      const track = state.tracks[id];
      if (track.kind === '示例') continue;
      trackOrder.push(track.archiveID);
      if (included.has(id)) { linkedIDs.push(track.archiveID); continue; }
      included.add(id);
      const source = track.kind === 'B 站'
        ? { video: { _0: videoPosition(track.url, track.start), start: Number(track.start || 0), end: track.end ?? null } }
        : { missingAudio: {} };
      list.tracks.push({ id: track.archiveID, title: track.title, artist: track.artist, liked: favorites.has(id),
        album: track.album || null, lyrics: track.lyrics, source,
        audioDigest: track.kind === '本地' ? track.digest : undefined });
    }
    if (linkedIDs.length) {
      list.linkedIDs = linkedIDs;
      list.trackOrder = trackOrder;
    }
    return list;
  }
  const playlists = state.mixes.map(encodeList);
  const loose = state.tracks.filter(t => t.kind !== '示例' && !included.has(t.id));
  if (loose.length) {
    const extra = encodeList({ name: '未归类歌曲', ids: loose.map(track => track.id), archiveID: looseListID });
    const existing = playlists.find(list => archiveKey(list.id) === looseListID);
    if (existing) {
      existing.tracks.push(...extra.tracks);
      existing.trackOrder?.push(...extra.tracks.map(track => track.id));
    } else playlists.push(extra);
  }
  return { format: 'Muse', version: 1, playlists, includesArtwork: false };
}

// Foundation writes uppercase UUIDs. Keep legacy non-UUID identifiers opaque.
function archiveKey(id) {
  return typeof id === 'string' && /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(id)
    ? id.toLowerCase() : id;
}

// Stage the entire merge first. No array from the current player may be mutated on failure.
function mergeArchive(state, archive, validLyrics, verified) {
  if (archive?.format !== 'Muse' || archive.version !== 1 || !Array.isArray(archive.playlists)) throw Error('无效的备份版本或格式');
  const next = { ...state, tracks: state.tracks.slice(), mixes: state.mixes.slice(),
    order: state.order.slice(), favorites: state.favorites.slice() };
  const lists = new Map(next.mixes.map((list, i) => [list.name, i]));
  const locations = new Map();
  const listIDs = new Map(next.mixes.map((list, i) => [archiveKey(list.archiveID), i]).filter(([id]) => id));
  if (archive.playlists.length > 10000) throw Error('备份过大');
  const references = new Map();
  const linkedLists = [];
  const incomingLists = new Set();
  const trackIDs = new Map(next.tracks.filter(t => t.archiveID).map(t => [archiveKey(t.archiveID), t.id]));
  // A portable ID can be different on another device with the same local file.
  const available = new Map();
  let fingerprints = 0;
  for (const track of next.tracks) {
    if (track.kind !== '本地' || !track.url) continue;
    const digest = verified ? verified.get(track.url) : track.digest;
    if (!digest || (track.digest && track.digest !== digest)) continue;
    if (!track.digest) {
      next.tracks[track.id] = { ...track, digest };
      fingerprints++;
    }
    available.set(digest, available.has(digest) ? undefined : track.id);
  }
  const digestCounts = new Map();
  let trackCount = 0;
  for (const list of archive.playlists) {
    if (!Array.isArray(list?.tracks)) throw Error('歌单格式无效');
    trackCount += list.tracks.length;
    if (trackCount > 10000) throw Error('备份过大');
    for (const item of list.tracks) {
      if (item?.audioDigest) digestCounts.set(item.audioDigest, (digestCounts.get(item.audioDigest) || 0) + 1);
    }
  }
  const favorites = new Set(next.favorites);
  let added = 0, duplicates = 0, missing = 0, linked = 0, enriched = 0;
  let linkCount = 0;
  for (const list of archive.playlists) {
    const name = typeof list.name === 'string' && list.name.trim() || '导入歌单';
    const listID = archiveKey(list.id);
    if (listID && incomingLists.has(listID)) throw Error('歌单 ID 重复');
    if (listID) incomingLists.add(listID);
    const refs = list.linkedIDs ?? [];
    if (!Array.isArray(refs)) throw Error('歌曲关联无效');
    linkCount += refs.length;
    if (linkCount > 100000) throw Error('备份过大');
    let index = listIDs.get(listID) ?? lists.get(name);
    if (list.id && next.mixes[index]?.archiveID && archiveKey(next.mixes[index].archiveID) !== listID) index = undefined;
    const ids = index === undefined ? [] : next.mixes[index].ids.slice();
    const known = locations.get(listID || name) ?? new Map();
    if (!locations.has(listID || name)) {
      for (const id of ids) {
        const track = next.tracks[id];
        if (track.kind === 'B 站') known.set(videoPosition(track.url, track.start), id);
      }
      locations.set(listID || name, known);
    }
    const priorCount = ids.length;
    const priorIDs = new Set(ids);
    for (const item of list.tracks) {
      const video = item?.source?.video;
      if (!video && !item?.source?.missingAudio) throw Error('音源无效');
      const trackID = archiveKey(item.id);
      if (trackID && references.has(trackID)) throw Error('曲目 ID 重复');
      const url = video ? videoPosition(video._0 ?? video.url ?? video.link, video.start) : '';
      const start = video ? Number(video.start ?? new URL(url).searchParams.get('t') ?? 0) : 0;
      const end = video?.end ?? null;
      if (end !== null && (!Number.isSafeInteger(end) || end <= start)) throw Error('无效的分曲时间');
      const digest = !video && typeof item.audioDigest === 'string' && /^[a-f0-9]{64}$/.test(item.audioDigest)
        ? item.audioDigest : undefined;
      const localCopy = digestCounts.get(digest) === 1 ? available.get(digest) : undefined;
      const existing = trackIDs.get(trackID) ?? known.get(url) ?? localCopy;
      if (existing !== undefined) {
        const track = next.tracks[existing];
        const original = track.kind === 'B 站' ? videoPosition(track.url, track.start) : '';
        if (original !== url) throw Error('曲目来源冲突');
        if (digest && track.kind === '本地' && !track.url && !track.digest) {
          next.tracks[existing] = { ...track, digest };
          fingerprints++;
        }
        if (existing === localCopy && !trackIDs.has(trackID)) {
          const lyrics = track.lyrics ?? (validLyrics(item.lyrics) ? item.lyrics : undefined);
          const album = track.album || (typeof item.album === 'string' ? item.album : track.album);
          const favorite = item.liked === true && !favorites.has(existing);
          if (favorite || album !== track.album || lyrics !== track.lyrics) {
            next.tracks[existing] = { ...track, lyrics, album };
            if (favorite) favorites.add(existing);
            enriched++;
          }
        }
        if (trackID) references.set(trackID, existing);
        if (!priorIDs.has(existing)) { ids.push(existing); priorIDs.add(existing); linked++; }
        duplicates++;
        continue;
      }
      const id = next.tracks.length;
      priorIDs.add(id);
      if (trackID) references.set(trackID, id);
      if (video) known.set(url, id);
      const lyrics = validLyrics(item.lyrics) ? item.lyrics : undefined;
      next.tracks.push({ id, archiveID: item.id, title: String(item.title || (video ? 'B 站视频' : '本地音乐')),
        artist: String(item.artist || (video ? 'B 站' : '本地音乐')),
        album: typeof item.album === 'string' ? item.album : '', kind: video ? 'B 站' : '本地', c: 0, d: 0, url, digest, lyrics, start, end });
      ids.push(id);
      if (video) next.order.push(id);
      else missing++;
      if (item.liked) favorites.add(id);
      added++;
    }
    if (index === undefined) {
      index = next.mixes.length;
      lists.set(name, index);
      next.mixes.push({ name, tag: '导入资料库', c: 0, ids });
    } else next.mixes[index] = { ...next.mixes[index], ids };
    if (list.id) {
      listIDs.set(listID, index);
      next.mixes[index].archiveID ??= list.id;
    }
    if (list.trackOrder != null) {
      const members = [...list.tracks.map(track => track.id), ...refs].map(archiveKey);
      const order = list.trackOrder;
      if (!Array.isArray(order) || order.length !== members.length) throw Error('歌单顺序无效');
      const remaining = new Set(members);
      if (!order.every(id => remaining.delete(archiveKey(id)))) throw Error('歌单顺序无效');
      linkedLists.push({ index, order, priorCount });
    } else if (refs.length) {
      // Legacy backups can include owned rows without IDs. Only resolve explicit references.
      linkedLists.push({ index, order: refs, priorCount: ids.length });
    }
  }
  // Forward references are available now. Keep local positions and append new rows in archive order.
  for (const { index, order, priorCount } of linkedLists) {
    const mix = next.mixes[index];
    const ids = new Set(mix.ids.slice(0, priorCount));
    for (const ref of order) {
      const id = references.get(archiveKey(ref));
      if (id === undefined) throw Error('歌曲关联无效');
      ids.add(id);
    }
    linked += ids.size - mix.ids.length;
    mix.ids = [...ids];
  }
  next.favorites = [...favorites];
  return { next, added, duplicates, missing, linked, fingerprints, enriched };
}
