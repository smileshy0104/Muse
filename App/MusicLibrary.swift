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
    struct CollectionKey: Hashable {
        let artist: String
        let album: String?
        var title: String { album ?? artist }
    }

    struct SongCollection: Identifiable {
        let id: CollectionKey
        let tracks: [Track]
        let searchText: String
    }

    private(set) var artists: [SongCollection] = []
    private(set) var albums: [SongCollection] = []
    private var addedIndex: URL { folder.appending(path: "added-order-v1.json") }
    private var addedOrder: [UUID] = []
    private var addedRank: [UUID: Int] = [:]
    var recentlyAdded: [Track] { addedOrder.prefix(100).compactMap { tracksByID[$0] } }

    private func updateAddedOrder(persist: Bool) {
        // Older libraries have no import dates. Preserve their visible order as the initial baseline.
        var remaining = Set(tracksByID.keys)
        let previous = addedOrder.filter { remaining.remove($0) != nil }
        let next = songs.compactMap { remaining.remove($0.id) } + previous
        if next == addedOrder && addedRank.count == next.count { return }
        addedOrder = next
        addedRank = Dictionary(uniqueKeysWithValues: next.enumerated().map { ($1, $0) })
        if persist { try? JSONEncoder().encode(next).write(to: addedIndex, options: .atomic) }
    }

    enum SongOrder: String, CaseIterable {
        case original = "默认顺序", title = "歌名", artist = "歌手", added = "最近添加", plays = "播放次数"
    }

    enum SongSource: String, CaseIterable {
        case all = "全部来源", local = "本地音乐", video = "B 站"
    }

    func arranged(_ rows: [Track], order: SongOrder, source: SongSource) -> [Track] {
        let filtered: [Track]
        switch source {
        case .all: filtered = rows
        case .local: filtered = rows.filter { $0.link == nil }
        case .video: filtered = rows.filter { $0.link != nil }
        }
        switch order {
        case .original: return filtered
        case .title: return filtered.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .artist: return filtered.sorted { $0.artist.localizedStandardCompare($1.artist) == .orderedAscending }
        case .added: return filtered.sorted { addedRank[$0.id, default: .max] < addedRank[$1.id, default: .max] }
        case .plays: return filtered.sorted { playCounts[$0.id, default: 0] > playCounts[$1.id, default: 0] }
        }
    }

    private func collections(byAlbum: Bool) -> [SongCollection] {
        var groups: [CollectionKey: [Track]] = [:]
        for track in songs {
            let name = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
            let artist = name.isEmpty ? "未知歌手" : name
            let album = track.album?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if byAlbum && album.isEmpty { continue }
            groups[CollectionKey(artist: artist, album: byAlbum ? album : nil), default: []].append(track)
        }
        return groups.map { key, tracks in
            let text = searchable(key.artist) + " " + searchable(key.album ?? "")
            return SongCollection(id: key, tracks: tracks, searchText: text)
        }.sorted {
            let result = $0.id.title.localizedStandardCompare($1.id.title)
            if result == .orderedSame { return $0.id.artist.localizedStandardCompare($1.id.artist) == .orderedAscending }
            return result == .orderedAscending
        }
    }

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
    struct SearchResults {
        var tracks: [Track] = []
        var playlists: [Playlist] = []
        var collections: [SongCollection] = []
    }
    private var lastSearch: (query: String, results: SearchResults)?
    var recentSongs: [Track] { recentTrackIDs.compactMap { tracksByID[$0] } }
    func art(for song: Track) -> Data? { song.cover ?? covers[song.id] }
    func search(_ text: String) -> SearchResults {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return SearchResults() }
        if let cached = lastSearch, cached.query == query { return cached.results }
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        func matches(_ text: String) -> Bool { words.allSatisfy { text.localizedStandardContains($0) } }
        let tracks = searchFields.indices.compactMap { matches(searchFields[$0]) ? songs[$0] : nil }
        let playlists = playlistFields.indices.compactMap { matches(playlistFields[$0]) ? displayLists[$0] : nil }
        let groups = (artists + albums).filter { matches($0.searchText) }
        let results = SearchResults(tracks: tracks, playlists: playlists, collections: groups)
        lastSearch = (query, results)
        return results
    }

    // Keep the stored file reference until a replacement has been committed.
    private(set) var unavailableFiles = Set<String>()
    private var failedChecks = Set<String>()
    private var healthIndex: URL { folder.appending(path: "audio-health-v1.json") }

    private func unavailableAudio() -> Set<String> {
        let names = Set(lists.flatMap { $0.tracks.compactMap(\.managedFilename) })
        guard !names.isEmpty else { return [] }
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return unavailableFiles }
        return names.subtracting(files).union(failedChecks.intersection(names))
    }

    private func refreshAvailability(updateQueue: Bool = true) {
        let unavailable = unavailableAudio()
        guard unavailable != unavailableFiles else {
            if updateQueue && queue.tracks.contains(where: { tracksByID[$0.id]?.needsAudio == true }) { reconcileQueue() }
            return
        }
        objectWillChange.send()
        unavailableFiles = unavailable
        rebuildIndex()
        if updateQueue { reconcileQueue() }
    }

    private func rebuildIndex() {
        lastSearch = nil
        let previous = songs
        var visible = lists
        if !unavailableFiles.isEmpty {
            for i in visible.indices {
                for j in visible[i].tracks.indices {
                    if let name = visible[i].tracks[j].managedFilename, unavailableFiles.contains(name) {
                        visible[i].tracks[j].source = .missingAudio
                    }
                }
            }
        }
        songs = visible.flatMap(\.tracks)
        localSongs = songs.filter { $0.link == nil }
        likedSongs = songs.filter(\.liked)
        if phoneticCache.count > songs.count * 4 + lists.count * 2 { phoneticCache.removeAll() }
        artists = collections(byAlbum: false)
        albums = collections(byAlbum: true)
        if !songs.elementsEqual(previous, by: {
            $0.title == $1.title && $0.artist == $1.artist && $0.album == $1.album && $0.lyrics == $1.lyrics
        }) {
            searchFields = songs.map { song in
                let fields = [song.title, song.artist, song.album ?? ""]
                let lyrics = song.lyrics?.lines.map(\.text).joined(separator: " ") ?? ""
                return fields.map(searchable).joined(separator: " ") + " " + lyrics
            }
        }
        playlistFields = lists.map { searchable($0.name) }
        tracksByID.removeAll(keepingCapacity: true)
        covers.removeAll(keepingCapacity: true)
        for list in visible {
            for track in list.tracks {
                tracksByID[track.id] = track
                covers[track.id] = list.cover
            }
        }
        displayLists = visible.map { original in
            guard original.linkedIDs != nil || original.trackOrder != nil else { return original }
            var display = original
            display.tracks = original.orderedIDs.compactMap { tracksByID[$0] }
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
        if let bytes = try? Data(contentsOf: healthIndex), let failed = try? JSONDecoder().decode(Set<String>.self, from: bytes) {
            failedChecks = failed
        }
        unavailableFiles = unavailableAudio()
        rebuildIndex()
        if let data = try? Data(contentsOf: addedIndex) {
            addedOrder = (try? JSONDecoder().decode([UUID].self, from: data)) ?? []
        }
        updateAddedOrder(persist: false)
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
        queue.restore(saved.queue, available: tracksByID, includeOnline: mixedPlayback)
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
            if let previous = localReturnTrack {
                localQueue.select(previous.id)
                seconds = 0
                if let position = interruptedLocal, position.id == previous.id { seconds = position.seconds }
            } else {
                localQueue = PlaybackQueue()
            }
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
            checkpoint()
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

    private var localReturnTrack: Track? {
        if let position = interruptedLocal,
           let previous = queue.tracks.first(where: { $0.id == position.id && $0.managedFilename != nil }) {
            return previous
        }
        return queue.tracks.first { $0.managedFilename != nil }
    }

    func closeVideo() {
        let previous = localReturnTrack
        let position = interruptedLocal
        interruptedLocal = nil
        resetVideoSession()
        video = nil
        onlineRows = []
        videoOriginal = []
        if queue.current?.link != nil {
            if let previous {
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

    private func commit(_ next: [Playlist], merging removed: Set<UUID> = [], into kept: Track? = nil) throws {
        if readOnly { throw CocoaError(.fileWriteNoPermission) }
        var next = next
        for i in next.indices {
            if let order = next[i].trackOrder { next[i].applyOrder(order) }
        }
        try artwork.save(next, rotatingBackup: lastGoodIndex != nil) { bytes in
            try LibraryArchive.Backup.save(bytes, replacing: lastGoodIndex, to: index)
            lastGoodIndex = bytes
        }
        let replaced = failedChecks.isEmpty ? [] : Set(lists.flatMap { $0.tracks.compactMap(\.managedFilename) })
            .intersection(failedChecks).subtracting(next.flatMap { $0.tracks.compactMap(\.managedFilename) })
        lists = next
        unavailableFiles.subtract(replaced)
        rebuildIndex()
        updateAddedOrder(persist: true)
        if !replaced.isEmpty { isolateReplacedFiles(replaced) }
        if let kept {
            // Verification established byte equality, so the current player can keep its position.
            queue.mergeDuplicates(removed, into: kept)
            if let position = interruptedLocal, removed.contains(position.id) {
                interruptedLocal = LocalPosition(id: kept.id, seconds: position.seconds, counted: position.counted)
            }
            var counts = playCounts.filter { !removed.contains($0.key) }
            let total = removed.reduce(playCounts[kept.id, default: 0]) { sum, key in
                sum + min(Int.max - sum, playCounts[key, default: 0])
            }
            if total > 0 { counts[kept.id] = total }
            var seen = Set<UUID>()
            let history = recentTrackIDs.map { removed.contains($0) ? kept.id : $0 }.filter { seen.insert($0).inserted }
            saveCounts(counts)
            saveRecent(history)
            checkpoint()
        } else {
            saveCounts(playCounts.filter { tracksByID[$0.key] != nil })
            saveRecent(recentTrackIDs.filter { tracksByID[$0] != nil })
        }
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
        reconcileQueue()
    }

    // Move only replaced app copies after the new index is durable. A readable mismatch may be worth recovering.
    private func isolateReplacedFiles(_ names: Set<String>) {
        let manager = FileManager.default
        let directory = folder.appending(path: "ReplacedAudio", directoryHint: .isDirectory)
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { throw LibraryArchive.Failure.invalid }
            for name in names {
                let source = folder.appending(path: name)
                guard (try? AudioImport.stamp(source)) != nil else { continue }
                try manager.moveItem(at: source, to: directory.appending(path: name))
            }
        } catch { problem = "新音频已保存，旧副本隔离失败。\n\(error.localizedDescription)" }
    }

    private func reconcileQueue() {
        let previous = queue.current
        let count = queue.tracks.count
        let wasPlaying = playing
        queue.reconcile(songs)
        let selectionChanged = previous?.id != queue.currentID || previous?.managedFilename != queue.current?.managedFilename
        if selectionChanged {
            stopPlayer()
            if let selected = queue.current {
                if selected.link == nil || (wasPlaying && onlineAutoplayAllowed) { load(selected, autoplay: wasPlaying) }
                else { closeVideo() }
            }
        }
        if count != queue.tracks.count || selectionChanged { checkpoint() }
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

    func prepareMerge(_ archive: LibraryArchive) async throws -> LibraryArchive.Preview {
        let snapshot = lists
        let preview = try await archive.preview(in: folder, against: snapshot, unavailable: unavailableAudio())
        guard lists == snapshot else { throw LibraryArchive.Failure.stale }
        return preview
    }

    @discardableResult
    func merge(_ preview: LibraryArchive.Preview, preferIncoming: Bool,
               version: LibraryArchive.Backup? = nil) async throws -> LibraryArchive.Plan {
        guard preview.original == lists else { throw LibraryArchive.Failure.stale }
        if let version {
            let backup = try await previousLibrary(version)
            guard backup.playlists == preview.archive.playlists else { throw LibraryArchive.Failure.stale }
        }
        let current = try await prepareMerge(preview.archive)
        guard preview.original == current.original, preview.unavailable == current.unavailable,
              preview.verified == current.verified, current.verified.allSatisfy({
                  (try? AudioImport.stamp(folder.appending(path: $0.key))) == $0.value.stamp
              }) else { throw LibraryArchive.Failure.stale }
        let plan = current.plan(preferIncoming: preferIncoming)
        if plan.hasChanges { try commit(plan.lists) }
        refreshAvailability()
        return plan
    }

    func checkAudio(full: Bool = false) async throws -> AudioImport.Health {
        guard !readOnly, importProgress == nil else { throw LibraryArchive.Failure.stale }
        importProgress = AudioImport.Progress()
        defer { importProgress = nil }
        let snapshot = lists
        let job = AudioImport(destination: folder, existing: [], roots: [])
        let result = try await job.inspect(snapshot.flatMap(\.tracks).filter { $0.link == nil }, full: full) {
            self.importProgress = $0
        }
        guard snapshot == lists else { throw LibraryArchive.Failure.stale }
        try Task.checkCancellation()
        var next = snapshot
        for i in next.indices {
            for j in next[i].tracks.indices {
                let track = next[i].tracks[j]
                if track.audioDigest == nil, let name = track.managedFilename, let file = result.verified[name] {
                    guard try AudioImport.stamp(folder.appending(path: name)) == file.stamp else { throw LibraryArchive.Failure.stale }
                    next[i].tracks[j].audioDigest = file.digest
                }
            }
        }
        try Task.checkCancellation()
        if next != snapshot { try commit(next) }
        try? JSONEncoder().encode(result.verified).write(to: job.cacheURL, options: .atomic)
        let failed = result.unreadable.union(result.changed)
        if failed != failedChecks {
            try JSONEncoder().encode(failed).write(to: healthIndex, options: .atomic)
            failedChecks = failed
        }
        refreshAvailability()
        return result
    }

    func mergeDuplicates(_ group: [Track], keeping id: UUID) async throws {
        let ids = Set(group.map(\.id))
        guard !readOnly, importProgress == nil, group.count > 1, ids.count == group.count,
              var kept = group.first(where: { $0.id == id }), group.allSatisfy({ tracksByID[$0.id] == $0 })
        else { throw LibraryArchive.Failure.stale }
        let snapshot = lists
        importProgress = AudioImport.Progress()
        defer { importProgress = nil }
        let job = AudioImport(destination: folder, existing: [], roots: [])
        let source = try await job.verifyDuplicates(group)
        if kept.needsAudio { kept.source = source }
        try Task.checkCancellation()
        refreshAvailability()
        guard snapshot == lists, group.allSatisfy({ tracksByID[$0.id] == $0 }) else { throw LibraryArchive.Failure.stale }
        kept.liked = group.contains(where: \.liked)
        kept.lyrics = kept.lyrics ?? group.compactMap(\.lyrics).first
        kept.cover = kept.cover ?? group.compactMap(\.cover).first
        kept.album = kept.album ?? group.compactMap(\.album).first
        let removed = ids.subtracting([id])
        var next = lists
        for i in next.indices {
            let order = next[i].orderedIDs
            guard !ids.isDisjoint(with: order) else { continue }
            next[i].tracks.removeAll { removed.contains($0.id) }
            var links = (next[i].linkedIDs ?? []).filter { !ids.contains($0) }
            if let index = next[i].tracks.firstIndex(where: { $0.id == id }) {
                next[i].tracks[index] = kept
            } else { links.append(id) }
            next[i].linkedIDs = links.isEmpty ? nil : links
            next[i].applyOrder(order.map { removed.contains($0) ? id : $0 })
        }
        try commit(next, merging: removed, into: kept)
    }

    func cleanUnused(_ copies: [AudioImport.UnusedCopy]) async throws {
        guard !readOnly, importProgress == nil, !copies.isEmpty,
              try Data(contentsOf: index) == lastGoodIndex else { throw LibraryArchive.Failure.stale }
        let job = AudioImport(destination: folder, existing: [], roots: [])
        let active = Set(lists.flatMap { $0.tracks.compactMap(\.managedFilename) })
        let snapshot = lastGoodIndex
        importProgress = AudioImport.Progress()
        defer { importProgress = nil }
        let confirmed = try await job.unusedCopies(excluding: active, selecting: Set(copies.map(\.url)))
        try Task.checkCancellation()
        guard snapshot == lastGoodIndex, try Data(contentsOf: index) == snapshot,
              confirmed == copies.sorted(by: { $0.url.path < $1.url.path }),
              confirmed.allSatisfy({ (try? AudioImport.stamp($0.url)) == $0.fingerprint.stamp }) else {
            throw LibraryArchive.Failure.stale
        }
        var failures = 0
        for copy in confirmed {
            do {
                guard try AudioImport.stamp(copy.url) == copy.fingerprint.stamp else {
                    throw LibraryArchive.Failure.stale
                }
                try FileManager.default.removeItem(at: copy.url)
            } catch { failures += 1 }
        }
        if failures > 0 {
            throw NSError(domain: "Muse.AudioCleanup", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "已清理 \(confirmed.count - failures) 份副本，\(failures) 份已变化或无法删除。请重新检查后再试。"])
        }
    }

    func previewAssociations(_ roots: [URL]) async throws -> AudioImport.AssociationPlan {
        guard !readOnly, importProgress == nil else { throw LibraryArchive.Failure.stale }
        importProgress = AudioImport.Progress()
        defer { importProgress = nil }
        let job = AudioImport(destination: folder, existing: [], roots: roots)
        refreshAvailability()
        return try await job.associations(for: localSongs.filter(\.needsAudio)) { self.importProgress = $0 }
    }

    func attachAudio(_ source: URL, to id: UUID) async throws {
        refreshAvailability()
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
        refreshAvailability()
        let snapshot = lists
        let batch = try await job.copyAssociations(matches, local: localSongs) { self.importProgress = $0 }
        var discard = batch.created
        defer {
            for url in discard { try? FileManager.default.removeItem(at: url) }
        }
        try Task.checkCancellation()
        refreshAvailability()
        guard snapshot == lists, matches.allSatisfy({ $0.track.needsAudio && tracksByID[$0.id] == $0.track }),
              batch.verified.allSatisfy({ (try? AudioImport.stamp($0.key)) == $0.value }) else {
            throw LibraryArchive.Failure.stale
        }
        let updates = Dictionary(uniqueKeysWithValues: batch.tracks.map { ($0.id, $0) })
        var next = lists
        for i in next.indices {
            for j in next[i].tracks.indices {
                if let track = updates[next[i].tracks[j].id] { next[i].tracks[j] = track }
            }
        }
        try commit(next)
        discard.subtract(batch.verified.keys)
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

    enum BatchEdit {
        case favorite(Bool)
        case metadata(artist: String, album: String)
        case remove
    }

    func editTracks(_ selected: Set<UUID>, change: BatchEdit) throws {
        guard !selected.isEmpty, selected.allSatisfy({ tracksByID[$0] != nil }) else { throw LibraryArchive.Failure.stale }
        var next = lists
        var removed: [Track] = []
        for i in next.indices {
            if case .remove = change {
                removed += next[i].tracks.filter { selected.contains($0.id) }
                next[i].tracks.removeAll { selected.contains($0.id) }
                next[i].linkedIDs?.removeAll { selected.contains($0) }
                continue
            }
            for j in next[i].tracks.indices where selected.contains(next[i].tracks[j].id) {
                switch change {
                case .favorite(let liked): next[i].tracks[j].liked = liked
                case .metadata(let artist, let album):
                    let artist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
                    let album = album.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !artist.isEmpty { next[i].tracks[j].artist = artist }
                    if !album.isEmpty { next[i].tracks[j].album = album }
                case .remove: break
                }
            }
        }
        guard next != lists else { return }
        try commit(next)
        if !removed.isEmpty { removeCopies(of: removed) }
    }

    private func removeCopies(of removed: [Track]) {
        let remaining = Set(lists.flatMap { $0.tracks.compactMap(\.managedFilename) })
        for name in Set(removed.compactMap(\.managedFilename)).subtracting(remaining) {
            let copy = folder.appending(path: name)
            guard FileManager.default.fileExists(atPath: copy.path) else { continue }
            do { try FileManager.default.removeItem(at: copy) }
            catch { problem = "已更新资料库，但无法清理音频副本。\n\(error.localizedDescription)" }
        }
    }

    // Deleting an owning playlist transfers shared tracks to their first surviving list.
    func remove(playlistID: UUID, trackID: UUID? = nil) -> Bool {
        var next = lists
        guard let i = next.firstIndex(where: { $0.id == playlistID }) else { return false }
        let removed = next[i].tracks
        if let trackID {
            guard removed.contains(where: { $0.id == trackID }) else { return false }
            do { try editTracks([trackID], change: .remove); return true }
            catch { problem = error.localizedDescription; return false }
        }
        next.remove(at: i)
        let records = Dictionary(removed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var orphaned = Set(records.keys)
        for j in next.indices {
            guard let links = next[j].linkedIDs else { continue }
            let transfer = links.filter { orphaned.remove($0) != nil }
            guard !transfer.isEmpty else { continue }
            let order = next[j].orderedIDs
            next[j].tracks.append(contentsOf: transfer.compactMap { records[$0] })
            next[j].trackOrder = order
            let moved = Set(transfer)
            next[j].linkedIDs = links.filter { !moved.contains($0) }
        }
        do { try commit(next) } catch { problem = error.localizedDescription; return false }
        removeCopies(of: removed)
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
                let processed = result.duplicates + result.repaired + result.ambiguous + result.failures.count
                if result.playlistID == nil && processed < changes.files.count {
                    syncMessage = "同步未能保存，稍后自动重试。"
                    return
                }
                for failure in result.failures { changes.stamps.removeValue(forKey: failure.url.path) }
                source.playlistID = result.playlistID ?? source.playlistID
                source.stamps = changes.stamps
                try JSONEncoder().encode(source).write(to: syncIndex, options: .atomic)
                synced = source
                let errors = changes.failures + result.failures
                syncMessage = "新增 \(result.tracks.count) 首 · 修复 \(result.repaired) 首 · 待确认 \(result.ambiguous) 首 · 失败 \(errors.count) 项 · \(Date.now.formatted(date: .omitted, time: .shortened))"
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
        refreshAvailability()
        let existing = localSongs.compactMap(\.managedFilename).map { folder.appending(path: $0) }
        let job = AudioImport(destination: folder, existing: existing, roots: roots ?? urls)
        let wanted = Set(localSongs.filter(\.needsAudio).compactMap(\.audioDigest))
        var batch = await job.run(urls, pending: wanted, progress: { self.importProgress = $0 }) { copy, fallback in
            await Self.localTrack(copy, fallback: fallback)
        }
        guard !batch.tracks.isEmpty || !batch.reusable.isEmpty else { return batch }
        let staged = batch.tracks
        var discard = Set(staged.compactMap(\.managedFilename))
        defer {
            for file in discard { try? FileManager.default.removeItem(at: folder.appending(path: file)) }
        }
        batch.tracks = []
        guard !Task.isCancelled else { return batch }
        refreshAvailability()
        var next = lists
        var pending: [String: [(Int, Int)]] = [:]
        for i in next.indices {
            for j in next[i].tracks.indices {
                let track = next[i].tracks[j]
                if let digest = track.audioDigest, tracksByID[track.id]?.needsAudio == true {
                    pending[digest, default: []].append((i, j))
                }
            }
        }
        let playable = Set(localSongs.compactMap(\.managedFilename))
        for (digest, (url, stamp)) in batch.reusable {
            guard let matches = pending[digest], playable.contains(url.lastPathComponent), (try? AudioImport.stamp(url)) == stamp else {
                batch.duplicates += 1
                continue
            }
            guard matches.count == 1, let (i, j) = matches.first else {
                batch.ambiguous += 1
                continue
            }
            next[i].tracks[j].source = .file(url.lastPathComponent)
            batch.repaired += 1
        }
        var ambiguousFiles = Set<String>()
        for copy in staged {
            guard let digest = copy.audioDigest, let matches = pending[digest] else {
                batch.tracks.append(copy)
                continue
            }
            guard matches.count == 1, let (i, j) = matches.first else {
                if let file = copy.managedFilename { ambiguousFiles.insert(file) }
                batch.ambiguous += 1
                continue
            }
            next[i].tracks[j].source = copy.source
            batch.repaired += 1
        }
        guard batch.repaired > 0 || !batch.tracks.isEmpty else { return batch }
        if !batch.tracks.isEmpty {
            if let playlistID, let index = next.firstIndex(where: { $0.id == playlistID }) {
                let order = next[index].orderedIDs
                next[index].tracks.append(contentsOf: batch.tracks)
                next[index].applyOrder(order)
                batch.playlistID = playlistID
            } else {
                let title = name ?? "本地音乐 · " + Date.now.formatted(date: .numeric, time: .shortened)
                let list = Playlist(name: title, tracks: batch.tracks)
                next.insert(list, at: 0)
                batch.playlistID = list.id
            }
        }
        do {
            try Task.checkCancellation()
            try commit(next)
            discard = ambiguousFiles
        } catch {
            batch.tracks = []
            batch.repaired = 0
            batch.playlistID = nil
            if !Task.isCancelled { problem = "无法保存导入结果。\n\(error.localizedDescription)" }
        }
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

    func moveQueue(from offsets: IndexSet, to destination: Int) {
        queue.move(from: offsets, to: destination)
        checkpoint()
    }

    func moveVideoRows(from offsets: IndexSet, to destination: Int) {
        if mixedVideo {
            moveQueue(from: offsets, to: destination)
        } else {
            PlaybackQueue.move(&onlineRows, from: offsets, to: destination)
            if videoMode != .shuffle { videoOriginal = onlineRows }
        }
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
            if !FileManager.default.fileExists(atPath: folder.appending(path: name).path) {
                refreshAvailability(updateQueue: false)
            }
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
