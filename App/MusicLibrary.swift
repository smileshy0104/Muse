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
    private let folder: URL
    private var index: URL { folder.appending(path: "library-v1.json") }
    var songs: [Track] { lists.flatMap(\.tracks) }

    init(folder: URL = URL.applicationSupportDirectory.appending(path: "Muse", directoryHint: .isDirectory)) {
        self.folder = folder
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
        if let current {
            if let updated = songs.first(where: { $0.id == current.id }) {
                if current != updated { self.current = updated }
            } else {
                player?.stop()
                completion = nil
                player = nil
                playing = false
                self.current = nil
            }
        }
    }

    func rename(_ list: Playlist, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = lists.firstIndex(where: { $0.id == list.id }) else { return }
        var next = lists
        next[index].name = trimmed
        do { try commit(next) } catch { problem = error.localizedDescription }
    }

    func update(_ track: Track, title: String, artist: String, link: String) throws {
        var next = lists
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw ImportFailure.noTitle(1) }
        for i in next.indices {
            guard let j = next[i].tracks.firstIndex(where: { $0.id == track.id }) else { continue }
            if let url = track.link, link != url.absoluteString {
                let replacement = try VideoImport.parse(link)[0]
                if replacement.link != url { next[i].tracks[j].source = replacement.source }
            }
            next[i].tracks[j].title = title
            next[i].tracks[j].artist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
            try commit(next)
            return
        }
        throw CocoaError(.fileNoSuchFile)
    }

    // A track belongs to exactly one playlist in the v1 schema. Commit before
    // deleting managed copies, and never remove a file still in another list.
    func remove(playlistID: UUID, trackID: UUID? = nil) -> Bool {
        var next = lists
        guard let i = next.firstIndex(where: { $0.id == playlistID }) else { return false }
        let removed = next[i].tracks.filter { trackID == nil || $0.id == trackID }
        if trackID == nil { next.remove(at: i) }
        else { next[i].tracks.removeAll { $0.id == trackID } }
        do { try commit(next) } catch { problem = error.localizedDescription; return false }
        let remaining = Set(songs.compactMap(\.managedFilename))
        for name in Set(removed.compactMap(\.managedFilename)).subtracting(remaining) {
            let copy = folder.appending(path: name)
            guard FileManager.default.fileExists(atPath: copy.path) else { continue }
            do { try FileManager.default.removeItem(at: copy) }
            catch { problem = "已更新资料库，但无法清理音频副本。\n\(error.localizedDescription)" }
        }
        return true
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
        guard let name = track.managedFilename else { return }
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
