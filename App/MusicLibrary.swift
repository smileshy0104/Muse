import Foundation
import AVFoundation
import Combine

@MainActor
final class MusicLibrary: ObservableObject {
    @Published private(set) var lists: [Playlist] = []
    @Published private(set) var current: Track?
    @Published private(set) var playing = false
    @Published var problem: String?
    private var player: AVAudioPlayer?
    private var completion: AnyCancellable?
    private var readOnly = false
    private let folder = URL.applicationSupportDirectory.appending(path: "Muse", directoryHint: .isDirectory)
    private var index: URL { folder.appending(path: "library-v1.json") }
    var songs: [Track] { lists.flatMap(\.tracks) }

    init() {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: index.path) {
                lists = try JSONDecoder().decode([Playlist].self, from: Data(contentsOf: index))
            }
        } catch {
            readOnly = true
            problem = "无法读取音乐库，已暂停写入以保留原文件。\n\(error.localizedDescription)"
        }
    }

    private func commit(_ next: [Playlist]) throws {
        if readOnly { throw CocoaError(.fileWriteNoPermission) }
        try JSONEncoder().encode(next).write(to: index, options: .atomic)
        lists = next
    }

    @discardableResult
    func add(_ list: Playlist) -> Bool {
        do {
            try commit([list] + lists)
            return true
        } catch {
            problem = "无法保存歌单。\n\(error.localizedDescription)"
            return false
        }
    }

    func favorite(_ song: Track) {
        var next = lists
        for i in next.indices {
            guard let j = next[i].tracks.firstIndex(where: { $0.id == song.id }) else { continue }
            next[i].tracks[j].liked.toggle()
            do { try commit(next) } catch { problem = error.localizedDescription }
            return
        }
    }

    func importFiles(_ urls: [URL]) async -> UUID? {
        guard !urls.isEmpty, !readOnly else { return nil }
        let destination = folder
        do {
            let list = try await Task.detached(priority: .userInitiated) {
                var copied: [URL] = []
                var tracks: [Track] = []
                do {
                    for source in urls {
                        let access = source.startAccessingSecurityScopedResource()
                        defer { if access { source.stopAccessingSecurityScopedResource() } }
                        let name = UUID().uuidString + "." + source.pathExtension
                        let copy = destination.appending(path: name)
                        try FileManager.default.copyItem(at: source, to: copy)
                        copied.append(copy)
                        let title = source.deletingPathExtension().lastPathComponent
                        tracks.append(Track(title: title, artist: "本地音乐", source: .file(name)))
                    }
                    return Playlist(name: "本地音乐 · " + Date.now.formatted(date: .numeric, time: .shortened), tracks: tracks)
                } catch {
                    for url in copied { try? FileManager.default.removeItem(at: url) }
                    throw error
                }
            }.value
            if add(list) { return list.id }
            for track in list.tracks {
                if case .file(let name) = track.source { try? FileManager.default.removeItem(at: folder.appending(path: name)) }
            }
        } catch { problem = "导入失败，原文件未改动。\n\(error.localizedDescription)" }
        return nil
    }

    func play(_ track: Track) {
        guard case let .file(name) = track.source, !name.contains("/"), !name.contains("..") else { return }
        do {
            let next = try AVAudioPlayer(contentsOf: folder.appending(path: name))
            #if os(iOS)
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            #endif
            guard next.play() else { problem = "播放失败，请检查音频格式。"; return }
            player?.stop()
            player = next
            current = track
            playing = true
            completion = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect().sink { [weak self] _ in
                guard let self, self.playing, self.player?.isPlaying == false else { return }
                self.playing = false
                self.completion = nil
            }
        } catch { problem = "无法打开音频。\n\(error.localizedDescription)" }
    }

    func pause() {
        player?.pause()
        playing = false
    }

    func toggle() {
        if playing { pause() }
        else if let player, completion != nil { playing = player.play() }
        else if let current { play(current) }
    }
}
