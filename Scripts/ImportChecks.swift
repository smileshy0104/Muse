import Foundation
import AVFoundation

// Offline integration checks use a disposable library and synthetic metadata.
@main
struct ImportChecks {
    enum Failure: Error { case failed(String) }
    static func check(_ ok: Bool, _ label: String) throws {
        guard ok else { throw Failure.failed(label) }
        print("✓ \(label)")
    }

    static func metadata(_ pages: String, description: String = "") throws -> VideoMetadata {
        let payload = #"{"code":0,"data":{"bvid":"BV1B7411m7LV","aid":42,"title":"歌单","desc":"\#(description)","owner":{"name":"上传者"},"pic":"http://i2.hdslb.com/bfs/archive/a.jpg","pages":[\#(pages)]}}"#
        return try VideoMetadata.decode(Data(payload.utf8), for: "BV1B7411m7LV")
    }

    @MainActor static func main() async throws {
        let bv = "BV1B7411m7LV"
        let first = try VideoImport.address(bv)
        let link = try VideoImport.address("https://www.bilibili.com/video/\(bv)?p=2&t=33")
        let one = #"{"page":1,"part":"甲 - 歌手","duration":120}"#
        let multi = try metadata(one + #",{"page":2,"part":"乙","duration":90}"#)
        let all = try multi.preview(for: first, directory: "")
        try check(all.tracks.count == 2 && all.suggestedIDs == nil && all.tracks[0].artist == "歌手" && all.tracks[1].artist == "未知歌手", "预览所有分 P，不把 UP 主当歌手")
        let specific = try multi.preview(for: link, directory: "")
        try check(specific.suggestedIDs == Set([specific.tracks[1].id]) && specific.tracks[1].link?.query == "p=2&t=33", "只预选指定分 P，保留起点")
        try check(multi.coverURL?.absoluteString == "https://i2.hdslb.com/bfs/archive/a.jpg", "封面地址使用 HTTPS")
        let single = try metadata(one, description: #"简介\n00:00 甲\n00:44 乙\n谢谢"#)
        let chapters = try single.preview(for: first, directory: "")
        try check(chapters.tracks.map(\.title) == ["甲", "乙"], "识别简介中的时间戳")
        let unsplit = try single.preview(for: first, directory: "", readChapters: false)
        try check(unsplit.tracks.count == 1 && unsplit.tracks[0].title == "歌单", "关闭按简介分曲后保留整段")
        let manual = try single.preview(for: first, directory: "00:07 手填 - 作者")
        try check(manual.tracks.count == 1 && manual.tracks[0].title == "手填", "用户目录优先")
        let invalid = try metadata(one, description: #"00:00 A\n02:01 B"#).preview(for: first, directory: "")
        try check(invalid.tracks.count == 1 && invalid.tracks[0].title == "歌单", "越界时间不自动分曲")
        let offline = try await VideoPreview.load("【分享标题】 https://b23.tv/ABC", directory: "", online: false)
        try check(offline.name == "分享标题" && offline.tracks.first?.link?.host == "b23.tv", "离线短链保留分享标题")
        do {
            _ = try VideoMetadata.decode(Data(#"{"code":62002,"data":null}"#.utf8), for: bv)
            throw Failure.failed("应识别不可见稿件")
        } catch MetadataError.unavailable { print("✓ 提示稿件不可见") }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appending(path: "library")
        let library = MusicLibrary(folder: root)
        let legacy = Playlist(name: "旧版本", tracks: all.tracks)
        let oldData = try JSONEncoder().encode(legacy)
        let decoded = try JSONDecoder().decode(Playlist.self, from: oldData)
        try check(decoded.cover == nil && decoded == legacy, "读取不含封面的旧歌单")
        let list = Playlist(name: "导入", tracks: chapters.tracks, cover: Data([1,2,3]))
        try check(library.add(list), "写入临时资料库")
        let song = list.tracks[0]
        library.favorite(song)
        library.rename(list, to: " 修订 ")
        try library.update(song, title: "新曲名", artist: "新歌手", link: "https://www.bilibili.com/video/\(bv)?p=5")
        let reloaded = MusicLibrary(folder: root)
        let changed = reloaded.songs.first
        try check(reloaded.lists.first?.name == "修订" && reloaded.lists.first?.cover == list.cover && changed?.id == song.id && changed?.liked == true && changed?.title == "新曲名" && changed?.link?.query == "p=5&t=0", "换源和改名后保留收藏、曲目 ID 和封面")
        try check(reloaded.remove(playlistID: list.id, trackID: song.id) && reloaded.songs.count == 1, "移除单曲不影响其余曲目")
        let original = directory.appending(path: "original.wav")
        try Data([0,1,2]).write(to: original)
        let bad = await reloaded.importBatch([original])
        try check(bad.failures.count == 1 && bad.tracks.isEmpty, "拒绝伪装成 WAV 的损坏文件")
        try FileManager.default.removeItem(at: original)
        let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!
        let samples = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800)!
        samples.frameLength = 800
        samples.floatChannelData![0].update(repeating: 0, count: 800)
        try AVAudioFile(forWriting: original, settings: format.settings).write(from: samples)
        guard let imported = await reloaded.importFiles([original]), let copied = reloaded.songs.first?.managedFilename else { throw Failure.failed("复制本地文件") }
        let file = root.appending(path: copied)
        try check(reloaded.songs.first?.title == "original" && reloaded.songs.first?.cover == nil, "无元数据回退到文件名")
        try check(FileManager.default.fileExists(atPath: file.path) && reloaded.remove(playlistID: imported) && !FileManager.default.fileExists(atPath: file.path) && FileManager.default.fileExists(atPath: original.path), "删除歌单仅清理托管副本")
        try check(Track(title: "", artist: "", source: .file("../original.wav")).managedFilename == nil, "拒绝资料库以外的文件路径")

        var rows = try VideoImport.parse(bv, timestamps: (1...32).map { "P\($0) 曲目\($0) - Muse" }.joined(separator: "\n"))
        rows[0].album = "Evening"
        rows[0].cover = Data([4,5,6])
        let group = Playlist(name: "月色", tracks: rows, cover: Data([1,2,3]))
        try check(reloaded.add(group) && reloaded.search("  MUSE  ").tracks.count == 32 && reloaded.search("月色").playlists == [group], "跨歌单搜索歌手和歌单名，忽略大小写及两端空格")
        try check(reloaded.search("evening").tracks == [rows[0]] && reloaded.search("曲目32").tracks == [rows[31]], "搜索专辑与歌曲")
        try check(reloaded.art(for: rows[0]) == rows[0].cover && reloaded.art(for: rows[1]) == group.cover, "优先曲目封面，再用歌单封面")
        try check(reloaded.search("qumu32").tracks.contains(rows[31]) && reloaded.search("ys").playlists.contains(group), "拼音全拼和首字母检索")
        reloaded.openVideo(rows[0], in: rows)
        reloaded.videoStarted(rows[1])
        try check(reloaded.recentSongs.isEmpty, "加载中或上一首的迟到回调不记为播放")
        for track in rows {
            reloaded.openVideo(track, in: rows)
            reloaded.videoStarted(track)
        }
        reloaded.openVideo(rows[2], in: rows)
        reloaded.videoStarted(rows[2])
        let saved = MusicLibrary(folder: root)
        try check(saved.recentSongs == [rows[2]] + rows[3...].reversed() && saved.recentTrackIDs.count == 30, "最近播放限制 30 首，去重置顶，重启恢复顺序")
        try check(saved.playCounts[rows[2].id] == 2 && saved.frequentSongs.first == rows[2], "跨启动保存播放次数并按频率排序")
        try check(saved.songs.first == rows[0], "带专辑和封面的曲目往返存储")
        reloaded.favorite(rows[2])
        try check(reloaded.video?.liked == true && reloaded.videoRows[2].liked, "视频面板和快照同步收藏变化")
        try check(reloaded.remove(playlistID: group.id, trackID: rows[2].id) && reloaded.video == nil && reloaded.videoRows.isEmpty && !reloaded.recentTrackIDs.contains(rows[2].id), "移除当前视频同时关闭面板并清理历史")
        reloaded.clearRecent()
        try check(MusicLibrary(folder: root).recentSongs.isEmpty && reloaded.songs.count == 32, "清空历史不删除歌曲")
        let batch = MusicLibrary(folder: root.appending(path: "batch"))
        let local = Track(title: "同名", artist: "另一位歌手", source: .missingAudio)
        var albumTrack = local
        albumTrack.album = "Evening"
        let shared = Playlist(name: "共享", tracks: [])
        let ids = [rows[0].id, rows[1].id]
        try check(batch.add(group) && batch.add(Playlist(name: "另一张", tracks: [albumTrack])) &&
                  batch.add(shared) && batch.link(ids, to: shared.id), "准备跨歌单批量操作")
        try check(batch.albums.count == 2 && batch.artists.count == 2 && batch.search("evening muse").collections.count == 1,
                  "同名专辑按歌手区分，搜索可定位歌手与专辑")
        try check(batch.arranged(batch.songs, order: .title, source: .video).map(\.id) == rows.map(\.id) &&
                  batch.arranged(batch.songs, order: .original, source: .local) == [albumTrack], "自然排序、来源筛选与原歌单顺序独立")
        try batch.setLyrics(Lyrics.parse(Data("[00:00]临时歌词".utf8)), for: ids[0])
        try check(batch.search("歌词 qumu1 Muse").tracks.map(\.id) == [ids[0]], "多个关键词可跨歌词、拼音与歌手检索")
        try batch.setLyrics(nil, for: ids[0])
        try check(batch.search("歌词 qumu1 Muse").tracks.isEmpty, "删除歌词后搜索缓存正确刷新")
        try batch.editTracks(Set(ids), change: .favorite(true))
        try batch.editTracks(Set(ids), change: .metadata(artist: "合唱", album: "现场"))
        let edited = MusicLibrary(folder: root.appending(path: "batch"))
        try check(edited.displayLists[0].tracks.count == 2 && edited.displayLists[0].tracks.allSatisfy {
            $0.liked && $0.artist == "合唱" && $0.album == "现场"
        } && edited.search("合唱 现场").tracks.count == 2, "批量收藏和修改信息同步到共享歌单、分组与搜索")
        try edited.editTracks(Set(ids), change: .remove)
        try check(edited.displayLists[0].tracks.isEmpty && edited.songs.count == 31 && edited.likedSongs.isEmpty &&
                  edited.recentlyAdded.allSatisfy { !ids.contains($0.id) }, "批量删除清理所有引用与最近添加记录")
        try Data("broken".utf8).write(to: root.appending(path: "recent-v1.json"))
        let repaired = MusicLibrary(folder: root)
        try check(repaired.recentSongs.isEmpty && repaired.songs.count == 32 && repaired.add(legacy), "历史损坏不影响主资料库读写")
    }
}
