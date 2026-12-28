// Run with node --test Scripts/WindowsChecks.cjs. All files and storage are isolated.
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const vm = require('node:vm');
const { webcrypto } = require('node:crypto');
const { scanAudio, verifyLocalAudio, verifyScan } = require('../Windows/audio-import.cjs');

const library = { crypto: webcrypto, URL };
vm.runInNewContext(fs.readFileSync(require.resolve('../Windows/library.js'), 'utf8'), library);
const { createLibraryStore, mergeArchive } = library;
const state = { tracks: [], mixes: [{ name: '歌单', ids: [] }], order: [], recent: [], favorites: [], current: null, pos: 0 };
const video = { title: '演唱会', source: { video: { _0: 'https://www.bilibili.com/video/BV1GJ411x7h7/?p=1&t=10', start: 10 } } };
const archive = { format: 'Muse', version: 1, playlists: [{ name: '歌单', tracks: [video] }] };

function fixture() {
  const entries = new Map();
  const messages = [];
  const storage = {
    getItem: key => entries.get(key) ?? null,
    removeItem: key => entries.delete(key),
    setItem: (key, value) => entries.set(key, value)
  };
  const open = () => createLibraryStore(storage, message => messages.push(message));
  const store = open();
  assert.ok(store.persist(state));
  const key = entries.keys().next().value;
  return { open, store, entries, messages, key, storage };
}

test('共享歌曲与自有歌曲交错时保留顺序，兼容旧文件并拒绝错误顺序', () => {
  const tracks = ['甲', '乙', '丙'].map((title, id) => ({ title, id, kind: '本地', archiveID: webcrypto.randomUUID() }));
  const mixes = [[0, 1], [1, 2, 0]].map((ids, i) => ({ ids, name: '列表' + i, archiveID: webcrypto.randomUUID() }));
  const backup = library.exportLibrary({ ...state, tracks, mixes });
  const empty = { ...state, mixes: [] };
  const list = backup.playlists[1];
  list.trackOrder = list.trackOrder.map(id => id.toUpperCase());
  const first = mergeArchive(empty, backup, () => false).next;
  assert.deepEqual([...first.mixes[1].ids], [1, 2, 0]);
  assert.deepEqual(mergeArchive(first, backup, () => false).next.mixes, first.mixes);
  backup.playlists.reverse();
  const reversed = mergeArchive(empty, backup, () => false).next;
  assert.equal(reversed.mixes[0].ids.map(id => reversed.tracks[id].title).join(''), '乙丙甲');
  list.trackOrder[0] = list.trackOrder[1];
  assert.throws(() => mergeArchive(first, backup, () => false), /顺序/);
  list.trackOrder.pop();
  assert.throws(() => mergeArchive(first, backup, () => false), /顺序/);
  assert.deepEqual([...first.mixes[1].ids], [1, 2, 0]);
  delete list.trackOrder;
  backup.playlists.reverse();
  assert.deepEqual([...mergeArchive(empty, backup, () => false).next.mixes[1].ids], [2, 1, 0]);
  delete list.tracks[0].id;
  assert.deepEqual([...mergeArchive(empty, backup, () => false).next.mixes[1].ids], [2, 1, 0]);
});

test('连续导出未归类歌曲保持同一个歌单，保留同名自建歌单和新增歌曲', () => {
  const track = { id: 0, kind: '本地', title: '甲', archiveID: webcrypto.randomUUID() };
  const custom = { ids: [], name: '未归类歌曲', archiveID: webcrypto.randomUUID() };
  const source = { ...state, tracks: [track], mixes: [custom] };
  const first = mergeArchive({ ...state, mixes: [] }, library.exportLibrary(source), () => false).next;
  const second = mergeArchive(first, library.exportLibrary(source), () => false).next;
  assert.equal(second.mixes.length, 2);
  second.tracks.push({ ...track, id: 1, title: '乙', archiveID: webcrypto.randomUUID() });
  const again = library.exportLibrary(second);
  assert.equal(again.playlists.length, 2);
  assert.equal(again.playlists[1].tracks.length, 2);
  assert.equal(mergeArchive(first, again, () => false).added, 1);
});

