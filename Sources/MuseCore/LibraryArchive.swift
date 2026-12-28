import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A portable snapshot, not the on-disk database. It never carries managed file names.
struct LibraryArchive {
    private struct Envelope: Codable {
        let format: String
        let version: Int
        let playlists: [Playlist]
        var includesArtwork: Bool?
    }
    static let limit = 128 * 1024 * 1024
    let playlists: [Playlist]
    private let includesArtwork: Bool
    private init(_ lists: [Playlist], includesArtwork: Bool = true) {
        playlists = lists
        self.includesArtwork = includesArtwork
    }

    enum Failure: LocalizedError {
        case size, invalid, version, stale, audio
        var errorDescription: String? {
            switch self {
            case .size: return "文件超过 128 MB 或曲目超过 10000 首。可关闭封面导出或分歌单传输。"
            case .invalid: return "文件不是有效的 Muse 备份，或包含无效的链接、封面、歌词或重复 ID。"
            case .version: return "此文件使用了其他版本的备份格式，请检查 Muse 版本。"
            case .stale: return "预览后资料库已变化，请重新选择文件并确认。"
            case .audio: return "无法读取所选音频，请检查文件格式和内容。"
            }
        }
    }

    static func encode(_ lists: [Playlist], includeArtwork: Bool = true) throws -> Data {
        // Reject oversized artwork before allocating its full Base64 JSON representation.
        var remaining = limit
        func countArtwork(_ data: Data?) throws {
            guard let data else { return }
            remaining -= ((data.count + 2) / 3) * 4
            if remaining < 0 { throw Failure.size }
        }
        var portable = lists
        for i in portable.indices {
            if !includeArtwork { portable[i].cover = nil }
            try countArtwork(portable[i].cover)
            for j in portable[i].tracks.indices {
                if !includeArtwork { portable[i].tracks[j].cover = nil }
                try countArtwork(portable[i].tracks[j].cover)
                if portable[i].tracks[j].link == nil { portable[i].tracks[j].source = .missingAudio }
            }
        }
        try validate(portable)
        let envelope = Envelope(format: "Muse", version: 1, playlists: portable,
                                includesArtwork: includeArtwork ? nil : false)
        let data = try JSONEncoder().encode(envelope)
        guard data.count <= limit else { throw Failure.size }
        return data
    }

    static func read(_ url: URL) async throws -> Self {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while let block = try handle.read(upToCount: 256 * 1024), !block.isEmpty {
            try Task.checkCancellation()
            guard data.count + block.count <= limit else { throw Failure.size }
            data.append(block)
        }
        return try decode(data)
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= limit else { throw Failure.size }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.format == "Muse" else { throw Failure.invalid }
        guard envelope.version == 1 else { throw Failure.version }
        try validate(envelope.playlists)
        return Self(envelope.playlists, includesArtwork: envelope.includesArtwork ?? true)
    }

    enum Backup: String, CaseIterable {
        case previous = "library-previous.json"
        case second = "library-previous-2.json"
        case third = "library-previous-3.json"

        var title: String {
            switch self {
            case .previous: return "上一版"
            case .second: return "2 次修改前"
            case .third: return "3 次修改前"
            }
        }

        static func save(_ bytes: Data, replacing prior: Data?, to index: URL) throws {
            guard let prior else { return try bytes.write(to: index, options: .atomic) }
            let folder = index.deletingLastPathComponent()
            let targets = allCases.map { folder.appending(path: $0.rawValue) }
            let history = try targets.map { url -> Data? in
                guard FileManager.default.fileExists(atPath: url.path) else { return nil }
                return try Data(contentsOf: url, options: .mappedIfSafe)
            }
            var changed: [Int] = []
            do {
                for i in targets.indices.reversed() {
                    guard let data = i == 0 ? prior : history[i - 1] else { continue }
                    try data.write(to: targets[i], options: .atomic)
                    changed.append(i)
                }
                try bytes.write(to: index, options: .atomic)
            } catch {
                for i in changed.reversed() {
                    if let old = history[i] { try? old.write(to: targets[i], options: .atomic) }
                    else { try? FileManager.default.removeItem(at: targets[i]) }
                }
                throw error
            }
        }
    }

