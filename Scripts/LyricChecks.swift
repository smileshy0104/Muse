import Foundation
import AVFoundation

@main struct LyricChecks {
    enum Failure: Error { case failed(String) }
    static func check(_ ok: Bool, _ name: String) throws {
        guard ok else { throw Failure.failed(name) }
        print("✓ \(name)")
    }

    static func checkCaptions() throws {
        let metadata = Data(#"{"code":0,"data":{"aid":42,"bvid":"BV1GJ411x7h7","title":"演示","pages":[{"page":1,"cid":31,"part":"甲"},{"page":2,"cid":32,"part":"乙"}]}}"#.utf8)
        let video = try VideoMetadata.decode(metadata, for: "av42")
        try check(video.pages.first(where: { $0.page == 2 })?.cid == 32, "AV 链接按分 P 定位字幕 CID")
        let response = Data(#"""
        {"code":0,"data":{"cid":32,"subtitle":{"subtitles":[
          {"lan":"ai-zh","ai_type":1,"subtitle_url":"//aisubtitle.hdslb.com/bfs/ai_subtitle/a.json"},
          {"lan":"en","subtitle_url":"//subtitle.bilibili.com/bfs/subtitle/b.json"},
          {"lan":"zh-Hans","subtitle_url":"https://other.invalid/bfs/subtitle/c.json"},
          {"lan":"zh-CN","subtitle_url":"//i0.hdslb.com/bfs/subtitle/d.json?token=test"}
        ]}}}
        """#.utf8)
        let selected = try VideoCaptions.select(response, cid: 32)
        try check(selected.url?.absoluteString == "https://i0.hdslb.com/bfs/subtitle/d.json?token=test",
                  "优先选择人工中文字幕并排除外部地址")
        do { _ = try VideoCaptions.select(response, cid: 31); throw Failure.failed("错误分 P") }
        catch VideoCaptions.Failure.unavailable { print("✓ 跳过其他分 P 的字幕") }
        for login in [true, false] {
            let bytes = Data(#"{"code":0,"data":{"need_login_subtitle":\#(login),"subtitle":{"subtitles":[]}}}"#.utf8)
            do { _ = try VideoCaptions.select(bytes, cid: 32); throw Failure.failed("空字幕") }
            catch let error as VideoCaptions.Failure {
                try check(error == (login ? .login : .missing), login ? "字幕登录提示" : "独立字幕缺失提示")
            }
        }
        let cues = Data(#"""
        {"body":[{"from":27,"to":30,"content":"之前"},{"from":29,"to":31,"content":"跨界"},
                 {"from":32.25,"to":35,"content":"正文"},{"from":32.25,"to":34,"content":"译文"},
                 {"from":36,"to":37,"content":"之后"}]}
        """#.utf8)
        let lyrics = try VideoCaptions.parse(cues, start: 30, end: 34, label: "测试").lyrics
        try check(lyrics.lines.map(\.milliseconds) == [0, 2250] && lyrics.lines[1].text == "正文\n译文",
                  "字幕裁剪到当前分曲，起点归零并合并同时间译文")
        try check(lyrics.activeIndex(at: 1.5) == nil && lyrics.activeIndex(at: 2.25) == 1 &&
                  lyrics.activeIndex(at: 4) == nil && lyrics.activeIndex(at: 0.2) == 0, "字幕空档取消高亮，支持向后跳转")
        do { _ = try VideoCaptions.parse(cues, start: 40, end: nil, label: "测试"); throw Failure.failed("空分曲") }
        catch VideoCaptions.Failure.empty { print("✓ 区分无字幕和分曲时间范围内无字幕") }
    }

    @MainActor static func main() async throws {
        try checkCaptions()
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
        let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800)!
        buffer.frameLength = buffer.frameCapacity
        buffer.floatChannelData![0].update(repeating: 0, count: 800)
        for name in [a,b].compactMap(\.managedFilename) {
            try AVAudioFile(forWriting: root.appending(path: name), settings: format.settings).write(from: buffer)
        }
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
        do { try library.setLyrics(lyrics, for: UUID()); throw Failure.failed("无效歌曲") }
        catch Lyrics.Failure.unavailable { print("✓ 不写入已不存在的曲目") }

        let chapters = try VideoImport.parse("BV1GJ411x7h7", timestamps: "00:30 甲 - 另一位\n00:45 丙 - Muse")
        try check(library.add(Playlist(name: "合集", tracks: chapters)), "导入有起点的分曲")
        library.openVideo(chapters[0], in: chapters)
        let session = library.videoSession
        let ambiguous = root.appending(path: "甲.lrc")
        let tagged = root.appending(path: "编号.lrc")
        let byName = root.appending(path: "muse - 丙.lrc")
        try Data("[00:01]测试".utf8).write(to: ambiguous)
        try Data("[ti:甲]\n[ar:另一位]\n[00:02.24]测试".utf8).write(to: tagged)
        try Data("[00:03]测试".utf8).write(to: byName)
        let skipped = try await library.matchLyrics([ambiguous, byName, byName])
        try check(skipped == 0 && library.video?.lyrics == nil, "同名歌曲或多个候选歌词跳过匹配")
        let count = try await library.matchLyrics([tagged, byName, ambiguous, root.appending(path: "missing.lrc")])
        try check(count == 2 && library.video?.lyrics?.lines.first?.milliseconds == 2240 &&
                  library.videoRows[1].lyrics?.lines.first?.milliseconds == 3000 && library.track(id: a.id)?.lyrics == nil,
                  "按标签和文件名批量匹配，忽略无效文件")
        try library.setLyrics(lyrics, for: chapters[0].id)
        let repeated = try await library.matchLyrics([tagged])
        try check(repeated == 0 && library.video?.lyrics == lyrics && library.videoSession == session,
                  "批量导入保留手动歌词，导入期间保持播放会话")
        let progress = library.videoProgress
        progress.state = .paused
        progress.update(elapsed: 0, duration: 15)
        var seeks: [Double] = []
        progress.sendSeek = { seconds, _ in seeks.append(seconds) }
        library.seekToLyric(lyrics.lines[1], trackID: chapters[0].id)
        library.seekToLyric(lyrics.lines[3], trackID: chapters[0].id)
        library.seekToLyric(lyrics.lines[0], trackID: chapters[1].id)
        try check(seeks == [2.24] && progress.state == .paused, "分曲按相对时间跳转，忽略越界行和其他歌曲")
        let archive = try LibraryArchive.decode(LibraryArchive.encode(library.lists))
        try check(archive.playlists[0].tracks[0].lyrics == lyrics && MusicLibrary(folder: root).track(id: chapters[0].id)?.lyrics == lyrics,
                  "B 站歌词随资料库保存和备份往返")
        try library.setLyrics(nil, for: chapters[0].id)
        try check(library.video?.lyrics == nil && library.videoRows[1].lyrics != nil, "移除单曲歌词保留其他分曲")
        var other = Track(title: "甲", artist: "另一位", source: .missingAudio)
        other.lyrics = delayed
        try check(library.add(Playlist(name: "旧歌单", tracks: [other])) && library.matchingLyrics(for: chapters[0]) == delayed &&
                  library.matchingLyrics(for: a) == nil, "复用同歌名同歌手的资料库歌词，区分不同歌手")
        var alternate = Track(title: "甲", artist: "另一位", source: .missingAudio)
        alternate.lyrics = lyrics
        try check(library.add(Playlist(name: "其他版本", tracks: [alternate])) && library.matchingLyrics(for: chapters[0]) == nil,
                  "同一歌手有多个不同歌词版本时跳过推荐")
    }
}
