import Foundation

public struct Track: Codable, Identifiable, Equatable {
    public enum Source: Codable, Equatable {
        case video(URL, start: Int, end: Int?)
        case file(String)
        /// A portable record has metadata but no authority to open a local file.
        case missingAudio
    }

    public let id: UUID
    public var title: String
    public var artist: String
    public var source: Source
    public var liked: Bool
    /// Optional metadata extracted from an authorized local audio file.
    public var album: String?
    var lyrics: Lyrics?
    /// SHA-256 of the entire audio file, shared with Windows portable backups.
    var audioDigest: String?
    public var cover: Data?

    public init(title: String, artist: String, source: Source) {
        id = UUID()
        self.title = title
        self.artist = artist
        self.source = source
        liked = false
    }

    public var link: URL? {
        guard case let .video(url, _, _) = source else { return nil }
        return url
    }

    var needsAudio: Bool { source == .missingAudio }

    /// Only files created by the local importer are eligible for playback and cleanup.
    var managedFilename: String? {
        guard case let .file(name) = source, !name.contains("/"), !name.contains("\0"),
              let dot = name.firstIndex(of: "."), UUID(uuidString: String(name[..<dot])) != nil,
              !name[name.index(after: dot)...].contains(".") else { return nil }
        return name
    }

    public var positionLabel: String? {
        guard case let .video(url, start, _) = source, url.host != "b23.tv" else { return nil }
        let page = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "p" }?.value ?? "1"
        let time = start >= 3600
            ? String(format: "%ld:%02ld:%02ld", start / 3600, start / 60 % 60, start % 60)
            : String(format: "%ld:%02ld", start / 60, start % 60)
        return "P\(page) · \(time)"
    }
}

public struct Playlist: Identifiable, Codable, Equatable {
    public let id: UUID
    public var name: String
    public var tracks: [Track]
    public var cover: Data?

    // Other playlists reference the one stored record by ID.
    var linkedIDs: [UUID]?
    // Earlier backups store owned rows first, followed by shared rows.
    var trackOrder: [UUID]?
    var orderedIDs: [UUID] { trackOrder ?? (tracks.map(\.id) + (linkedIDs ?? [])) }

    mutating func applyOrder(_ preferred: [UUID]) {
        let members = tracks.map(\.id) + (linkedIDs ?? [])
        var remaining = Set(members)
        var order = preferred.filter { remaining.remove($0) != nil }
        order.append(contentsOf: members.filter { remaining.contains($0) })
        trackOrder = order == members ? nil : order
    }

    public init(name: String, tracks: [Track], cover: Data? = nil) {
        id = UUID()
        self.name = name
        self.tracks = tracks
        self.cover = cover
    }
}

public enum ImportFailure: LocalizedError, Equatable {
    case badURL, shortLink, badLine(Int), nonIncreasing(Int), noTitle(Int)
    case mixedDirectory(Int), badPage(Int), repeatedPage(Int)

    public var errorDescription: String? {
        switch self {
        case .badURL: return "请粘贴有效的 B 站视频链接或 BV 号。"
        case .shortLink: return "按目录分曲需要完整视频链接或 BV 号。短链接可以整段收藏。"
        case .mixedDirectory(let n): return "第 \(n) 行的目录类型与前面不同。请分别导入分 P 目录和时间戳目录。"
        case .badPage(let n): return "第 \(n) 行的分 P 编号无效，请使用 P1 歌名。"
        case .repeatedPage(let n): return "第 \(n) 行的分 P 编号重复了。"
        case .badLine(let n): return "第 \(n) 行的时间格式有误，请使用 04:06 歌名 或 1:04:06 歌名。"
        case .nonIncreasing(let n): return "第 \(n) 行的开始时间必须晚于上一首。"
        case .noTitle(let n): return "第 \(n) 行缺少歌名。"
        }
    }
}

/// Parses only user-provided text. No scraping, login cookies or remote requests.
public enum VideoImport {
    public static func duplicateIDs(in tracks: [Track], existing: Set<URL>) -> Set<UUID> {
        // The parser normalizes video links to a video ID, page and start time.
        var seen = existing
        var duplicates: Set<UUID> = []
        for track in tracks {
            if let link = track.link, !seen.insert(link).inserted { duplicates.insert(track.id) }
        }
        return duplicates
    }

    private struct Cue {
        var page: Int? = nil
        let seconds: Int
        let title: String
        let artist: String
    }

    struct Address {
        let url: URL
        let id: String?
        let page: Int
        let start: Int
        let explicitPosition: Bool
    }

