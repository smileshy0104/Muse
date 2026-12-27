import Foundation
import AVFoundation
import Combine
#if os(macOS)
import AppKit
#endif

@MainActor
final class MusicLibrary: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var lists: [Playlist] = []
    @Published private(set) var queue = PlaybackQueue()
    @Published private(set) var recentTrackIDs: [UUID] = []
    @Published private(set) var video: Track?
    @Published private(set) var videoRows: [Track] = []
    @Published private(set) var videoMode: VideoMode = .ordered
    private var videoOriginal: [Track] = []

    enum BiliSource: String, CaseIterable {
        case preferAudio, audioOnly, video

        var title: String {
            switch self {
            case .preferAudio: return "优先纯音频"
            case .audioOnly: return "仅纯音频"
            case .video: return "官方视频"
            }
        }
    }
    enum BiliQuality: String, CaseIterable {
        case best, standard, saving

        var title: String {
            switch self {
            case .best: return "最高可用音质"
            case .standard: return "标准音质"
            case .saving: return "省流音质"
            }
        }
    }

    enum VideoMode: String, CaseIterable {
        case ordered, shuffle, repeatOne

        var title: String {
            switch self {
            case .ordered: return "顺序播放"
            case .shuffle: return "随机播放"
            case .repeatOne: return "单曲循环"
            }
        }

        var symbol: String {
            switch self {
            case .ordered: return "arrow.right"
            case .shuffle: return "shuffle"
            case .repeatOne: return "repeat.1"
            }
        }
    }
    struct VideoAudio: Equatable {
        let muted: Bool
        let volume: Double

        var startsMuted: Bool { muted || volume == 0 }

        init?(muted: Bool, volume: Double) {
            guard (0...1).contains(volume) else { return nil }
            self.muted = muted
            self.volume = volume
        }
    }

    // Keep frequent time updates out of the library view hierarchy.
    @MainActor final class VideoProgress: ObservableObject {
        let source: BiliSource
        let quality: BiliQuality
        let fallback: Bool
        var retryOffset: Double = 0
        var usesAudio: Bool { source != .video && !fallback }

        init(source: BiliSource = .preferAudio, quality: BiliQuality = .best, fallback: Bool = false) {
            self.source = source
            self.quality = quality
            self.fallback = fallback
        }

        enum State { case loading, playing, buffering, paused, ended, failed }
        @Published var state: State = .loading
        @Published var audio = VideoAudio(muted: false, volume: 1)!
        var session = UUID() {
            didSet { pendingSeek = nil }
        }
        @Published private(set) var elapsed: Double = 0
        @Published private(set) var duration: Double = 0
        private var pendingSeek: UUID?
        private var confirmedTime: Double = 0
        var sendSeek: ((Double, UUID) -> Void)?
        var toggle: (() -> Void)?
        var setAudio: ((VideoAudio) -> Void)?
        var changeChapter: ((Int, Int?, UUID) -> Void)?

        func disconnect() {
            pendingSeek = nil
            sendSeek = nil
            toggle = nil
            setAudio = nil
            changeChapter = nil
        }

        func seek(to seconds: Double) {
            guard seconds.isFinite, duration > 0, let sendSeek else { return }
            let target = max(0, min(seconds, duration - 0.05))
            guard abs(target - elapsed) > 0.05 else { return }
            let request = UUID()
            pendingSeek = request
            elapsed = target
            sendSeek(target, request)
        }

        func seekFailed(_ request: UUID) {
            guard pendingSeek == request else { return }
            pendingSeek = nil
            elapsed = confirmedTime
        }

        func update(elapsed: Double, duration: Double, request: UUID? = nil) {
            guard elapsed.isFinite, duration.isFinite, duration >= 0, duration < Double(Int.max) else { return }
            // Keep both sliders at the requested position until WebKit catches up.
            guard request == pendingSeek else { return }
            pendingSeek = nil
            if self.duration != duration { self.duration = duration }
            confirmedTime = min(max(0, elapsed), duration)
            if self.elapsed != confirmedTime { self.elapsed = confirmedTime }
        }
    }

    private(set) var videoProgress = VideoProgress()
    var videoSession: UUID { videoProgress.session }
    private(set) var initialVideoAudio: VideoAudio?
    private(set) var videoPlayRequested = false
    private var currentVideoAudio: VideoAudio?
    private var startedSession: UUID?
    private var tracksByID: [UUID: Track] = [:]
    private var covers: [UUID: Data] = [:]
    @Published private(set) var playing = false
    @Published private(set) var volume: Float = 1
    @Published private(set) var playbackNotice: String?
    @Published var problem: String?
    private var player: AVAudioPlayer?
    private var lastAudibleVolume: Float = 1
    var current: Track? { queue.current }
    var elapsed: TimeInterval { player?.currentTime ?? 0 }
    var duration: TimeInterval { player?.duration ?? 0 }
    private(set) var readOnly = false
    private var lastGoodIndex: Data?
    private let artwork: LibraryArtwork
    private var previousIndex: URL { folder.appending(path: "library-previous.json") }
    var hasLocalBackup: Bool { FileManager.default.fileExists(atPath: previousIndex.path) }
    private var playbackIndex: URL { folder.appending(path: "playback-v1.json") }
    private struct PlaybackState: Codable, Equatable {
        let queue: PlaybackQueue.Snapshot
        let seconds: Double
        let volume: Float
        let lastAudibleVolume: Float
    }
    private var lastCheckpoint: PlaybackState?
    private var checkpointTask: Task<Void, Never>?
    private var checkpointError = false
    private let folder: URL
    private let preferences: UserDefaults?
    @Published private(set) var historyEnabled = true
    @Published private(set) var restoreEnabled = true

    func setHistoryEnabled(_ enabled: Bool) {
        historyEnabled = enabled
        preferences?.set(enabled, forKey: "savePlaybackHistory")
    }

    func setRestoreEnabled(_ enabled: Bool) throws {
        if !enabled {
            guard !readOnly else { throw CocoaError(.fileWriteNoPermission) }
            if FileManager.default.fileExists(atPath: playbackIndex.path) {
                try FileManager.default.removeItem(at: playbackIndex)
            }
            lastCheckpoint = nil
            checkpointTask?.cancel()
        }
        restoreEnabled = enabled
        preferences?.set(enabled, forKey: "restorePlayback")
        if enabled {
            checkpoint()
            if playing { scheduleCheckpoints() }
        }
    }
    private var index: URL { folder.appending(path: "library-v1.json") }
    private var recentIndex: URL { folder.appending(path: "recent-v1.json") }
    private(set) var songs: [Track] = []
    private(set) var localSongs: [Track] = []
    private(set) var likedSongs: [Track] = []
    private var searchFields: [String] = []
    private var lastSearch: (query: String, tracks: [Track], playlists: [Playlist])?
    var recentSongs: [Track] { recentTrackIDs.compactMap { tracksByID[$0] } }
    func art(for song: Track) -> Data? { song.cover ?? covers[song.id] }
    func search(_ text: String) -> (tracks: [Track], playlists: [Playlist]) {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return ([], []) }
        if let cached = lastSearch, cached.query == query { return (cached.tracks, cached.playlists) }
        let tracks = searchFields.indices.compactMap { searchFields[$0].localizedStandardContains(query) ? songs[$0] : nil }
        let playlists = lists.filter { $0.name.localizedStandardContains(query) }
        lastSearch = (query, tracks, playlists)
        return (tracks, playlists)
    }

    private func rebuildIndex() {
        lastSearch = nil
        songs = lists.flatMap(\.tracks)
        localSongs = songs.filter { $0.link == nil }
        likedSongs = songs.filter(\.liked)
        searchFields = songs.map { $0.title + " " + $0.artist + " " + ($0.album ?? "") }
        tracksByID.removeAll(keepingCapacity: true)
        covers.removeAll(keepingCapacity: true)
        for list in lists {
            for track in list.tracks {
                tracksByID[track.id] = track
                covers[track.id] = list.cover
            }
        }
    }

    override convenience init() {
        self.init(folder: URL.applicationSupportDirectory.appending(path: "Muse", directoryHint: .isDirectory), preferences: .standard)
    }

    init(folder: URL, preferences: UserDefaults? = nil) {
        self.folder = folder
        self.artwork = LibraryArtwork(folder: folder)
        self.preferences = preferences
        super.init()
        videoMode = preferences?.string(forKey: "videoMode").flatMap(VideoMode.init(rawValue:)) ?? .ordered
        historyEnabled = preferences?.object(forKey: "savePlaybackHistory") as? Bool ?? true
        restoreEnabled = preferences?.object(forKey: "restorePlayback") as? Bool ?? true
        #if os(macOS)
        NotificationCenter.default.addObserver(self, selector: #selector(willQuit), name: NSApplication.willTerminateNotification, object: nil)
        #endif
        #if os(iOS)
        NotificationCenter.default.addObserver(self, selector: #selector(interrupted), name: AVAudioSession.interruptionNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(routeChanged), name: AVAudioSession.routeChangeNotification, object: nil)
        #endif
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: index.path) {
                let bytes = try Data(contentsOf: index)
                lists = try artwork.decode(bytes)
                lastGoodIndex = bytes
            }
        } catch {
            readOnly = true
            let hint = hasLocalBackup ? "可从「＋ → 备份与迁移」预览并恢复上一版。" : ""
            problem = "无法读取音乐库，已暂停写入以保留原文件。\(hint)\n\(error.localizedDescription)"
            return
        }
        rebuildIndex()
        restorePlayback()
        // History is disposable. A damaged sidecar must never lock the library.
        if let data = try? Data(contentsOf: recentIndex), let ids = try? JSONDecoder().decode([UUID].self, from: data) {
            var seen = Set<UUID>()
            recentTrackIDs = Array(ids.filter { tracksByID[$0] != nil && seen.insert($0).inserted }.prefix(30))
        }
    }

    #if os(macOS)
    @objc private func willQuit(_ notification: Notification) { checkpoint() }
    #endif

    private func restorePlayback() {
        guard restoreEnabled, let data = try? Data(contentsOf: playbackIndex),
              let saved = try? JSONDecoder().decode(PlaybackState.self, from: data),
              saved.seconds.isFinite, saved.seconds >= 0,
              (0...1).contains(saved.volume), saved.lastAudibleVolume > 0, saved.lastAudibleVolume <= 1 else { return }
        let files = try? Set(FileManager.default.contentsOfDirectory(atPath: folder.path))
        queue.restore(saved.queue, available: tracksByID, files: files)
        lastCheckpoint = saved
        guard let song = current else { return }
        volume = saved.volume
        lastAudibleVolume = saved.lastAudibleVolume
        load(song, autoplay: false)
        if song.id == saved.queue.selected, saved.seconds < duration { player?.currentTime = saved.seconds }
    }

    func checkpoint() {
        guard restoreEnabled, !readOnly else { return }
        do {
            if let snapshot = queue.snapshot {
                let saved = PlaybackState(queue: snapshot, seconds: elapsed, volume: volume, lastAudibleVolume: lastAudibleVolume)
                guard saved != lastCheckpoint else { return }
                try JSONEncoder().encode(saved).write(to: playbackIndex, options: .atomic)
                lastCheckpoint = saved
            } else if lastCheckpoint != nil {
                if FileManager.default.fileExists(atPath: playbackIndex.path) { try FileManager.default.removeItem(at: playbackIndex) }
                lastCheckpoint = nil
            }
            checkpointError = false
        } catch {
            if !checkpointError { problem = "无法保存续播进度，当前播放不受影响。\n\(error.localizedDescription)" }
            checkpointError = true
        }
    }

    private func scheduleCheckpoints() {
        guard restoreEnabled else { return }
        checkpointTask?.cancel()
        checkpointTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                guard let self, self.playing else { return }
                self.checkpoint()
            }
        }
    }

    private func saveRecent(_ ids: [UUID]) {
        guard !readOnly, ids != recentTrackIDs else { return }
        recentTrackIDs = ids
        do { try JSONEncoder().encode(ids).write(to: recentIndex, options: .atomic) }
        catch { problem = "无法保存最近播放，歌曲仍可播放。\n\(error.localizedDescription)" }
    }

    private func remember(_ id: UUID) {
        guard historyEnabled, tracksByID[id] != nil else { return }
        saveRecent([id] + recentTrackIDs.filter { $0 != id }.prefix(29))
    }

    func clearRecent() { saveRecent([]) }

    func openVideo(_ track: Track, in items: [Track], mode: VideoMode? = nil) {
        var seen = Set<UUID>()
        let rows = items.filter { $0.link != nil && seen.insert($0.id).inserted }
        guard let selected = rows.first(where: { $0.id == track.id }) else { return }
        pause()
        if let mode { setVideoMode(mode) }
        videoOriginal = rows
        arrangeVideos(around: selected)
        if video != nil && (preferences?.object(forKey: "videoAutoplay") as? Bool ?? true) {
            playVideo(selected.id)
        } else {
            selectVideo(selected.id)
        }
    }

    private func arrangeVideos(around selected: Track) {
        videoRows = videoMode == .shuffle
            ? [selected] + videoOriginal.filter { $0.id != selected.id }.shuffled()
            : videoOriginal
    }

    func setVideoMode(_ mode: VideoMode) {
        guard mode != videoMode else { return }
        videoMode = mode
        preferences?.set(mode.rawValue, forKey: "videoMode")
        // Changing order must not replace the playing WebView or its session.
        if let video { arrangeVideos(around: video) }
    }

    func videoAudioChanged(_ audio: VideoAudio, session: UUID) {
        guard session == videoSession, video != nil else { return }
        currentVideoAudio = audio
        if videoProgress.audio != audio { videoProgress.audio = audio }
    }

    func stepVideo(forward: Bool) {
        guard let id = video?.id, let index = videoRows.firstIndex(where: { $0.id == id }) else { return }
        let target = index + (forward ? 1 : -1)
        guard videoRows.indices.contains(target) else { return }
        playVideo(videoRows[target].id)
    }

    func playVideo(_ id: UUID) {
        switchVideo(to: id, audio: currentVideoAudio, manual: true)
    }

    func reloadVideo() {
        guard let video else { return }
        let offset = videoProgress.state == .failed ? videoProgress.retryOffset : 0
        selectVideo(video.id, continuingWith: currentVideoAudio, requestPlay: true)
        videoProgress.retryOffset = offset
    }

    private var preferredSource: BiliSource {
        preferences?.string(forKey: "biliSource").flatMap(BiliSource.init(rawValue:)) ?? .preferAudio
    }

    private var preferredQuality: BiliQuality {
        preferences?.string(forKey: "biliQuality").flatMap(BiliQuality.init(rawValue:)) ?? .best
    }

    func audioUnavailable(session: UUID) {
        guard videoSession == session, videoProgress.usesAudio, let video else { return }
        // Never restart a paused or partially played track in the video player.
        guard videoProgress.source == .preferAudio, preferredSource != .audioOnly,
              startedSession != session, videoProgress.retryOffset == 0, videoProgress.state != .paused else {
            if startedSession == session { videoProgress.retryOffset = videoProgress.elapsed }
            videoProgress.disconnect()
            videoProgress.update(elapsed: 0, duration: 0)
            videoProgress.state = .failed
            return
        }
        let audio = currentVideoAudio
        let requested = videoPlayRequested
        resetVideoSession(fallback: true)
        initialVideoAudio = audio
        currentVideoAudio = audio
        videoPlayRequested = requested
        self.video = video
    }

    private func switchVideo(to id: UUID, audio: VideoAudio?, manual: Bool) {
        guard let selected = videoRows.first(where: { $0.id == id }) else { return }
        if videoProgress.source == preferredSource, videoProgress.quality == preferredQuality,
           let change = videoProgress.changeChapter, videoProgress.duration > 0,
           videoProgress.state != .failed, let link = video?.link,
           case let .video(target, start, end) = selected.source,
           let current = try? VideoImport.address(link.absoluteString), current.id != nil,
           let next = try? VideoImport.address(target.absoluteString),
           current.id == next.id, current.page == next.page {
            // Reuse the document, but give each chapter its own event identity.
            videoProgress.session = UUID()
            videoProgress.retryOffset = 0
            videoProgress.state = .loading
            videoProgress.update(elapsed: 0, duration: 0)
            startedSession = nil
            video = selected
            change(start, end, videoSession)
        } else {
            selectVideo(id, continuingWith: audio, requestPlay: manual)
        }
    }

    func selectVideo(_ id: UUID, continuingWith audio: VideoAudio? = nil, requestPlay: Bool = false) {
        guard let selected = videoRows.first(where: { $0.id == id }) else { return }
        resetVideoSession()
        initialVideoAudio = audio
        currentVideoAudio = audio
        videoPlayRequested = requestPlay
        video = selected
    }

    private func resetVideoSession(fallback: Bool = false) {
        videoProgress.disconnect()
        videoProgress = VideoProgress(source: preferredSource, quality: preferredQuality, fallback: fallback)
        initialVideoAudio = nil
        currentVideoAudio = nil
        videoPlayRequested = false
        startedSession = nil
    }

    var nextVideo: Track? {
        guard let video else { return nil }
        if videoMode == .repeatOne { return video }
        guard let index = videoRows.firstIndex(where: { $0.id == video.id }),
              videoRows.indices.contains(index + 1) else { return nil }
        return videoRows[index + 1]
    }

    func videoStarted(_ track: Track, session: UUID? = nil) {
        guard session == nil || session == videoSession,
              video?.id == track.id, video?.source == track.source else { return }
        videoProgress.state = .playing
        guard startedSession != videoSession else { return }
        startedSession = videoSession
        remember(track.id)
    }

    // Only a natural media end or a known chapter boundary can advance playback.
    // Ignore stale events, including those from the same track before a replay.
    func videoEnded(session: UUID, continuous: Bool, audio: VideoAudio? = nil) {
        guard session == videoSession, startedSession == session else { return }
        startedSession = nil
        videoProgress.state = .ended
        guard !stopAfterTrack(), continuous, !playing, let nextVideo else { return }
        switchVideo(to: nextVideo.id, audio: audio ?? currentVideoAudio, manual: false)
    }

    func closeVideo() {
        resetVideoSession()
        video = nil
        videoRows = []
        videoOriginal = []
    }

    private func commit(_ next: [Playlist]) throws {
        if readOnly { throw CocoaError(.fileWriteNoPermission) }
        try artwork.save(next, rotatingBackup: lastGoodIndex != nil) { bytes in
            if let lastGoodIndex { try lastGoodIndex.write(to: previousIndex, options: .atomic) }
            try bytes.write(to: index, options: .atomic)
            lastGoodIndex = bytes
        }
        lists = next
        rebuildIndex()
        saveRecent(recentTrackIDs.filter { tracksByID[$0] != nil })
        if let id = video?.id {
            if let updated = tracksByID[id] {
                if video?.source != updated.source {
                    resetVideoSession()
                }
                video = updated
                videoRows = videoRows.compactMap { tracksByID[$0.id] }
                videoOriginal = videoOriginal.compactMap { tracksByID[$0.id] }
            } else { closeVideo() }
        }
        let previous = queue.currentID
        let count = queue.tracks.count
        let wasPlaying = playing
        queue.reconcile(songs)
        if previous != queue.currentID {
            stopPlayer()
            if let current { load(current, autoplay: wasPlaying) }
        }
        if count != queue.tracks.count || previous != queue.currentID { checkpoint() }
    }

    func previousLibrary() async throws -> LibraryArchive {
        try await LibraryArchive.localBackup(in: folder)
    }

    // A broken primary index stays read-only until the user explicitly confirms
    // recovery. Preserve the damaged bytes separately before replacing it.
    func recoverPrevious(_ preview: LibraryArchive) async throws {
        guard readOnly else { throw LibraryArchive.Failure.stale }
        let backup = try await previousLibrary()
        guard readOnly, preview.playlists == backup.playlists else { throw LibraryArchive.Failure.stale }
        if FileManager.default.fileExists(atPath: index.path) {
            let saved = folder.appending(path: "library-unreadable-\(UUID().uuidString).json")
            try FileManager.default.copyItem(at: index, to: saved)
        }
        readOnly = false
        do { try commit(backup.playlists) }
        catch { readOnly = true; throw error }
        problem = nil
        restorePlayback()
    }

    func merge(_ archive: LibraryArchive, previewedAgainst snapshot: [Playlist], preferIncoming: Bool) throws {
        guard lists == snapshot else { throw LibraryArchive.Failure.stale }
        let plan = archive.plan(against: lists, preferIncoming: preferIncoming)
        if plan.hasChanges { try commit(plan.lists) }
    }

    func attachAudio(_ source: URL, to id: UUID) async throws {
        guard tracksByID[id]?.needsAudio == true else { throw LibraryArchive.Failure.stale }
        let ext = source.pathExtension.lowercased()
        guard !ext.isEmpty, ext.count <= 12, ext.allSatisfy({ $0.isLetter || $0.isNumber }) else {
            throw LibraryArchive.Failure.audio
        }
        let name = UUID().uuidString + "." + ext
        let copy = folder.appending(path: name)
        do {
            try await Task.detached(priority: .userInitiated) {
                let access = source.startAccessingSecurityScopedResource()
                defer { if access { source.stopAccessingSecurityScopedResource() } }
                let properties = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard properties.isRegularFile == true, properties.isSymbolicLink != true else { throw LibraryArchive.Failure.audio }
                try FileManager.default.copyItem(at: source, to: copy)
                guard let audio = try? AVAudioPlayer(contentsOf: copy), audio.duration > 0, audio.prepareToPlay() else {
                    throw LibraryArchive.Failure.audio
                }
            }.value
            try Task.checkCancellation()
            var next = lists
            for i in next.indices {
                guard let j = next[i].tracks.firstIndex(where: { $0.id == id && $0.needsAudio }) else { continue }
                next[i].tracks[j].source = .file(name)
                try commit(next)
                return
            }
            throw LibraryArchive.Failure.stale
        } catch {
            try? FileManager.default.removeItem(at: copy)
            throw error
        }
    }

    func rename(_ list: Playlist, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = lists.firstIndex(where: { $0.id == list.id }) else { return }
        var next = lists
        next[index].name = trimmed
        do { try commit(next) } catch { problem = error.localizedDescription }
    }

    func track(id: UUID) -> Track? { tracksByID[id] }

    // Resolve the original selection again after the picker returns. Playback may
    // have advanced, or other edits may already have been committed.
    func setLyrics(_ lyrics: Lyrics?, for id: UUID) throws {
        var next = lists
        for i in next.indices {
            guard let j = next[i].tracks.firstIndex(where: { $0.id == id }) else { continue }
            next[i].tracks[j].lyrics = lyrics
            try commit(next)
            return
        }
        throw Lyrics.Failure.unavailable
    }

    func matchingLyrics(for track: Track) -> Lyrics? {
        let artist = Lyrics.key(track.artist)
        guard !["", "未知歌手", "本地音乐", "b站"].contains(artist) else { return nil }
        let title = Lyrics.key(track.title)
        var match: Lyrics?
        for other in songs where other.id != track.id {
            guard let lyrics = other.lyrics, Lyrics.key(other.title) == title,
                  Lyrics.key(other.artist) == artist else { continue }
            if let match, match != lyrics { return nil }
            match = lyrics
        }
        return match
    }

    func matchLyrics(_ urls: [URL]) async throws -> Int {
        var files: [Lyrics.File] = []
        for url in urls {
            try Task.checkCancellation()
            if let file = try? await Lyrics.readFile(url) { files.append(file) }
        }
        try Task.checkCancellation()
        // Resolve against the current library after all file reads. A title alone
        // must be unique even if a different recording already has lyrics.
        var index: [String: Set<UUID>] = [:]
        for track in songs {
            let title = Lyrics.key(track.title), artist = Lyrics.key(track.artist)
            index[title, default: []].insert(track.id)
            index[title + "-" + artist, default: []].insert(track.id)
            index[artist + "-" + title, default: []].insert(track.id)
        }
        var matches: [UUID: [Lyrics]] = [:]
        for file in files {
            guard let candidates = index[file.matchKey] else { continue }
            let ids = candidates.filter { id in
                guard let track = tracksByID[id] else { return false }
                if let title = file.title, title != Lyrics.key(track.title) { return false }
                if let artist = file.artist, artist != Lyrics.key(track.artist) { return false }
                return true
            }
            guard ids.count == 1, let id = ids.first else { continue }
            matches[id, default: []].append(file.lyrics)
        }
        var next = lists
        var count = 0
        for i in next.indices {
            for j in next[i].tracks.indices {
                let track = next[i].tracks[j]
                guard track.lyrics == nil, let found = matches[track.id], found.count == 1 else { continue }
                next[i].tracks[j].lyrics = found[0]
                count += 1
            }
        }
        if count > 0 { try commit(next) }
        return count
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

    @Published private(set) var importProgress: AudioImport.Progress?

    func importFiles(_ urls: [URL]) async -> UUID? {
        await importBatch(urls).playlistID
    }

    func importBatch(_ urls: [URL], roots: [URL]? = nil, appendingTo playlistID: UUID? = nil) async -> AudioImport.Result {
        guard !urls.isEmpty, importProgress == nil else { return AudioImport.Result() }
        guard !readOnly else {
            problem = "资料库当前只读，请先恢复资料库。"
            return AudioImport.Result()
        }
        importProgress = AudioImport.Progress()
        defer { importProgress = nil }
        let existing = localSongs.compactMap(\.managedFilename).map { folder.appending(path: $0) }
        let job = AudioImport(destination: folder, existing: existing, roots: roots ?? urls)
        var batch = await job.run(urls, progress: { self.importProgress = $0 }) { copy, fallback in
            await Self.localTrack(copy, fallback: fallback)
        }
        if !Task.isCancelled, !batch.tracks.isEmpty {
            if let playlistID, let index = lists.firstIndex(where: { $0.id == playlistID }) {
                var next = lists
                next[index].tracks.append(contentsOf: batch.tracks)
                do {
                    try commit(next)
                    batch.playlistID = playlistID
                    return batch
                } catch { problem = "无法更新歌单。\n\(error.localizedDescription)" }
            } else {
                let title = "本地音乐 · " + Date.now.formatted(date: .numeric, time: .shortened)
                let list = Playlist(name: title, tracks: batch.tracks)
                if add(list) {
                    batch.playlistID = list.id
                    return batch
                }
            }
        }
        for file in batch.tracks.compactMap(\.managedFilename) {
            try? FileManager.default.removeItem(at: folder.appending(path: file))
        }
        batch.tracks.removeAll()
        return batch
    }

    private nonisolated static func localTrack(_ url: URL, fallback: String) async -> Track {
        var track = Track(title: fallback, artist: "本地音乐", source: .file(url.lastPathComponent))
        guard let items = try? await AVURLAsset(url: url).load(.commonMetadata) else { return track }
        for item in items {
            if item.commonKey == .commonKeyArtwork {
                if let data = try? await item.load(.dataValue) { track.cover = CoverThumbnail.make(data) }
                continue
            }
            guard item.commonKey == .commonKeyTitle || item.commonKey == .commonKeyArtist || item.commonKey == .commonKeyAlbumName,
                  let value = try? await item.load(.stringValue) else { continue }
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            switch item.commonKey {
            case .commonKeyTitle: track.title = text
            case .commonKeyArtist: track.artist = text
            case .commonKeyAlbumName: track.album = text
            default: break
            }
        }
        return track
    }

    func play(_ track: Track, in items: [Track], shuffle: Bool = false) {
        guard track.managedFilename != nil else { return }
        var next = queue
        next.start(items, at: track.id, shuffle: shuffle)
        guard next.currentID == track.id else { return }
        queue = next
        load(track)
    }

    func choose(_ track: Track) {
        guard queue.tracks.contains(where: { $0.id == track.id }) else { return }
        queue.select(track.id)
        load(track)
    }

    func step(forward: Bool) {
        if let next = queue.neighbor(forward: forward) { choose(next) }
    }

    func enqueueNext(_ track: Track) {
        if current == nil { play(track, in: [track]) }
        else { queue.playNext(track); checkpoint() }
    }

    func removeFromQueue(_ id: UUID) { queue.remove(id); checkpoint() }
    func clearOthers() { queue.keepCurrent(); checkpoint() }
    func toggleShuffle() { queue.toggleShuffle(); checkpoint() }
    func cycleRepeat() {
        switch queue.repeatMode {
        case .off: queue.repeatMode = .all
        case .all: queue.repeatMode = .one
        case .one: queue.repeatMode = .off
        }
        checkpoint()
    }

    func setVolume(_ value: Float) {
        guard value.isFinite else { return }
        volume = min(1, max(0, value))
        if volume > 0 { lastAudibleVolume = volume }
        player?.volume = volume
    }
    func toggleMute() { setVolume(volume > 0 ? 0 : lastAudibleVolume) }

    func seekToLyric(_ line: Lyrics.Line, trackID: UUID) {
        guard line.seconds >= 0 else { return }
        if let video {
            guard video.id == trackID, line.seconds < videoProgress.duration else { return }
            videoProgress.seek(to: line.seconds)
            return
        }
        guard current?.id == trackID, line.seconds < duration else { return }
        seek(to: line.seconds)
    }

    func seek(to seconds: TimeInterval) {
        guard let player, seconds.isFinite else { return }
        objectWillChange.send()
        player.currentTime = min(max(0, seconds), max(0, player.duration - 0.01))
        checkpoint()
    }

    private func stopPlayer() {
        checkpointTask?.cancel()
        player?.delegate = nil
        player?.stop()
        player = nil
        playing = false
        playbackNotice = nil
    }

    private func resume(_ audio: AVAudioPlayer) throws {
        #if os(iOS)
        try AVAudioSession.sharedInstance().setCategory(.playback)
        try AVAudioSession.sharedInstance().setActive(true)
        #endif
        guard audio.play() else { throw CocoaError(.fileReadCorruptFile) }
        if video != nil { closeVideo() }
        playing = true
        if let id = current?.id { remember(id) }
        checkpoint()
        scheduleCheckpoints()
    }

    private func load(_ track: Track, autoplay: Bool = true) {
        stopPlayer()
        guard let name = track.managedFilename else { return }
        do {
            let audio = try AVAudioPlayer(contentsOf: folder.appending(path: name))
            audio.volume = volume
            audio.delegate = self
            guard audio.duration > 0, !autoplay || audio.prepareToPlay() else { throw CocoaError(.fileReadCorruptFile) }
            player = audio
            if autoplay { try resume(audio) }
        } catch {
            stopPlayer()
            playbackNotice = "无法播放「\(track.title)」，请检查文件或切换曲目。"
        }
    }

    enum SleepTimer: Equatable {
        case deadline(Date)
        case endOfTrack
    }
    @Published private(set) var sleepTimer: SleepTimer?
    private var sleepTask: Task<Void, Never>?

    func setSleepTimer(_ timer: SleepTimer?) {
        sleepTask?.cancel()
        sleepTask = nil
        sleepTimer = timer
        guard case let .deadline(end) = timer else { return }
        sleepTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow))) }
            catch { return }
            guard let self, !Task.isCancelled, self.sleepTimer == timer else { return }
            self.setSleepTimer(nil)
            self.pause()
            if self.video != nil { self.closeVideo() }
        }
    }

    private func stopAfterTrack() -> Bool {
        guard sleepTimer == .endOfTrack else { return false }
        setSleepTimer(nil)
        return true
    }

    func pause() {
        checkpointTask?.cancel()
        player?.pause()
        playing = false
        checkpoint()
    }

    func toggle() {
        if playing { pause() }
        else if let player {
            do { try resume(player); playbackNotice = nil }
            catch { playbackNotice = "暂时无法继续播放，请检查音频输出。" }
        } else if let current { load(current) }
    }

    // Ignore delayed callbacks from a replaced player. Pausing is never an end event.
    nonisolated func audioPlayerDidFinishPlaying(_ audio: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.player === audio, self.playing else { return }
            self.playing = false
            guard flag else { self.playbackNotice = "音频播放中断，请检查文件。"; return }
            if !self.stopAfterTrack(), let next = self.queue.neighbor(forward: true, automatic: true) {
                self.choose(next)
            } else {
                audio.currentTime = 0
                self.checkpointTask?.cancel()
                self.checkpoint()
            }
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ audio: AVAudioPlayer, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, self.player === audio else { return }
            self.stopPlayer()
            self.playbackNotice = "音频解码失败，请切换曲目。"
        }
    }

    #if os(iOS)
    @objc private func interrupted(_ note: Notification) {
        if note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue { pause() }
    }
    @objc private func routeChanged(_ note: Notification) {
        if note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { pause() }
    }
    #endif
}
