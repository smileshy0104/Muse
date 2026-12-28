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
        var attempts = 0
        let retried = try await short.playerURL { _ in
            attempts += 1
            if attempts == 1 { throw URLError(.timedOut) }
            return try VideoImport.address("https://www.bilibili.com/video/BV1uT4y1P7CX?p=2&t=15")
        }
        try check(attempts == 2 && retried == fullURL, "短链接超时只重试一次并保留起点")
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
        library.openVideo(parts[0], in: selection)
        library.setSleepTimer(.endOfTrack)
        library.videoStarted(parts[0])
        library.videoEnded(session: library.videoSession, continuous: true)
        try check(library.video == parts[0] && library.sleepTimer == nil, "本曲结束定时优先于视频连播")
        library.setSleepTimer(.deadline(.now))
        library.setSleepTimer(nil)
        await Task.yield()
        try check(library.video != nil, "取消定时不会停止播放")
        library.setSleepTimer(.deadline(.now))
        try await waitFor { library.video == nil }
        try check(library.video == nil && library.sleepTimer == nil, "定时到期时关闭在线播放器")
        try checkVideoSeek()
        try checkVideoModes(in: folder.appending(path: "video-modes"))
        try await checkVideoAudio(in: folder.appending(path: "video-audio"))
        var queue = PlaybackQueue()
        queue.start(list.tracks + [a], at: a.id, shuffle: false)
        try check(queue.tracks == [a,b,c] && queue.neighbor(forward: false) == nil, "队列排除视频、去重并保持原顺序")
        queue.toggleShuffle()
        try check(queue.current == a && Set(queue.tracks.map(\.id)).count == 3 && queue.index == 0, "随机播放保留当前曲目且不重复")
        queue.toggleShuffle()
        try check(queue.tracks == [a,b,c], "关闭随机恢复歌单顺序")
        queue.move(from: IndexSet([0, 2]), to: 3)
        try check(queue.tracks == [b, a, c] && queue.current == a, "拖动多首歌曲保持当前曲目和相对顺序")
        queue.move(from: IndexSet(integer: 1), to: 0)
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
        let suite = "MuseMixed-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(true, forKey: "mixedPlayback")
        let mixed = MusicLibrary(folder: folder, preferences: preferences)
        mixed.setVolume(0.25)
        mixed.openVideo(video, in: [video, b])
        let firstVideo = MusicLibrary(folder: folder, preferences: preferences)
        try check(firstVideo.queue.tracks == [video, b] && firstVideo.current == b && firstVideo.elapsed == 0 &&
                  firstVideo.video == nil && !firstVideo.playing, "首次从 B 站开始播放也能恢复混合队列")
        mixed.setVideoMode(.shuffle)
        try check(MusicLibrary(folder: folder, preferences: preferences).queue.shuffled, "在线切换随机模式后立即保存")
        mixed.setVideoMode(.ordered)
        mixed.clearOthers()
        try check(MusicLibrary(folder: folder, preferences: preferences).queue.tracks.isEmpty, "清空本地返回点后丢弃旧进度")
        mixed.closeVideo()
        mixed.openVideo(video, in: list.tracks)
        mixed.setVideoMode(.shuffle)
        try check(mixed.video == video && mixed.videoRows.first == video && mixed.queue.shuffled,
                  "混合随机队列保留正在播放的在线曲目")
        mixed.setVideoMode(.ordered)
        mixed.enqueueNext(c)
        try check(mixed.nextVideo == c && mixed.videoNeighbor(forward: false) == a, "混合队列支持下一首优先和返回上一首")
        mixed.closeVideo()
        try check(mixed.current == a && !mixed.playing && mixed.video == nil, "关闭混合队列的在线面板后本地保持暂停")
        mixed.seek(to: 0.8)
        mixed.openVideo(video, in: list.tracks)
        mixed.closeVideo()
        try check(mixed.current == a && !mixed.playing && abs(mixed.elapsed - 0.8) < 0.02,
                  "手动打开并关闭在线曲目后保留本地暂停位置")
        mixed.choose(video)
        mixed.enqueueNext(c)
        let duringVideo = MusicLibrary(folder: folder, preferences: preferences)
        try check(duringVideo.video == nil && duringVideo.current == a && abs(duringVideo.elapsed - 0.8) < 0.02 &&
                  duringVideo.queue.tracks == [a, video, c, b],
                  "在线期间退出后恢复混合顺序和本地暂停点")
        mixed.closeVideo()
        try check(abs(mixed.elapsed - 0.8) < 0.02, "从队列切到在线曲目也保留本地进度")
        let restored = MusicLibrary(folder: folder, preferences: preferences)
        try check(restored.current == a && abs(restored.elapsed - 0.8) < 0.02,
                  "重启后保留混合队列返回位置")
        mixed.openVideo(video, in: [video, b])
        let changed = MusicLibrary(folder: folder, preferences: preferences)
        try check(changed.current == b && changed.queue.tracks == [video, b] && changed.elapsed == 0,
                  "切换混合歌单后从新歌单的本地曲目起点恢复")
        mixed.closeVideo()
        let testFolder = folder.appending(path: "health")
        let health = MusicLibrary(folder: testFolder, preferences: preferences)
        let stale = try audioFile(in: testFolder, seconds: 1)
        var playable = try audioFile(in: testFolder, seconds: 2)
        let testList = Playlist(name: "混合", tracks: [video, playable, stale])
        try check(health.add(testList), "创建临时健康检查歌单")
        health.openVideo(video, in: testList.tracks)
        let activeSession = health.videoSession
        health.moveVideoRows(from: IndexSet(integer: 2), to: 1)
        let reordered = MusicLibrary(folder: testFolder, preferences: preferences)
        try check(health.videoSession == activeSession && reordered.queue.tracks == [video, stale, playable], "混合队列拖动后保持会话并记住顺序")
        try FileManager.default.removeItem(at: testFolder.appending(path: stale.title))
        _ = try await health.checkAudio()
        playable.audioDigest = try AudioImport.digest(testFolder.appending(path: playable.title))
        try check(health.videoSession == activeSession && health.videoRows == [video, playable], "检查后立即从混合队列移除缺失歌曲")
        health.closeVideo()
        try check(health.current == playable && health.duration > 0 && !health.playing, "关闭在线面板回到有效本地歌曲")
        if CommandLine.arguments.contains("--no-output") { return }
        var duplicate = Track(title: "保留版本", artist: "静音", source: playable.source)
        try check(health.add(Playlist(name: "重复版本", tracks: [duplicate])), "添加相同内容的另一条记录")
        health.play(duplicate, in: [duplicate, playable])
        health.play(playable, in: [duplicate, playable])
        health.pause()
        health.seek(to: 0.7)
        let report = try await health.checkAudio()
        duplicate.audioDigest = playable.audioDigest
        try await health.mergeDuplicates(report.groups[0], keeping: duplicate.id)
        let savedMerge = MusicLibrary(folder: testFolder, preferences: preferences)
        try check(savedMerge.queue.tracks == [duplicate] && abs(savedMerge.elapsed - 0.7) < 0.05 &&
                  savedMerge.playCounts[duplicate.id] == 2 && savedMerge.recentTrackIDs == [duplicate.id],
                  "合并正在收听的重复歌曲后保留队列、进度、播放次数和最近记录")
        mixed.play(a, in: list.tracks)
        mixed.seek(to: 1.4)
        try await waitFor { mixed.video == video }
        try check(mixed.mixedVideo && !mixed.playing && mixed.nextVideo == b && mixed.videoRows == list.tracks,
                  "本地自然结束后保留混合队列并切到在线曲目")
        let session = mixed.videoSession
        mixed.videoStarted(video, session: session)
        mixed.videoEnded(session: session, continuous: true)
        try check(mixed.playing && mixed.current == b && mixed.video == nil && mixed.volume == 0.25,
                  "在线曲目结束后切回本地并保留音量")
        mixed.videoEnded(session: session, continuous: true)
        try check(mixed.current == b, "过期在线事件不能跳过本地曲目")
        mixed.openVideo(video, in: list.tracks)
        mixed.setSleepTimer(.endOfTrack)
        mixed.videoStarted(video)
        mixed.videoEnded(session: mixed.videoSession, continuous: true)
        try check(mixed.video == video && mixed.sleepTimer == nil, "本曲结束定时优先于混合连播")
        mixed.stepVideo(forward: false)
        try check(mixed.playing && mixed.current == a, "在线曲目可以回到本地上一首")
        preferences.set(false, forKey: "videoContinuous")
        mixed.seek(to: 1.4)
        try await waitFor { !mixed.playing }
        try check(mixed.video == nil && !mixed.playing, "关闭连播后不自动加载在线曲目")
        mixed.pause()
        let missing = Track(title: "文件丢失", artist: "", source: .file(UUID().uuidString + ".wav"))
        library.play(missing, in: [missing, a])
        try await waitFor { library.playing }
        try check(library.playing && library.current == a && library.playbackNotice != nil, "文件缺失时跳到下一首并提示")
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
        library.setSleepTimer(.endOfTrack)
        library.seek(to: 2.7)
        try await waitFor { !library.playing }
        try check(!library.playing && library.sleepTimer == nil, "睡眠定时优先于单曲循环")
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

    @MainActor static func checkVideoAudio(in folder: URL) async throws {
        let music = MusicLibrary(folder: folder)
        let rows = try VideoImport.parse("BV1uT4y1P7CX", timestamps: "P1 甲\nP2 乙\nP3 丙")
        let audible = MusicLibrary.VideoAudio(muted: false, volume: 0.25)!
        let quiet = MusicLibrary.VideoAudio(muted: true, volume: 0.6)!
        let zero = MusicLibrary.VideoAudio(muted: false, volume: 0)!
        try check(MusicLibrary.VideoAudio(muted: false, volume: .nan) == nil &&
                  MusicLibrary.VideoAudio(muted: false, volume: 1.1) == nil, "拒绝无效网页音量")
        music.openVideo(rows[0], in: rows)
        let first = music.videoSession
        music.videoStarted(rows[0], session: first)
        music.videoEnded(session: first, continuous: true, audio: audible)
        let url = try await rows[1].playerURL(muted: music.initialVideoAudio?.startsMuted)
        try check(music.video == rows[1] && music.initialVideoAudio == audible && url.query?.hasSuffix("&muted=0") == true,
                  "自动连播继承音量，明确请求下一分 P 有声播放")
        music.videoEnded(session: first, continuous: true, audio: quiet)
        try check(music.initialVideoAudio == audible, "旧页面不能覆盖新分 P 的声音状态")
        music.videoStarted(rows[1], session: music.videoSession)
        music.videoEnded(session: music.videoSession, continuous: true, audio: quiet)
        let mutedURL = try await rows[2].playerURL(muted: music.initialVideoAudio?.startsMuted)
        try check(music.initialVideoAudio == quiet && mutedURL.query?.hasSuffix("&muted=1") == true,
                  "主动静音后连播保持静音并保留原音量")
        music.setVideoMode(.repeatOne)
        music.videoStarted(rows[2], session: music.videoSession)
        music.videoEnded(session: music.videoSession, continuous: true, audio: zero)
        try check(music.video == rows[2] && music.initialVideoAudio == zero && zero.startsMuted,
                  "单曲循环时音量为零不会突然出声")
        music.selectVideo(rows[0].id)
        try check(music.initialVideoAudio == nil, "手动选曲不套用过期的连播音量")
        let beforeStep = music.videoSession
        music.videoAudioChanged(audible, session: beforeStep)
        music.stepVideo(forward: true)
        try check(music.video == rows[1] && music.videoPlayRequested && music.initialVideoAudio == audible,
                  "刘海下一首主动播放并继承当前网页音量")
        music.videoAudioChanged(quiet, session: music.videoSession)
        music.videoAudioChanged(audible, session: beforeStep)
        music.stepVideo(forward: false)
        try check(music.video == rows[0] && music.videoPlayRequested && music.initialVideoAudio == quiet,
                  "刘海上一首保留用户静音，忽略旧页面音量事件")
        let atStart = music.videoSession
        music.stepVideo(forward: false)
        try check(music.videoSession == atStart, "队首点击上一首不重载")
        music.videoStarted(rows[0], session: music.videoSession)
        music.videoEnded(session: music.videoSession, continuous: true, audio: audible)
        try check(!music.videoPlayRequested, "自动连播不继承手动播放请求")
        music.closeVideo()
        try check(music.initialVideoAudio == nil && music.volume == 1, "关闭视频清除临时声音状态且不影响本地音量")
    }

    @MainActor static func checkVideoSeek() throws {
        let progress = MusicLibrary.VideoProgress()
        var requests: [UUID] = []
        progress.sendSeek = { _, request in requests.append(request) }
        progress.update(elapsed: 5, duration: 60)
        progress.seek(to: 40)
        progress.update(elapsed: 5.2, duration: 60)
        try check(progress.elapsed == 40 && requests.count == 1, "点击后立即显示目标，忽略排队中的旧进度")
        progress.seek(to: 12)
        progress.update(elapsed: 40, duration: 60, request: requests[0])
        try check(progress.elapsed == 12 && requests.count == 2, "连续点击只接受最后一次跳转")
        progress.update(elapsed: 12, duration: 60, request: requests[1])
        progress.update(elapsed: 12.5, duration: 60)
        progress.seek(to: 12.51)
        try check(progress.elapsed == 12.5 && requests.count == 2, "确认后继续更新进度，跳过极小的重复跳转")
        progress.seek(to: 30)
        progress.seekFailed(requests.last!)
        try check(progress.elapsed == 12.5 && requests.count == 3, "跳转失败时恢复已确认的进度")
        progress.seek(to: 25)
        progress.session = UUID()
        progress.update(elapsed: 0, duration: 10)
        progress.update(elapsed: 25, duration: 60, request: requests.last)
        try check(progress.elapsed == 0 && progress.duration == 10, "切换分曲后忽略上一首的跳转确认")
    }

    @MainActor static func checkVideoModes(in folder: URL) throws {
        let suite = "Muse.VideoMode.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let music = MusicLibrary(folder: folder, preferences: prefs)
        let directory = (1...98).map { "P\($0) 曲目\($0)" }.joined(separator: "\n")
        let rows = try VideoImport.parse("BV1uT4y1P7CX", timestamps: directory)
        let list = Playlist(name: "分 P 合集", tracks: rows)
        guard music.add(list) else { throw Failure(description: "临时视频歌单") }
        music.openVideo(rows[1], in: rows)
        let initial = music.videoSession
        try check(music.videoProgress.usesAudio && music.videoProgress.source == .preferAudio &&
                  music.videoProgress.quality == .best, "首次加载优先使用最高可用音质")
        music.audioUnavailable(session: initial)
        try check(music.videoSession != initial && music.videoProgress.fallback && !music.videoProgress.usesAudio &&
                  music.video == rows[1] && music.videoRows == rows, "音轨不可用时在原队列回退同一分 P")
        prefs.set("audioOnly", forKey: "biliSource")
        prefs.set("saving", forKey: "biliQuality")
        music.reloadVideo()
        let strict = music.videoSession
        music.audioUnavailable(session: initial)
        try check(music.videoSession == strict && music.videoProgress.state == .loading &&
                  music.videoProgress.quality == .saving, "省流模式忽略上次会话的错误")
        music.videoProgress.update(elapsed: 2, duration: 12)
        music.audioUnavailable(session: strict)
        try check(music.videoProgress.state == .failed && music.videoProgress.usesAudio &&
                  music.videoProgress.duration == 0, "仅纯音频失败后停止播放并清空进度")
        prefs.set("video", forKey: "biliSource")
        music.reloadVideo()
        try check(!music.videoProgress.usesAudio && !music.videoProgress.fallback, "可直接选择官方视频")
        prefs.removeObject(forKey: "biliSource")
        prefs.removeObject(forKey: "biliQuality")
        music.reloadVideo()
        music.videoStarted(rows[1])
        music.videoProgress.update(elapsed: 21, duration: 50)
        music.audioUnavailable(session: music.videoSession)
        try check(music.videoProgress.state == .failed && !music.videoProgress.fallback, "播放中断时避免自动从头播放视频")
        music.reloadVideo()
        try check(music.videoProgress.retryOffset == 21, "纯音频中断后重试保留分曲内位置")
        let session = music.videoSession
        music.videoStarted(rows[1], session: session)
        try check(music.videoMode == .ordered && music.nextVideo == rows[2], "默认顺序播放：P2 预览 P3")
        music.setVideoMode(.shuffle)
        let shuffled = music.videoRows
        try check(music.videoSession == session && shuffled.first == rows[1] && shuffled.count == 98 && Set(shuffled.map(\.id)).count == 98, "随机模式保留当前页面，98 个分 P 每轮各一次")
        let restored = MusicLibrary(folder: folder, preferences: prefs)
        try check(restored.videoMode == .shuffle && restored.video == nil, "重启记住视频模式，不自动打开网页")
        music.videoEnded(session: session, continuous: true)
        try check(music.video == shuffled[1] && music.nextVideo == shuffled[2], "随机连播与预览一致")
        music.selectVideo(shuffled[3].id)
        try check(music.videoRows == shuffled && music.nextVideo == shuffled[4], "手动切换不重新打乱队列")
        music.selectVideo(rows[1].id)
        let second = music.videoSession
        music.videoStarted(rows[1], session: second)
        music.setVideoMode(.ordered)
        try check(music.videoRows == rows && music.videoSession == second, "切回顺序不重载并恢复原始分 P 次序")
        music.videoEnded(session: second, continuous: true)
        try check(music.video == rows[2], "切回顺序后 P2 自动接 P3")
        let third = music.videoSession
        music.videoStarted(rows[2], session: third)
        music.setVideoMode(.repeatOne)
        try check(music.nextVideo == rows[2] && music.videoSession == third, "单曲循环不会立即重新开始")
        music.videoEnded(session: third, continuous: true)
        let replay = music.videoSession
        try check(music.video == rows[2] && replay != third, "自然结束后重播同一分 P")
        music.videoStarted(rows[2], session: replay)
        music.videoEnded(session: third, continuous: true)
        try check(music.videoSession == replay, "忽略上轮结束通知")
        music.videoEnded(session: replay, continuous: false)
        try check(music.videoSession == replay, "关闭自动连播时不循环")
        music.selectVideo(rows[3].id)
        try check(music.video == rows[3] && music.videoMode == .repeatOne, "单曲循环不阻止手动切歌")
        music.setVideoMode(.shuffle)
        guard music.remove(playlistID: list.id, trackID: rows[0].id) else { throw Failure(description: "删除视频") }
        music.setVideoMode(.ordered)
        try check(music.videoRows == Array(rows.dropFirst()) && music.video == rows[3], "切换模式不会恢复已删除曲目")
        let chapters = try VideoImport.parse("BV1GJ411x7h7", timestamps: "00:00 一\n00:12 二\n00:22 三")
        music.openVideo(chapters[0], in: chapters)
        let page = music.videoProgress
        page.update(elapsed: 10, duration: 12)
        var offset = -1
        page.changeChapter = { start, _, _ in offset = start }
        let oldSession = music.videoSession
        music.videoStarted(chapters[0], session: music.videoSession)
        music.videoEnded(session: music.videoSession, continuous: true)
        try check(music.video == chapters[1] && music.video?.link?.query == "p=1&t=12", "同一分 P 的时间戳切换到下一首起点")
        try check(page === music.videoProgress && oldSession != music.videoSession && offset == 12,
                  "同一分 P 连播复用页面并更新分曲事件标识")
        music.videoStarted(chapters[1], session: music.videoSession)
        music.videoEnded(session: oldSession, continuous: true)
        try check(music.video == chapters[1], "旧分曲迟到的结束通知不会触发跳曲")
        music.videoEnded(session: music.videoSession, continuous: false)
        try check(page.state == .ended && music.video == chapters[1], "关闭连播时在当前分曲结束")
        music.reloadVideo()
        try check(page !== music.videoProgress && page.changeChapter == nil, "重新加载时释放旧网页控制器")
        music.audioUnavailable(session: music.videoSession)
        let fallback = music.videoProgress
        fallback.update(elapsed: 1, duration: 10)
        fallback.changeChapter = { _, _, _ in }
        prefs.set("audioOnly", forKey: "biliSource")
        music.stepVideo(forward: true)
        try check(music.videoProgress.usesAudio && fallback.changeChapter == nil, "切换仅纯音频后下一首分曲释放视频播放器")
    }

    @MainActor static func main() async {
        do { try await run() }
        catch { print("播放检查失败，\(error)"); exit(1) }
    }
}