test('新版备份给未关联的旧曲目补全指纹，重命名后可找回', () => {
  const track = { id: 0, kind: '本地', title: '旧名', archiveID: webcrypto.randomUUID() };
  const source = { ...state, tracks: [track], mixes: [{ ids: [0], name: '歌单', archiveID: webcrypto.randomUUID() }] };
  const old = mergeArchive(state, library.exportLibrary(source), () => false).next;
  track.digest = 'a'.repeat(64);
  const backup = library.exportLibrary(source);
  const { next, fingerprints, added } = mergeArchive(old, backup, () => false);
  assert.equal(fingerprints, 1);
  assert.equal(added, 0);
  assert.equal(old.tracks[0].digest, undefined);
  const file = { url: 'file:///E:/new.wav', title: '新名', digest: track.digest };
  assert.equal(library.planAudioImport(next.tracks, [file]).replacements.length, 1);
  assert.equal(mergeArchive(next, backup, () => false).fingerprints, 0);
  old.tracks[0].url = file.url;
  assert.equal(mergeArchive(old, backup, () => false).fingerprints, 0);
});

test('恢复另一设备的同一音频时复用本机文件，保留共享歌曲和空专辑', () => {
  const id = () => webcrypto.randomUUID();
  const local = { id: 0, kind: '本地', title: '本机', artist: 'Muse', archiveID: id(), digest: 'c'.repeat(64), url: 'file:///D:/local.wav' };
  const lyrics = { lines: [{ milliseconds: 0, text: '测试' }] };
  const source = { ...state, favorites: [0], tracks: [{ ...local, archiveID: id(), title: '另一设备', lyrics }],
    mixes: ['通勤', '夜晚'].map(name => ({ ids: [0], name, archiveID: id() })) };
  const backup = library.exportLibrary(source);
  const base = { ...state, tracks: [local], mixes: [] };
  const result = mergeArchive(base, backup, () => true);
  assert.equal(result.next.tracks[0].lyrics, lyrics);
  assert.equal(result.next.favorites[0], 0);
  assert.equal(base.favorites.length, 0);
  assert.equal(base.tracks[0].lyrics, undefined);
  assert.equal(result.added + result.missing, 0);
  assert.equal(result.next.tracks[0].url, local.url);
  assert.equal(result.next.tracks[0].title, '本机');
  assert.ok(result.next.mixes.every(list => list.ids.length === 1 && list.ids[0] === 0));
  assert.equal(mergeArchive(result.next, backup, () => false).linked, 0);
  const restored = mergeArchive({ ...state, mixes: [] }, backup, () => false).next;
  assert.equal(library.exportLibrary(restored).playlists[0].tracks[0].album, null);
  const ambiguous = { ...base, tracks: [local, { ...local, id: 1, archiveID: id() }] };
  assert.equal(mergeArchive(ambiguous, backup, () => false).missing, 1);
});

test('保存失败时资料库和内存都保留原状态', () => {
  const { storage, store, open, messages, key } = fixture();
  assert.ok(store.persist({ ...state, pos: 6 }));
  const prior = storage.getItem(key + '-previous');
  const write = storage.setItem;
  storage.setItem = (name, value) => {
    if (name === key) throw Error('No space');
    write(name, value);
  };
  const plan = mergeArchive(state, archive, () => false);
  assert.equal(store.persist(plan.next), false);
  assert.equal(state.tracks.length, 0);
  assert.equal(state.mixes[0].ids.length, 0);
  assert.equal(open().restore().tracks.length, 0);
  assert.equal(storage.getItem(key + '-previous'), prior);
  assert.match(messages.at(-1), /保存失败/);
});

test('相同内容移动路径可更新原曲目，同名不同内容保留，旧版路径兼容', () => {
  const old = { kind: '本地', id: 0, title: '歌曲', url: 'file:///C:/音乐/song.mp3', digest: 'a' };
  const moved = { title: '歌曲', url: 'file:///D:/song.mp3', digest: 'a' };
  const other = { title: '歌曲', url: 'file:///E:/song.mp3', digest: 'b' };
  const plan = library.planAudioImport([old], [moved, other, moved]);
  assert.equal(plan.duplicates, 1);
  assert.equal(plan.candidates.length, 1);
  assert.equal(plan.candidates[0], other);
  assert.equal(plan.replacements[0].original, old);
  assert.equal(plan.replacements[0].file, moved);
  const legacy = { ...old, digest: undefined };
  const samePath = { ...moved, url: encodeURI(old.url) };
  assert.equal(library.planAudioImport([legacy], [samePath]).duplicates, 1);
});