    static func localBackup(in folder: URL, version: Backup = .previous) async throws -> Self {
        let url = folder.appending(path: version.rawValue)
        var lists = try LibraryArtwork(folder: folder).decode(Data(contentsOf: url))
        try validate(lists, local: true)
        for i in lists.indices {
            for j in lists[i].tracks.indices {
                let track = lists[i].tracks[j]
                if case .file = track.source {
                    guard let name = track.managedFilename else { throw Failure.invalid }
                    let file = folder.appending(path: name)
                    try Task.checkCancellation()
                    if let actual = try? AudioImport.fingerprint(file), track.audioDigest == nil || track.audioDigest == actual.digest {
                        lists[i].tracks[j].audioDigest = actual.digest
                    } else {
                        lists[i].tracks[j].source = .missingAudio
                    }
                }
            }
        }
        try Task.checkCancellation()
        return Self(lists)
    }

    private static func validate(_ lists: [Playlist], local: Bool = false) throws {
        var listIDs = Set<UUID>(), songIDs = Set<UUID>()
        guard local || lists.count <= 10000 else { throw Failure.size }
        for list in lists {
            guard listIDs.insert(list.id).inserted, !list.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  validCover(list.cover) else { throw Failure.invalid }
            for song in list.tracks {
                guard songIDs.insert(song.id).inserted, !song.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      validCover(song.cover) else { throw Failure.invalid }
                guard local || songIDs.count <= 10000 else { throw Failure.size }
                if let digest = song.audioDigest {
                    guard song.link == nil, digest.utf8.count == 64,
                          digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
                    else { throw Failure.invalid }
                }
                switch song.source {
                case .file: guard local && song.managedFilename != nil else { throw Failure.invalid }
                case .missingAudio: break
                case let .video(url, start, end):
                    guard start >= 0, end.map({ $0 > start }) ?? true,
                          let parsed = try? VideoImport.parse(url.absoluteString).first,
                          case let .video(canonical, offset, _) = parsed.source,
                          canonical.absoluteString == url.absoluteString, start == offset else { throw Failure.invalid }
                }
                if let lyrics = song.lyrics {
                    guard (1...5000).contains(lyrics.lines.count) else { throw Failure.invalid }
                    var previous = -1, bytes = 0
                    for line in lyrics.lines {
                        bytes += line.text.utf8.count
                        guard line.milliseconds > previous, !line.text.isEmpty, bytes <= Lyrics.byteLimit else { throw Failure.invalid }
                        previous = line.milliseconds
                    }
                }
            }
        }
        var linkCount = 0
        for list in lists {
            let links = list.linkedIDs ?? []
            linkCount += links.count
            guard local || linkCount <= 100000 else { throw Failure.size }
            let unique = Set(links)
            guard unique.count == links.count, unique.isSubset(of: songIDs),
                  unique.isDisjoint(with: list.tracks.map(\.id)) else { throw Failure.invalid }
            if let order = list.trackOrder {
                guard order.count == list.tracks.count + links.count,
                      Set(order) == unique.union(list.tracks.map(\.id)) else { throw Failure.invalid }
            }
        }
    }

