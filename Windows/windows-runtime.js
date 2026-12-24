(function () {
  if (!window.museWindows) return;
  const stateKey = 'muse-windows-state-v1';
  const fileURL = value => /^file:/i.test(value) ? value : 'file:///' + String(value).split(String.fromCharCode(92)).join('/').replace(/^\/+/, '').split(' ').join('%20');
  const snapshot = () => ({ tracks, mixes, favorites: [...favorites], recent, order, current, pos, shuffled, repeat, volume, previousVolume });
  function persist(state = snapshot()) {
    try {
      localStorage.setItem(stateKey, JSON.stringify(state));
      return true;
    } catch {
      toast('资料库保存失败，请检查可用空间。');
      return false;
    }
  }
  function applyState(saved) {
    if (Array.isArray(saved.tracks)) {
      tracks.splice(0, tracks.length, ...saved.tracks);
      ids.splice(0, ids.length, ...tracks.map(track => track.id));
    }
    if (Array.isArray(saved.mixes)) mixes.splice(0, mixes.length, ...saved.mixes);
    if (Array.isArray(saved.favorites)) favorites = new Set(saved.favorites);
    if (Array.isArray(saved.recent)) recent = saved.recent.filter(id => tracks[id]);
    if (Array.isArray(saved.order)) order = saved.order.filter(id => tracks[id]);
    current = saved.current === null ? null : tracks[saved.current]?.id ?? order[0] ?? ids[0] ?? null;
    if (Number.isFinite(saved.pos)) pos = Math.max(0, saved.pos);
    if (typeof saved.shuffled === 'boolean') shuffled = saved.shuffled;
    if (typeof saved.repeat === 'boolean') repeat = saved.repeat;
    if (Number.isFinite(saved.volume)) volume = Math.max(0, Math.min(1, saved.volume));
    if (Number.isFinite(saved.previousVolume)) previousVolume = Math.max(0, Math.min(1, saved.previousVolume));
  }

  function restore() {
    try {
      const saved = JSON.parse(localStorage.getItem(stateKey) || 'null');
      if (saved) applyState(saved);
    } catch {
      toast('无法读取上次保存的资料库。');
    }
  }
  const originalStart = start;
  start = function () { const track = song(); if (track?.kind === '本地' && track.url) audio.src = fileURL(track.url); const result = originalStart(); persist(); return result; };
  const originalSelect = select;
  select = function (id, queue, auto) { const result = originalSelect(id, queue, auto); persist(); return result; };
  const originalSeek = seek;
  seek = function (seconds) { const result = originalSeek(seconds); persist(); return result; };
  const originalVol = vol;
  vol = function (value) { const result = originalVol(value); persist(); return result; };
  const originalMenu = menu;
  menu = function (id) {
    originalMenu(id);
    const button = document.createElement('button');
    button.className = 'row hover menuItem accent';
    button.textContent = '从资料库删除';
    button.onclick = () => confirmDeletion(id);
    $('sheet').querySelector('.sheetBody').append(button);
  };

  document.addEventListener('contextmenu', event => {
    if ($('overlay').classList.contains('open')) return;
    const row = event.target.closest('[data-track]');
    if (!row && !event.target.closest('#dock .dockSong')) return;
    event.preventDefault();
    menu(row ? Number(row.dataset.track) : current);
  });

  function confirmDeletion(id) {
    const track = tracks[id];
    const message = '这首歌将从所有歌单、收藏、最近播放和播放队列中删除。';
    const detail = track.kind === '本地' ? '原始音频文件会保留。' : '';
    sheet('从资料库删除这首歌？', info(track) + notice(message + detail),
          foot('deleteTrack:' + id, '删除歌曲'), true);
  }

  function deleteTrack(id) {
    const track = tracks[id];
    if (!track) return;
    // The renderer uses array positions as IDs. Remap every reference together.
    const remap = value => value > id ? value - 1 : value;
    const withoutTrack = values => values.filter(value => value !== id).map(remap);
    const next = snapshot();
    next.tracks = tracks.filter(item => item !== track).map((item, index) => ({ ...item, id: index }));
    next.mixes = mixes.map(mix => ({ ...mix, ids: withoutTrack(mix.ids) }));
    next.favorites = withoutTrack(next.favorites);
    next.recent = withoutTrack(recent);
    next.order = withoutTrack(order);
    const wasCurrent = current === id;
    const wasPlaying = running;
    if (wasCurrent) {
      next.current = next.order[order.indexOf(id)] ?? next.order.at(-1) ?? null;
      next.pos = 0;
    } else {
      next.current = remap(current);
    }
    if (!persist(next)) return;

    closeSheet();
    if (wasCurrent) {
      quiet();
      serial++;
      audio.removeAttribute('src');
      audio.load();
      if (full) fold();
    }
    if (biliTrackID !== null) biliTrackID = biliTrackID === id ? null : remap(biliTrackID);
    applyState(next);
    target = null;
    render();
    if (wasCurrent && wasPlaying && track.kind !== 'B 站' && song()?.kind === track.kind) {
      select(current);
    }
    toast('已从资料库删除「' + track.title + '」');
  }

  const originalAct = act;
  act = function (key) {
    if (key.startsWith('deleteTrack:')) return deleteTrack(Number(key.split(':')[1]));
    if (key === 'browse') {
      window.museWindows.pickAudioFiles().then(paths => {
        if (!paths.length) return;
        draft = paths.map((filePath, index) => { const name = filePath.split(String.fromCharCode(92)).pop().split('/').pop(); return { path: filePath, title: name.replace(/\.[^.]+$/, ''), artist: '本地音乐', kind: '本地', d: 0, c: (index + 3) % 6, hint: '#' + (index + 1) }; });
        demoKind = 'files'; pending = '本地精选'; preview();
      });
      return;
    }
    const result = originalAct(key); persist(); return result;
  };
  function exportArchive() {
    const uuid = () => crypto.randomUUID();
    return { format: 'Muse', version: 1, playlists: mixes.map(mix => ({ id: uuid(),
      name: mix.name,
      tracks: mix.ids.map(id => {
        const track = tracks[id];
        return { id: uuid(), title: track.title, artist: track.artist, liked: favorites.has(id), album: track.album || null,
          source: track.kind === 'B 站' ? { video: { _0: track.url, start: Number(track.start || 0), end: null } } : { missingAudio: {} } };
      })
    })) };
  }
  function importArchive(archive) {
    if (!archive || archive.format !== 'Muse' || !Array.isArray(archive.playlists)) return false;
    let added = 0;
    for (const list of archive.playlists) {
      const idsForList = [];
      for (const item of Array.isArray(list.tracks) ? list.tracks : []) {
        const video = item.source?.video;
        const url = video?._0 || video?.url || video?.link;
        if (!url) continue;
        const id = tracks.length;
        tracks.push({ id, title: item.title || 'B 站视频', artist: item.artist || 'B 站', album: item.album || list.name, kind: 'B 站', c: 0, d: 0, url, start: Number(video.start || 0), end: video.end == null ? null : Number(video.end) });
        ids.push(id); order.push(id); idsForList.push(id); if (item.liked) favorites.add(id); added += 1;
      }
      if (idsForList.length) mixes.push({ name: list.name || '导入歌单', tag: '导入资料库', c: 0, ids: idsForList });
    }
    if (!added) return false;
    persist(); render(); return true;
  }
  const originalAbout = about;
  about = function () {
    originalAbout();
    const body = document.querySelector('#sheet .sheetBody');
    if (!body) return;
    body.insertAdjacentHTML('beforeend', '<div class="row gap" style="margin-top:14px"><button class="pill" id="windowsExport">导出资料库</button><button class="pill" id="windowsImport">导入 Muse 备份</button></div>');
    document.querySelector('#windowsExport').onclick = async () => toast(await window.museWindows.exportBackup(exportArchive()) ? '资料库已导出' : '导出已取消');
    document.querySelector('#windowsImport').onclick = async () => toast(importArchive(await window.museWindows.importBackup()) ? '资料库已导入' : '备份格式无效或没有可导入的 B 站曲目');
  };
  window.museWindows.onCommand(command => { if (command === 'toggle') return running ? pause() : start(); if (command === 'prev') return skip(-1); if (command === 'next') return skip(1); });
  const originalSource = source;
  let biliTrackID = null;
  let biliStartedAt = 0;
  source = function (id) {
    const track = tracks[id]; const match = track?.url?.match(/video\/(BV[A-Za-z0-9]+|av\d+)/i);
    if (!match) return originalSource(id);
    const code = match[1]; const query = code.startsWith('BV') ? 'bvid=' + code : 'aid=' + code.slice(2);
    const playerURL = 'https://player.bilibili.com/player.html?' + query + '&p=' + Number(track.p || 1) + '&t=' + Number(track.start || 0) + '&autoplay=1&danmaku=0';
    biliTrackID = id;
    biliStartedAt = Date.now() - Number(track.start || 0) * 1000;
    running = true;
    sheet('在 B 站播放', info(track) + '<iframe class="biliFrame" src="' + playerURL + '" allow="autoplay; fullscreen" allowfullscreen></iframe>' + notice('官方播放器已嵌入 Muse。'), '', true);
    dock();
  };
  window.addEventListener('message', event => {
    if (!event.origin.includes('bilibili.com') || !event.data) return;
    const message = typeof event.data === 'string' ? (() => { try { return JSON.parse(event.data); } catch { return null; } })() : event.data;
    const seconds = Number(message?.currentTime ?? message?.data?.currentTime);
    if (!Number.isFinite(seconds) || biliTrackID === null) return;
    const track = tracks[biliTrackID];
    if (!track) return;
    pos = Math.max(0, seconds - Number(track.start || 0));
    track.d = Math.max(track.d || 0, pos);
    progressUpdate();
    persist();
  });
  setInterval(() => {
    if (biliTrackID === null || !running || !document.querySelector('.biliFrame')) return;
    pos = Math.max(0, (Date.now() - biliStartedAt) / 1000 - Number(tracks[biliTrackID]?.start || 0));
    progressUpdate();
  }, 500);
  const originalSave = save;
  save = function () { draft.forEach(track => { if (track.path) { track.url = fileURL(track.path); delete track.path; } }); const result = originalSave(); persist(); return result; };
  restore(); setInterval(persist, 3000); window.addEventListener('beforeunload', () => persist()); render();
}());