test('同路径更新和同名冲突不依赖扫描顺序，恢复后优先按内容匹配', () => {
  const track = { id: 0, kind: '本地', artist: '甲', title: '雨', url: 'file:///D:/rain.wav', digest: 'a'.repeat(64) };
  const changed = { url: track.url, title: '雨', digest: 'b'.repeat(64) };
  const other = { url: 'file:///E:/rain.wav', title: '雨', digest: 'c'.repeat(64) };
  const update = library.planAudioImport([track], [changed]);
  assert.equal(update.replacements[0].original, track);
  assert.equal(update.duplicates, 0);
  const pending = { ...track, url: '', digest: undefined };
  for (const files of [[changed, other], [other, changed]]) {
    const conflict = library.planAudioImport([pending], files);
    assert.equal(conflict.ambiguous, 2);
    assert.equal(conflict.candidates.length, 2);
    assert.equal(conflict.replacements.length, 0);
  }
  const pair = library.planAudioImport([pending, { ...pending, id: 1 }], [other]);
  assert.equal(pair.ambiguous, 1);
  assert.equal(pair.replacements.length, 0);
  const backup = library.exportLibrary({ ...state, tracks: [track], mixes: [{ name: '歌单', ids: [0] }] });
  const restored = mergeArchive(state, backup, () => false).next;
  assert.equal(restored.tracks[0].digest, track.digest);
  const renamed = { ...other, title: '重命名', digest: track.digest };
  const plan = library.planAudioImport(restored.tracks, [changed, renamed]);
  assert.equal(plan.replacements.length, 1);
  assert.equal(plan.replacements[0].file, renamed);
  assert.equal(plan.candidates[0], changed);
});

test('同时移动和替换原路径时优先按内容关联，支持互换路径', () => {
  const a = { id: 0, kind: '本地', title: '甲', url: 'file:///D:/a.wav', digest: 'a'.repeat(64) };
  const moved = { ...a, url: 'file:///D:/moved.wav' };
  const changed = { title: '乙', url: a.url, digest: 'b'.repeat(64) };
  for (const files of [[moved, changed], [changed, moved]]) {
    const plan = library.planAudioImport([a], files);
    assert.equal(plan.duplicates, 0);
    assert.equal(plan.replacements.length, 1);
    assert.equal(plan.replacements[0].file, moved);
    assert.equal(plan.candidates[0], changed);
  }
  const b = { ...changed, id: 1, kind: '本地', url: moved.url };
  const swap = library.planAudioImport([a, b], [changed, moved]);
  assert.equal(swap.replacements.length, 2);
  assert.ok(swap.replacements.every(({ original, file }) => original.digest === file.digest));
  const unchanged = library.planAudioImport([a], [moved, a]);
  assert.equal(unchanged.duplicates, 2);
  assert.equal(unchanged.replacements.length, 0);
  const pending = { ...a, url: '' };
  const conflict = library.planAudioImport([pending, { ...pending, id: 1 }], [moved]);
  assert.equal(conflict.ambiguous, 1);
  assert.equal(conflict.duplicates, 0);
  assert.equal(conflict.replacements.length, 0);
});

test('同一路径可复用给唯一待关联记录，多个候选需要人工确认', () => {
  const file = { id: 0, title: '原曲', kind: '本地', url: 'file:///D:/a.wav', digest: 'd'.repeat(64) };
  const pending = { ...file, id: 1, url: '' };
  const plan = library.planAudioImport([file, pending], [file]);
  assert.equal(plan.replacements[0].original, pending);
  assert.equal(plan.replacements[0].shared, true);
  assert.equal(plan.duplicates, 0);
  const shared = library.planAudioImport([file, { ...pending, url: file.url }], [file]);
  assert.equal(shared.duplicates, 1);
  assert.equal(shared.ambiguous, 0);
  const conflict = library.planAudioImport([file, pending, { ...pending, id: 2 }], [file]);
  assert.equal(conflict.replacements.length, 0);
  assert.equal(conflict.ambiguous, 1);
});

