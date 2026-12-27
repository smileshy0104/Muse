import Foundation

/// Bilibili exposes subtitles per CID. Keep downloaded cues out of the library and backups.
struct VideoCaptions {
    enum Failure: LocalizedError {
        case login, missing, empty, unavailable

        var errorDescription: String? {
            switch self {
            case .login: return "B 站要求登录后查看字幕"
            case .missing: return "这个分 P 暂无可用的独立字幕"
            case .empty: return "这首歌的时间范围内没有字幕"
            case .unavailable: return "暂时无法读取 B 站字幕"
            }
        }
    }

    struct Subtitle: Decodable {
        let lan: String?
        let lan_doc: String?
        let subtitle_url: String?
        let ai_type: Int?

        var priority: Int {
            let language = (lan ?? "").lowercased()
            let automatic = language.hasPrefix("ai-") || (ai_type ?? 0) > 0
            let code = language.replacingOccurrences(of: "ai-", with: "")
            let order = ["zh-hans", "zh-cn", "zh", "zh-hant", "zh-tw", "zh-hk"]
            return (automatic ? 10 : 0) + (order.firstIndex(of: code) ?? order.count)
        }

        var url: URL? {
            guard let address = subtitle_url,
                  var parts = URLComponents(string: address.hasPrefix("//") ? "https:" + address : address),
                  let host = parts.host?.lowercased(), parts.port == nil, parts.user == nil, parts.password == nil,
                  ["http", "https"].contains(parts.scheme),
                  host == "subtitle.bilibili.com" || host.hasSuffix(".hdslb.com"),
                  parts.path.hasPrefix("/bfs/"), !parts.path.contains("..") else { return nil }
            parts.scheme = "https"
            return parts.url
        }
    }

    private struct Player: Decodable {
        struct Info: Decodable {
            struct Menu: Decodable { let subtitles: [Subtitle]? }
            let need_login_subtitle: Bool?
            let subtitle: Menu?
            let cid: Int?
        }
        let code: Int
        let data: Info?
    }

    static func select(_ data: Data, cid: Int) throws -> Subtitle {
        let response = try JSONDecoder().decode(Player.self, from: data)
        if response.code == -101 { throw Failure.login }
        guard response.code == 0, let info = response.data, info.cid == nil || info.cid == cid else {
            throw Failure.unavailable
        }
        let tracks = info.subtitle?.subtitles ?? []
        if let best = tracks.filter({ $0.url != nil }).min(by: { $0.priority < $1.priority }) { return best }
        if info.need_login_subtitle == true { throw Failure.login }
        guard info.subtitle != nil, tracks.isEmpty else { throw Failure.unavailable }
        throw Failure.missing
    }

    private struct Document: Decodable {
        struct Cue: Decodable { let from: Double; let to: Double; let content: String }
        let body: [Cue]
    }

    let label: String
    let lyrics: Lyrics

    static func parse(_ data: Data, start: Int, end: Int?, label: String) throws -> Self {
        let document = try JSONDecoder().decode(Document.self, from: data)
        let origin = Double(start), limit = end.map(Double.init) ?? .infinity
        var groups: [Int: [String]] = [:]
        var ends: [Int: Int] = [:]
        for cue in document.body {
            guard cue.from >= 0, cue.from < cue.to, cue.to <= 31_536_000,
                  cue.from < limit, cue.to > origin else { continue }
            let text = cue.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let time = Int((max(0, cue.from - origin) * 1000).rounded())
            let stop = Int(((min(limit, cue.to) - origin) * 1000).rounded())
            guard stop > time else { continue }
            groups[time, default: []].append(text)
            ends[time] = max(ends[time] ?? 0, stop)
        }
        guard !groups.isEmpty else { throw Failure.empty }
        let lines = groups.keys.sorted().map { time in
            Lyrics.Line(milliseconds: time, text: groups[time, default: []].joined(separator: "\n"), endMilliseconds: ends[time])
        }
        return Self(label: label, lyrics: Lyrics(lines: lines))
    }
}

extension VideoClient {
    func captions(for track: Track, cookies: [HTTPCookie]) async throws -> VideoCaptions {
        guard case let .video(link, start, end) = track.source else { throw ImportFailure.badURL }
        var source = try VideoImport.address(link.absoluteString)
        if source.id == nil { source = try await resolve(source.url) }
        let video = try await metadata(source)
        guard let cid = video.pages.first(where: { $0.page == source.page })?.cid, cid > 0,
              let id = source.id else { throw MetadataError.missingPart }
        let query = id.hasPrefix("av") ? "aid=\(id.dropFirst(2))" : "bvid=\(id)"
        guard let url = URL(string: "https://api.bilibili.com/x/player/v2?\(query)&cid=\(cid)") else { throw ImportFailure.badURL }
        var request = URLRequest(url: url)
        // Only the fixed player metadata endpoint receives this temporary login.
        request.allHTTPHeaderFields = HTTPCookie.requestHeaderFields(with: cookies)
        request.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
        let data = try await read(request, limit: 2_000_000)
        let subtitle = try VideoCaptions.select(data, cid: cid)
        guard let file = subtitle.url else { throw VideoCaptions.Failure.unavailable }
        try Task.checkCancellation()
        var body = URLRequest(url: file)
        body.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
        let bytes = try await read(body, limit: 4_000_000)
        return try VideoCaptions.parse(bytes, start: start > 0 ? start : source.start,
                                       end: end, label: subtitle.lan_doc ?? subtitle.lan ?? "字幕")
    }
}
