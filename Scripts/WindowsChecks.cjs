// Run with node --test Scripts/WindowsChecks.cjs. All files and storage are isolated.
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const vm = require('node:vm');
const { webcrypto } = require('node:crypto');
const { scanAudio } = require('../Windows/audio-import.cjs');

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