test('备份合并只采用已核验的本机文件并补全旧库指纹', async t => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'muse-verify-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const filename = path.join(root, 'clip.wav');
  fs.writeFileSync(filename, 'original');
  const { files: [file] } = await scanAudio([filename], new AbortController().signal, () => {});
  const item = { source: { missingAudio: {} }, audioDigest: file.digest };
  const input = { ...archive, playlists: [{ name: '恢复', tracks: [item] }] };
  const base = { ...state, tracks: [{ id: 0, kind: '本地', url: file.url }] };
  const verified = await verifyLocalAudio(base.tracks, input);
  const merged = mergeArchive(base, input, () => false, verified);
  assert.equal(merged.next.tracks[0].digest, file.digest);
  assert.equal(merged.linked, 1);
  assert.equal(merged.fingerprints, 1);
  assert.equal(base.tracks[0].digest, undefined);
  const scanned = new Map([[file.url, filename]]);
  assert.equal(await verifyScan(scanned, [file]), true);
  assert.equal(await verifyScan(scanned, [{ ...file, url: 'file:///other.wav' }]), false);
  fs.writeFileSync(filename, 'modified');
  assert.equal(await verifyScan(scanned, [file]), false);
  const changed = await verifyLocalAudio(merged.next.tracks, input);
  assert.equal(mergeArchive(merged.next, input, () => false, changed).missing, 1);
  fs.unlinkSync(filename);
  assert.equal((await verifyLocalAudio(merged.next.tracks, input)).size, 0);
});

test('Apple 大写 UUID 往返合并保留共享关系、曲目数和原有指纹', () => {
  const track = { id: 0, kind: '本地', title: '甲', archiveID: webcrypto.randomUUID(),
    url: 'file:///D:/a.wav', digest: 'a'.repeat(64) };
  const mixes = ['早', '晚'].map(name => ({ name, ids: [0], archiveID: webcrypto.randomUUID() }));
  const original = { ...state, tracks: [track], mixes };
  const apple = library.exportLibrary(original);
  for (const list of apple.playlists) {
    list.id = list.id.toUpperCase();
    for (const row of list.tracks) row.id = row.id.toUpperCase();
  }
  const { next, added, linked } = mergeArchive(original, apple, () => false);
  assert.equal(added + linked, 0);
  assert.equal(next.mixes.length, 2);
  assert.equal(next.tracks.length, 1);
  assert.equal(next.tracks[0].digest, track.digest);
  assert.equal(next.mixes[1].ids[0], 0);
  apple.playlists[1].tracks.push({ ...apple.playlists[0].tracks[0], id: track.archiveID });
  assert.throws(() => mergeArchive(original, apple, () => false), /ID 重复/);
});

test('保留三次修改，回退前保存当前库，写入失败回滚所有备份', () => {
  const { entries, key, store, storage, open } = fixture();
  for (let pos = 1; pos <= 5; pos++) assert.ok(store.persist({ ...state, pos }));
  const backups = store.backupOptions();
  assert.equal(backups.length, 3);
  assert.equal(store.recover(null, 2, backups[0].revision), false);
  assert.ok(store.recover(null, 2, backups[2].revision));
  assert.equal(open().restore().pos, 2);
  assert.equal(JSON.parse(entries.get(key + '-previous')).pos, 5);
  const initial = new Map(entries);
  const write = storage.setItem;
  storage.setItem = (name, value) => {
    if (name === key) throw Error('Full');
    write(name, value);
  };
  assert.equal(store.persist(state), false);
  assert.deepEqual(entries, initial);
  storage.setItem = write;
  entries.set(key + '-previous', 'broken');
  assert.equal(store.backupOptions().length, 2);
  assert.ok(store.recover(null, 1));
  assert.equal(open().restore().pos, 4);
});

