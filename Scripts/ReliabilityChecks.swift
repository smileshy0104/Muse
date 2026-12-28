import Foundation
import AVFoundation
import Combine

// No user files, network or audible samples are involved in these checks.
@main @MainActor struct ReliabilityChecks {
    enum Failure: Error { case failed(String) }
    static func check(_ ok: Bool, _ label: String) throws {
        guard ok else { throw Failure.failed(label) }
        print("✓ \(label)")
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try testPrivacy(root.appending(path: "privacy"))
        try await testRecovery(root.appending(path: "recovery"))
        try await testBatch(root.appending(path: "batch"))
        try testSearch(root.appending(path: "search"))
        try await testSync(root.appending(path: "sync"))
        let rc = MusicLibrary.versionParts("v1.0.0-rc.5")!
        try check(rc.lexicographicallyPrecedes(MusicLibrary.versionParts("1.0.0-rc.10")!) &&
                  rc.lexicographicallyPrecedes(MusicLibrary.versionParts("1.0.0")!) &&
                  MusicLibrary.versionParts("v1.0.0/other") == nil, "检查更新按数字比较候选版与正式版")
        if !CommandLine.arguments.contains("--no-output") {
            try await testPlayback(root.appending(path: "playback"))
        }
    }

    static func testSync(_ root: URL) async throws {
        let input = root.appending(path: "音乐", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: input, withIntermediateDirectories: true)
        let library = MusicLibrary(folder: root.appending(path: "library"))
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!
        func clip(_ i: Int) throws {
            let url = input.appending(path: "clip-\(i).wav")
            let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 800)!
            buffer.frameLength = 800
            buffer.floatChannelData![0].update(repeating: Float(i) * 0.0001, count: 800)
            try AVAudioFile(forWriting: url, settings: fmt.settings).write(from: buffer)
        }
        func waitSync() async throws {
            for _ in 0..<200 where library.syncing { try await Task.sleep(for: .milliseconds(25)) }
            guard !library.syncing else { throw Failure.failed("同步超时") }
        }
        for i in 0..<6 { try clip(i) }
        try library.setSyncFolder(input)
        await Task.yield()
        try await waitSync()
        try check(library.songs.count == 6, "同步文件夹首次扫描导入六个等长音频")
        try clip(6)
        try FileManager.default.moveItem(at: input.appending(path: "clip-0.wav"), to: input.appending(path: "new.wav"))
        try FileManager.default.removeItem(at: input.appending(path: "clip-1.wav"))
        library.syncNow()
        try await waitSync()
        try check(library.lists.count == 1 && library.songs.count == 7, "增量同步跳过改名的重复音乐并保留已导入副本")
        let replaced = input.appending(path: "clip-2.wav")
        let modified = try replaced.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
        try clip(7)
        try Data(contentsOf: input.appending(path: "clip-7.wav")).write(to: replaced, options: .atomic)
        try FileManager.default.removeItem(at: input.appending(path: "clip-7.wav"))
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: replaced.path)
        library.syncNow()
        try await waitSync()
        try check(library.songs.count == 8, "增量同步识别同大小、同修改时间的音频替换")
        try library.setSyncFolder(nil)
        try check(library.syncedFolderName == nil, "停止同步清理目录授权")
    }

    static func testPrivacy(_ folder: URL) throws {
        let suite = "Muse.Tests.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let music = MusicLibrary(folder: folder, preferences: preferences)
        let rows = try VideoImport.parse("BV1GJ411x7h7", timestamps: "P1 甲\nP2 乙")
        try check(music.historyEnabled && music.restoreEnabled, "默认保留既有历史和续播行为")
        guard music.add(Playlist(name: "测试", tracks: rows)) else { throw Failure.failed("临时资料库") }
        music.openVideo(rows[0], in: rows)
        music.videoStarted(rows[0])
        music.setHistoryEnabled(false)
        music.openVideo(rows[1], in: rows)
        music.videoStarted(rows[1])
        try check(music.recentSongs == [rows[0]], "停用历史后不追加也不清除原有记录")
        try music.setRestoreEnabled(false)
        let restored = MusicLibrary(folder: folder, preferences: preferences)
        try check(!restored.historyEnabled && !restored.restoreEnabled, "设置重启后生效")
        restored.clearRecent()
        try check(MusicLibrary(folder: folder, preferences: preferences).recentSongs.isEmpty, "关闭历史时也能清空已有记录")
    }

    static func testRecovery(_ folder: URL) async throws {
        let library = MusicLibrary(folder: folder)
        let track = try VideoImport.parse("BV1GJ411x7h7")[0]
        let list = Playlist(name: "初始歌单", tracks: [track])
        let index = folder.appending(path: "library-v1.json")
        let previous = folder.appending(path: "library-previous.json")
        try check(library.add(list) && !library.hasLocalBackup, "首次保存不生成空备份")
        let initial = try Data(contentsOf: index)
        library.favorite(track)
        try check(try Data(contentsOf: previous) == initial, "自动备份与上一次提交的清单逐字节一致")
        let saved = library.lists
        library.rename(list, to: "已改名")
        let preview = try await library.previousLibrary()
        try check(preview.playlists == saved && library.lists[0].name == "已改名", "自动备份滚动一版且预览不修改主库")
        try await library.merge(library.prepareMerge(preview), preferIncoming: true)
        try check(library.lists == saved, "可从上一版找回改名前的名称")
        let versions = try library.localBackups.map { try Data(contentsOf: folder.appending(path: $0.rawValue)) }
        let blocked = folder.appending(path: "blocked")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        do {
            try LibraryArchive.Backup.save(initial, replacing: Data(contentsOf: index), to: blocked)
            throw Failure.failed("写入目录应失败")
        } catch is CocoaError {
            let after = try library.localBackups.map { try Data(contentsOf: folder.appending(path: $0.rawValue)) }
            try check(versions.count == 3 && after == versions, "主清单写入失败时完整回滚三个备份")
        }
        let broken = Data("invalid primary".utf8)
        try broken.write(to: index, options: .atomic)
        let damaged = MusicLibrary(folder: folder)
        let recovery = try await damaged.previousLibrary()
        try check(damaged.readOnly && !damaged.add(list), "损坏的主库在恢复前不可写")
        try check(try Data(contentsOf: index) == broken, "检查和预览不会覆盖损坏主库")
        try await damaged.recoverPrevious(recovery)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        guard let copy = files.first(where: { $0.lastPathComponent.hasPrefix("library-unreadable-") }) else { throw Failure.failed("保留损坏文件") }
        try check(try Data(contentsOf: copy) == broken, "恢复保留原始损坏文件")
        try check(!damaged.readOnly && MusicLibrary(folder: folder).lists == recovery.playlists, "恢复成功后重启可读")
        let external = try LibraryArchive.decode(LibraryArchive.encode(damaged.lists))
        try FileManager.default.removeItem(at: previous)
        try broken.write(to: index, options: .atomic)
        let locked = MusicLibrary(folder: folder)
        try locked.recoverLibrary(from: external)
        try check(!locked.readOnly && MusicLibrary(folder: folder).lists == external.playlists, "缺少上一版时可以从外部备份恢复")
        let absent = Track(title: "待找回", artist: "Muse", source: .file(UUID().uuidString + ".wav"))
        let local = Playlist(name: "本地", tracks: [absent])
        try check(damaged.add(local) && damaged.remove(playlistID: local.id), "恢复后允许继续修改")
        let missing = try await damaged.previousLibrary()
        try check(missing.playlists.first?.tracks.first?.needsAudio == true, "找回本地记录时缺失的音频标为待关联")
        try await damaged.merge(damaged.prepareMerge(missing), preferIncoming: false)
        try check(damaged.track(id: absent.id)?.needsAudio == true, "合并备份不生成虚假音源")
        try Data("broken checkpoint".utf8).write(to: folder.appending(path: "playback-v1.json"))
        let clean = MusicLibrary(folder: folder)
        try check(clean.current == nil && !clean.readOnly && clean.lists == damaged.lists, "损坏续播记录不影响主资料库")
    }

    static func testBatch(_ folder: URL) async throws {
        let library = MusicLibrary(folder: folder)
        let sources = (0..<9).map { folder.appending(path: "sample-\($0).wav") }
        for (index, url) in sources.enumerated() {
            let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!
            let samples = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800)!
            samples.frameLength = AVAudioFrameCount(800 - index)
            samples.floatChannelData![0].update(repeating: 0, count: 800)
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: samples)
        }
        let imported = await library.importFiles(sources)
        try check(imported != nil && library.songs.map(\.title) == sources.map { $0.deletingPathExtension().lastPathComponent }, "并发读取九份音频标签后保留原顺序")
        let before = try Set(FileManager.default.contentsOfDirectory(atPath: folder.path))
        let absent = folder.appending(path: "absent.wav")
        let rejected = await library.importBatch([sources[0], absent])
        let after = try Set(FileManager.default.contentsOfDirectory(atPath: folder.path))
        try check(rejected.duplicates == 1 && rejected.failures.count == 1 && rejected.playlistID == nil &&
                  before == after && library.lists.count == 1, "重复和失败项不产生空歌单或残留文件")
        let input = folder.appending(path: "album", directoryHint: .isDirectory)
        let nested = input.appending(path: "disc2", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let single = nested.appending(path: "extra.wav")
        func writeClip(_ url: URL, value: Float) throws {
            let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!
            let samples = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 400)!
            samples.frameLength = 400
            samples.floatChannelData![0].update(repeating: value, count: 400)
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: samples)
        }
        try writeClip(single, value: 0)
        try FileManager.default.copyItem(at: single, to: nested.appending(path: "same.wav"))
        try FileManager.default.copyItem(at: sources[2], to: input.appending(path: "renamed.wav"))
        try Data([4]).write(to: input.appending(path: "cover.jpg"))
        try FileManager.default.createSymbolicLink(at: input.appending(path: "loop"), withDestinationURL: input)
        let partial = await library.importBatch([input, absent])
        try check(partial.tracks.map(\.title) == ["extra"] && partial.duplicates == 2 && partial.failures.count == 1,
                  "递归导入跳过非音频、符号链接、同批和已有的重复内容，保留成功项")
        try writeClip(absent, value: 0.0001)
        let retry = await library.importBatch(partial.failures.map(\.url), appendingTo: partial.playlistID)
        try check(retry.tracks.count == 1 && retry.failures.isEmpty && library.songs.count == 11 &&
                  retry.playlistID == partial.playlistID && library.lists.count == 2 &&
                  library.lists.first?.tracks.map(\.title) == ["extra", "absent"], "重试成功后追加到原歌单，等长不同内容均可保留")
        let recovered = MusicLibrary(folder: folder)
        try check(recovered.recentlyAdded.first?.id == retry.tracks.first?.id && recovered.songs[0].title == "extra",
                  "最近添加独立于歌单顺序，追加导入后重启仍排在最前")
        let duplicate = await recovered.importBatch([single])
        try check(duplicate.duplicates == 1 && recovered.songs.count == 11, "重启后仍能识别已导入的音频")
        let cancelLibrary = MusicLibrary(folder: folder.appending(path: "cancel"))
        // Cancel synchronously from the progress event after the first copy.
        let observer = cancelLibrary.$importProgress.sink { progress in
            if progress?.completed == 1 { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let cancelled = await Task { await cancelLibrary.importBatch(sources) }.value
        observer.cancel()
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "cancel").path)
        try check(cancelled.playlistID == nil && cancelLibrary.importProgress == nil &&
                  !leftovers.contains(where: { $0.hasSuffix(".wav") }), "取消导入清理本批副本并结束进度")
        library.favorite(library.songs[0])
        let backup = try await library.previousLibrary()
        try check(backup.playlists[0].tracks[0].managedFilename == library.songs[0].managedFilename, "内部备份能找回仍存在的托管音频引用")
        let previous = folder.appending(path: "library-previous.json")
        try Data("broken".utf8).write(to: previous, options: .atomic)
        do { _ = try await library.previousLibrary(); throw Failure.failed("应拒绝损坏备份") }
        catch is DecodingError {
            try check(MusicLibrary(folder: folder).songs == library.songs, "备份损坏不影响主库")
        }
    }

    static func testSearch(_ folder: URL) throws {
        let library = MusicLibrary(folder: folder)
        let rows = (0..<10000).map { Track(title: "曲目-\($0)", artist: "演示歌手", source: .missingAudio) }
        let list = Playlist(name: "压力测试", tracks: rows)
        let clock = ContinuousClock()
        let save = clock.measure { _ = library.add(list) }
        try check(library.songs.count == 10000 && library.localSongs.count == 10000, "一万首临时曲目的索引与本地分类一致")
        let first = clock.measure { _ = library.search("曲目-9999") }
        var hits = 0
        let cached = clock.measure { for _ in 0..<100 { hits += library.search("曲目-9999").tracks.count } }
        try check(hits == 100 && library.search("曲目-9999").tracks.first?.id == rows.last?.id, "重复搜索命中同一条结果")
        print("10000 首 · 写入并建索引 \(save) · 首次查询 \(first) · 重复查询 100 次 \(cached)")
        library.favorite(rows[9999])
        try check(library.likedSongs.count == 1 && library.search("曲目-9999").tracks.first?.liked == true, "收藏后刷新搜索和喜欢列表")
        try library.update(rows[9999], title: "改名", artist: "新歌手", link: "")
        try check(library.search("曲目-9999").tracks.isEmpty && library.search("新歌手").tracks.first?.id == rows.last?.id, "改名后旧查询不返回过期结果")
    }

    static func testPlayback(_ folder: URL) async throws {
        let library = MusicLibrary(folder: folder)
        let name = UUID().uuidString + ".wav"
        do {
            let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160000)!
            buffer.frameLength = buffer.frameCapacity
            buffer.floatChannelData![0].update(repeating: 0, count: Int(buffer.frameLength))
            let file = try AVAudioFile(forWriting: folder.appending(path: name), settings: format.settings)
            try file.write(from: buffer)
        }
        let rows = ["甲", "乙", "丙"].map { Track(title: $0, artist: "静音", source: .file(name)) }
        let video = try VideoImport.parse("BV1GJ411x7h7")[0]
        let list = Playlist(name: "测试", tracks: rows + [video])
        guard library.add(list) else { throw Failure.failed("临时歌单") }
        library.play(rows[1], in: list.tracks, shuffle: true)
        library.setVolume(0.35)
        library.toggleMute()
        library.cycleRepeat()
        library.pause()
        library.seek(to: 5.6)
        var filtered = PlaybackQueue()
        let missing = Track(title: "缺失", artist: "Muse", source: .file(UUID().uuidString + ".wav"))
        let mixed = PlaybackQueue.Snapshot(order: [missing.id, video.id, rows[0].id, rows[0].id], original: [rows[0].id], selected: missing.id, shuffled: true, mode: .all)
        filtered.restore(mixed, available: [missing.id: missing, video.id: video, rows[0].id: rows[0]], files: [name])
        try check(filtered.tracks == [rows[0]] && filtered.current == rows[0], "恢复过滤失效引用、视频和重复 ID")
        filtered.restore(mixed, available: [video.id: video, rows[0].id: rows[0]], files: [name], includeOnline: true)
        try check(filtered.tracks == [video, rows[0]] && filtered.current == rows[0], "混合队列保留在线位置，重启只选中本地音乐")
        let file = folder.appending(path: "playback-v1.json")
        let state = try Data(contentsOf: file)
        try check(!String(decoding: state, as: UTF8.self).contains(name), "续播记录不保存音频路径")
        try library.setRestoreEnabled(false)
        library.seek(to: 5.6)
        try check(!FileManager.default.fileExists(atPath: file.path) && library.current?.id == rows[1].id, "关闭续播清除文件且保持当前队列")
        try library.setRestoreEnabled(true)
        try check(FileManager.default.fileExists(atPath: file.path), "重新开启续播保存当前进度")
        library.clearRecent()
        let restored = MusicLibrary(folder: folder)
        try check(restored.queue.snapshot == library.queue.snapshot && restored.queue.repeatMode == .all, "重启保留随机队列和循环模式")
        try check(restored.current == rows[1] && abs(restored.elapsed - 5.6) < 0.05 && !restored.playing && restored.recentSongs.isEmpty, "恢复歌曲及进度但不自动播放或新增历史")
        try check(restored.volume == 0, "重启保留静音")
        restored.toggleMute()
        try check(restored.volume == 0.35, "解除静音恢复原音量")
        restored.toggleShuffle()
        try check(restored.queue.tracks == rows, "恢复后可关闭随机，找回原顺序")
        restored.enqueueNext(rows[0])
        let next = MusicLibrary(folder: folder)
        try check(next.queue.neighbor(forward: true) == rows[0], "插队后立即保存新次序")
        next.toggle()
        try await Task.sleep(for: .milliseconds(200))
        try check(next.playing && next.elapsed > 5.6, "手动继续时从恢复点向前播放")
        next.openVideo(video, in: list.tracks)
        let reopened = MusicLibrary(folder: folder)
        try check(reopened.video == nil && reopened.current == rows[1] && !reopened.playing, "不恢复视频网页，只保留暂停的本地队列")
        reopened.clearOthers()
        try check(MusicLibrary(folder: folder).queue.tracks == [rows[1]], "只留当前歌曲后重启仍生效")
        try check(reopened.remove(playlistID: list.id) && !FileManager.default.fileExists(atPath: file.path), "清空播放来源后移除续播文件")
        try state.write(to: file)
        try check(MusicLibrary(folder: folder).current == nil, "过期续播文件不复活已删除曲目")
    }
}
