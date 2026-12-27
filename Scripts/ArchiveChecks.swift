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
        try library.merge(archive, previewedAgainst: [], preferIncoming: false)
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
        try second.merge(archive, previewedAgainst: [], preferIncoming: false)
        let restored = MusicLibrary(folder: destination)
        try check(restored.lists.first == video && restored.lists.map(\.id) == first.lists.map(\.id), "跨资料库保留歌单顺序、ID、视频位置与封面")
        let missing = restored.track(id: song.id)
        try check(missing?.needsAudio == true && missing?.liked == true && missing?.lyrics == lyrics, "本地曲目保留身份、收藏与歌词")
        var queue = PlaybackQueue()
        queue.start(restored.songs, at: song.id, shuffle: false)
        try check(queue.tracks.isEmpty, "未关联记录不可进入本地播放队列")
        try check(!archive.plan(against: second.lists, preferIncoming: true).hasChanges, "重复导入无变化")
        let stale = second.lists
        second.favorite(song)
        do { try second.merge(archive, previewedAgainst: stale, preferIncoming: true); throw Failure.failed("过期预览") }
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
        try second.merge(archive, previewedAgainst: second.lists, preferIncoming: true)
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
        try other.merge(backup, previewedAgainst: [], preferIncoming: false)
        try check(other.songs.count == 3 && other.displayLists.first?.tracks.first?.id == song.id, "跨设备恢复共享引用且没有重复歌曲")
        try check(second.remove(playlistID: owner) && second.track(id: song.id)?.managedFilename == linked, "删除原歌单保留共享歌曲和音频")
        try check(second.remove(playlistID: shared.id) && FileManager.default.fileExists(atPath: audio.path) && !FileManager.default.fileExists(atPath: destination.appending(path: linked).path), "删除迁移歌单只清理关联副本，保留原件")
    }
}