test('损坏主库时阻止自动写入，恢复上一版后保留损坏原件', () => {
  const { store, entries, open, key } = fixture();
  assert.ok(store.persist({ ...state, pos: 27 }));
  for (const raw of ['{', 'null', '{"tracks":[]}', '{"tracks":[null],"mixes":[]}']) {
    entries.set(key, raw);
    const reader = open();
    assert.equal(reader.restore(), null);
    reader.checkpoint(state);
    assert.equal(reader.persist(state), false);
    assert.equal(entries.get(key), raw);
    assert.ok(reader.recover());
    assert.equal(entries.get(key + '-unreadable'), raw);
    assert.equal(open().restore().pos, 0);
  }
});

test('兼容 v1 资料库，续播独立保存且按版本隔离', () => {
  const { entries, key, open } = fixture();
  entries.set(key, JSON.stringify(state));
  const store = open();
  assert.equal(store.restore().mixes[0].name, '歌单');
  store.checkpoint(state);
  const before = entries.get(key);
  store.checkpoint({ ...state, pos: 13 });
  assert.equal(entries.get(key), before);
  assert.equal(open().restore().pos, 13);
  assert.ok(store.persist({ ...state, pos: 2 }));
  assert.equal(open().restore().pos, 2);
});

test('恢复单歌单的旧库时过滤失效收藏、历史和队列引用', () => {
  const { entries, key, open } = fixture();
  const track = { id: 0, title: '本地音频', artist: '未知', kind: '本地', url: 'file:///D:/track.wav' };
  entries.set(key, JSON.stringify({ tracks: [track], mixes: [{ name: '唯一歌单', ids: [0] }],
    favorites: [0, 4], order: [-1, 0, 'length'], current: 7, pos: 33 }));
  const saved = open().restore();
  assert.deepEqual([...saved.favorites], [0]);
  assert.deepEqual([...saved.order], [0]);
  assert.deepEqual([...saved.recent], []);
  assert.equal(saved.current, 0);
  assert.equal(saved.pos, 0);
});

test('重复合并只新增同歌单中的新分曲，拒绝错误链接和版本', () => {
  const merged = mergeArchive(state, archive, () => false);
  assert.equal(merged.added, 1);
  assert.equal(merged.next.mixes.length, 1);
  const again = mergeArchive(merged.next, archive, () => false);
  assert.equal(again.duplicates, 1);
  assert.equal(again.added, 0);
  const expanded = structuredClone(archive);
  const other = structuredClone(video);
  other.source.video.start = 22;
  expanded.playlists[0].tracks.push(other);
  assert.equal(mergeArchive(again.next, expanded, () => false).added, 1);
  other.source.video._0 = 'https://example.org/';
  assert.throws(() => mergeArchive(state, expanded, () => false));
  assert.throws(() => mergeArchive(state, { ...archive, version: 99 }, () => false));
});

test('文件夹递归扫描、特殊字符、相同内容、部分失败和取消', async t => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'muse-scan-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const folder = path.join(root, '音乐');
  fs.mkdirSync(folder);
  fs.writeFileSync(path.join(folder, 'Song #1%.mp3'), 'same');
  fs.writeFileSync(path.join(folder, 'Song 2.wav'), 'same');
  fs.writeFileSync(path.join(folder, 'cover.png'), 'art');
  fs.writeFileSync(path.join(folder, 'empty.aac'), '');
  const abort = new AbortController();
  const result = await scanAudio([root], abort.signal, () => {});
  assert.equal(result.files.length, 2);
  assert.equal(result.failures.length, 1);
  assert.equal(result.files[0].digest, result.files[1].digest);
  assert.ok(result.files.some(file => file.url.includes('%231%25')));
  const second = await scanAudio([root], abort.signal, () => {});
  assert.deepEqual(second.files, result.files);
  fs.writeFileSync(path.join(folder, 'Song 2.wav'), 'updated');
  const updated = await scanAudio([root], abort.signal, () => {});
  assert.notEqual(updated.files[0].digest, updated.files[1].digest);
  const cancelled = await scanAudio([root], abort.signal, () => abort.abort());
  assert.equal(cancelled.files.length, 0);
});