    static func address(_ input: String) throws -> Address {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let bv = #"^BV[A-Za-z0-9]{10}$"#
        let raw: String
        if value.range(of: bv, options: .regularExpression) != nil {
            raw = "https://www.bilibili.com/video/" + value
        } else if let match = value.range(of: #"https?://[^\s，。！？【】]+"#, options: .regularExpression) {
            raw = String(value[match])
        } else { throw ImportFailure.badURL }

        guard let parts = URLComponents(string: raw), let host = parts.host?.lowercased(),
              parts.user == nil, parts.password == nil, parts.port == nil else { throw ImportFailure.badURL }
        let pieces = parts.path.split(separator: "/").map(String.init)
        if host == "b23.tv" {
            guard pieces.count == 1, pieces[0].range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil,
                  let url = URL(string: "https://b23.tv/" + pieces[0]) else { throw ImportFailure.badURL }
            return Address(url: url, id: nil, page: 1, start: 0, explicitPosition: false)
        }
        guard ["www.bilibili.com", "m.bilibili.com", "bilibili.com"].contains(host),
              pieces.count == 2, pieces[0] == "video",
              pieces[1].range(of: #"^(BV[A-Za-z0-9]{10}|av[0-9]+)$"#, options: .regularExpression) != nil
        else { throw ImportFailure.badURL }

        func parameter(_ name: String, minimum: Int) -> Int {
            let text = parts.queryItems?.first(where: { $0.name == name })?.value ?? ""
            return max(minimum, Int(text) ?? minimum)
        }
        let page = parameter("p", minimum: 1)
        let start = parameter("t", minimum: 0)
        let explicit = start > 0 || parts.queryItems?.contains(where: { $0.name == "p" }) == true
        guard let url = URL(string: "https://www.bilibili.com/video/\(pieces[1])/") else { throw ImportFailure.badURL }
        return Address(url: url, id: pieces[1], page: page, start: start, explicitPosition: explicit)
    }

    public static func parse(_ input: String, timestamps: String = "") throws -> [Track] {
        try parse(address(input), directory: timestamps)
    }

    static func parse(_ source: Address, directory: String) throws -> [Track] {
        let hasCues = !directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard let id = source.id else {
            if hasCues { throw ImportFailure.shortLink }
            return [Track(title: "B 站视频", artist: "B 站", source: .video(source.url, start: 0, end: nil))]
        }
        let name = id + (source.page > 1 ? " · P\(source.page)" : "")
        let cues = hasCues ? try parseCues(directory) : [Cue(seconds: source.start, title: name, artist: "B 站")]
        return try cues.enumerated().map { index, cue in
            let address = "\(source.url.absoluteString)?p=\(cue.page ?? source.page)&t=\(cue.seconds)"
            guard let url = URL(string: address) else { throw ImportFailure.badURL }
            let end = cue.page == nil && index + 1 < cues.count ? cues[index + 1].seconds : nil
            return Track(title: cue.title, artist: cue.artist, source: .video(url, start: cue.seconds, end: end))
        }
    }

    private static func parseCues(_ text: String) throws -> [Cue] {
        var cues: [Cue] = []
        var pages: Set<Int> = []
        let brackets = CharacterSet(charactersIn: "[]【】()（）")
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline })
        for (index, raw) in lines.enumerated() {
            let line = String(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            let n = index + 1
            let fields = line.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            guard let stamp = fields.first else { continue }
            let token = String(stamp).trimmingCharacters(in: brackets).uppercased()
            let isPage = token.hasPrefix("P")
            if let first = cues.first, (first.page != nil) != isPage { throw ImportFailure.mixedDirectory(n) }
            var page: Int?
            var seconds = 0
            if isPage {
                let digits = token.dropFirst()
                guard digits.allSatisfy(\.isNumber), let number = Int(digits), number > 0 else { throw ImportFailure.badPage(n) }
                guard pages.insert(number).inserted else { throw ImportFailure.repeatedPage(n) }
                page = number
            } else {
                let columns = token.replacingOccurrences(of: "：", with: ":")
                    .split(separator: ":", omittingEmptySubsequences: false)
                guard (2...3).contains(columns.count), columns.allSatisfy({ !$0.isEmpty && $0.count <= 6 && $0.allSatisfy(\.isNumber) }),
                      columns.dropFirst().allSatisfy({ $0.count == 2 && (Int($0) ?? 60) < 60 })
                else { throw ImportFailure.badLine(n) }
                for column in columns {
                    guard let number = Int(column) else { throw ImportFailure.badLine(n) }
                    seconds = seconds * 60 + number
                }
                if let last = cues.last, last.seconds >= seconds { throw ImportFailure.nonIncreasing(n) }
            }
            guard fields.count == 2 else { throw ImportFailure.noTitle(n) }
            let names = String(fields[1]).components(separatedBy: " - ")
            let title = names[0].trimmingCharacters(in: .whitespaces)
            let artist = names.dropFirst().joined(separator: " - ").trimmingCharacters(in: .whitespaces)
            guard !title.isEmpty else { throw ImportFailure.noTitle(n) }
            cues.append(Cue(page: page, seconds: seconds, title: title, artist: artist.isEmpty ? "未知歌手" : artist))
        }
        return cues
    }
}
