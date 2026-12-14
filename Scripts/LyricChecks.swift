import Foundation

@main struct LyricChecks {
    enum Failure: Error { case failed(String) }
    static func check(_ ok: Bool, _ name: String) throws {
        guard ok else { throw Failure.failed(name) }
        print("✓ \(name)")
    }

    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MusicLibrary(folder: root)
        let file = root.appending(path: "test.lrc")
        let text = "\u{feff}[ar:Muse]\r\n[01:02.345][00:05.2] 星光✨\r\n[00:02.34] 早晨\r\n[00:02.34] Morning\r\n[00:00] 起点\r\n[00:63] 无效\r\n[offset:+100]"
        try Data(text.utf8).write(to: file)
        let lyrics = try await Lyrics.read(file)
        try check(lyrics.lines.map(\.milliseconds) == [0, 2240, 5100, 62245], "多时间戳、乱序、三种小数精度、偏移和越界秒数")
        try check(lyrics.lines[1].text == "早晨\nMorning" && lyrics.lines.last?.text == "星光✨", "相同时间的双语歌词合并，保留 Unicode")
        try check(lyrics.activeIndex(at: 2.24) == 1 && lyrics.activeIndex(at: 2.239) == 0, "边界与向后跳转")
        try check(lyrics.activeIndex(at: 100) == 3 && lyrics.activeIndex(at: .nan) == nil, "末行和无效播放位置")
        let delayed = try Lyrics.parse(Data("[offset:-250]\n[00:02:04] 迟到".data(using: .utf16)!))
        try check(delayed.lines.first?.milliseconds == 2290 && delayed.activeIndex(at: 2) == nil, "UTF-16、负偏移和前奏无高亮")
        for (data, name) in [(Data("[ti:title]\n[00:00]  ".utf8), "空歌词"), (Data([0xff,0x41]), "未知编码"),
                             (Data(count: Lyrics.byteLimit + 1), "超大文件"), (Data((String(repeating: "[00:01]", count: 5001) + "X").utf8), "过多时间戳")] {
            do { _ = try Lyrics.parse(data); throw Failure.failed(name) }
            catch is Lyrics.Failure { print("✓ 拒绝\(name)") }
        }
        let a = Track(title: "甲", artist: "Muse", source: .file(UUID().uuidString + ".wav"))
        let b = Track(title: "乙", artist: "Muse", source: .file(UUID().uuidString + ".wav"))
        let video = try VideoImport.parse("BV1GJ411x7h7")[0]
        let list = Playlist(name: "临时歌单", tracks: [a,b,video])
        try check(library.add(list) && MusicLibrary(folder: root).songs == list.tracks, "兼容无歌词的旧资料库")
        library.favorite(a)
        try library.setLyrics(lyrics, for: a.id)
        let saved = MusicLibrary(folder: root)
        try check(saved.track(id: a.id)?.lyrics == lyrics && saved.track(id: a.id)?.liked == true && saved.track(id: b.id)?.lyrics == nil, "重启保留歌词，不覆盖收藏和其他曲目")
        do { try library.setLyrics(try Lyrics.parse(Data()), for: a.id); throw Failure.failed("无效替换") }
        catch Lyrics.Failure.noLines { try check(library.track(id: a.id)?.lyrics == lyrics, "错误文件不覆盖已有歌词") }
        try library.setLyrics(delayed, for: a.id)
        try check(library.track(id: a.id)?.lyrics == delayed, "替换已有歌词")
        try library.setLyrics(nil, for: a.id)
        let original = try Data(contentsOf: file)
        try check(MusicLibrary(folder: root).track(id: a.id)?.lyrics == nil && original == Data(text.utf8), "移除后不修改原始 LRC")
        for id in [video.id, UUID()] {
            do { try library.setLyrics(lyrics, for: id); throw Failure.failed("无效歌曲") }
            catch Lyrics.Failure.unavailable { print(id == video.id ? "✓ 视频不可导入歌词" : "✓ 不写入已不存在的曲目") }
        }
    }
}