test('稳定版跳过候选版，候选版按数字比较且忽略草稿和无效标签', () => {
  const releases = [{ tag_name: 'v1.0.0-rc.10' }, { tag_name: 'v2.0.0/other' }, { tag_name: 'v3.0.0', draft: true }];
  assert.equal(library.newestRelease('1.0.0-rc.5', releases), 'v1.0.0-rc.10');
  assert.equal(library.newestRelease('0.9.0', releases), null);
  releases.push({ tag_name: 'v1.0.0' });
  assert.equal(library.newestRelease('1.0.0-rc.5', releases), 'v1.0.0');
});

test('磁盘迁移保留旧库，主库损坏且无上一版时可安全重建', t => {
  const { libraryFiles } = require('../Windows/library-files.cjs');
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'muse-store-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const access = libraryFiles(root);
  const { storage, key } = fixture();
  const open = () => createLibraryStore(storage, () => {}, (...args) => ({ value: access(...args) }));
  const store = open();
  assert.equal(store.restore().pos, 0);
  assert.ok(store.persist({ ...state, pos: 25 }));
  assert.equal(open().restore().pos, 25);
  assert.equal(JSON.parse(storage.getItem(key)).pos, 0);
  access('write', 'library', 'broken');
  access('remove', 'previous');
  const damaged = open();
  assert.equal(damaged.restore(), null);
  assert.ok(!damaged.recover());
  assert.ok(damaged.recover(state));
  assert.equal(access('read', 'unreadable'), 'broken');
  assert.ok(open().restore());
  assert.throws(() => access('write', '../other', 'invalid'));
});

test('跨歌单本地曲目备份保留收藏和歌词，恢复后可按名称关联', () => {
  const lyrics = { lines: [{ milliseconds: 0, text: '测试' }] };
  const local = { id: 0, title: '音频', kind: '本地', artist: '演示', archiveID: webcrypto.randomUUID(), lyrics, url: 'file:///D:/private.wav' };
  const mixes = ['歌单', '通勤'].map(name => ({ archiveID: webcrypto.randomUUID(), name, ids: [0] }));
  const backup = library.exportLibrary({ tracks: [local], mixes, favorites: [0] });
  assert.ok(!JSON.stringify(backup).includes('private.wav'));
  const { next, linked, missing } = mergeArchive(state, backup, () => true);
  assert.equal(missing, 1);
  assert.equal(linked, 1);
  assert.equal(next.tracks[0].url, '');
  assert.deepEqual(next.tracks[0].lyrics, lyrics);
  assert.equal(next.favorites[0], 0);
  assert.equal(next.mixes[1].ids[0], 0);
  assert.equal(mergeArchive(next, backup, () => true).added, 0);
  const plan = library.planAudioImport(next.tracks, [{ url: 'file:///E:/test.wav', title: '音频', digest: 'a' }]);
  assert.equal(plan.replacements[0].original, next.tracks[0]);
});

test('B 站元数据短暂断网后重试一次，停止播放后丢弃重试', async () => {
  let open, retry;
  const audio = { remove() {}, pause() {}, removeAttribute() {}, load() {} };
  const context = {
    document: { createElement: () => audio, body: { append() {} } },
    window: { MediaSource: class { addEventListener(_, callback) { open = callback; } } },
    URL: { createObjectURL: () => 'blob:test', revokeObjectURL() {} },
    setTimeout(callback, delay) { if (delay === 800) retry = callback; },
    clearInterval() {}, clearTimeout() {}
  };
  vm.runInNewContext(fs.readFileSync(require.resolve('../App/BiliAudio.js'), 'utf8'), context);
  for (const cancel of [false, true]) {
    let attempts = 0;
    const events = [];
    retry = null;
    const player = context.createBiliAudio({ id: 'BV1GJ411x7h7', session: 1 }, async () => {
      attempts++;
      throw Error('Temporary network error');
    }, message => events.push(message.event));
    const result = open();
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(typeof retry, 'function');
    if (cancel) player.stop();
    retry();
    await result;
    assert.equal(attempts, cancel ? 1 : 2);
    assert.deepEqual(events, cancel ? [] : ['error']);
  }
});
