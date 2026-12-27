// Shared by the local WebKit document and Electron. Transport stays in the
// host so the renderer needs neither cookies nor a persistent media URL.
function createBiliAudio(options, read, notify) {
  const audio = document.createElement('audio');
  audio.disableRemotePlayback = true;
  document.body.append(audio);
  let { session, start, end, autoplay } = options;
  let media, buffer, objectURL, stream;
  let segments = [];
  let duration = 0;
  let disposed = false;
  let busy = false;
  let finished = false;
  let ready = false;
  let timer, stallTimer, lastSegment;
  function watchBuffering() {
    clearTimeout(stallTimer);
    stallTimer = setTimeout(fail, 18000);
  }
  const report = (event, extra = {}) => {
    if (!disposed) notify({ event, session, volume: audio.volume, muted: audio.muted, ...extra });
  };
  const limit = () => Math.min(end ?? duration, duration);
  const length = () => Math.max(0, limit() - start);
  const elapsed = () => Math.min(length(), Math.max(0, audio.currentTime - start));

  function stop() {
    if (disposed) return;
    disposed = true;
    clearInterval(timer);
    clearTimeout(stallTimer);
    audio.pause();
    audio.removeAttribute('src');
    audio.load();
    audio.remove();
    if (objectURL) URL.revokeObjectURL(objectURL);
  }

  function fail() {
    if (disposed) return;
    report('error', { elapsed: elapsed() });
    stop();
  }

  async function metadata(url) {
    let response;
    try {
      response = await read(url);
    } catch {
      // One delayed retry for transport failure, never for a rejected API response.
      if (disposed) throw Error('cancelled');
      await new Promise(resolve => setTimeout(resolve, 800));
      if (disposed) throw Error('cancelled');
      response = await read(url);
    }
    const result = JSON.parse(response);
    if (disposed || result.code !== 0 || !result.data) throw Error('metadata');
    return result.data;
  }

  async function resolve() {
    const { id, page, quality } = options;
    const query = id.startsWith('av') ? 'aid=' + id.slice(2) : 'bvid=' + id;
    const api = 'https://api.bilibili.com/x/';
    const info = await metadata(api + 'web-interface/view?' + query);
    const part = info.pages.find(item => item.page === page);
    if (!Number.isSafeInteger(part?.cid) || part.cid <= 0) throw Error('page');
    const result = await metadata(api + 'player/playurl?' + query + '&cid=' + part.cid + '&fnval=16');
    const candidates = (result.dash?.audio ?? []).filter(item =>
      (item.mimeType ?? item.mime_type) === 'audio/mp4' && /^mp4a\.40\.(2|5|29)$/.test(item.codecs) &&
      Number.isFinite(item.bandwidth) && item.bandwidth > 0 &&
      media.constructor.isTypeSupported('audio/mp4; codecs="' + item.codecs + '"'));
    candidates.sort((a, b) => a.bandwidth - b.bandwidth || a.id - b.id);
    const best = quality === 'saving' ? candidates[0] : quality === 'standard'
      ? candidates.find(item => item.id === 30232) ?? candidates[0] : candidates.at(-1);
    if (!best) throw Error('audio');
    const range = best.SegmentBase?.indexRange ?? best.segment_base?.index_range;
    if (!/^\d+-\d+$/.test(range)) throw Error('index');
    const [index, last] = range.split('-').map(Number);
    if (!index || index >= last || last >= 1048576) throw Error('range');
    return { index, last, id: best.id, codec: best.codecs, bandwidth: best.bandwidth,
      urls: [best.baseUrl ?? best.base_url, ...(best.backupUrl ?? best.backup_url ?? [])].filter(Boolean) };
  }

  async function bytes(first, last, refreshed = false) {
    for (const url of stream.urls) {
      if (disposed) throw Error('cancelled');
      try {
        const encoded = await read(url, first, last);
        const raw = atob(encoded);
        if (raw.length !== last - first + 1) throw Error('incomplete');
        const data = new Uint8Array(raw.length);
        for (let i = 0; i < raw.length; i++) data[i] = raw.charCodeAt(i);
        return data;
      } catch { /* Try the next URL for this representation. */ }
    }
    if (refreshed || disposed) throw Error('unavailable');
    // Allow a later segment to refresh independently on long recordings.
    const fresh = await resolve();
    if (fresh.id !== stream.id || fresh.index !== stream.index || fresh.last !== stream.last ||
        fresh.codec !== stream.codec) throw Error('changed');
    stream = fresh;
    return bytes(first, last, true);
  }

  // ISO BMFF sidx v0/v1: map time to byte ranges without fetching earlier songs.
  function parseIndex(header) {
    const view = new DataView(header.buffer, stream.index);
    const size = view.getUint32(0);
    const version = view.getUint8(8);
    const scale = view.getUint32(16);
    if (view.getUint32(4) !== 0x73696478 || size !== view.byteLength || version > 1 || !scale) throw Error('sidx');
    const firstOffset = version ? Number(view.getBigUint64(28)) : view.getUint32(24);
    let offset = stream.last + 1 + firstOffset;
    let cursor = version ? 40 : 32;
    const count = view.getUint16(cursor - 2);
    if (!count || cursor + count * 12 > size) throw Error('references');
    let ticks = 0;
    for (let i = 0; i < count; i++, cursor += 12) {
      const length = view.getUint32(cursor);
      const span = view.getUint32(cursor + 4);
      if (!length || length > 1048576 || !span || !Number.isSafeInteger(offset + length)) throw Error('invalid segment');
      ticks += span;
      segments.push({ first: offset, last: offset + length - 1, until: ticks / scale });
      offset += length;
    }
    duration = ticks / scale;
    if (!length()) throw Error('offset');
  }

  function append(data) {
    return new Promise(resolve => {
      buffer.addEventListener('updateend', resolve, { once: true });
      buffer.appendBuffer(data);
    });
  }

  async function loadSegment() {
    const now = Math.max(audio.currentTime, start);
    let edge = now;
    const ranges = buffer.buffered;
    for (let i = 0; i < ranges.length; i++) {
      if (ranges.start(i) <= now + 0.04 && ranges.end(i) > now) edge = ranges.end(i);
    }
    if (edge > now && edge >= duration - 0.04) {
      if (media.readyState === 'open') media.endOfStream();
      return;
    }
    // Chromium may stall just before a cut if it coincides with a fragment boundary.
    if (edge >= limit() + 0.5) return;
    if (edge - now >= (audio.paused ? 0.1 : 12)) return;
    if (now > 60 && ranges.length && ranges.start(0) < now - 60) {
      buffer.remove(0, now - 30);
      return;
    }
    const part = segments.find(item => item.until > edge + (edge > now ? 0.04 : 0));
    if (!part) return;
    // A malformed or discontinuous fragment must not cause a download loop.
    if (lastSegment === part) throw Error('no buffer progress');
    lastSegment = part;
    const token = session;
    let data;
    try {
      data = await bytes(part.first, part.last);
    } catch (error) {
      if (token !== session || lastSegment !== part) return;
      throw error;
    }
    if (!disposed) await append(data);
  }

  async function fill() {
    if (disposed || !ready || busy || buffer.updating || finished) return;
    busy = true;
    try { await loadSegment(); }
    catch { fail(); }
    finally { busy = false; }
  }

  function progress(seekRequest) {
    report('progress', { elapsed: elapsed(), duration: length(), seekRequest: seekRequest ?? null });
  }
  function checkPosition() {
    if (!ready || disposed || finished || audio.seeking) return;
    // AAC frame rounding can leave the buffered end a few ms before a chapter cut.
    if (audio.ended || (!audio.paused && audio.currentTime >= limit() - 0.04)) {
      finished = true;
      clearTimeout(stallTimer);
      audio.pause();
      report('progress', { elapsed: length(), duration: length() });
      report('ended');
    } else progress();
  }
  function seek(seconds, request, token) {
    if (!ready || disposed || session !== token || !Number.isFinite(seconds)) return false;
    finished = false;
    lastSegment = null;
    if (!audio.paused) watchBuffering();
    const target = Math.max(0, Math.min(seconds, length() - 0.05));
    audio.currentTime = start + target;
    report('progress', { elapsed: target, duration: length(), seekRequest: request ?? null });
    fill();
    return true;
  }
  function play() {
    if (finished) seek(0, null, session);
    autoplay = true;
    const token = session;
    if (ready && audio.readyState < 3) watchBuffering();
    if (ready) audio.play().catch(error => {
      if (disposed || finished || !autoplay || token !== session) return;
      if (error.name === 'NotAllowedError') {
        clearTimeout(stallTimer);
        report('paused', { blocked: true });
      }
      else if (error.name !== 'AbortError') fail();
    });
  }
  function retryPlay(token) {
    if (!disposed && !finished && autoplay && token === session && audio.paused) play();
  }
  function pause() {
    autoplay = false;
    audio.pause();
  }
  function setAudio(muted, volume) {
    audio.muted = muted;
    try { audio.volume = volume; } catch { /* System volume only. */ }
    report('volume');
  }
  function chapter(offset, boundary, token) {
    if (disposed || !ready || offset >= duration) return false;
    session = token;
    start = offset;
    end = boundary;
    seek(0, null, session);
    play();
    return true;
  }

  async function open() {
    stream = await resolve();
    const header = await bytes(0, stream.last);
    if (disposed) return;
    parseIndex(header);
    buffer = media.addSourceBuffer('audio/mp4; codecs="' + stream.codec + '"');
    buffer.onerror = fail;
    await append(header.subarray(0, stream.index));
    if (disposed) return;
    media.duration = duration;
    clearTimeout(stallTimer);
    ready = true;
    setAudio(options.muted, options.volume);
    report('ready', { bandwidth: stream.bandwidth });
    seek(options.elapsed ?? 0, null, session);
    if (autoplay) play();
    else report('paused');
    timer = setInterval(fill, 250);
  }

  audio.onerror = fail;
  function playing() {
    if (finished || audio.paused || audio.seeking || audio.readyState < 3) return;
    clearTimeout(stallTimer);
    report('playing');
  }
  audio.onplaying = playing;
  audio.onpause = () => {
    if (!finished && audio.paused && !audio.ended) {
      clearTimeout(stallTimer);
      report('paused');
    }
  };
  audio.onwaiting = () => {
    checkPosition();
    if (!audio.paused && !finished) {
      watchBuffering();
      report('waiting');
    }
  };
  audio.ontimeupdate = checkPosition;
  audio.onended = checkPosition;
  audio.onseeked = () => {
    checkPosition();
    if (audio.paused && !finished) report('paused');
    else playing();
  };
  audio.onvolumechange = () => report('volume');
  const Source = window.MediaSource ?? window.ManagedMediaSource;
  if (!Source) throw Error('MediaSource unavailable');
  media = new Source();
  media.addEventListener('sourceopen', () => open().catch(fail), { once: true });
  objectURL = URL.createObjectURL(media);
  audio.src = objectURL;
  watchBuffering();
  return { stop, play, pause, retryPlay, setAudio, seek, chapter, toggle: () => audio.paused ? play() : pause() };
}
