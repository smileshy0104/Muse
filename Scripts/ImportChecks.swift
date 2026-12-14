import Foundation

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
        guard let imported = await reloaded.importFiles([original]), let copied = reloaded.songs.first?.managedFilename else { throw Failure.failed("复制本地文件") }
        let file = root.appending(path: copied)
        try check(FileManager.default.fileExists(atPath: file.path) && reloaded.remove(playlistID: imported) && !FileManager.default.fileExists(atPath: file.path) && FileManager.default.fileExists(atPath: original.path), "删除歌单仅清理托管副本")
        try check(Track(title: "", artist: "", source: .file("../original.wav")).managedFilename == nil, "拒绝资料库以外的文件路径")
    }
}
