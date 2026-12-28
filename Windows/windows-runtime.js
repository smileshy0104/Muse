(function () {
  if (!window.museWindows) return;
  const store = createLibraryStore(localStorage, toast, window.museWindows.libraryFile);
  const persist = store.persist;
  const checkpoint = () => store.checkpoint(snapshot());
  const snapshot = () => ({ tracks, mixes, favorites: [...favorites], recent, order, current, pos, shuffled, repeat, volume, previousVolume });
  function applyState(saved) {
    if (Array.isArray(saved.tracks)) {
      // Older timestamp imports only stored the length up to the next chapter.
      for (const track of saved.tracks) {
        if (track.kind === 'B 站' && track.end === undefined && track.d > 0) {
          track.end = Number(track.start || 0) + Number(track.d);
        }
      }
      tracks.splice(0, tracks.length, ...saved.tracks);
      ids.splice(0, ids.length, ...tracks.map(track => track.id));
    }
    if (Array.isArray(saved.mixes)) mixes.splice(0, mixes.length, ...saved.mixes);
    if (Array.isArray(saved.favorites)) favorites = new Set(saved.favorites);
    if (Array.isArray(saved.recent)) recent = saved.recent.filter(id => tracks[id]);
    if (Array.isArray(saved.order)) order = saved.order.filter(id => tracks[id]);
    current = saved.current === null ? null : tracks[saved.current]?.id ?? order[0] ?? ids[0] ?? null;
    if (current !== null) order = playableQueue(order, current);
    if (Number.isFinite(saved.pos)) pos = Math.max(0, saved.pos);
    if (typeof saved.shuffled === 'boolean') shuffled = saved.shuffled;
    if (typeof saved.repeat === 'boolean') repeat = saved.repeat;
    if (Number.isFinite(saved.volume)) volume = Math.max(0, Math.min(1, saved.volume));
    if (Number.isFinite(saved.previousVolume)) previousVolume = Math.max(0, Math.min(1, saved.previousVolume));
  }

  const emptyLibrary = () => ({ ...snapshot(), tracks: [], mixes: [{ name: '我的音乐', tag: '本地音乐', ids: [], c: 0 }],
    favorites: [], recent: [], order: [], current: null, pos: 0 });
  const originalStart = start;
  start = function () {
    const track = song();
    if (track?.kind === '本地' && !track.url) return attachAudio(track);
    const result = originalStart();
    checkpoint();
    return result;
  };
  audio.addEventListener('error', () => {
    if (!running || song()?.kind !== '本地' || audio.getAttribute('src') !== song().url) return;
    const failed = song().title;
    const index = order.indexOf(current);
    const next = order.slice(index + 1).find(id => tracks[id]?.url && (tracks[id].kind === '本地' || mixedPlayback()));
    serial++;
    quiet();
    if (sleepAtEnd) stopForSleep();
    else if (index >= 0 && next !== undefined) select(next);
    else dock();
    toast('无法播放「' + failed + '」，可在歌曲菜单重新关联音频。');
  });
  const originalPause = pause;
  pause = function () {
    if (biliAudio) biliAudio.pause();
    else originalPause();
  };
  const originalSelect = select;
  const mixedPlayback = () => localStorage.getItem('muse-mixed-playback') === '1';
  function playableQueue(queue, selected) {
    const kind = tracks[selected]?.kind;
    const separate = kind && kind !== '示例' && !mixedPlayback();
    return queue.filter(id => {
      const track = tracks[id];
      return track && (track.kind !== '本地' || track.url) && (!separate || track.kind === kind);
    });
  }

  select = function (id, queue, auto) {
    if (!tracks[id]) return;
    if (tracks[id].kind === '本地' && !tracks[id].url) return attachAudio(tracks[id]);
    stopBili();
    originalSelect(id, queue && playableQueue(queue, id), auto);
    checkpoint();
  };
  let dragging = false;
  // Preview a pointer drag locally. Only the final position should cost a range request.
  document.addEventListener('input', event => {
    const slider = event.target;
    if (!biliAudio || slider.dataset.range !== 'seek' || !slider.matches(':active')) return;
    event.stopImmediatePropagation();
    dragging = true;
    slider.style.setProperty('--v', 100 * slider.value / slider.max + '%');
    slider.parentElement.querySelector('.elapsed').textContent = clock(+slider.value);
  }, true);
  document.addEventListener('change', event => {
    if (!biliAudio || event.target.dataset.range !== 'seek') return;
    dragging = false;
    seek(+event.target.value);
  });
  document.addEventListener('pointerup', () => { dragging = false; });
  document.addEventListener('pointercancel', () => { dragging = false; });
  const originalSeek = seek;
  seek = function (seconds) {
    if (biliAudio) biliAudio.seek(seconds, null, session);
    else originalSeek(seconds);
    checkpoint();
  };
  const originalVol = vol;
  vol = function (value) {
    originalVol(value);
    biliAudio?.setAudio(value === 0, value);
    checkpoint();
  };
  const lyricLimit = 512 * 1024;
  const lyricKey = text => text.normalize('NFKC').toLowerCase().replace(/\s/g, '');

  function validLyrics(lyrics) {
    const lines = lyrics?.lines;
    if (!Array.isArray(lines) || !lines.length || lines.length > 5000) return false;
    const encoder = new TextEncoder();
    let previous = -1, size = 0;
    for (const line of lines) {
      if (!Number.isSafeInteger(line?.milliseconds) || line.milliseconds <= previous ||
          typeof line.text !== 'string' || !line.text.length) return false;
      previous = line.milliseconds;
      size += encoder.encode(line.text).length;
      if (size > lyricLimit) return false;
    }
    return true;
  }

  async function readLyrics(file) {
    if (file.size > lyricLimit) throw Error('歌词文件超过 512 KB。');
    const bytes = new Uint8Array(await file.arrayBuffer());
    let encoding = 'utf-8';
    if (bytes[0] === 255 && bytes[1] === 254) encoding = 'utf-16le';
    if (bytes[0] === 254 && bytes[1] === 255) encoding = 'utf-16be';
    const text = new TextDecoder(encoding, { fatal: true }).decode(bytes);
    if (text.includes('\0')) throw Error('无效编码');
    const entries = [];
    let title, artist, offset = 0, size = 0;
    const encoder = new TextEncoder();
    for (const raw of text.split(/[\r\n]+/)) {
      const line = raw.trim();
      const tag = line.match(/^\[(ti|ar|offset):(.+)\]$/i);
      if (tag) {
        const key = tag[1].toLowerCase(), value = tag[2].trim();
        if (key === 'ti' && value) title = lyricKey(value);
        if (key === 'ar' && value) artist = lyricKey(value);
        if (key === 'offset' && /^[+-]?\d{1,8}$/.test(value)) offset = Number(value);
        continue;
      }
      const stamp = /\[(\d{1,4}):([0-5]\d)(?:[.:](\d{1,3}))?\]\s*/y;
      const times = [];
      let match, cursor = 0;
      while ((match = stamp.exec(line))) {
        times.push((Number(match[1]) * 60 + Number(match[2])) * 1000 + Number((match[3] || '').padEnd(3, '0')));
        if (times.length + entries.length > 5000) throw Error('时间点过多');
        cursor = stamp.lastIndex;
      }
      const words = line.slice(cursor).trim();
      if (!words || !times.length) continue;
      size += encoder.encode(words).length * times.length;
      if (size > lyricLimit) throw Error('歌词过长');
      for (const time of times) entries.push({ time, words });
    }
    const lines = [];
    for (const { time, words } of entries.sort((a, b) => a.time - b.time)) {
      const milliseconds = Math.max(0, time - offset);
      if (lines.at(-1)?.milliseconds === milliseconds) lines.at(-1).text += '\n' + words;
      else lines.push({ milliseconds, text: words });
    }
    if (!validLyrics({ lines })) throw Error('无效歌词');
    return { title, artist, name: lyricKey(file.name.replace(/\.[^.]+$/, '')), lyrics: { lines } };
  }

  function saveLyrics(changes) {
    const next = snapshot();
    next.tracks = tracks.map(track => changes.has(track) ? { ...track, lyrics: changes.get(track) } : track);
    if (!persist(next)) return false;
    for (const [track, lyrics] of changes) track.lyrics = lyrics;
    closeSheet();
    if (full) player();
    return true;
  }

  function pickLyrics(track) {
    const input = document.createElement('input');
    input.type = 'file';
    input.accept = '.lrc,.txt';
    input.multiple = !track;
    input.onchange = async () => {
      const files = [];
      for (const file of input.files) {
        try { files.push(await readLyrics(file)); } catch { /* Skip unreadable candidates. */ }
      }
      if (track) {
        if (!tracks.includes(track)) return toast('歌曲已移除，请重新选择。');
        if (!files.length) return toast('请使用带时间戳的 LRC，最大 512 KB。');
        if (saveLyrics(new Map([[track, files[0].lyrics]]))) toast('歌词已导入');
        return;
      }
      const index = new Map();
      for (const song of tracks) {
        if (song.kind === '示例') continue;
        const title = lyricKey(song.title), artist = lyricKey(song.artist);
        for (const key of [title, title + '-' + artist, artist + '-' + title]) {
          if (!index.has(key)) index.set(key, new Set());
          index.get(key).add(song);
        }
      }
      const changes = new Map(), seen = new Set();
      for (const file of files) {
        const found = [...(index.get(file.title || file.name) || [])].filter(song =>
          (!file.title || file.title === lyricKey(song.title)) && (!file.artist || file.artist === lyricKey(song.artist)));
        if (found.length !== 1 || found[0].lyrics) continue;
        const song = found[0];
        if (seen.has(song)) changes.delete(song);
        else changes.set(song, file.lyrics);
        seen.add(song);
      }
      if (changes.size && !saveLyrics(changes)) return;
      toast('已匹配 ' + changes.size + ' 首，跳过 ' + (input.files.length - changes.size) + ' 份。可在歌曲菜单单独导入。');
    };
    input.click();
  }

  function matchingLyrics(track) {
    const artist = lyricKey(track.artist);
    if (['', '未知歌手', '本地音乐', 'b站'].includes(artist)) return null;
    const title = lyricKey(track.title);
    let match = null;
    for (const other of tracks) {
      if (other === track || !other.lyrics || lyricKey(other.title) !== title || lyricKey(other.artist) !== artist) continue;
      if (match && (match.lines.length !== other.lyrics.lines.length || match.lines.some((line, i) =>
        line.milliseconds !== other.lyrics.lines[i].milliseconds || line.text !== other.lyrics.lines[i].text))) return null;
      match = other.lyrics;
    }
    return match;
  }

  // Online subtitles belong only to the open lyrics panel, never to the saved track.
  let captions = null;

  function chapterLines(track, result) {
    const start = Number(track.start || result.start || 0);
    const end = track.end > start ? track.end : Infinity;
    const grouped = new Map();
    for (const { from, to, content } of result.body) {
      if (!Number.isFinite(from) || !Number.isFinite(to) || from < 0 || to <= from || to > 31536000 ||
          from >= end || to <= start || typeof content !== 'string' || !content.trim()) continue;
      const milliseconds = Math.round(Math.max(0, from - start) * 1000);
      const endMilliseconds = Math.round((Math.min(end, to) - start) * 1000);
      if (endMilliseconds <= milliseconds) continue;
      const line = grouped.get(milliseconds);
      if (line) {
        line.text += '\n' + content.trim();
        line.endMilliseconds = Math.max(line.endMilliseconds, endMilliseconds);
      } else grouped.set(milliseconds, { milliseconds, endMilliseconds, text: content.trim() });
    }
    return [...grouped.values()].sort((a, b) => a.milliseconds - b.milliseconds);
  }

  async function loadCaptions(track, login = false) {
    const request = { track, status: 'loading' };
    captions = request;
    try {
      if (login) await window.museWindows.captionLogin();
      if (captions !== request) return;
      const result = await window.museWindows.captions(track.url);
      if (captions !== request) return;
      request.status = result.status;
      if (result.status === 'ready') {
        request.label = result.label;
        request.lines = chapterLines(track, result);
        if (!request.lines.length) request.status = 'empty';
      }
    } catch { request.status = 'error'; }
    if (captions === request && full && song() === track && !track.lyrics) {
      $('lines').innerHTML = lyricText();
      syncLyrics();
    }
  }

  function currentLines() {
    const track = song();
    return track?.lyrics?.lines ?? (captions?.track === track ? captions?.lines : null);
  }

  const originalFold = fold;
  fold = function () { captions = null; originalFold(); };
  const originalLyricText = lyricText;
  lyricText = function () {
    const track = song();
    if (track.kind !== 'B 站' || track.lyrics) captions = null;
    else if (captions?.track !== track) loadCaptions(track);
    if (track.kind === '示例') return originalLyricText();
    const lines = currentLines();
    const status = captions?.status;
    const message = { loading: '正在获取 B 站字幕', login: 'B 站要求登录后查看字幕',
      missing: '这个分 P 暂无可用的独立字幕', empty: '这首歌的时间范围内没有字幕', error: '暂时无法读取 B 站字幕' };
    if (!lines?.length) return '<div class="sourceInfo"><h2>' + (message[status] || '这首歌还没有歌词') + '</h2>' +
      (status === 'login' ? '<button class="round white" data-a="captionLogin">登录 B 站查看字幕</button>' : '') +
      (status === 'error' || status === 'login' ? '<button class="round white" data-a="captionRetry">重新获取</button>' : '') +
      (matchingLyrics(track) ? '<button class="round white" data-a="reuseLrc:' + current + '">使用资料库匹配的歌词</button>' : '') +
      '<button class="round white" data-a="lrc:' + current + '">导入 LRC 歌词</button>' +
      (track.kind === 'B 站' ? '<button class="round white" data-a="external:' + current + '">打开原视频</button>' : '') + '</div>';
    return (captions ? '<small>B 站字幕 · ' + esc(captions.label) + '</small>' : '') +
      '<div id="syncedLines" style="max-height:65vh;overflow:auto;scrollbar-width:none;padding:22vh 0;overflow-wrap:anywhere">' +
      lines.map((line, index) => '<button data-a="seekLrc:' + index + '" style="white-space:pre-line">' +
        esc(line.text) + '</button>').join('') + '</div>';
  };
  function syncLyrics() {
    const panel = $('syncedLines');
    const lines = currentLines();
    if (!panel || !lines) return;
    let low = 0, high = lines.length;
    while (low < high) {
      const middle = Math.floor((low + high) / 2);
      if (lines[middle].milliseconds <= pos * 1000) low = middle + 1;
      else high = middle;
    }
    const expired = low > 0 && lines[low - 1].endMilliseconds <= pos * 1000;
    const key = expired ? 'gap' : String(low);
    if (panel.dataset.active === key) return;
    panel.dataset.active = key;
    panel.querySelector('.focus')?.classList.remove('focus');
    if (expired) return;
    const active = panel.children[low - 1];
    if (active) {
      active.classList.add('focus');
      active.scrollIntoView({ block: 'center', behavior: matchMedia('(prefers-reduced-motion: reduce)').matches ? 'instant' : 'smooth' });
    } else panel.scrollTop = 0;
  }
  const originalPlayer = player;
  player = function () { originalPlayer(); syncLyrics(); };
  const originalProgressUpdate = progressUpdate;
  progressUpdate = function () { originalProgressUpdate(); if (full) syncLyrics(); };

  const originalMenu = menu;
  menu = function (id) {
    originalMenu(id);
    const track = tracks[id];
    if (track.kind !== '示例') {
      const body = $('sheet').querySelector('.sheetBody');
      if (!track.lyrics && matchingLyrics(track)) body.insertAdjacentHTML('beforeend', item('reuseLrc:' + id, 'lyric', '使用资料库匹配的歌词'));
      body.insertAdjacentHTML('beforeend', item('lrc:' + id, 'lyric', track.lyrics ? '替换 LRC 歌词' : '导入 LRC 歌词'));
      if (track.lyrics) body.insertAdjacentHTML('beforeend', item('removeLrc:' + id, 'x', '移除歌词'));
    }
    if (track.kind === '本地') {
      const attach = document.createElement('button');
      attach.className = 'row hover menuItem';
      attach.textContent = track.url ? '重新关联本地音频' : '关联本地音频';
      attach.onclick = () => attachAudio(track);
      $('sheet').querySelector('.sheetBody').append(attach);
    }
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
      stopBili();
      quiet();
      serial++;
      audio.removeAttribute('src');
      audio.load();
      if (full) fold();
    }
    applyState(next);
    target = null;
    render();
    if (wasCurrent && wasPlaying && track.kind !== 'B 站' && song()?.kind === track.kind) {
      select(current);
    }
    toast('已从资料库删除「' + track.title + '」');
  }

  const originalImporter = importer;
  importer = function (local, keep) {
    originalImporter(local, keep);
    if (!local) return;
    const area = $('sheet').querySelector('.fileArea');
    area.insertAdjacentHTML('afterend', '<button class="pill" data-a="folder">选择文件夹</button>');
    $('sheet').querySelector('.notice span').textContent = '可以直接拖入音频或文件夹。歌曲按原路径播放，移动后可扫描新文件夹更新路径。';
  };

  let scanning = false;
  let scanned = [];
  let invalidURLs = [];
  let probe;
  let plan;
  function beginScan(retry) {
    if (scanning) return false;
    if (store.locked) {
      toast('资料库只读，请先恢复备份。');
      return false;
    }
    if (!retry) { scanned = []; invalidURLs = []; }
    scanning = true;
    sheet('查找本地音乐', '<p id="scanName" class="trunc">正在查找音频文件…</p>' +
      '<progress id="scanProgress" style="width:100%"></progress>',
      '<button class="pill" data-a="close">取消</button>', true);
    return true;
  }

  const originalClose = closeSheet;
  closeSheet = function () {
    if (scanning && $('scanProgress')) {
      window.museWindows.cancelScan();
      probe?.abort();
    }
    scanned = [];
    plan = null;
    originalClose();
  };

  window.museWindows.onProgress(({ count, total, name }) => {
    const bar = $('scanProgress');
    if (!bar) return;
    bar.max = total;
    bar.value = count;
    $('scanName').textContent = count + ' / ' + total + ' · ' + name;
  });

  function previewFiles() {
    draft = plan.candidates.map((file, index) => ({ ...file, artist: '本地音乐', kind: '本地',
      d: file.d, c: (index + 3) % 6, hint: '#' + (index + 1) }));
    scanned = [];
    plan = null;
    demoKind = 'files';
    pending = '本地精选';
    preview();
    $('sheet').querySelector('.hint').textContent = '按原路径播放，移动后可扫描新文件夹更新路径。';
  }

  function resetLocalPlayer() {
    serial++;
    quiet();
    audio.removeAttribute('src');
    audio.load();
  }

  async function relinkFiles() {
    const preview = plan;
    const selected = all('input[data-relink]:checked');
    if (!selected.length) return toast('请勾选需要更新的音频。');
    let resetCurrent = false;
    const updates = selected.map(row => plan.replacements[Number(row.dataset.relink)]);
    const files = updates.map(({ file }) => ({ url: file.url, digest: file.digest }));
    const valid = await window.museWindows.verifyScan(files).catch(() => false);
    if (plan !== preview) return;
    if (!valid) return toast('音频已变化或无法读取，请重新扫描。');
    const next = snapshot();
    next.tracks = tracks.slice();
    const moving = new Set(updates.map(update => update.original));
    const occupied = new Set(tracks.filter(t => t.kind === '本地' && t.url && !moving.has(t)).map(t => audioPath(t.url)));
    for (const { original, file, shared } of updates) {
      const reuse = shared && !original.url && original.digest === file.digest;
      if (!reuse && occupied.has(audioPath(file.url))) return toast('目标路径仍被占用，请同时勾选互换路径的歌曲。');
      if (tracks[original.id] !== original) return toast('歌曲已更改，请重新扫描。');
      if (original.id === current) resetCurrent = true;
      next.tracks[original.id] = { ...original, url: file.url, digest: file.digest, d: file.d || original.d };
    }
    if (resetCurrent) next.pos = 0;
    if (!persist(next)) return;
    if (resetCurrent) resetLocalPlayer();
    applyState(next);
    render();
    showScanResults(plan.failures);
    toast('已更新 ' + selected.length + ' 首歌曲的音频');
  }

  function showScanResults(failures) {
    plan = planAudioImport(tracks, scanned);
    plan.failures = failures;
    // Recompute after relinking. Other new files can be imported independently.
    const occupied = new Set(tracks.filter(t => t.kind === '本地' && t.url).map(t => audioPath(t.url)));
    const proposed = plan.candidates;
    plan.candidates = proposed.filter(file => !occupied.has(audioPath(file.url)));
    const waiting = proposed.length - plan.candidates.length;
    const { candidates, duplicates, replacements, ambiguous } = plan;
    if (!failures.length && candidates.length && !duplicates && !replacements.length && !ambiguous && !waiting) return previewFiles();
    const summary = '可导入 ' + candidates.length + ' 首，重复 ' + duplicates + ' 首，可更新 ' + replacements.length + ' 首，失败 ' + failures.length + ' 项。' +
      (waiting ? '另有 ' + waiting + ' 个文件的路径仍被占用，请先更新原曲目的关联。' : '') +
      (ambiguous ? '其中 ' + ambiguous + ' 个文件存在匹配冲突，可从歌曲菜单手动关联。' : '');
    const moves = replacements.map(({ original, file, reason }, i) =>
      '<label class="row gap"><input type="checkbox" data-relink="' + i + '">' +
      '<span style="overflow-wrap:anywhere">' + esc(reason) + ' · ' + esc(original.title) + ' · ' + esc(original.artist) + ' → ' + esc(decodeURI(file.url)) + '</span></label>').join('');
    const relink = moves ? '<p>请核对音频后勾选。更新会保留歌单、收藏和歌词。</p>' + moves +
      '<button class="pill" data-a="relinkFiles">更新所选音频</button>' : '';
    const names = failures.map(name => '<p class="trunc">' + esc(name) + '</p>').join('');
    const retry = failures.length ? '<button class="pill" data-a="retryFiles">重试失败项</button>' : '';
    const proceed = candidates.length ? '<button class="round primary" data-a="previewFiles">预览曲目</button>' : '';
    sheet('扫描结果', notice(summary) + names + relink, retry + proceed, true);
  }

  // Let Chromium verify the first decodable frame without playing or loading the full file.
  function durationOf(url, signal) {
    return new Promise(resolve => {
      const media = new Audio();
      const timer = setTimeout(failed, 8000);
      function finish(duration) {
        clearTimeout(timer);
        signal.removeEventListener('abort', failed);
        media.onloadeddata = media.onerror = null;
        media.removeAttribute('src');
        media.load();
        resolve(duration);
      }
      function failed() { finish(0); }
      signal.addEventListener('abort', failed);
      media.onloadeddata = () => finish(Number.isFinite(media.duration) ? media.duration : 0);
      media.onerror = failed;
      media.preload = 'auto';
      media.src = url;
    });
  }

  async function attachAudio(track) {
    if (!beginScan(false)) return;
    try {
      const result = await window.museWindows.scanAudio('attach');
      if (!result || !$('scanProgress')) return;
      const file = result.files[0];
      probe = new AbortController();
      const duration = file && await durationOf(file.url, probe.signal);
      if (probe.signal.aborted) return;
      if (!duration) return toast('所选音频无法播放。');
      if (tracks[track.id] !== track) return toast('曲目已变更，请重新选择。');
      const next = snapshot();
      next.tracks = tracks.slice();
      next.tracks[track.id] = { ...track, url: file.url, digest: file.digest, d: duration };
      if (track.id === current) next.pos = 0;
      if (!persist(next)) return;
      if (track.id === current) resetLocalPlayer();
      applyState(next);
      render();
      toast('已关联「' + track.title + '」');
    } catch { toast('关联音频失败，请重试。'); }
    finally {
      scanning = false;
      probe = null;
      if ($('scanProgress')) closeSheet();
    }
  }

  async function completeScan(result) {
    try {
      if (!$('scanProgress')) return;
      if (!result) { scanning = false; return closeSheet(); }
      probe = new AbortController();
      invalidURLs = [];
      const failures = [...result.failures];
      const bar = $('scanProgress');
      bar.max = result.files.length || 1;
      bar.value = 0;
      const signal = probe.signal;
      const pendingFiles = result.files.entries();
      const verified = new Array(result.files.length);
      async function verifyFiles() {
        for (const [index, file] of pendingFiles) {
          if (signal.aborted || !$('scanProgress')) return;
          $('scanName').textContent = '验证音频 · ' + file.title;
          const duration = await durationOf(file.url, signal);
          if (signal.aborted || !$('scanProgress')) return;
          if (duration > 0) verified[index] = { ...file, d: duration };
          else { invalidURLs.push(file.url); failures.push(file.title + ' · 无法解码'); }
          bar.value++;
        }
      }
      await Promise.all([verifyFiles(), verifyFiles(), verifyFiles()]);
      if (signal.aborted || !$('scanProgress')) return;
      for (const file of verified) if (file) scanned.push(file);
      showScanResults(failures);
    } finally { scanning = false; probe = null; }
  }

  async function scanFiles(source) {
    if (!beginScan(source === 'retry')) return;
    try { await completeScan(await window.museWindows.scanAudio(source, invalidURLs)); }
    catch {
      await completeScan(null);
      toast('读取文件失败，请重试。');
    }
  }

  window.museWindows.onDrop((phase, result) => {
    if (phase === 'start') {
      if ($('overlay').classList.contains('open') && !$('sheet').querySelector('.fileArea')) return false;
      return beginScan(false);
    }
    completeScan(result);
    if (phase === 'error') toast('读取文件失败，请重试。');
  });

  const originalAct = act;
  act = function (key) {
    const [command, value] = key.split(':');
    if (['all', 'random', 'hero'].includes(command)) {
      const available = playableQueue(command === 'hero' ? mixes[0].ids : visible);
      if (!available.length) return toast('暂无可播放的歌曲，请先关联本地音频。');
      shuffled = command === 'random';
      const first = shuffled ? Math.floor(Math.random() * available.length) : 0;
      return select(available[first], available);
    }
    if (command === 'later' && !playableQueue([Number(value)], current).length) {
      closeSheet();
      return toast(tracks[Number(value)]?.url ? '请先在设置中开启混合连播。' : '请先关联本地音频。');
    }
    if (command === 'captionLogin' || command === 'captionRetry') {
      loadCaptions(song(), command === 'captionLogin');
      $('lines').innerHTML = lyricText();
      return;
    }
    if (command === 'lrc') return pickLyrics(tracks[Number(value)]);
    if (command === 'matchLrc') return pickLyrics();
    if (command === 'reuseLrc') {
      const track = tracks[Number(value)];
      const match = matchingLyrics(track);
      if (match && !track.lyrics && saveLyrics(new Map([[track, match]]))) toast('已使用资料库歌词');
      return;
    }
    if (command === 'removeLrc') {
      const track = tracks[Number(value)];
      return sheet('从这首歌移除歌词？', info(track), foot('clearLrc:' + value, '移除歌词'), true);
    }
    if (command === 'clearLrc') return saveLyrics(new Map([[tracks[Number(value)], null]]));
    if (command === 'seekLrc') {
      const line = currentLines()?.[Number(value)];
      if (line && line.milliseconds < song().d * 1000) seek(line.milliseconds / 1000);
      return;
    }
    if (key.startsWith('deleteTrack:')) return deleteTrack(Number(key.split(':')[1]));
    if (key === 'browse') return scanFiles('files');
    if (key === 'folder') return scanFiles('folder');
    if (key === 'retryFiles') return scanFiles('retry');
    if (key === 'relinkFiles') return relinkFiles();
    if (key === 'previewFiles') return previewFiles();
    const edit = ['heart', 'create', 'put', 'pickOne', 'remove'].includes(command);
    if (edit && store.locked) return toast('资料库只读，请先恢复备份。');
    const before = edit ? structuredClone(snapshot()) : null;
    const result = originalAct(key);
    if (edit && !persist(snapshot())) {
      applyState(before);
      if (page.startsWith('mix:') && !mixes[mixNo()]) go('home');
      else render();
    } else if (['later', 'shuffle', 'repeat', 'toggle'].includes(command)) checkpoint();
    return result;
  };
  function exportArchive() {
    const next = snapshot();
    const assignID = item => item.archiveID ? item : { ...item, archiveID: crypto.randomUUID() };
    next.mixes = mixes.map(assignID);
    next.tracks = tracks.map(assignID);
    if (mixes.some(list => !list.archiveID) || tracks.some(t => !t.archiveID)) {
      if (!persist(next)) return null;
      applyState(next);
    }
    return exportLibrary(next);
  }

  function recoverLibrary(next) {
    if (!store.recover(next)) return toast('恢复失败，请检查备份和磁盘空间。');
    recovering = true;
    location.reload();
  }

  async function importArchive() {
    try {
      const result = await window.museWindows.importBackup();
      if (!result) return;
      const { archive, verified } = result;
      const base = store.locked ? emptyLibrary() : snapshot();
      const { next, added, duplicates, missing, linked, fingerprints, enriched } = mergeArchive(base, archive, validLyrics, new Map(verified));
      const summary = '新增 ' + added + ' 首，重复 ' + duplicates + ' 首，待关联音频 ' + missing + ' 首。' +
        (fingerprints ? '已补全 ' + fingerprints + ' 首歌曲的音频指纹。' : '') +
        (enriched ? '已合并 ' + enriched + ' 首歌曲的信息。' : '');
      if (store.locked) {
        if (confirm(summary + '保留损坏的清单并从此备份恢复？')) recoverLibrary(next);
        return;
      }
      if (added || linked || fingerprints || enriched || next.mixes.length > mixes.length) {
        if (!persist(next)) return;
        applyState(next);
        render();
      }
      toast(summary);
    } catch {
      toast('备份格式或曲目无效，请检查文件。');
    }
  }
  const modeKey = 'muse-bili-source';
  const qualityKey = 'muse-bili-quality';
  const mode = () => localStorage.getItem(modeKey) || 'preferAudio';
  const quality = () => localStorage.getItem(qualityKey) || 'best';
  const updatesKey = 'muse-update-checks';
  let availableRelease;
  let checking = false;
  async function checkUpdates(automatic) {
    if (checking) return;
    checking = true;
    if ($('checkUpdates')) $('checkUpdates').disabled = true;
    try {
      const { current, releases } = await window.museWindows.updates();
      availableRelease = newestRelease(current, releases);
      if (availableRelease) {
        if ($('checkUpdates')) about();
        toast('Muse ' + availableRelease + ' 已发布，前往「关于与设置」查看。');
      } else if (!automatic) toast('当前已是最新版本。');
    } catch { if (!automatic) toast('暂时无法检查更新，请稍后重试。'); }
    finally {
      checking = false;
      if ($('checkUpdates')) $('checkUpdates').disabled = false;
    }
  }
  about = function () {
    sheet('播放与资料库',
      '<label class="row gap"><input type="checkbox" id="mixedPlayback">本地音乐与 B 站混合连播</label>' +
      '<p>下次选歌时按列表顺序混合排队。播放 B 站曲目需要联网。</p>' +
      '<label class="label" for="sourceMode">B 站播放来源</label>' +
      '<select class="field" id="sourceMode"><option value="preferAudio">优先纯音频</option>' +
      '<option value="audioOnly">仅纯音频</option><option value="video">官方视频</option></select>' +
      '<label class="label" for="qualityMode">纯音频音质</label>' +
      '<select class="field" id="qualityMode"><option value="best">最高可用音质</option>' +
      '<option value="standard">标准音质</option><option value="saving">省流音质</option></select>' +
      notice('下次加载时生效。优先纯音频在开播前无法加载音轨时会转为视频。仅纯音频可避免视频流量。') +
      '<label class="label" for="sleepTimer">睡眠定时</label>' +
      '<select class="field" id="sleepTimer"><option value="off">关闭</option>' +
      '<option value="15">15 分钟</option><option value="30">30 分钟</option>' +
      '<option value="60">60 分钟</option><option value="end">本曲结束后停止</option></select>' +
      item('matchLrc', 'lyric', '批量匹配 LRC 歌词') +
      '<div class="row gap"><button class="pill" id="windowsExport">导出资料库</button>' +
      '<button class="pill" id="windowsImport">导入 Muse 备份</button></div>' +
      '<label class="row gap"><input type="checkbox" id="automaticChecks">启动时自动检查 GitHub 更新</label>' +
      '<button class="pill" id="checkUpdates">检查更新</button>' +
      (availableRelease ? '<button class="pill" id="getUpdate">下载 ' + esc(availableRelease) + '</button>' : '') +
      '<label class="label" for="backupVersion">本机自动备份</label><select class="field" id="backupVersion"></select>' +
      '<button class="pill" id="restorePrevious">恢复所选版本</button>' +
      (store.locked ? '<button class="pill" id="rebuild">保留损坏清单并新建资料库</button>' : ''));
    $('mixedPlayback').checked = mixedPlayback();
    $('mixedPlayback').onchange = event => {
      localStorage.setItem('muse-mixed-playback', event.target.checked ? '1' : '0');
      if (!event.target.checked && current !== null) {
        order = playableQueue(order, current);
        checkpoint();
      }
    };
    $('automaticChecks').checked = localStorage.getItem(updatesKey) === '1';
    $('automaticChecks').onchange = event => localStorage.setItem(updatesKey, event.target.checked ? '1' : '0');
    $('checkUpdates').onclick = () => checkUpdates(false);
    if ($('getUpdate')) $('getUpdate').onclick = () => window.open('https://github.com/smileshy0104/Muse/releases/tag/' + availableRelease, '_blank', 'noopener');
    if (store.locked) {
      $('windowsExport').disabled = true;
      $('rebuild').onclick = () => {
        if (confirm('保存损坏的清单并从空资料库开始？')) recoverLibrary(emptyLibrary());
      };
    }
    if (sleepDeadline) {
      const label = new Date(sleepDeadline).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
      $('sleepTimer').add(new Option('将在 ' + label + ' 停止', 'active'), 0);
      $('sleepTimer').value = 'active';
    } else $('sleepTimer').value = sleepAtEnd ? 'end' : 'off';
    $('sleepTimer').onchange = event => {
      setSleepTimer(event.target.value);
      about();
    };
    const backups = store.backupOptions();
    const versions = $('backupVersion');
    for (const backup of backups) {
      const label = ['上一版', '2 次修改前', '3 次修改前'][backup.index];
      versions.add(new Option(label + ' · ' + backup.mixes + ' 个歌单 · ' + backup.tracks + ' 首', backup.index));
    }
    if (!backups.length) versions.add(new Option('暂无可用备份'));
    versions.disabled = $('restorePrevious').disabled = !backups.length;
    $('restorePrevious').onclick = () => {
      const backup = backups[versions.selectedIndex];
      if (!backup || !confirm('将当前资料库替换为「' + versions.selectedOptions[0].text + '」并重新加载播放器？')) return;
      if (store.recover(null, backup.index, backup.revision)) {
        recovering = true;
        location.reload();
      } else toast('恢复失败，请重新打开设置并检查磁盘空间。');
    };
    $('sourceMode').value = mode();
    $('qualityMode').value = quality();
    $('qualityMode').disabled = mode() === 'video';
    $('sourceMode').onchange = event => {
      localStorage.setItem(modeKey, event.target.value);
      $('qualityMode').disabled = mode() === 'video';
    };
    $('qualityMode').onchange = event => localStorage.setItem(qualityKey, event.target.value);
    $('windowsExport').onclick = async () => {
      const archive = exportArchive();
      if (archive) toast(await window.museWindows.exportBackup(archive) ? '资料库已导出' : '导出已取消或失败');
    };
    $('windowsImport').onclick = importArchive;
  };
  window.museWindows.onCommand(command => act(command));

  let recovering = false;
  let sleepDeadline = 0;
  let sleepAtEnd = false;
  let sleepTimeout;
  function setSleepTimer(choice) {
    clearTimeout(sleepTimeout);
    sleepDeadline = 0;
    sleepAtEnd = choice === 'end';
    if (!['15', '30', '60'].includes(choice)) return;
    const delay = Number(choice) * 60000;
    sleepDeadline = Date.now() + delay;
    sleepTimeout = setTimeout(stopForSleep, delay);
  }

  function stopForSleep() {
    setSleepTimer('off');
    if (song()?.kind === 'B 站') {
      stopBili();
      running = false;
      dock();
    } else {
      pause();
      if (song()?.d && pos >= song().d) pos = 0;
    }
    checkpoint();
    if ($('sleepTimer')) about();
    toast('睡眠定时已结束');
  }

  const originalSkip = skip;
  skip = function (direction, ended = false) {
    if (ended && sleepAtEnd) return stopForSleep();
    if (ended && !repeat && !shuffled && mixedPlayback() && order.indexOf(current) === order.length - 1) {
      quiet();
      pos = 0;
      dock();
      checkpoint();
      return;
    }
    originalSkip(direction, ended);
  };
  audio.onended = () => {
    if (running && song()?.kind === '本地' && audio.getAttribute('src') === song().url && audio.ended) skip(1, true);
  };

  let session = 0;
  function stopBili() {
    session++;
    dragging = false;
    biliAudio?.stop();
    biliAudio = null;
    if (document.querySelector('.biliFrame')) closeSheet();
  }

  function videoPlayer(track, options, fallback) {
    const query = options.id.startsWith('BV') ? 'bvid=' + options.id : 'aid=' + options.id.slice(2);
    const url = 'https://player.bilibili.com/player.html?' + query + '&p=' + options.page +
      '&t=' + Math.floor(options.start + pos) + '&autoplay=1&danmaku=0';
    sheet(fallback ? '纯音频不可用，已切换到视频' : 'B 站视频', info(track) +
      '<iframe class="biliFrame" style="width:100%;aspect-ratio:16/9;border:0" src="' + url +
      '" allow="autoplay; fullscreen" allowfullscreen></iframe>');
  }

  window.addEventListener('message', event => {
    const frame = document.querySelector('.biliFrame');
    if (!frame || event.source !== frame.contentWindow || event.origin !== 'https://player.bilibili.com') return;
    let message = event.data;
    if (typeof message === 'string') {
      try { message = JSON.parse(message); } catch { return; }
    }
    if (message?.event === 'ended') return finishOnlineTrack();
    const seconds = Number(message?.currentTime ?? message?.data?.currentTime);
    if (!Number.isFinite(seconds) || !song()) return;
    if (song().end && seconds >= song().end) return finishOnlineTrack();
    pos = Math.max(0, seconds - Number(song().start || 0));
    song().d = Math.max(song().d || 0, pos);
    progressUpdate();
  });

  function finishOnlineTrack() {
    running = false;
    pos = 0;
    if (sleepAtEnd) return stopForSleep();
    if (repeat || shuffled || order.indexOf(current) + 1 < order.length) return skip(1, true);
    stopBili();
    dock();
    checkpoint();
  }

  function unavailable(options) {
    if (session !== options.session) return;
    stopBili();
    running = false;
    dock();
    if (options.mode === 'preferAudio' && mode() !== 'audioOnly' && !options.started) videoPlayer(song(), options, true);
    else toast('纯音频不可用，请点击播放重试或更换播放来源。');
  }

  function onAudio(event, options) {
    if (event.session !== session || !song()) return;
    switch (event.event) {
      case 'progress':
        pos = event.elapsed;
        song().d = event.duration;
        if (!dragging) progressUpdate();
        return;
      case 'playing':
      case 'paused':
        options.started = true;
        if (running === (event.event === 'playing')) return;
        running = event.event === 'playing';
        dragging = false;
        dock();
        checkpoint();
        break;
      case 'ended': return finishOnlineTrack();
      case 'error': unavailable(options); break;
    }
  }

  const originalSource = source;
  source = async function (id) {
    if (biliAudio) { biliAudio.play(); return; }
    const token = ++session;
    const track = tracks[id];
    const selected = mode();
    if (!URL.canParse(track.url)) return toast('链接无效，请检查曲目信息。');
    let url = new URL(track.url);
    if (url.hostname === 'b23.tv') {
      const target = await window.museWindows.resolveShort(url.href).catch(() => null);
      if (token !== session) return;
      if (target) url = new URL(target);
    }
    const match = url.pathname.match(/^\/video\/(BV[A-Za-z0-9]{10}|av\d+)\/?$/);
    if (!match) {
      if (selected === 'audioOnly') toast('无法解析音频，请使用完整的 B 站链接。');
      else originalSource(id);
      return;
    }
    const start = Number(track.start || url.searchParams.get('t') || 0);
    const page = Number(url.searchParams.get('p') || track.p || 1);
    if (!Number.isSafeInteger(start) || start < 0 || !Number.isSafeInteger(page) || page < 1) return;
    const end = Number.isFinite(track.end) && track.end > start ? track.end : null;
    const options = {
      id: match[1], page, start, end, session: token,
      mode: selected, quality: quality(), elapsed: pos, autoplay: true, muted: !volume, volume
    };
    if (selected === 'video') { videoPlayer(track, options, false); return; }
    try {
      biliAudio = createBiliAudio(options, window.museWindows.readAudio, event => onAudio(event, options));
    } catch { unavailable(options); }
  };
  save = function () {
    const name = $('mixName').value.trim() || pending;
    const next = snapshot();
    next.tracks = tracks.slice();
    const selected = [];
    for (const [index, row] of all('.checkRow').entries()) {
      if (!row.querySelector('.choice').checked) continue;
      const track = draft[index];
      const id = next.tracks.length;
      const title = row.querySelector('.nameField').value.trim() || track.title;
      const artist = row.querySelector('.artistField').value.trim() || track.artist;
      next.tracks.push({ ...track, title, artist, album: name, id });
      selected.push(id);
    }
    if (!selected.length) return toast('请至少选择一首歌曲');
    const tag = demoKind === 'files' ? '本地音乐' : demoKind === 'real' ? 'B 站链接' : '导入示例';
    next.mixes = [...mixes, { name, c: next.tracks[selected[0]].c, tag, ids: selected }];
    if (!persist(next)) return;
    applyState(next);
    draft = [];
    closeSheet();
    go('mix:' + (mixes.length - 1));
    toast('已将 ' + selected.length + ' 首歌曲加入「' + name + '」');
  };

  const saved = store.restore();
  if (saved) applyState(saved);
  if (localStorage.getItem(updatesKey) === '1') checkUpdates(true);
  setInterval(() => { if (running && !recovering) checkpoint(); }, 3000);
  window.addEventListener('beforeunload', () => { if (!recovering) checkpoint(); });
  render();
}());
