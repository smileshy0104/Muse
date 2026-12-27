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
    @Published private var onlineRows: [Track] = []
    var mixedVideo: Bool { video != nil && queue.includesOnline && queue.currentID == video?.id }
    var videoRows: [Track] { mixedVideo ? queue.tracks : onlineRows }
    var mixedPlayback: Bool { preferences?.bool(forKey: "mixedPlayback") == true }
    private struct LocalPosition {
        let id: UUID
        let seconds: TimeInterval
        let counted: Bool
    }
    private var interruptedLocal: LocalPosition?

    private func rememberLocalPosition(finished: Bool = false) {
        guard let current else { return }
        interruptedLocal = LocalPosition(id: current.id, seconds: finished ? 0 : elapsed,
                                         counted: !finished && countedPlayback)
    }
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
    var current: Track? { queue.current.flatMap { $0.link == nil ? $0 : nil } }
    var elapsed: TimeInterval { player?.currentTime ?? 0 }
    var duration: TimeInterval { player?.duration ?? 0 }
    private(set) var readOnly = false
    private var lastGoodIndex: Data?
    private let artwork: LibraryArtwork
    var localBackups: [LibraryArchive.Backup] {
        LibraryArchive.Backup.allCases.filter { FileManager.default.fileExists(atPath: folder.appending(path: $0.rawValue).path) }
    }
    var hasLocalBackup: Bool { !localBackups.isEmpty }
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
    private var statsIndex: URL { folder.appending(path: "plays-v1.json") }
    @Published private(set) var playCounts: [UUID: Int] = [:]
    var frequentSongs: [Track] {
        playCounts.keys.compactMap { tracksByID[$0] }.sorted {
            let lhs = playCounts[$0.id, default: 0], rhs = playCounts[$1.id, default: 0]
            return lhs == rhs ? $0.title.localizedStandardCompare($1.title) == .orderedAscending : lhs > rhs
        }
    }
    private var recentIndex: URL { folder.appending(path: "recent-v1.json") }
    private(set) var songs: [Track] = []
    private(set) var localSongs: [Track] = []
    private(set) var likedSongs: [Track] = []
    private var searchFields: [String] = []
    private var playlistFields: [String] = []
    private var phoneticCache: [String: String] = [:]

    private func searchable(_ value: String) -> String {
        guard !value.utf8.allSatisfy({ $0 < 128 }) else { return value }
        if let cached = phoneticCache[value] { return cached }
        let roman = value.applyingTransform(.mandarinToLatin, reverse: false) ?? value
        let words = roman.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "zh_CN"))
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let key = value + " " + words.joined() + " " + String(words.compactMap(\.first))
        phoneticCache[value] = key
        return key
    }
    private var lastSearch: (query: String, tracks: [Track], playlists: [Playlist])?
    var recentSongs: [Track] { recentTrackIDs.compactMap { tracksByID[$0] } }
    func art(for song: Track) -> Data? { song.cover ?? covers[song.id] }
    func search(_ text: String) -> (tracks: [Track], playlists: [Playlist]) {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return ([], []) }
        if let cached = lastSearch, cached.query == query { return (cached.tracks, cached.playlists) }
        let tracks = searchFields.indices.compactMap { searchFields[$0].localizedStandardContains(query) ? songs[$0] : nil }
        let playlists = playlistFields.indices.compactMap { playlistFields[$0].localizedStandardContains(query) ? displayLists[$0] : nil }
        lastSearch = (query, tracks, playlists)
        return (tracks, playlists)
    }

    private func rebuildIndex() {
        lastSearch = nil
        let previous = songs
        songs = lists.flatMap(\.tracks)
        localSongs = songs.filter { $0.link == nil }
        likedSongs = songs.filter(\.liked)
        if phoneticCache.count > songs.count * 4 + lists.count * 2 { phoneticCache.removeAll() }
        // Favorites, lyrics and file associations change the rows but not their search text.
        if !songs.elementsEqual(previous, by: { $0.title == $1.title && $0.artist == $1.artist && $0.album == $1.album }) {
            searchFields = songs.map { song in
                let fields = [song.title, song.artist, song.album ?? ""]
                return fields.joined(separator: " ") + " " + fields.map(searchable).joined(separator: " ")
            }
        }
        playlistFields = lists.map { searchable($0.name) }
        tracksByID.removeAll(keepingCapacity: true)
        covers.removeAll(keepingCapacity: true)
        for list in lists {
            for track in list.tracks {
                tracksByID[track.id] = track
                covers[track.id] = list.cover
            }
        }
        displayLists = lists.map { original in
            guard let links = original.linkedIDs else { return original }
            var display = original
            display.tracks.append(contentsOf: links.compactMap { tracksByID[$0] })
            return display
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
            let hint = "请从「＋ → 备份与迁移」恢复或新建资料库。"
            problem = "无法读取音乐库，已暂停写入以保留原文件。\(hint)\n\(error.localizedDescription)"
            return
        }
        rebuildIndex()
        restorePlayback()
        #if os(macOS)
        if let data = try? Data(contentsOf: syncIndex), let source = try? JSONDecoder().decode(SyncedFolder.self, from: data) {
            synced = source
            scheduleSync()
        }
        #endif
        if let data = try? Data(contentsOf: statsIndex), let counts = try? JSONDecoder().decode([UUID: Int].self, from: data) {
            playCounts = counts.filter { tracksByID[$0.key] != nil && $0.value > 0 }
        }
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
        queue.restore(saved.queue, available: tracksByID, files: files, includeOnline: mixedPlayback)
        lastCheckpoint = saved
        guard let song = current else { return }
        volume = saved.volume
        lastAudibleVolume = saved.lastAudibleVolume
        load(song, autoplay: false)
        if song.id == saved.queue.selected, saved.seconds < duration { player?.currentTime = saved.seconds }
    }

    func checkpoint() {
        guard restoreEnabled, !readOnly else { return }
        var localQueue = queue
        var seconds = elapsed
        if queue.current?.link != nil {
            // Persist the local return point, never restart an online session on launch.
            guard let position = interruptedLocal else { return }
            localQueue.select(position.id)
            guard localQueue.currentID == position.id else { return }
            seconds = position.seconds
        }
        do {
            if let snapshot = localQueue.snapshot {
                let saved = PlaybackState(queue: snapshot, seconds: seconds, volume: volume, lastAudibleVolume: lastAudibleVolume)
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

    private func saveCounts(_ counts: [UUID: Int]) {
        guard !readOnly, counts != playCounts else { return }
        do {
            try JSONEncoder().encode(counts).write(to: statsIndex, options: .atomic)
            playCounts = counts
        } catch { problem = "无法保存播放统计。\n\(error.localizedDescription)" }
    }

    private func remember(_ id: UUID, newPlay: Bool = true) {
        guard historyEnabled, !readOnly, tracksByID[id] != nil else { return }
        if newPlay {
            var counts = playCounts
            if counts[id, default: 0] < Int.max { counts[id, default: 0] += 1 }
            saveCounts(counts)
        }
        saveRecent([id] + recentTrackIDs.filter { $0 != id }.prefix(29))
    }

    func clearRecent() { saveRecent([]); saveCounts([:]) }

    func openVideo(_ track: Track, in items: [Track], mode: VideoMode? = nil) {
        guard let selected = items.first(where: { $0.id == track.id && $0.link != nil }) else { return }
        if mixedPlayback, items.contains(where: { $0.managedFilename != nil }) {
            pause()
            rememberLocalPosition()
            let order = mode ?? videoMode
            queue.start(items, at: track.id, shuffle: order == .shuffle, includeOnline: true)
            queue.repeatMode = order == .repeatOne ? .one : .off
            stopPlayer()
            beginOnline(selected, audio: VideoAudio(muted: volume == 0, volume: Double(volume)), requestPlay: false)
            return
        }
        var seen = Set<UUID>()
        let rows = items.filter { $0.link != nil && seen.insert($0.id).inserted }
        if mixedVideo { closeVideo() }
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
        onlineRows = videoMode == .shuffle
            ? [selected] + videoOriginal.filter { $0.id != selected.id }.shuffled()
            : videoOriginal
    }

    var activeVideoMode: VideoMode {
        guard mixedVideo else { return videoMode }
        if queue.repeatMode == .one { return .repeatOne }
        return queue.shuffled ? .shuffle : .ordered
    }

    func setVideoMode(_ mode: VideoMode) {
        if mixedVideo {
            if queue.shuffled != (mode == .shuffle) { queue.toggleShuffle() }
            queue.repeatMode = mode == .repeatOne ? .one : .off
        }
        guard mode != videoMode else { return }
        videoMode = mode
        preferences?.set(mode.rawValue, forKey: "videoMode")
        // Changing order must not replace the playing WebView or its session.
        if let video, !mixedVideo { arrangeVideos(around: video) }
    }

    func videoAudioChanged(_ audio: VideoAudio, session: UUID) {
        guard session == videoSession, video != nil else { return }
        currentVideoAudio = audio
        if videoProgress.audio != audio { videoProgress.audio = audio }
    }

    func videoNeighbor(forward: Bool) -> Track? {
        if mixedVideo { return queue.neighbor(forward: forward) }
        guard let id = video?.id, let index = onlineRows.firstIndex(where: { $0.id == id }) else { return nil }
        let target = index + (forward ? 1 : -1)
        return onlineRows.indices.contains(target) ? onlineRows[target] : nil
    }

    func stepVideo(forward: Bool) {
        if let target = videoNeighbor(forward: forward) { playVideo(target.id) }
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
        if mixedVideo {
            queue.select(id)
            if selected.link == nil {
                if let audio { setVolume(audio.startsMuted ? 0 : Float(audio.volume)) }
                closeVideo()
                load(selected)
                return
            }
        }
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
            beginOnline(selected, audio: audio, requestPlay: manual)
        }
    }

    func selectVideo(_ id: UUID, continuingWith audio: VideoAudio? = nil, requestPlay: Bool = false) {
        guard let selected = videoRows.first(where: { $0.id == id }), selected.link != nil else { return }
        if mixedVideo { queue.select(id) }
        beginOnline(selected, audio: audio, requestPlay: requestPlay)
    }

    private func beginOnline(_ selected: Track, audio: VideoAudio? = nil, requestPlay: Bool) {
        resetVideoSession()
        initialVideoAudio = audio
        currentVideoAudio = audio
        videoPlayRequested = requestPlay
        video = selected
        if mixedVideo { checkpoint() }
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
        if mixedVideo { return queue.neighbor(forward: true, automatic: true) }
        if videoMode == .repeatOne { return video }
        return videoNeighbor(forward: true)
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
        let position = interruptedLocal
        interruptedLocal = nil
        resetVideoSession()
        video = nil
        onlineRows = []
        videoOriginal = []
        if queue.current?.link != nil {
            let local = queue.tracks.filter { $0.managedFilename != nil }
            if let previous = local.first(where: { $0.id == position?.id }) ?? local.first {
                queue.select(previous.id)
                load(previous, autoplay: false)
                if let position, position.id == previous.id, position.seconds < duration {
                    player?.currentTime = position.seconds
                    countedPlayback = position.counted
                }
            } else { queue = PlaybackQueue() }
            checkpoint()
        }
    }

    private func commit(_ next: [Playlist]) throws {
        if readOnly { throw CocoaError(.fileWriteNoPermission) }
        try artwork.save(next, rotatingBackup: lastGoodIndex != nil) { bytes in
            try LibraryArchive.Backup.save(bytes, replacing: lastGoodIndex, to: index)
            lastGoodIndex = bytes
        }
        lists = next
        rebuildIndex()
        saveCounts(playCounts.filter { tracksByID[$0.key] != nil })
        saveRecent(recentTrackIDs.filter { tracksByID[$0] != nil })
        if let id = video?.id {
            if let updated = tracksByID[id] {
                if video?.source != updated.source {
                    resetVideoSession()
                }
                video = updated
                onlineRows = onlineRows.compactMap { tracksByID[$0.id] }
                videoOriginal = videoOriginal.compactMap { tracksByID[$0.id] }
            } else { closeVideo() }
        }
        let previous = queue.currentID
        let count = queue.tracks.count
        let wasPlaying = playing
        queue.reconcile(songs)
        if previous != queue.currentID {
            stopPlayer()
            if let selected = queue.current {
                if selected.link == nil || (wasPlaying && onlineAutoplayAllowed) { load(selected, autoplay: wasPlaying) }
                else { closeVideo() }
            }
        }
        if count != queue.tracks.count || previous != queue.currentID { checkpoint() }
    }

    func exportArchive(_ selection: [Playlist], includeArtwork: Bool) async throws -> Data {
        let directory = folder
        return try await Task.detached(priority: .userInitiated) {
            var portable = selection
            // Older libraries have no fingerprint. Read only accessible managed copies.
            for i in portable.indices {
                for j in portable[i].tracks.indices {
                    let track = portable[i].tracks[j]
                    guard track.audioDigest == nil, let name = track.managedFilename else { continue }
                    let file = directory.appending(path: name)
                    guard let attributes = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                          attributes.isRegularFile == true, attributes.isSymbolicLink != true else { continue }
                    portable[i].tracks[j].audioDigest = try? AudioImport.digest(file)
                }
            }
            return try LibraryArchive.encode(portable, includeArtwork: includeArtwork)
        }.value
    }

    func previousLibrary(_ version: LibraryArchive.Backup = .previous) async throws -> LibraryArchive {
        try await LibraryArchive.localBackup(in: folder, version: version)
    }

    // A broken primary index stays read-only until the user explicitly confirms
    // recovery. Preserve the damaged bytes separately before replacing it.
    func recoverPrevious(_ preview: LibraryArchive, version: LibraryArchive.Backup = .previous) async throws {
        guard readOnly else { throw LibraryArchive.Failure.stale }
        let backup = try await previousLibrary(version)
        guard readOnly, preview.playlists == backup.playlists else { throw LibraryArchive.Failure.stale }
        try recoverLibrary(from: backup)
    }

    func recoverLibrary(from archive: LibraryArchive?) throws {
        guard readOnly else { throw LibraryArchive.Failure.stale }
        if FileManager.default.fileExists(atPath: index.path) {
            let saved = folder.appending(path: "library-unreadable-\(UUID().uuidString).json")
            try FileManager.default.copyItem(at: index, to: saved)
        }
        readOnly = false
        do { try commit(archive?.playlists ?? []) }
        catch { readOnly = true; throw error }
        problem = nil
        restorePlayback()
    }

    func merge(_ archive: LibraryArchive, previewedAgainst snapshot: [Playlist], preferIncoming: Bool) throws {
        guard lists == snapshot else { throw LibraryArchive.Failure.stale }
        let plan = archive.plan(against: lists, preferIncoming: preferIncoming)
        if plan.hasChanges { try commit(plan.lists) }
    }

    func previewAssociations(_ roots: [URL]) async throws -> AudioImport.AssociationPlan {
        guard !readOnly, importProgress == nil else { throw LibraryArchive.Failure.stale }
        importProgress = AudioImport.Progress()
        defer { importProgress = nil }
        let job = AudioImport(destination: folder, existing: [], roots: roots)
        return try await job.associations(for: localSongs.filter(\.needsAudio)) { self.importProgress = $0 }
    }

    func attachAudio(_ source: URL, to id: UUID) async throws {
        guard let track = tracksByID[id], track.needsAudio else { throw LibraryArchive.Failure.stale }
        let match = AudioImport.Association(track: track, file: source, previewDigest: nil)
        try await attachAudio([match], roots: [source])
    }

    func attachAudio(_ matches: [AudioImport.Association], roots: [URL]) async throws {
        guard !readOnly, importProgress == nil, !matches.isEmpty,
              Set(matches.map(\.id)).count == matches.count else { throw LibraryArchive.Failure.stale }
        importProgress = AudioImport.Progress()
        defer { importProgress = nil }
        let job = AudioImport(destination: folder, existing: [], roots: roots)
        let copies = try await job.copyAssociations(matches) { self.importProgress = $0 }
        do {
            try Task.checkCancellation()
            guard matches.allSatisfy({ $0.track.needsAudio && tracksByID[$0.id] == $0.track }) else {
                throw LibraryArchive.Failure.stale
            }
            let updates = Dictionary(uniqueKeysWithValues: copies.map { ($0.id, $0) })
            var next = lists
            for i in next.indices {
                for j in next[i].tracks.indices {
                    if let track = updates[next[i].tracks[j].id] { next[i].tracks[j] = track }
                }
            }
            try commit(next)
        } catch {
            for name in copies.compactMap(\.managedFilename) {
                try? FileManager.default.removeItem(at: folder.appending(path: name))
            }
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

    private(set) var displayLists: [Playlist] = []

    @discardableResult
    func link(_ ids: [UUID], to destination: UUID) -> Bool {
        guard let index = lists.firstIndex(where: { $0.id == destination }) else { return false }
        do { try setLinks((lists[index].linkedIDs ?? []) + ids, on: destination); return true }
        catch { problem = error.localizedDescription; return false }
    }

    func setLinks(_ ids: [UUID], on id: UUID) throws {
        guard let index = lists.firstIndex(where: { $0.id == id }) else { throw LibraryArchive.Failure.stale }
        var seen = Set(lists[index].tracks.map(\.id))
        let valid = ids.filter { tracksByID[$0] != nil && seen.insert($0).inserted }
        guard valid != (lists[index].linkedIDs ?? []) else { return }
        var next = lists
        next[index].linkedIDs = valid.isEmpty ? nil : valid
        try commit(next)
    }

    func unlink(_ ids: Set<UUID>, from destination: UUID) {
        guard let index = lists.firstIndex(where: { $0.id == destination }), let links = lists[index].linkedIDs else { return }
        let kept = links.filter { !ids.contains($0) }
        do { try setLinks(kept, on: destination) } catch { problem = error.localizedDescription }
    }

    // Deleting an owning playlist transfers shared tracks to their first surviving list.
    func remove(playlistID: UUID, trackID: UUID? = nil) -> Bool {
        var next = lists
        guard let i = next.firstIndex(where: { $0.id == playlistID }) else { return false }
        let removed = next[i].tracks.filter { trackID == nil || $0.id == trackID }
        if let trackID {
            guard !removed.isEmpty else { return false }
            next[i].tracks.removeAll { $0.id == trackID }
            for j in next.indices where next[j].linkedIDs?.contains(trackID) == true {
                next[j].linkedIDs?.removeAll { $0 == trackID }
            }
        } else {
            next.remove(at: i)
            var orphaned = Set(removed.map(\.id))
            for j in next.indices {
                guard let links = next[j].linkedIDs else { continue }
                let transfer = links.filter { orphaned.remove($0) != nil }
                guard !transfer.isEmpty else { continue }
                next[j].tracks.append(contentsOf: transfer.compactMap { tracksByID[$0] })
                let moved = Set(transfer)
                next[j].linkedIDs = links.filter { !moved.contains($0) }
            }
        }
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

    #if os(macOS)
    @Published private(set) var newRelease: String?
    @Published private(set) var updateMessage = ""
    @Published private(set) var checkingUpdates = false
    @Published var updateDismissed = false
    var releasePage: URL {
        URL(string: "https://github.com/smileshy0104/Muse/releases")!.appending(path: "tag/" + (newRelease ?? ""))
    }

    nonisolated static func versionParts(_ tag: String) -> [Int]? {
        let value = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        let parts = value.components(separatedBy: "-rc.")
        let numbers = parts[0].components(separatedBy: ".")
        guard parts.count <= 2, numbers.count == 3 else { return nil }
        var result: [Int] = []
        for field in numbers + parts.dropFirst() {
            guard let number = Int(field), number >= 0, String(number) == field else { return nil }
            result.append(number)
        }
        if result.count == 3 { result.append(Int.max) }
        return result
    }

    func checkForUpdates(automatic: Bool) async {
        guard !checkingUpdates, !automatic || preferences?.bool(forKey: "automaticUpdateChecks") == true else { return }
        checkingUpdates = true
        defer { checkingUpdates = false }
        updateMessage = "正在检查…"
        struct Release: Decodable { let tag_name: String; let draft: Bool }
        do {
            let info = Bundle.main.infoDictionary ?? [:]
            let channel = info["MuseChannel"] as? String ?? ""
            let version = (info["CFBundleShortVersionString"] as? String ?? "") + (channel.isEmpty ? "" : "-" + channel)
            guard var current = Self.versionParts(version) else { throw URLError(.cannotParseResponse) }
            let url = URL(string: "https://api.github.com/repos/smileshy0104/Muse/releases?per_page=30")!
            let session = URLSession(configuration: .ephemeral)
            defer { session.finishTasksAndInvalidate() }
            let (bytes, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: 10))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let releases = try JSONDecoder().decode([Release].self, from: bytes)
            var best: String?
            for release in releases where !release.draft {
                guard let parts = Self.versionParts(release.tag_name), !channel.isEmpty || parts.last == Int.max,
                      current.lexicographicallyPrecedes(parts) else { continue }
                current = parts
                best = release.tag_name
            }
            newRelease = best
            updateDismissed = false
            updateMessage = best == nil ? "当前已是最新版本。" : ""
        } catch { updateMessage = "暂时无法检查更新，请稍后重试。" }
    }

    private struct SyncedFolder: Codable {
        var bookmark: Data
        var name: String
        var playlistID: UUID?
        var stamps: [String: AudioImport.Stamp] = [:]
    }
    private var syncIndex: URL { folder.appending(path: "folder-sync.json") }
    @Published private var synced: SyncedFolder?
    @Published private(set) var syncMessage = ""
    @Published private(set) var syncing = false
    var syncedFolderName: String? { synced?.name }
    private var syncTask: Task<Void, Never>?
    private var scheduledSync: Task<Void, Never>?

    func setSyncFolder(_ url: URL?) throws {
        guard !syncing else { return }
        guard let url else {
            if FileManager.default.fileExists(atPath: syncIndex.path) { try FileManager.default.removeItem(at: syncIndex) }
            synced = nil
            syncMessage = ""
            scheduledSync?.cancel()
            return
        }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let data = try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                        includingResourceValuesForKeys: nil, relativeTo: nil)
        let source = SyncedFolder(bookmark: data, name: url.lastPathComponent)
        try JSONEncoder().encode(source).write(to: syncIndex, options: .atomic)
        synced = source
        scheduleSync()
    }

    private func scheduleSync() {
        scheduledSync?.cancel()
        syncNow()
        scheduledSync = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
                guard self?.synced != nil else { return }
                self?.syncNow()
            }
        }
    }

    func cancelSync() { syncTask?.cancel() }

    func syncNow() {
        guard var source = synced, !syncing, importProgress == nil, !readOnly else { return }
        syncing = true
        syncMessage = "正在检查新增文件…"
        syncTask = Task {
            defer { syncing = false; syncTask = nil }
            do {
                var stale = false
                let url = try URL(resolvingBookmarkData: source.bookmark, options: [.withSecurityScope, .withoutUI],
                                  relativeTo: nil, bookmarkDataIsStale: &stale)
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                if stale {
                    source.bookmark = try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                          includingResourceValuesForKeys: nil, relativeTo: nil)
                }
                let job = AudioImport(destination: folder, existing: [], roots: [url])
                var changes = await job.changes(since: source.stamps)
                try Task.checkCancellation()
                guard importProgress == nil else { syncMessage = "正在导入其他歌曲，稍后自动重试。"; return }
                let result = await importBatch(changes.files, roots: [], appendingTo: source.playlistID, name: source.name)
                try Task.checkCancellation()
                if !changes.files.isEmpty && result.playlistID == nil && result.duplicates + result.failures.count < changes.files.count {
                    syncMessage = "同步未能保存，稍后自动重试。"
                    return
                }
                for failure in result.failures { changes.stamps.removeValue(forKey: failure.url.path) }
                source.playlistID = result.playlistID ?? source.playlistID
                source.stamps = changes.stamps
                try JSONEncoder().encode(source).write(to: syncIndex, options: .atomic)
                synced = source
                let errors = changes.failures + result.failures
                syncMessage = "新增 \(result.tracks.count) 首 · 失败 \(errors.count) 项 · \(Date.now.formatted(date: .omitted, time: .shortened))"
                if let first = errors.first { syncMessage += "\n\(first.url.lastPathComponent) · \(first.reason)" }
            } catch is CancellationError { syncMessage = "已取消本次同步。" }
            catch { syncMessage = "无法同步，请重新选择文件夹。\n\(error.localizedDescription)" }
        }
    }
    #endif

    @Published private(set) var importProgress: AudioImport.Progress?

    func importFiles(_ urls: [URL]) async -> UUID? {
        await importBatch(urls).playlistID
    }

    func importBatch(_ urls: [URL], roots: [URL]? = nil, appendingTo playlistID: UUID? = nil, name: String? = nil) async -> AudioImport.Result {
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
                let title = name ?? "本地音乐 · " + Date.now.formatted(date: .numeric, time: .shortened)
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
        next.start(items, at: track.id, shuffle: shuffle, includeOnline: mixedPlayback)
        guard next.currentID == track.id else { return }
        queue = next
        load(track)
    }

    func choose(_ track: Track, finished: Bool = false) {
        guard queue.tracks.contains(where: { $0.id == track.id }) else { return }
        if mixedVideo { playVideo(track.id); return }
        if track.link != nil { rememberLocalPosition(finished: finished) }
        queue.select(track.id)
        load(track)
    }

    func step(forward: Bool) {
        if let next = queue.neighbor(forward: forward) { choose(next) }
    }

    func enqueueNext(_ track: Track) {
        if queue.currentID == nil { play(track, in: [track]) }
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
        countedPlayback = false
        playing = false
        playbackNotice = nil
    }

    private var countedPlayback = false
    private func resume(_ audio: AVAudioPlayer) throws {
        #if os(iOS)
        try AVAudioSession.sharedInstance().setCategory(.playback)
        try AVAudioSession.sharedInstance().setActive(true)
        #endif
        guard audio.play() else { throw CocoaError(.fileReadCorruptFile) }
        if video != nil { closeVideo() }
        playing = true
        if let id = current?.id { remember(id, newPlay: !countedPlayback); countedPlayback = true }
        checkpoint()
        scheduleCheckpoints()
    }

    private var onlineAutoplayAllowed: Bool {
        preferences?.object(forKey: "videoAutoplay") as? Bool != false &&
        preferences?.object(forKey: "videoContinuous") as? Bool != false
    }

    private var failedPlaybackIDs = Set<UUID>()
    private var skipTask: Task<Void, Never>?

    private func skipUnavailable(_ track: Track) {
        stopPlayer()
        failedPlaybackIDs.insert(track.id)
        if sleepTimer != .endOfTrack, let next = queue.neighbor(forward: true),
           next.link == nil || onlineAutoplayAllowed, !failedPlaybackIDs.contains(next.id) {
            queue.select(next.id)
            skipTask = Task { @MainActor [weak self] in
                guard !Task.isCancelled, let self, self.queue.currentID == next.id, self.player == nil, self.failedPlaybackIDs.contains(track.id) else { return }
                self.load(next, recovering: true)
            }
        } else {
            _ = stopAfterTrack()
            playbackNotice = "无法播放「\(track.title)」，请检查文件或切换曲目。"
        }
    }

    private func load(_ track: Track, autoplay: Bool = true, recovering: Bool = false) {
        if !recovering { skipTask?.cancel(); failedPlaybackIDs.removeAll() }
        stopPlayer()
        if track.link != nil {
            let audio = VideoAudio(muted: volume == 0, volume: Double(volume))
            beginOnline(track, audio: audio, requestPlay: true)
            return
        }
        if video != nil { closeVideo() }
        guard let name = track.managedFilename else { return }
        do {
            let audio = try AVAudioPlayer(contentsOf: folder.appending(path: name))
            audio.volume = volume
            audio.delegate = self
            guard audio.duration > 0, !autoplay || audio.prepareToPlay() else { throw CocoaError(.fileReadCorruptFile) }
            player = audio
            if autoplay { try resume(audio) }
            if recovering { playbackNotice = "已跳过 \(failedPlaybackIDs.count) 首无法播放的歌曲。" }
        } catch {
            if autoplay && player == nil { skipUnavailable(track); return }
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
        skipTask?.cancel()
        failedPlaybackIDs.removeAll()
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
            if !flag, let current = self.current { self.skipUnavailable(current); return }
            if !self.stopAfterTrack(), let next = self.queue.neighbor(forward: true, automatic: true),
               next.link == nil || self.onlineAutoplayAllowed {
                self.choose(next, finished: true)
            } else {
                self.countedPlayback = false
                audio.currentTime = 0
                self.checkpointTask?.cancel()
                self.checkpoint()
            }
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ audio: AVAudioPlayer, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, self.player === audio else { return }
            if self.playing, let current = self.current { self.skipUnavailable(current) }
            else { self.stopPlayer(); self.playbackNotice = "音频解码失败，请切换曲目。" }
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
