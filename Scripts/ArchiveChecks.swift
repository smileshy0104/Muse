import Foundation
import AVFoundation

@main @MainActor struct ArchiveChecks {
    enum Failure: Error { case failed(String) }
    static func check(_ ok: Bool, _ message: String) throws {
        guard ok else { throw Failure.failed(message) }
        print("✓ \(message)")
    }

    // Build malformed fixtures without relying on the production encoder to accept them.
    struct Fixture: Encodable {
        let format = "Muse"
        var version = 1
        let playlists: [Playlist]
    }
    static func reject(_ lists: [Playlist], _ message: String, version: Int = 1) throws {
        let data = try JSONEncoder().encode(Fixture(version: version, playlists: lists))
        do { _ = try LibraryArchive.decode(data); throw Failure.failed(message) }
        catch is LibraryArchive.Failure { print("✓ \(message)") }
    }

    static func checkArtwork(in folder: URL) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = try Data(contentsOf: URL(fileURLWithPath: "App/Artwork/print3.jpg"))
        guard let cover = CoverThumbnail.make(image) else { throw Failure.failed("缩略图") }
        var row = Track(title: "甲", artist: "Muse", source: .missingAudio)
        row.cover = cover
        let original = Playlist(name: "旧资料库", tracks: [row], cover: cover)
        let index = folder.appending(path: "library-v1.json")
        let directory = folder.appending(path: "Artwork")
        try JSONEncoder().encode([original]).write(to: index)
        let library = MusicLibrary(folder: folder)
        library.favorite(row)
        let migrated = MusicLibrary(folder: folder)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let old = try await migrated.previousLibrary()
        try check(files.count == 1 && migrated.lists == library.lists && old.playlists == [original],
                  "旧版内嵌封面去重，重启和上一版预览保留封面")
        let light = try LibraryArchive.decode(LibraryArchive.encode([original], includeArtwork: false))
        let merged = light.plan(against: migrated.lists, preferIncoming: true)
        try check(light.playlists[0].cover == nil && light.playlists[0].tracks[0].cover == nil && merged.lists == [original],
                  "不含封面备份更新收藏时保留本机歌单及曲目封面")
        migrated.rename(original, to: "新名称")
        let backup = try await migrated.previousLibrary()
        try check(backup.playlists == library.lists, "上一版可读取独立封面")
        let rotated = MusicLibrary(folder: folder)
        try check(rotated.remove(playlistID: original.id), "删除含封面歌单")
        let previous = try await rotated.previousLibrary()
        try check(previous.playlists[0].cover == cover, "上一版仍引用的封面继续有效")
        let clean = MusicLibrary(folder: folder)
        try check(clean.add(Playlist(name: "空歌单", tracks: [])), "重启后保存第二版")
        let second = try await clean.previousLibrary(.second)
        try check(second.playlists == previous.playlists, "两次修改前的备份仍保留封面")
        try check(clean.add(Playlist(name: "第二个歌单", tracks: [])), "保存第三版")
        let third = try await clean.previousLibrary(.third)
        try check(third.playlists == previous.playlists && clean.localBackups.count == 3, "三次修改前仍能恢复封面")
        try check(clean.add(Playlist(name: "第三个歌单", tracks: [])) && !FileManager.default.fileExists(atPath: files[0].path),
                  "最后一份引用退出备份后清理封面")
        try check(clean.add(original), "再次导入封面")
        let current = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        try FileManager.default.removeItem(at: current[0])
        let missing = MusicLibrary(folder: folder)
        try check(!missing.readOnly && missing.songs.first?.id == row.id && missing.art(for: missing.songs[0]) == nil,
                  "单个封面丢失时资料库仍可读写")
        let rows = (0..<1000).map { i in
            var track = Track(title: String(i), artist: "Muse", source: .missingAudio)
            track.cover = cover
            return track
        }
        let large = Playlist(name: "千首", tracks: rows)
        let data = try LibraryArchive.encode([large])
        let restored = try LibraryArchive.decode(data)
        try check(restored.playlists == [large], "千首带封面歌单可完整导出和导入")
    }

    static func checkAssociations(root: URL, song: Track, audio: URL) async throws {
        let folder = root.appending(path: "association")
        let library = MusicLibrary(folder: folder)
        let sources = root.appending(path: "music")
        let nested = sources.appending(path: "disc")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let renamed = nested.appending(path: "renamed.wav")
        try FileManager.default.copyItem(at: audio, to: renamed)
        let named = sources.appending(path: "旧歌.wav")
        func clip(_ url: URL, frames: AVAudioFrameCount) throws {
            let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!
            let data = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
            data.frameLength = frames
            data.floatChannelData![0].update(repeating: 0, count: Int(frames))
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: data)
        }
        try clip(named, frames: 900)
        let old = Track(title: "旧歌", artist: "乙", source: .missingAudio)
        let conflict = Track(title: "同名", artist: "丙", source: .missingAudio)
        try clip(sources.appending(path: "同名.wav"), frames: 901)
        try clip(nested.appending(path: "同名.wav"), frames: 902)
        let list = Playlist(name: "待关联", tracks: [song, old, conflict])
        let archive = try LibraryArchive.decode(LibraryArchive.encode([list]))
        try await library.merge(library.prepareMerge(archive), preferIncoming: false)
        let plan = try await library.previewAssociations([sources])
        try check(plan.matches.map(\.id) == [song.id, old.id] && plan.matches.map(\.exact) == [true, false] &&
                  plan.conflicts == 1 && library.songs.allSatisfy(\.needsAudio),
                  "递归预览按内容识别改名文件，旧备份可核对歌名，跳过同名冲突")
        try clip(named, frames: 920)
        do {
            try await library.attachAudio(plan.matches, roots: plan.roots)
            throw Failure.failed("预览后文件变化")
        } catch LibraryArchive.Failure.stale {
            let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            try check(!files.contains { $0.hasSuffix(".wav") } && library.songs.allSatisfy(\.needsAudio),
                      "第二个文件变化时撤销整批副本")
        }
        let fresh = try await library.previewAssociations([sources])
        library.favorite(old)
        do {
            try await library.attachAudio(fresh.matches, roots: fresh.roots)
            throw Failure.failed("预览过期")
        } catch LibraryArchive.Failure.stale {
            try check(library.track(id: old.id)?.liked == true, "过期关联不能覆盖收藏变动")
        }
        let final = try await library.previewAssociations([sources])
        try await library.attachAudio(final.matches, roots: final.roots)
        let restored = MusicLibrary(folder: folder)
        try check(restored.songs.filter(\.needsAudio) == [conflict] && restored.songs.prefix(2).allSatisfy {
            $0.audioDigest?.count == 64 && $0.managedFilename != nil
        } && restored.track(id: old.id)?.liked == true, "批量确认后重启保留曲目身份、指纹和收藏")
        let prior = try await restored.previousLibrary()
        try check(prior.playlists[0].tracks.allSatisfy(\.needsAudio), "批量关联只产生一次备份")
        try await restored.attachAudio(audio, to: conflict.id)
        let copies = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".wav") }
        try check(copies.count == 2 && restored.track(id: conflict.id)?.source == restored.track(id: song.id)?.source,
                  "手动关联已有音频时只保留一份托管副本")
        let retained = folder.appending(path: restored.track(id: song.id)!.managedFilename!)
        try check(restored.remove(playlistID: list.id, trackID: conflict.id) && FileManager.default.fileExists(atPath: retained.path),
                  "删除共享音频的一条记录后保留另一条记录")
    }

    static func checkSharedOrder(root: URL) async throws {
        let first = try VideoImport.parse("BV1GJ411x7h7")[0]
        let second = try VideoImport.parse("BV1GJ411x7h7")[0]
        let original = Playlist(name: "B 站", tracks: [first])
        var remote = original
        remote.tracks = [second]
        var link = Playlist(name: "共享分曲", tracks: [])
        link.linkedIDs = [second.id]
        let input = try LibraryArchive.decode(LibraryArchive.encode([link, remote]))
        let result = input.plan(against: [original], preferIncoming: false)
        try check(result.addedSongs == 0 && result.lists.first?.linkedIDs == [first.id], "B 站相同播放位置去重后保留前向共享引用")
        let tracks = ["甲", "乙", "丙"].map { Track(title: $0, artist: "Muse", source: .missingAudio) }
        let owner = Playlist(name: "原歌单", tracks: Array(tracks.prefix(2)))
        var shared = Playlist(name: "通勤", tracks: [tracks[2]])
        shared.linkedIDs = [tracks[1].id, tracks[0].id]
        let expected = [tracks[1], tracks[2], tracks[0]]
        shared.trackOrder = expected.map(\.id)
        let archive = try LibraryArchive.decode(LibraryArchive.encode([shared, owner]))
        let folder = root.appending(path: "order")
        let library = MusicLibrary(folder: folder)
        try await library.merge(library.prepareMerge(archive), preferIncoming: false)
        let loaded = MusicLibrary(folder: folder)
        try check(loaded.displayLists.first?.tracks == expected && !archive.plan(against: loaded.lists, preferIncoming: false).hasChanges,
                  "交错的共享歌曲在跨库导入、重启和重复合并后顺序一致")
        let again = try LibraryArchive.decode(LibraryArchive.encode(loaded.lists))
        try check(again.playlists.first?.orderedIDs == expected.map(\.id), "再次导出保留完整顺序")
        loaded.unlink([tracks[1].id], from: shared.id)
        try check(loaded.displayLists.first?.tracks == [tracks[2], tracks[0]] && loaded.link([tracks[1].id], to: shared.id),
                  "移除共享歌曲后可重新添加")
        let before = loaded.displayLists.first?.tracks
        try check(loaded.remove(playlistID: owner.id) && MusicLibrary(folder: folder).displayLists.first?.tracks == before,
                  "删除原歌单时接管共享歌曲并保留顺序")
        _ = try LibraryArchive.encode(loaded.lists)
        shared.trackOrder = [tracks[0].id, tracks[1].id, tracks[1].id]
        try reject([shared, owner], "拒绝顺序中重复的曲目")
        shared.trackOrder = [tracks[0].id, tracks[1].id]
        try reject([shared, owner], "拒绝顺序中缺失的曲目")
        shared.trackOrder = nil
        let legacy = try LibraryArchive.decode(LibraryArchive.encode([shared, owner]))
        try check(legacy.playlists[0].orderedIDs == [tracks[2].id, tracks[1].id, tracks[0].id], "兼容未保存顺序的旧版备份")
    }

    static func checkRepair(root: URL, audio: URL) async throws {
        let folder = root.appending(path: "repair")
        let library = MusicLibrary(folder: folder)
        let original = await library.importBatch([audio])
        guard let song = original.tracks.first, let name = song.managedFilename else { throw Failure.failed("初始化修复检查") }
        library.favorite(song)
        try library.setLyrics(Lyrics.parse(Data("[00:00]测试".utf8)), for: song.id)
        try library.update(song, title: "自定义标题", artist: "Muse", link: "")
        let shared = Playlist(name: "共享", tracks: [])
        try check(library.add(shared) && library.link([song.id], to: shared.id), "创建共享本地曲目")
        let saved = library.songs[0]
        try FileManager.default.removeItem(at: folder.appending(path: name))
        let launched = MusicLibrary(folder: folder)
        try check(launched.songs[0].needsAudio && launched.displayLists.allSatisfy { $0.tracks[0].needsAudio },
                  "启动时找出丢失的音频并更新全部歌单")
        let plan = try await library.previewAssociations([audio])
        try check(plan.matches.first?.id == song.id && plan.matches.first?.exact == true, "运行中丢失的音频可批量找回")
        let previous = folder.appending(path: "library-previous.json")
        let backup = try Data(contentsOf: previous)
        try FileManager.default.removeItem(at: previous)
        try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: false)
        let failed = await launched.importBatch([audio, root.appending(path: "music/旧歌.wav")])
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        try check(failed.repaired == 0 && failed.tracks.isEmpty && launched.songs[0].needsAudio &&
                  !files.contains { $0.hasSuffix(".wav") }, "混合修复与新增时写入失败会撤销全部副本")
        try FileManager.default.removeItem(at: previous)
        try backup.write(to: previous)
        launched.problem = nil
        let batch = await launched.importBatch([audio, audio])
        let firstRepair = MusicLibrary(folder: folder)
        var expected = saved
        expected.source = firstRepair.songs[0].source
        try check(batch.repaired == 1 && batch.tracks.isEmpty && batch.duplicates == 1 && batch.playlistID == nil &&
                  firstRepair.songs == [expected] && expected.managedFilename != nil && firstRepair.displayLists.count == 2 &&
                  firstRepair.displayLists.allSatisfy { $0.tracks == [expected] }, "重新导入修复原记录并保留歌名、歌词、收藏和共享关系")
        guard let repairedName = expected.managedFilename else { throw Failure.failed("修复后应有音频") }
        let file = folder.appending(path: repairedName)
        try Data([1, 2]).write(to: file)
        let health = try await firstRepair.checkAudio()
        try check(health.unreadable.count == 1 && firstRepair.songs[0].needsAudio, "健康检查标出无法播放的副本")
        let restarted = MusicLibrary(folder: folder)
        let candidates = try await restarted.previewAssociations([audio])
        try check(restarted.songs[0].needsAudio && candidates.matches.first?.id == song.id, "重启仍可定位检查发现的损坏副本")
        let recovery = await restarted.importBatch([audio])
        try check(recovery.repaired == 1 && restarted.songs.count == 1 && !FileManager.default.fileExists(atPath: file.path),
                  "重启后重新导入原音频修复并隔离旧副本")
        let repaired = MusicLibrary(folder: folder)
        guard let replacement = repaired.songs.first?.managedFilename else { throw Failure.failed("重新导入失败") }
        let replaced = folder.appending(path: replacement)
        try Data(contentsOf: root.appending(path: "music/旧歌.wav")).write(to: replaced, options: .atomic)
        let mismatch = try await repaired.checkAudio()
        try check(mismatch.changedTracks.first?.id == song.id && repaired.songs[0].needsAudio &&
                  MusicLibrary(folder: folder).songs[0].needsAudio, "能播放但指纹已变化的副本也标记为待关联")
        try await repaired.attachAudio(audio, to: song.id)
        let clean = try await repaired.checkAudio()
        try check(clean.unreadable.isEmpty && repaired.songs[0].managedFilename != nil && clean.unused.count == 2,
                  "手动关联后可以检查两份已隔离的旧音频")
        let selected = clean.unused[0]
        try Data([3, 4, 5, 6, 7]).write(to: selected.url, options: .atomic)
        do { try await repaired.cleanUnused(clean.unused); throw Failure.failed("清理预览已过期") }
        catch LibraryArchive.Failure.stale { try check(clean.unused.allSatisfy { FileManager.default.fileExists(atPath: $0.url.path) }, "拒绝清理已变化的副本") }
        let rescan = try await repaired.checkAudio()
        let date = try selected.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
        try Data([3, 4, 5, 6, 8]).write(to: selected.url, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: selected.url.path)
        do { try await repaired.cleanUnused(rescan.unused); throw Failure.failed("同大小替换") }
        catch LibraryArchive.Failure.stale {
            try check(rescan.unused.allSatisfy { FileManager.default.fileExists(atPath: $0.url.path) }, "大小和修改时间相同也拒绝清理已替换的副本")
        }
        let confirmed = try await repaired.checkAudio()
        try await repaired.cleanUnused(confirmed.unused)
        try check(try await repaired.checkAudio().unused.isEmpty && FileManager.default.fileExists(atPath: audio.path), "清理隔离区时保留原件和活动副本")
        let archive = try LibraryArchive.decode(LibraryArchive.encode(repaired.lists))
        var legacy = archive.playlists
        legacy[1].tracks[0].audioDigest = nil
        let enriched = archive.plan(against: legacy, preferIncoming: false)
        try check(enriched.fingerprints == 1 && enriched.hasChanges && enriched.lists == archive.playlists, "旧备份可补全音频指纹")
        var duplicate = Track(title: "另一个版本", artist: "Muse", source: .missingAudio)
        duplicate.audioDigest = saved.audioDigest
        let ambiguous = MusicLibrary(folder: root.appending(path: "ambiguous"))
        try await ambiguous.merge(ambiguous.prepareMerge(archive), preferIncoming: false)
        try check(ambiguous.add(Playlist(name: "另一张歌单", tracks: [duplicate])), "创建重复指纹记录")
        let skipped = await ambiguous.importBatch([audio])
        try check(skipped.ambiguous == 1 && ambiguous.songs.count == 2 && ambiguous.songs.allSatisfy(\.needsAudio),
                  "多个待关联记录指纹相同时保留原记录并提示逐首确认")
        try await ambiguous.attachAudio(audio, to: saved.id)
        let pending = try await ambiguous.checkAudio()
        try check(pending.missing == 1 && pending.duplicates == 1, "已知相同指纹的待关联记录也可合并")
        let reuse = await ambiguous.importBatch([audio])
        try check(reuse.repaired == 1 && reuse.duplicates == 0 && Set(ambiguous.songs.compactMap(\.managedFilename)).count == 1,
                  "再次导入时复用音频修复待关联记录")
        let duplicates = try await ambiguous.checkAudio()
        try check(duplicates.duplicates == 1 && ambiguous.songs.count == 2, "健康检查报告重复副本并保留两条记录")
        try await ambiguous.mergeDuplicates(duplicates.groups[0], keeping: duplicate.id)
        let merged = MusicLibrary(folder: root.appending(path: "ambiguous"))
        try check(merged.songs.count == 1 && merged.songs[0].liked && merged.songs[0].lyrics == saved.lyrics &&
                  merged.displayLists.allSatisfy { $0.tracks.map(\.id) == [duplicate.id] }, "选择保留版本后合并收藏、歌词和全部歌单")
        try check(try await merged.checkAudio().unused.isEmpty, "自动备份仍引用的音频不会被列入清理范围")
        let device = MusicLibrary(folder: root.appending(path: "other-device"))
        var local = await device.importBatch([audio]).tracks[0]
        local.liked = true
        local.lyrics = saved.lyrics
        let deviceFile = root.appending(path: "other-device").appending(path: local.managedFilename!)
        let preview = try await device.prepareMerge(archive)
        let beforeMerge = device.lists
        try FileManager.default.removeItem(at: deviceFile)
        do { try await device.merge(preview, preferIncoming: false); throw Failure.failed("预览后文件丢失") }
        catch LibraryArchive.Failure.stale { try check(device.lists == beforeMerge, "预览后文件丢失时拒绝合并") }
        try FileManager.default.copyItem(at: audio, to: deviceFile)
        let fresh = try await device.prepareMerge(archive)
        try Data(contentsOf: root.appending(path: "music/旧歌.wav")).write(to: deviceFile, options: .atomic)
        do { try await device.merge(fresh, preferIncoming: false); throw Failure.failed("预览后文件被替换") }
        catch LibraryArchive.Failure.stale { try check(device.lists == beforeMerge, "预览后替换为可播放的其他音频时拒绝合并") }
        let changed = try await device.prepareMerge(archive)
        try check(changed.plan(preferIncoming: false).missing == 1, "合并预览排除指纹已失效的本地文件")
        try Data(contentsOf: audio).write(to: deviceFile, options: .atomic)
        try await device.merge(device.prepareMerge(archive), preferIncoming: false)
        try check(device.songs == [local] && device.displayLists.count == 3 && device.displayLists.allSatisfy { $0.tracks == [local] },
                  "同一音频在不同设备独立导入后复用唯一的本机副本与全部关联")
        try check(!archive.plan(against: device.lists, preferIncoming: false).hasChanges, "异机音频重复合并保持幂等")

        let oldFolder = root.appending(path: "old-library")
        let oldLibrary = MusicLibrary(folder: oldFolder)
        var old = local
        old.audioDigest = nil
        let oldFile = oldFolder.appending(path: old.managedFilename!)
        try FileManager.default.copyItem(at: audio, to: oldFile)
        try check(oldLibrary.add(Playlist(name: "旧资料库", tracks: [old])), "准备缺少指纹的资料库")
        let legacyPlan = try await oldLibrary.prepareMerge(archive).plan(preferIncoming: false)
        try check(legacyPlan.addedSongs == 0 && legacyPlan.fingerprints == 1 && oldLibrary.songs[0].audioDigest == nil,
                  "预览时识别旧版副本，确认前不写入指纹")
        _ = try await oldLibrary.checkAudio()
        let reloaded = MusicLibrary(folder: oldFolder)
        try check(reloaded.songs == [local], "旧库检查后重启仍保留补全的指纹")
        try check(try await reloaded.checkAudio().reused == 1, "重启后自动复用未变化的音频检查结果")
        try check(try await reloaded.checkAudio(full: true).reused == 0, "支持手动完整复检")
        try check(reloaded.add(Playlist(name: "待关联", tracks: [duplicate])), "创建同指纹的待关联记录")
        let group = try await reloaded.checkAudio().groups[0]
        try await reloaded.mergeDuplicates(group, keeping: duplicate.id)
        try check(reloaded.songs.first?.id == duplicate.id && reloaded.songs.first?.source == old.source,
                  "保留待关联版本的标题并复用有效文件")
        let modified = try oldFile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
        var bytes = try Data(contentsOf: oldFile)
        bytes[bytes.count - 1] ^= 1
        try bytes.write(to: oldFile, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: oldFile.path)
        let checked = try await reloaded.checkAudio()
        try check(checked.reused == 0 && checked.changedTracks.count == 1, "增量检查识别同大小和时间的内容替换")
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let first = MusicLibrary(folder: root.appending(path: "A"))
        let destination = root.appending(path: "B")
        let second = MusicLibrary(folder: destination)
        defer { try? FileManager.default.removeItem(at: root) }
        try await checkArtwork(in: root.appending(path: "artwork-test"))
        let audio = root.appending(path: "original.wav")
        do {
            let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000)!
            buffer.frameLength = buffer.frameCapacity
            buffer.floatChannelData![0].update(repeating: 0, count: 8000)
            let file = try AVAudioFile(forWriting: audio, settings: format.settings)
            try file.write(from: buffer)
        }
        guard await first.importFiles([audio]) != nil, let song = first.songs.first,
              let name = song.managedFilename else { throw Failure.failed("初始化音频") }
        let digest = try AudioImport.digest(audio)
        try check(song.audioDigest == digest && digest.count == 64, "新导入文件记录完整音频指纹")
        var legacy = first.lists
        legacy[0].tracks[0].audioDigest = nil
        let exported = try await first.exportArchive(legacy, includeArtwork: false)
        let roundTrip = try LibraryArchive.decode(exported)
        try check(roundTrip.playlists[0].tracks[0].audioDigest == digest, "旧版托管文件在导出时补充指纹")
        try await checkAssociations(root: root, song: song, audio: audio)
        try await checkSharedOrder(root: root)
        try await checkRepair(root: root, audio: audio)
        first.favorite(song)
        let lyrics = try Lyrics.parse(Data("[00:00]第一行\n[00:00.50]第二行".utf8))
        try first.setLyrics(lyrics, for: song.id)
        let tracks = try VideoImport.parse("BV1GJ411x7h7", timestamps: "00:00 甲\n00:15 乙")
        let cover = CoverThumbnail.make(try Data(contentsOf: URL(fileURLWithPath: "App/Artwork/print1.jpg")))
        let video = Playlist(name: "视频", tracks: tracks, cover: cover)
        try check(cover != nil && first.add(video), "创建包含时间戳、封面、收藏与歌词的资料库")
        let bytes = try LibraryArchive.encode(first.lists)
        let json = String(decoding: bytes, as: UTF8.self)
        try check(!json.contains(name) && !json.contains(root.path) && !json.contains("recentTrackIDs"), "备份不含本机文件名、目录或历史记录")
        let url = root.appending(path: "backup.muse.json")
        try bytes.write(to: url)
        let archive = try await LibraryArchive.read(url)
        let plan = archive.plan(against: second.lists, preferIncoming: false)
        try check(plan.addedLists == 2 && plan.addedSongs == 3 && plan.missing == 1 && second.lists.isEmpty, "预览只读，区分待关联歌曲")
        try await second.merge(second.prepareMerge(archive), preferIncoming: false)
        let restored = MusicLibrary(folder: destination)
        try check(restored.lists.first == video && restored.lists.map(\.id) == first.lists.map(\.id), "跨资料库保留歌单顺序、ID、视频位置与封面")
        let missing = restored.track(id: song.id)
        try check(missing?.needsAudio == true && missing?.liked == true && missing?.lyrics == lyrics, "本地曲目保留身份、收藏与歌词")
        var queue = PlaybackQueue()
        queue.start(restored.songs, at: song.id, shuffle: false)
        try check(queue.tracks.isEmpty, "未关联记录不可进入本地播放队列")
        try check(!archive.plan(against: second.lists, preferIncoming: true).hasChanges, "重复导入无变化")
        let stale = try await second.prepareMerge(archive)
        second.favorite(song)
        do { try await second.merge(stale, preferIncoming: true); throw Failure.failed("过期预览") }
        catch LibraryArchive.Failure.stale { print("✓ 拒绝预览后发生变化的合并") }
        second.rename(video, to: "设备 B")
        let keep = archive.plan(against: second.lists, preferIncoming: false)
        try check(keep.conflicts == 2 && !keep.hasChanges && keep.lists == second.lists, "默认保留本机改名和收藏差异")
        let invalid = root.appending(path: "invalid.wav")
        try Data([1,2,3]).write(to: invalid)
        do { try await second.attachAudio(invalid, to: song.id); throw Failure.failed("错误音频") }
        catch LibraryArchive.Failure.audio {
            let files = try FileManager.default.contentsOfDirectory(atPath: destination.path)
            try check(second.track(id: song.id)?.needsAudio == true && !files.contains { $0.hasSuffix(".wav") }, "关联失败回滚副本")
        }
        try await second.attachAudio(audio, to: song.id)
        guard let linked = second.track(id: song.id)?.managedFilename else { throw Failure.failed("关联音频") }
        try check(linked != name && FileManager.default.fileExists(atPath: destination.appending(path: linked).path), "设备 B 独立复制授权音频")
        try await second.merge(second.prepareMerge(archive), preferIncoming: true)
        try check(second.track(id: song.id)?.managedFilename == linked && second.track(id: song.id)?.liked == true && second.lists.first == video, "采用文件信息也保留本机音源")
        let reverse = try LibraryArchive.decode(LibraryArchive.encode(second.lists))
        try check(!reverse.plan(against: first.lists, preferIncoming: true).hasChanges, "双向传递不替换设备 A 的音频")
        var changed = video
        changed.tracks[0].source = tracks[1].source
        changed.tracks.append(try VideoImport.parse("BV1GJ411x7h7")[0])
        let conflict = try LibraryArchive.decode(LibraryArchive.encode([changed])).plan(against: second.lists, preferIncoming: true)
        try check(conflict.skipped == 2 && !conflict.hasChanges, "跳过同 ID 换源和同歌单重复位置")
        let single = try LibraryArchive.decode(LibraryArchive.encode([video]))
        try check(single.playlists == [video] && single.plan(against: second.lists, preferIncoming: false).lists == second.lists, "单歌单导入不删除其他歌单")
        try reject(first.lists, "拒绝携带设备音频路径的文件")
        try reject([video, video], "拒绝重复歌单 ID")
        try reject([video, Playlist(name: "另一首", tracks: tracks)], "拒绝跨歌单重复曲目 ID")
        try reject([video], "拒绝未知备份版本", version: 2)
        changed = video
        changed.tracks[0].source = .video(URL(string: "https://example.org/")!, start: 0, end: nil)
        try reject([changed], "拒绝非 B 站视频链接")
        changed = video
        changed.cover = Data([4,5,6])
        try reject([changed], "拒绝无效封面")
        var badSong = missing!
        badSong.lyrics = Lyrics(lines: [lyrics.lines[0], lyrics.lines[0]])
        try reject([Playlist(name: "错误歌词", tracks: [badSong])], "拒绝无序或重复时间点")
        let shared = Playlist(name: "通勤", tracks: [])
        let owner = second.lists.last!.id
        try check(second.add(shared) && second.link([song.id, song.id], to: shared.id), "批量添加到空歌单")
        var standalone = second.displayLists.first!
        standalone.linkedIDs = nil
        let singleList = try LibraryArchive.decode(LibraryArchive.encode([standalone]))
        let planForExisting = singleList.plan(against: Array(second.lists.dropFirst()), preferIncoming: false)
        try check(planForExisting.addedLinks == 1 && planForExisting.addedSongs == 0, "单独导出共享歌单后重新关联已有音源")
        let backup = try LibraryArchive.decode(LibraryArchive.encode(second.lists))
        let other = MusicLibrary(folder: root.appending(path: "linked"))
        try await other.merge(other.prepareMerge(backup), preferIncoming: false)
        try check(other.songs.count == 3 && other.displayLists.first?.tracks.first?.id == song.id, "跨设备恢复共享引用且没有重复歌曲")
        try check(second.remove(playlistID: owner) && second.track(id: song.id)?.managedFilename == linked, "删除原歌单保留共享歌曲和音频")
        try check(second.remove(playlistID: shared.id) && FileManager.default.fileExists(atPath: audio.path) && !FileManager.default.fileExists(atPath: destination.appending(path: linked).path), "删除迁移歌单只清理关联副本，保留原件")
    }
}
