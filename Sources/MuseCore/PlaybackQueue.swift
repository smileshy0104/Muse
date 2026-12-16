import Foundation

/// A snapshot of the local rows visible at the time playback started.
/// Selection is by ID so edits, shuffling and removing earlier rows cannot move it.
struct PlaybackQueue {
    enum RepeatMode: String, CaseIterable, Codable {
        case off = "顺序播放", all = "列表循环", one = "单曲循环"
    }
    private var original: [Track] = []
    private(set) var tracks: [Track] = []
    private(set) var currentID: UUID?
    private(set) var shuffled = false
    var repeatMode: RepeatMode = .off

    var index: Int? { tracks.firstIndex { $0.id == currentID } }
    var current: Track? { index.map { tracks[$0] } }

    mutating func start(_ items: [Track], at id: UUID, shuffle: Bool) {
        var seen = Set<UUID>()
        let local = items.filter { $0.managedFilename != nil && seen.insert($0.id).inserted }
        guard local.contains(where: { $0.id == id }) else { return }
        original = local
        tracks = local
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
        guard track.managedFilename != nil, let currentID, currentID != track.id else { return }
        func insert(in rows: inout [Track]) {
            rows.removeAll { $0.id == track.id }
            if let i = rows.firstIndex(where: { $0.id == currentID }) { rows.insert(track, at: i + 1) }
        }
        insert(in: &original)
        insert(in: &tracks)
    }

    mutating func remove(_ id: UUID) {
        guard id != currentID else { return }
        original.removeAll { $0.id == id }
        tracks.removeAll { $0.id == id }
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

    mutating func restore(_ state: Snapshot, available: [UUID: Track], files: Set<String>? = nil) {
        var seen = Set<UUID>()
        let valid = state.order.compactMap { id -> Track? in
            guard let song = available[id], let name = song.managedFilename,
                  files?.contains(name) != false, seen.insert(id).inserted else { return nil }
            return song
        }
        tracks = valid
        currentID = seen.contains(state.selected) ? state.selected : valid.first?.id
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
        let available = Dictionary(library.filter { $0.managedFilename != nil }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let following = tracks[oldIndex...].first { available[$0.id] != nil }
        tracks = tracks.compactMap { available[$0.id] }
        original = original.compactMap { available[$0.id] }
        currentID = (following ?? tracks.last)?.id
    }
}

extension Track {
    /// The playback action can only return an official player URL or fail in Muse.
    func playerURL(autoplay: Bool = true, danmaku: Bool = false, muted: Bool? = nil,
                   resolve: (URL) async throws -> VideoImport.Address = VideoImport.expandShortLink) async throws -> URL {
        guard case let .video(link, start, _) = source else { throw ImportFailure.badURL }
        var address = try VideoImport.address(link.absoluteString)
        if address.id == nil { address = try await resolve(address.url) }
        guard let id = address.id else { throw MetadataError.badRedirect }
        let video = id.hasPrefix("av") ? "aid=\(id.dropFirst(2))" : "bvid=\(id)"
        let offset = start > 0 ? start : address.start
        guard var url = URL(string: "https://player.bilibili.com/player.html?\(video)&p=\(address.page)&t=\(offset)&autoplay=\(autoplay ? 1 : 0)&danmaku=\(danmaku ? 1 : 0)") else { throw ImportFailure.badURL }
        if let muted { url.append(queryItems: [URLQueryItem(name: "muted", value: muted ? "1" : "0")]) }
        return url
    }
}