    private static func validCover(_ data: Data?) -> Bool {
        guard let data else { return true }
        guard data.count <= 512 * 1024, let image = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(image) as String? == UTType.jpeg.identifier,
              let props = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any],
              let w = props[kCGImagePropertyPixelWidth as String] as? Int,
              let h = props[kCGImagePropertyPixelHeight as String] as? Int else { return false }
        return (1...360).contains(w) && (1...360).contains(h)
    }

    struct Preview {
        let archive: LibraryArchive
        let original: [Playlist]
        let unavailable: Set<String>
        let verified: [String: AudioImport.Fingerprint]

        func plan(preferIncoming: Bool) -> Plan {
            var local = original
            var filled = 0
            for i in local.indices {
                for j in local[i].tracks.indices {
                    let track = local[i].tracks[j]
                    if track.audioDigest == nil, let name = track.managedFilename, let file = verified[name] {
                        local[i].tracks[j].audioDigest = file.digest
                        filled += 1
                    }
                }
            }
            var plan = archive.plan(against: local, preferIncoming: preferIncoming, unavailable: unavailable)
            plan.fingerprints += filled
            return plan
        }
    }

    func preview(in folder: URL, against local: [Playlist], unavailable: Set<String>) async throws -> Preview {
        let wanted = Set(playlists.flatMap { $0.tracks.compactMap(\.audioDigest) })
        var unavailable = unavailable
        var verified: [String: AudioImport.Fingerprint] = [:]
        for track in local.flatMap(\.tracks) {
            try Task.checkCancellation()
            guard !wanted.isEmpty, let name = track.managedFilename, !unavailable.contains(name),
                  track.audioDigest.map(wanted.contains) ?? true else { continue }
            if let actual = verified[name] ?? (try? AudioImport.fingerprint(folder.appending(path: name))),
               track.audioDigest == nil || track.audioDigest == actual.digest {
                verified[name] = actual
            } else { unavailable.insert(name) }
        }
        try Task.checkCancellation()
        return Preview(archive: self, original: local, unavailable: unavailable, verified: verified)
    }

    struct Plan {
        fileprivate(set) var lists: [Playlist]
        fileprivate(set) var addedLists = 0, addedSongs = 0, missing = 0
        fileprivate(set) var unchanged = 0, conflicts = 0, updated = 0, skipped = 0
        fileprivate(set) var addedLinks = 0, fingerprints = 0
        var hasChanges: Bool { addedLists + addedSongs + updated + addedLinks + fingerprints > 0 }
    }

    // Each track has one owning record. A matching ID may update metadata only,
    // never move a song, change a URL or replace a device's local audio.
    func plan(against local: [Playlist], preferIncoming: Bool, unavailable: Set<String> = []) -> Plan {
        var result = Plan(lists: local)
        var fresh: [Playlist] = []
        var positions: [UUID: Int] = [:]
        var owned: [UUID: Track] = [:]
        for (i, list) in local.enumerated() {
            positions[list.id] = i
            for track in list.tracks { owned[track.id] = track }
        }
        // Only coalesce a portable row with a unique, playable copy. Existing IDs take priority.
        var available: [String: [UUID]] = [:]
        for track in owned.values {
            if let name = track.managedFilename, !unavailable.contains(name), let digest = track.audioDigest {
                available[digest, default: []].append(track.id)
            }
        }
        let digestCounts = playlists.flatMap(\.tracks).compactMap(\.audioDigest).reduce(into: [String: Int]()) {
            $0[$1, default: 0] += 1
        }
        var aliases: [UUID: UUID] = [:]
        var matchedAudio: [UUID: Track] = [:]
        var fingerprints: [UUID: String] = [:]
        for incoming in playlists {
            let index = positions[incoming.id]
            var target = index.map { local[$0] } ?? incoming
            if index == nil { target.tracks = []; target.linkedIDs = nil }
            if target.name != incoming.name || (includesArtwork && target.cover != incoming.cover) {
                result.conflicts += 1
                if preferIncoming {
                    target.name = incoming.name
                    if includesArtwork { target.cover = incoming.cover }
                    result.updated += 1
                }
            }
            var byID: [UUID: Int] = [:]
            for (i, song) in target.tracks.enumerated() { byID[song.id] = i }
            var shared = Set(target.linkedIDs ?? [])
            var localLinks: [URL: [UUID]] = [:]
            for id in target.tracks.map(\.id) + shared {
                if let url = owned[id]?.link { localLinks[url, default: []].append(id) }
            }
            for var song in incoming.tracks {
                if let digest = song.audioDigest, let original = owned[song.id], original.needsAudio, original.audioDigest == nil {
                    fingerprints[song.id] = digest
                }
                if let i = byID[song.id] {
                    let original = target.tracks[i]
                    guard original.link == song.link else { result.skipped += 1; continue }
                    song.source = original.source
                    // Metadata edits must never change the identity of a managed file.
                    if !original.needsAudio || original.audioDigest == nil || song.audioDigest == nil {
                        song.audioDigest = original.audioDigest
                    }
                    if !includesArtwork { song.cover = original.cover }
                    if original == song { result.unchanged += 1; continue }
                    result.conflicts += 1
                    if preferIncoming { target.tracks[i] = song; result.updated += 1 }
                } else if let original = owned[song.id], original.link == song.link {
                    if shared.insert(song.id).inserted {
                        if target.linkedIDs == nil { target.linkedIDs = [] }
                        target.linkedIDs?.append(song.id)
                        result.addedLinks += 1
                    } else { result.unchanged += 1 }
                } else if owned[song.id] != nil {
                    result.skipped += 1
                } else if let url = song.link, let matches = localLinks[url] {
                    if matches.count == 1 { aliases[song.id] = matches[0] }
                    result.skipped += 1
                } else if song.needsAudio, let digest = song.audioDigest, digestCounts[digest] == 1,
                          let matches = available[digest], matches.count == 1 {
                    let id = matches[0]
                    aliases[song.id] = id
                    matchedAudio[id] = song
                    if byID[id] == nil && shared.insert(id).inserted {
                        if target.linkedIDs == nil { target.linkedIDs = [] }
                        target.linkedIDs?.append(id)
                        result.addedLinks += 1
                    } else { result.unchanged += 1 }
                } else {
                    target.tracks.append(song)
                    result.addedSongs += 1
                    if song.needsAudio { result.missing += 1 }
                }
            }
            if let index { result.lists[index] = target }
            else if !target.tracks.isEmpty || incoming.tracks.isEmpty || !(target.linkedIDs ?? []).isEmpty || incoming.linkedIDs != nil { fresh.append(target) }
        }
        result.addedLists = fresh.count
        result.lists = fresh + result.lists
        // Resolve shared tracks after all owning records have been merged.
        let incomingByID = Dictionary(uniqueKeysWithValues: playlists.map { ($0.id, $0) })
        let records = Dictionary(result.lists.flatMap(\.tracks).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let compatible = Set(playlists.flatMap(\.tracks).compactMap { track -> UUID? in
            guard let saved = records[track.id], saved.link == track.link else { return nil }
            return track.id
        })
        for i in result.lists.indices {
            let target = result.lists[i]
            guard let incoming = incomingByID[target.id] else { continue }
            var existing = Set(target.tracks.map(\.id) + (target.linkedIDs ?? []))
            let additions = (incoming.linkedIDs ?? []).compactMap { ref -> UUID? in
                let id = aliases[ref] ?? ref
                guard (aliases[ref] != nil || compatible.contains(ref)), existing.insert(id).inserted else { return nil }
                return id
            }
            if !additions.isEmpty {
                result.lists[i].linkedIDs = (target.linkedIDs ?? []) + additions
                result.addedLinks += additions.count
            }
            let prior = positions[target.id].map { local[$0].orderedIDs } ?? []
            result.lists[i].applyOrder(prior + incoming.orderedIDs.map { aliases[$0] ?? $0 })
        }
        // Shared records may belong to another list. Fill gaps without replacing local edits.
        if !fingerprints.isEmpty || !matchedAudio.isEmpty {
            for i in result.lists.indices {
                for j in result.lists[i].tracks.indices {
                    let id = result.lists[i].tracks[j].id
                    if let incoming = matchedAudio[id] {
                        var row = result.lists[i].tracks[j]
                        row.liked = row.liked || incoming.liked
                        row.lyrics = row.lyrics ?? incoming.lyrics
                        row.album = row.album ?? incoming.album
                        row.cover = row.cover ?? incoming.cover
                        if row != result.lists[i].tracks[j] {
                            result.lists[i].tracks[j] = row
                            result.updated += 1
                        }
                    }
                    if let digest = fingerprints[id] {
                        result.lists[i].tracks[j].audioDigest = digest
                        result.fingerprints += 1
                    }
                }
            }
        }
        return result
    }
}

