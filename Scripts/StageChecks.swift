import AppKit
import SwiftUI
import AVFoundation

typealias MuseState<Value> = SwiftUI.State<Value>

// Standalone macOS checks use only generated silence and bundled illustrations.
@main @MainActor struct StageChecks {
    enum Failure: Error { case failed(String) }
    static func check(_ ok: Bool, _ message: String) throws {
        guard ok else { throw Failure.failed(message) }
        print("✓ \(message)")
    }

    static func main() async throws {
        let covers = try (1...6).map { try Data(contentsOf: URL(fileURLWithPath: "App/Artwork/print\($0).jpg")) }
        let palettes = covers.compactMap(CoverPalette.sample)
        try check(palettes.count == 6 && palettes.dropFirst().allSatisfy { $0 != palettes.first }, "六张原创插画均可取色，配色随封面变化")
        try check(CoverPalette.sample(Data([1,2])) == nil, "损坏封面不参与采样")
        let first = await CoverPalette.load(data: covers[0], id: UUID())
        try check(first == palettes[0] && first != .fallback, "优先使用内嵌封面的配色")
        try check(palettes.allSatisfy { palette in
            [palette.top, palette.bottom, palette.glow].allSatisfy { rgb in
                [rgb.red, rgb.green, rgb.blue].allSatisfy { (0...1).contains($0) }
            }
        }, "取色结果位于 sRGB 分量范围内")
        var phone = PhoneNavigation()
        let listID = UUID()
        try check(phone.tab == .home && phone.path.isEmpty && Set(PhoneTab.allCases.map(\.root)).count == 4, "手机默认首页且四个入口互不重复")
        phone.path = [.recent]
        phone.select(.library)
        phone.path = [.playlists, .list(listID)]
        phone.select(.home)
        try check(phone.path == [.recent], "切换标签后保留原浏览路径")
        phone.select(.home)
        try check(phone.path.isEmpty, "重复点击标签返回根页面")
        phone.select(.search)
        phone.path = [.list(listID)]
        phone.removeList(listID)
        try check(phone.path.isEmpty, "删除歌单后退出搜索中的歌单详情")
        phone.select(.library)
        try check(phone.path == [.playlists], "删除歌单同步清理其他标签，不丢失上级页面")
        phone.select(.liked)
        phone.showImport(listID)
        try check(phone.tab == .library && phone.path == [.list(listID)], "导入完成直达资料库歌单")
        try check(PlayerSwipe.accepts(CGSize(width: 5, height: -50), up: true) && PlayerSwipe.accepts(CGSize(width: 3, height: 55), up: false), "上滑展开和下滑收起")
        try check(!PlayerSwipe.accepts(CGSize(width: 60, height: 45), up: false) && !PlayerSwipe.accepts(CGSize(width: 3, height: 18), up: false) && !PlayerSwipe.accepts(CGSize(width: 1, height: 60), up: true), "忽略斜滑、短滑和逆向手势")
        guard CommandLine.arguments.contains("--render") else { return }
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let library = MusicLibrary(folder: folder)
        defer { library.pause(); try? FileManager.default.removeItem(at: folder) }
        let name = UUID().uuidString + ".wav"
        do {
            let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480000)!
            buffer.frameLength = buffer.frameCapacity
            buffer.floatChannelData![0].update(repeating: 0, count: Int(buffer.frameLength))
            let file = try AVAudioFile(forWriting: folder.appending(path: name), settings: format.settings)
            try file.write(from: buffer)
        }
        let rows = ["暮色列车", "松林深处", "夜航 · 一首很长很长的歌名用来检查窄屏布局"].enumerated().map { i, title in
            var song = Track(title: title, artist: "林屿", source: .file(name))
            song.album = "落日漫游"
            song.cover = covers[i]
            return song
        }
        guard library.add(Playlist(name: "静音验证", tracks: rows)) else { throw Failure.failed("临时资料库") }
        library.play(rows[0], in: rows)
        library.seek(to: 16)
        let before = library.elapsed
        let out = URL(fileURLWithPath: ".build/muse-checks", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for (w, h) in [(1180, 800), (800, 540), (844, 390), (568, 320), (390, 844), (320, 568)] {
            let size = CGSize(width: w, height: h)
            let stage = StageFixture(library: library).frame(width: size.width, height: size.height)
            let host = NSHostingView(rootView: stage)
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            window.orderBack(nil)
            try await Task.sleep(for: .milliseconds(850))
            host.layoutSubtreeIfNeeded()
            try check(abs(host.bounds.width - size.width) < 1 && abs(host.bounds.height - size.height) < 1, "沉浸页布局 \(w)×\(h) pt")
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Failure.failed("渲染") }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: out.appending(path: "stage-\(w).png"))
            if w == 1180 {
                try check(library.playing && library.current == rows[0] && library.elapsed > before, "进入沉浸页不重置当前进度")
                library.step(forward: true)
                try await Task.sleep(for: .milliseconds(450))
                try check(library.playing && library.current == rows[1] && library.queue.tracks == rows, "展开时切歌继续使用同一队列")
            }
            if w == 390 { library.step(forward: true); library.pause() }
            window.orderOut(nil)
            window.contentView = nil
        }
        try check(!library.playing && library.current == rows.last, "收起时保留暂停状态和曲目")
        let sample = "[00:01]清晨\n[00:04.25]列车驶过\n[00:08]湖面亮起来\n[01:01]超出时长"
        let lyrics = try Lyrics.parse(Data(sample.utf8))
        try library.setLyrics(lyrics, for: rows[0].id)
        try check(library.current == rows.last && library.queue.tracks.first?.lyrics == lyrics, "切歌后导入仍绑定原曲目")
        library.choose(library.queue.tracks[0])
        library.pause()
        library.seekToLyric(lyrics.lines[1], trackID: rows[0].id)
        try check(!library.playing && abs(library.elapsed - 4.25) < 0.02, "暂停时点击歌词只跳转，不自动播放")
        library.seekToLyric(lyrics.lines[3], trackID: rows[0].id)
        library.seekToLyric(lyrics.lines[0], trackID: rows[1].id)
        try check(abs(library.elapsed - 4.25) < 0.02, "忽略越界时间点及旧曲目的跳转")
        library.toggle()
        library.seekToLyric(lyrics.lines[2], trackID: rows[0].id)
        try await Task.sleep(for: .milliseconds(150))
        try check(library.playing && lyrics.activeIndex(at: library.elapsed) == 2, "播放中跳转后继续播放并匹配目标行")
        for w in [320, 390, 844] {
            let controls = VStack(spacing: 6) {
                PhoneMiniPlayer(library: library, song: rows[0]) {}
                PhoneTabs(selected: .library) { _ in }
            }.frame(width: CGFloat(w)).background(Color.white).environment(\.colorScheme, .light)
            let host = NSHostingView(rootView: controls)
            let size = host.fittingSize
            try check(size.width == CGFloat(w) && (110...148).contains(size.height), "手机播放与导航栏高度适配 \(w) pt")
            host.frame = CGRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Failure.failed("手机播放条渲染") }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: out.appending(path: "phone-\(w).png"))
            window.contentView = nil
        }
        try library.setLyrics(nil, for: rows[0].id)
        try check(library.playing && library.current?.lyrics == nil && library.elapsed >= 8, "移除歌词不重载播放器")
    }
}

private struct StageFixture: View {
    @ObservedObject var library: MusicLibrary
    var body: some View {
        if let song = library.current { PlayerStage(library: library, song: song) {} }
    }
}
