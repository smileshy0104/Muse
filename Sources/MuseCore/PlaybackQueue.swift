import Foundation

/// A snapshot of the playable rows visible at the time playback started.
/// Selection is by ID so edits, shuffling and removing earlier rows cannot move it.
struct PlaybackQueue {
    enum RepeatMode: String, CaseIterable, Codable {
        case off = "顺序播放", all = "列表循环", one = "单曲循环"
    }
    private var original: [Track] = []
    private(set) var tracks: [Track] = []
    private(set) var currentID: UUID?
    private(set) var shuffled = false
    private(set) var includesOnline = false
    var repeatMode: RepeatMode = .off

    var index: Int? { tracks.firstIndex { $0.id == currentID } }
    var current: Track? { index.map { tracks[$0] } }

    mutating func start(_ items: [Track], at id: UUID, shuffle: Bool, includeOnline: Bool = false) {
        var seen = Set<UUID>()
        let playable = items.filter {
            ($0.managedFilename != nil || (includeOnline && $0.link != nil)) && seen.insert($0.id).inserted
        }
        guard playable.contains(where: { $0.id == id }) else { return }
        includesOnline = includeOnline
        original = playable
        tracks = playable
        currentID = id
        shuffled = false
        if shuffle { toggleShuffle() }
    }

    mutating func toggleShuffle() {
        guard let current else { return }
        shuffled.toggle()
        tracks = shuffled ? [current] + original.filter { $0.id != current.id }.shuffled() : original
    }

    func neighbor(forward: Bool, automatic: Bool = false) -> Track? {
        guard let index else { return nil }
        if automatic && repeatMode == .one { return current }
        let destination = index + (forward ? 1 : -1)
        if tracks.indices.contains(destination) { return tracks[destination] }
        guard repeatMode == .all else { return nil }
        return forward ? tracks.first : tracks.last
    }

    mutating func select(_ id: UUID) {
        if tracks.contains(where: { $0.id == id }) { currentID = id }
    }

    mutating func playNext(_ track: Track) {
        guard track.managedFilename != nil || (includesOnline && track.link != nil),
              let currentID, currentID != track.id else { return }
        func insert(in rows: inout [Track]) {
            rows.removeAll { $0.id == track.id }
            if let i = rows.firstIndex(where: { $0.id == currentID }) { rows.insert(track, at: i + 1) }
        }
        insert(in: &original)
        insert(in: &tracks)
    }

    static func move(_ rows: inout [Track], from offsets: IndexSet, to destination: Int) {
        guard let last = offsets.last, last < rows.count, (0...rows.count).contains(destination) else { return }
        let moved = offsets.map { rows[$0] }
        let insertion = destination - offsets.count(in: 0..<destination)
        rows = rows.enumerated().compactMap { offsets.contains($0.offset) ? nil : $0.element }
        rows.insert(contentsOf: moved, at: insertion)
    }

    mutating func move(from offsets: IndexSet, to destination: Int) {
        Self.move(&tracks, from: offsets, to: destination)
        if !shuffled { original = tracks }
    }

    mutating func remove(_ id: UUID) {
        guard id != currentID else { return }
        original.removeAll { $0.id == id }
        tracks.removeAll { $0.id == id }
    }

    mutating func mergeDuplicates(_ removed: Set<UUID>, into kept: Track) {
        func remap(_ items: [Track]) -> [Track] {
            var included = false
            return items.compactMap { row in
                guard removed.contains(row.id) || row.id == kept.id else { return row }
                guard !included else { return nil }
                included = true
                return kept
            }
        }
        tracks = remap(tracks)
        original = remap(original)
        if let selected = currentID, removed.contains(selected) { currentID = kept.id }
    }

    mutating func keepCurrent() {
        guard let current else { return }
        original = [current]
        tracks = [current]
    }

    // Only store references. Never resurrect deleted songs, old tags or sandbox paths.
    struct Snapshot: Codable, Equatable {
        let order: [UUID]
        let original: [UUID]
        let selected: UUID
        let shuffled: Bool
        let mode: RepeatMode
    }

    var snapshot: Snapshot? {
        guard let currentID else { return nil }
        return Snapshot(order: tracks.map(\.id), original: shuffled ? original.map(\.id) : [],
                        selected: currentID, shuffled: shuffled, mode: repeatMode)
    }

    mutating func restore(_ state: Snapshot, available: [UUID: Track], files: Set<String>? = nil, includeOnline: Bool = false) {
        includesOnline = includeOnline
        var seen = Set<UUID>()
        let valid = state.order.compactMap { id -> Track? in
            guard let song = available[id] else { return nil }
            if let name = song.managedFilename {
                guard files?.contains(name) != false else { return nil }
            } else if !includeOnline || song.link == nil { return nil }
            return seen.insert(id).inserted ? song : nil
        }
        let local = valid.filter { $0.managedFilename != nil }
        guard !local.isEmpty else { self = PlaybackQueue(); return }
        tracks = valid
        currentID = local.first { $0.id == state.selected }?.id ?? local.first?.id
        repeatMode = state.mode
        shuffled = state.shuffled && !valid.isEmpty
        if shuffled {
            original = state.original.compactMap { seen.remove($0) != nil ? available[$0] : nil }
            original.append(contentsOf: valid.filter { seen.contains($0.id) })
        } else { original = valid }
    }

    /// Refresh from the library without silently appending new imports.
    mutating func reconcile(_ library: [Track]) {
        guard let oldIndex = index else { return }
        let playable = library.filter { $0.managedFilename != nil || (includesOnline && $0.link != nil) }
        let available = Dictionary(playable.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let following = tracks[oldIndex...].first { available[$0.id] != nil }
        tracks = tracks.compactMap { available[$0.id] }
        original = original.compactMap { available[$0.id] }
        currentID = (following ?? tracks.last)?.id
    }
}

extension VideoImport {
    static func canRetry(_ error: URLError) -> Bool {
        [.timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet].contains(error.code)
    }
}

extension Track {
    /// The playback action can only return an official player URL or fail in Muse.
    func playerURL(autoplay: Bool = true, danmaku: Bool = false, muted: Bool? = nil,
                   resolve: (URL) async throws -> VideoImport.Address = VideoImport.expandShortLink) async throws -> URL {
        guard case let .video(link, start, _) = source else { throw ImportFailure.badURL }
        var address = try VideoImport.address(link.absoluteString)
        if address.id == nil {
            do { address = try await resolve(address.url) }
            catch let error as URLError where VideoImport.canRetry(error) {
                try await Task.sleep(for: .milliseconds(800))
                try Task.checkCancellation()
                address = try await resolve(address.url)
            }
        }
        guard let id = address.id else { throw MetadataError.badRedirect }
        let video = id.hasPrefix("av") ? "aid=\(id.dropFirst(2))" : "bvid=\(id)"
        let offset = start > 0 ? start : address.start
        guard var url = URL(string: "https://player.bilibili.com/player.html?\(video)&p=\(address.page)&t=\(offset)&autoplay=\(autoplay ? 1 : 0)&danmaku=\(danmaku ? 1 : 0)") else { throw ImportFailure.badURL }
        if let muted { url.append(queryItems: [URLQueryItem(name: "muted", value: muted ? "1" : "0")]) }
        return url
    }
}