/// The only Data values in local playlists are cover thumbnails. External backups
/// keep embedding bytes, while the local index can also read legacy Base64 covers.
final class LibraryArtwork {
    private let directory: URL
    // Hash a bounded sample on every save. Equality still compares the full JPEG.
    private struct Cover: Hashable {
        let data: Data
        func hash(into hasher: inout Hasher) {
            hasher.combine(data.count)
            data.withUnsafeBytes { bytes in
                let middle = bytes.count / 2
                hasher.combine(bytes: UnsafeRawBufferPointer(rebasing: bytes[middle..<min(middle + 32, bytes.count)]))
            }
        }
    }
    private var files: [Cover: UUID] = [:]
    private var coverHistory: [Set<UUID>] = []

    init(folder: URL) {
        directory = folder.appending(path: "Artwork", directoryHint: .isDirectory)
    }

    func decode(_ bytes: Data) throws -> [Playlist] {
        var loaded: [UUID: Data] = [:]
        var missing = false
        let decoder = JSONDecoder()
        decoder.dataDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            guard value.hasPrefix("cover:") else {
                guard let data = Data(base64Encoded: value) else { throw LibraryArchive.Failure.invalid }
                return data
            }
            guard let id = UUID(uuidString: String(value.dropFirst(6))) else { throw LibraryArchive.Failure.invalid }
            if let cover = loaded[id] { return cover }
            let file = self.directory.appending(path: id.uuidString)
            guard FileManager.default.fileExists(atPath: file.path) else {
                missing = true
                return Data()
            }
            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            loaded[id] = data
            return data
        }
        var lists = try decoder.decode([Playlist].self, from: bytes)
        if missing {
            for i in lists.indices {
                if lists[i].cover?.isEmpty == true { lists[i].cover = nil }
                for j in lists[i].tracks.indices where lists[i].tracks[j].cover?.isEmpty == true {
                    lists[i].tracks[j].cover = nil
                }
            }
        }
        for (id, data) in loaded { files[Cover(data: data)] = id }
        return lists
    }

    // Retain artwork until its last referencing backup has rotated out.
    func save(_ lists: [Playlist], rotatingBackup: Bool, writeIndex: (Data) throws -> Void) throws {
        var next: [Cover: UUID] = [:]
        var created: [URL] = []
        let encoder = JSONEncoder()
        encoder.dataEncodingStrategy = .custom { data, encoder in
            let id: UUID
            let cover = Cover(data: data)
            if let existing = next[cover] ?? self.files[cover] {
                id = existing
            } else {
                if created.isEmpty {
                    try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
                }
                id = UUID()
                let file = self.directory.appending(path: id.uuidString)
                try data.write(to: file, options: .atomic)
                created.append(file)
            }
            next[cover] = id
            var container = encoder.singleValueContainer()
            try container.encode("cover:" + id.uuidString)
        }
        do {
            try writeIndex(encoder.encode(lists))
        } catch {
            for file in created { try? FileManager.default.removeItem(at: file) }
            throw error
        }
        let retained = Set(files.values)
        files = next
        guard rotatingBackup else { return }
        if coverHistory.isEmpty {
            // Pre-launch backups can reference any existing file. After two more saves
            // every surviving generation is known without decoding older libraries.
            let disk = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
            coverHistory.append(Set(disk?.compactMap(UUID.init(uuidString:)) ?? []))
        }
        coverHistory.append(retained)
        guard coverHistory.count > LibraryArchive.Backup.allCases.count else { return }
        var candidates = coverHistory.removeFirst()
        for ids in coverHistory { candidates.subtract(ids) }
        for id in candidates.subtracting(next.values) {
            try? FileManager.default.removeItem(at: directory.appending(path: id.uuidString))
        }
    }
}
