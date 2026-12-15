import Foundation
import AVFoundation

@main enum PlaybackChecks {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }
    static func check(_ condition: Bool, _ name: String) throws {
        guard condition else { throw Failure(description: name) }
        print("✓ \(name)")
    }

    static func audioFile(in folder: URL, seconds: Double) throws -> Track {
        let name = UUID().uuidString + ".wav"
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        let frames = AVAudioFrameCount(seconds * format.sampleRate)
        let data = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        data.frameLength = frames
        data.floatChannelData![0].update(repeating: 0, count: Int(frames))
        let file = try AVAudioFile(forWriting: folder.appending(path: name), settings: format.settings)
        try file.write(from: data)
        return Track(title: name, artist: "静音测试", source: .file(name))
    }

    @MainActor static func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    @MainActor static func run() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let library = MusicLibrary(folder: folder)
        defer { library.pause(); try? FileManager.default.removeItem(at: folder) }
        let a = try audioFile(in: folder, seconds: 1.5)
        let b = try audioFile(in: folder, seconds: 4)
        let c = try audioFile(in: folder, seconds: 3)
        let video = try VideoImport.parse("https://www.bilibili.com/video/BV1uT4y1P7CX?p=2&t=15")[0]
        let short = try VideoImport.parse("https://b23.tv/abc")[0]
        let av = try VideoImport.parse("https://www.bilibili.com/video/av123")[0]
        let fullURL = try await video.playerURL { _ in throw Failure(description: "完整地址不应展开短链") }
        try check(fullURL.absoluteString == "https://player.bilibili.com/player.html?bvid=BV1uT4y1P7CX&p=2&t=15&autoplay=1&danmaku=0", "内嵌播放保留 BV、分 P 和起点")
        try check(try await av.playerURL().query?.hasPrefix("aid=123&") == true, "AV 号使用内嵌播放器")
        let manual = try await video.playerURL(autoplay: false, danmaku: true)
        try check(manual.query?.hasSuffix("p=2&t=15&autoplay=0&danmaku=1") == true, "关闭自动播放和开启弹幕不改变分 P、起点")
        let expanded = try await short.playerURL { address in
            guard address.absoluteString == "https://b23.tv/abc" else { throw ImportFailure.badURL }
            return try VideoImport.address("https://www.bilibili.com/video/BV1uT4y1P7CX?p=2&t=15")
        }
        try check(expanded == fullURL, "已入库的短链接展开后仍在 Muse 内播放")
        do {
            _ = try await short.playerURL { _ in throw MetadataError.badRedirect }
            throw Failure(description: "短链展开失败时不能返回原站地址")
        } catch MetadataError.badRedirect { print("✓ 短链接失败不跳转原站") }
        do {
            _ = try await a.playerURL()
            throw Failure(description: "本地音频不可交给网页播放器")
        } catch ImportFailure.badURL { print("✓ 本地音乐不走网页播放") }
        let list = Playlist(name: "测试", tracks: [a, video, b, c])
        try check(library.add(list), "创建临时混合歌单")
        let parts = try VideoImport.parse("BV1uT4y1P7CX", timestamps: "P1 甲\nP2 乙")
        let selection = [parts[0], a, parts[1], av]
        library.openVideo(parts[0], in: selection)
        let firstSession = library.videoSession
        library.videoEnded(session: firstSession, continuous: true)
        try check(library.video == parts[0], "未开始的视频不触发连播")
        library.videoStarted(parts[0], session: firstSession)
        library.videoEnded(session: firstSession, continuous: false)
        try check(library.video == parts[0], "关闭连播时不跳转")
        library.videoStarted(parts[0], session: firstSession)
        library.videoEnded(session: firstSession, continuous: true)
        try check(library.video == parts[1] && library.videoRows == [parts[0], parts[1], av], "分 P 自然结束后按视频队列切换，跳过本地音频")
        let secondSession = library.videoSession
        library.videoStarted(parts[1], session: secondSession)
        library.videoEnded(session: firstSession, continuous: true)
        try check(library.video == parts[1], "旧页面重复结束通知不会跳过下一首")
        library.openVideo(parts[0], in: selection)
        library.openVideo(parts[1], in: selection)
        library.videoStarted(parts[1], session: secondSession)
        library.videoEnded(session: secondSession, continuous: true)
        try check(library.video == parts[1], "手动切回同一首也会拒绝之前的回调")
        library.videoStarted(parts[1], session: library.videoSession)
        library.videoEnded(session: library.videoSession, continuous: true)
        try check(library.video == av, "支持不同视频之间的连续切换")
        library.videoStarted(av, session: library.videoSession)
        library.videoEnded(session: library.videoSession, continuous: true)
        try check(library.video == av, "队列末尾不自动回到第一首")
        library.openVideo(parts[0], in: selection)
        let closed = library.videoSession
        library.videoStarted(parts[0], session: closed)
        library.closeVideo()
        library.videoEnded(session: closed, continuous: true)
        try check(library.video == nil && library.videoRows.isEmpty, "关闭面板后迟到的结束通知不重开播放器")
        var queue = PlaybackQueue()
        queue.start(list.tracks + [a], at: a.id, shuffle: false)
        try check(queue.tracks == [a,b,c] && queue.neighbor(forward: false) == nil, "队列排除视频、去重并保持原顺序")
        queue.toggleShuffle()
        try check(queue.current == a && Set(queue.tracks.map(\.id)).count == 3 && queue.index == 0, "随机播放保留当前曲目且不重复")
        queue.toggleShuffle()
        try check(queue.tracks == [a,b,c], "关闭随机恢复歌单顺序")
        queue.playNext(c)
        try check(queue.tracks == [a,c,b], "下一首播放移动已有项目")
        queue.remove(a.id)
        queue.remove(c.id)
        try check(queue.tracks == [a,b] && queue.current == a, "队列可移除其他曲目，保留正在播放项")
        queue.select(b.id)
        try check(queue.neighbor(forward: true, automatic: true) == nil, "顺序播放到末尾停止")
        queue.repeatMode = .all
        try check(queue.neighbor(forward: true) == a, "列表循环回到开头")
        queue.repeatMode = .one
        try check(queue.neighbor(forward: true, automatic: true) == b && queue.neighbor(forward: false) == a, "单曲循环不阻止手动切换")
        queue.reconcile([a])
        try check(queue.current == a, "删除末尾曲目后选中剩余项")
        queue.reconcile([])
        try check(queue.current == nil && queue.tracks.isEmpty, "空资料库不保留旧队列")

        library.setVolume(0.35)
        library.toggleMute()
        try check(library.volume == 0, "静音")
        library.toggleMute()
        try check(library.volume == 0.35, "恢复静音前音量")
        if CommandLine.arguments.contains("--no-output") { return }
        library.play(a, in: list.tracks)
        try check(library.playing && abs(library.duration - 1.5) < 0.02, "AVAudioPlayer 加载并启动静音 WAV")
        try check(library.recentSongs == [a], "启动本地播放后记录历史")
        library.openVideo(video, in: list.tracks)
        try check(library.videoRows == [video] && !library.playing && library.current == a, "底部视频面板暂停本地播放并保留队列")
        library.toggle()
        try check(library.playing && library.video == nil && library.videoRows.isEmpty, "恢复本地播放时关闭视频面板")
        library.pause()
        library.seek(to: 1.16)
        try await Task.sleep(nanoseconds: 400_000_000)
        try check(!library.playing && library.current == a && abs(library.elapsed - 1.16) < 0.05, "暂停后拖动不会触发自动切歌")
        library.toggle()
        try await waitFor { library.current == b }
        try check(library.current == b && library.playing && library.volume == 0.35, "自然结束触发下一首，跳过视频并保留音量")
        try check(library.recentSongs == [b, a], "自动连播记录下一首")
        library.step(forward: false)
        library.enqueueNext(c)
        library.step(forward: true)
        try check(library.current == c && library.playing, "手动切换与下一首优先级")
        library.cycleRepeat()
        library.cycleRepeat()
        library.seek(to: 2.7)
        try await waitFor { library.elapsed < 1 }
        try check(library.current == c && library.playing && library.elapsed < 1, "单曲自然结束后重新播放")
        library.cycleRepeat()
        library.choose(b)
        library.seek(to: 3.7)
        try await waitFor { !library.playing }
        try check(!library.playing && library.elapsed < 0.1 && library.current == b, "顺序播放结束后停在最后一首")
        library.toggle()
        try check(library.playing && library.current == b, "结束后可以重播")
        library.pause()
        library.choose(a)
        try check(library.remove(playlistID: list.id, trackID: a.id) && library.current == c && library.playing, "移除播放中的曲目后衔接剩余队列")
        library.clearOthers()
        try check(library.queue.tracks == [c] && library.songs.count == 3, "清理队列不删除资料库歌曲")
        try check(library.remove(playlistID: list.id) && !library.playing && library.current == nil, "删除歌单后停止播放并清空队列")
    }

    @MainActor static func main() async {
        do { try await run() }
        catch { print("播放检查失败，\(error)"); exit(1) }
    }
}
