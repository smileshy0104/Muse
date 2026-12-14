import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A portable snapshot, not the on-disk database. It never carries managed file names.
struct LibraryArchive {
    private struct Envelope: Codable {
        let format: String
        let version: Int
        let playlists: [Playlist]
    }
    static let limit = 32 * 1024 * 1024
    let playlists: [Playlist]
    private init(_ lists: [Playlist]) { playlists = lists }

    enum Failure: LocalizedError {
        case size, invalid, version, stale, audio
        var errorDescription: String? {
            switch self {
            case .size: return "文件超过 32 MB 或曲目超过 10000 首。请分歌单传输。"
            case .invalid: return "文件不是有效的 Muse 备份，或包含无效的链接、封面、歌词或重复 ID。"
            case .version: return "此文件使用了其他版本的备份格式，请检查 Muse 版本。"
            case .stale: return "预览后资料库已变化，请重新选择文件并确认。"
            case .audio: return "无法读取所选音频，请检查文件格式和内容。"
            }
        }
    }

    static func encode(_ lists: [Playlist]) throws -> Data {
        var portable = lists
        for i in portable.indices {
            for j in portable[i].tracks.indices where portable[i].tracks[j].link == nil {
                portable[i].tracks[j].source = .missingAudio
            }
        }
        try validate(portable)
        let data = try JSONEncoder().encode(Envelope(format: "Muse", version: 1, playlists: portable))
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
        return Self(envelope.playlists)
    }

    // Internal recovery only: unlike a portable archive, the previous on-device
    // index may refer to copies still present in this library's own sandbox.
    static func localBackup(in folder: URL) async throws -> Self {
        let url = folder.appending(path: "library-previous.json")
        var lists = try JSONDecoder().decode([Playlist].self, from: Data(contentsOf: url))
        try validate(lists, local: true)
        for i in lists.indices {
            for j in lists[i].tracks.indices {
                let track = lists[i].tracks[j]
                if case .file = track.source {
                    guard let name = track.managedFilename else { throw Failure.invalid }
                    let file = folder.appending(path: name)
                    let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    if values?.isRegularFile != true || values?.isSymbolicLink == true {
                        lists[i].tracks[j].source = .missingAudio
                    }
                }
            }
        }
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
                    guard song.link == nil, (1...5000).contains(lyrics.lines.count) else { throw Failure.invalid }
                    var previous = -1, bytes = 0
                    for line in lyrics.lines {
                        bytes += line.text.utf8.count
                        guard line.milliseconds > previous, !line.text.isEmpty, bytes <= Lyrics.byteLimit else { throw Failure.invalid }
                        previous = line.milliseconds
                    }
                }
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

    struct Plan {
        fileprivate(set) var lists: [Playlist]
        fileprivate(set) var addedLists = 0, addedSongs = 0, missing = 0
        fileprivate(set) var unchanged = 0, conflicts = 0, updated = 0, skipped = 0
        var hasChanges: Bool { addedLists + addedSongs + updated > 0 }
    }

    // Songs belong to one playlist. A matching ID may update metadata only,
    // never move a song, change a URL or replace a device's local audio.
    func plan(against local: [Playlist], preferIncoming: Bool) -> Plan {
        var result = Plan(lists: local)
        var fresh: [Playlist] = []
        var positions: [UUID: Int] = [:]
        var owners: [UUID: UUID] = [:]
        for (i, list) in local.enumerated() {
            positions[list.id] = i
            for track in list.tracks { owners[track.id] = list.id }
        }
        for incoming in playlists {
            let index = positions[incoming.id]
            var target = index.map { local[$0] } ?? incoming
            if index == nil { target.tracks = [] }
            if target.name != incoming.name || target.cover != incoming.cover {
                result.conflicts += 1
                if preferIncoming {
                    target.name = incoming.name
                    target.cover = incoming.cover
                    result.updated += 1
                }
            }
            var byID: [UUID: Int] = [:]
            for (i, song) in target.tracks.enumerated() { byID[song.id] = i }
            let localLinks = Set(target.tracks.compactMap(\.link))
            for var song in incoming.tracks {
                if let i = byID[song.id] {
                    let original = target.tracks[i]
                    guard original.link == song.link else { result.skipped += 1; continue }
                    song.source = original.source
                    if original == song { result.unchanged += 1; continue }
                    result.conflicts += 1
                    if preferIncoming { target.tracks[i] = song; result.updated += 1 }
                } else if owners[song.id] != nil || song.link.map(localLinks.contains) == true {
                    result.skipped += 1
                } else {
                    target.tracks.append(song)
                    result.addedSongs += 1
                    if song.needsAudio { result.missing += 1 }
                }
            }
            if let index { result.lists[index] = target }
            else if !target.tracks.isEmpty || incoming.tracks.isEmpty { fresh.append(target) }
        }
        result.addedLists = fresh.count
        result.lists = fresh + result.lists
        return result
    }
}
