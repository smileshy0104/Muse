import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A preview has no side effects on the library. Only the selected rows are saved.
struct VideoPreview {
    var name: String
    var tracks: [Track]
    var detail: String
    var warning: String?
    var cover: Data?
    var suggestedIDs: Set<UUID>?

    static func load(_ input: String, directory: String, online: Bool, readChapters: Bool = true) async throws -> Self {
        var source = try VideoImport.address(input)
        let manual = !directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if manual && source.id != nil { _ = try VideoImport.parse(source, directory: directory) }
        if online {
            let client = VideoClient()
            do {
                if source.id == nil { source = try await client.resolve(source.url) }
                let metadata = try await client.metadata(source)
                var preview = try metadata.preview(for: source, directory: directory, readChapters: readChapters)
                if let url = metadata.coverURL {
                    preview.cover = try? await client.thumbnail(url)
                }
                try Task.checkCancellation()
                return preview
            } catch let failure as ImportFailure {
                throw failure
            } catch {
                try Task.checkCancellation()
                var local = try offline(source, directory: directory, input: input)
                local.warning = error is MetadataError ? error.localizedDescription : "无法读取视频信息，请检查网络或稍后重试。"
                return local
            }
        }
        return try offline(source, directory: directory, input: input)
    }

    private static func offline(_ source: VideoImport.Address, directory: String, input: String) throws -> Self {
        var tracks = try VideoImport.parse(source, directory: directory)
        let shared = input.components(separatedBy: "http").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = shared.hasPrefix("【") && shared.contains("】") ? String(shared.dropFirst().prefix(while: { $0 != "】" })) : ""
        if !title.isEmpty && directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { tracks[0].title = title }
        let name = title.isEmpty ? (tracks.count == 1 ? tracks[0].title : "B 站音乐合集") : title
        return Self(name: name, tracks: tracks, detail: "按粘贴内容导入 · 未核实视频")
    }
}

enum MetadataError: LocalizedError {
    case unavailable, invalidResponse, badRedirect, missingPart, invalidStart, busy
    var errorDescription: String? {
        switch self {
        case .unavailable: return "视频不可见或已下架。可返回更换链接。"
        case .invalidResponse: return "没有读到有效的视频信息。"
        case .badRedirect: return "短链接无法展开。可改用带 BV 号的完整链接。"
        case .missingPart: return "没有找到链接指定的分 P，请核对编号。"
        case .invalidStart: return "链接起点超过视频时长，请核对时间。"
        case .busy: return "B 站暂未提供数据，请稍后重试。"
        }
    }
}

struct VideoMetadata: Decodable {
    struct Page: Decodable {
        let page: Int
        let cid: Int?
        let part: String
        let duration: Int?
    }
    struct Owner: Decodable { let name: String }
    let title: String
    let bvid: String
    let aid: Int?
    let desc: String?
    let owner: Owner?
    let pic: String?
    let pages: [Page]

    var coverURL: URL? {
        guard let pic, var parts = URLComponents(string: pic),
              ["http", "https"].contains(parts.scheme),
              let host = parts.host, ["i0.hdslb.com", "i1.hdslb.com", "i2.hdslb.com"].contains(host),
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.path.hasPrefix("/bfs/") else { return nil }
        parts.scheme = "https"
        return parts.url
    }

    private struct Envelope: Decodable { let code: Int; let data: VideoMetadata? }
    static func decode(_ bytes: Data, for id: String) throws -> Self {
        let envelope = try JSONDecoder().decode(Envelope.self, from: bytes)
        switch envelope.code {
        case -404, 62002, 62004: throw MetadataError.unavailable
        case 0: break
        default: throw MetadataError.busy
        }
        guard let video = envelope.data,
              video.bvid == id || (id.hasPrefix("av") && video.aid == Int(id.dropFirst(2)) && video.aid != nil),
              !video.title.isEmpty, !video.pages.isEmpty,
              video.pages.allSatisfy({ $0.page > 0 }), Set(video.pages.map(\.page)).count == video.pages.count
        else { throw MetadataError.invalidResponse }
        return video
    }

    // Only suggest chapters when a complete, ordered list starts near the beginning.
    private func chapters(_ source: VideoImport.Address) -> [Track]? {
        guard pages.count == 1, source.start == 0, let desc, desc.utf8.count <= 64_000 else { return nil }
        let pattern = #"^\s*[\[【（(]?(?:[0-9]+[:：])?[0-9]+[:：][0-9]{2}[\]】）)]?\s+\S"#
        let rows = desc.split(whereSeparator: { $0.isNewline }).map(String.init).filter {
            $0.range(of: pattern, options: .regularExpression) != nil
        }
        guard rows.count >= 2, let tracks = try? VideoImport.parse(source, directory: rows.joined(separator: "\n")),
              case .video(_, let first, _) = tracks[0].source, first <= 30,
              case .video(_, let last, _) = tracks[tracks.count - 1].source,
              last < (pages[0].duration ?? Int.max) else { return nil }
        return tracks
    }

    func preview(for source: VideoImport.Address, directory: String, readChapters: Bool = true) throws -> VideoPreview {
        let author = owner.map { " · UP 主 \($0.name)" } ?? ""
        if !directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let tracks = try VideoImport.parse(source, directory: directory)
            let available = Set(pages.map(\.page))
            let missing = tracks.contains { track in
                guard let link = track.link, let target = try? VideoImport.address(link.absoluteString) else { return true }
                return !available.contains(target.page)
            }
            return VideoPreview(name: title, tracks: tracks, detail: "手动目录" + author,
                                warning: missing ? MetadataError.missingPart.localizedDescription : nil)
        }
        guard let requested = pages.first(where: { $0.page == source.page }) else { throw MetadataError.missingPart }
        if readChapters, let tracks = chapters(source) {
            return VideoPreview(name: title, tracks: tracks, detail: "从简介识别时间戳，请核对" + author)
        }
        var suggested: Set<UUID>? = source.explicitPosition ? [] : nil
        let tracks = try pages.map { page -> Track in
            let selected = page.page == requested.page
            let target = VideoImport.Address(url: source.url, id: source.id, page: page.page,
                                             start: selected ? source.start : 0, explicitPosition: true)
            if let duration = page.duration, target.start >= duration && duration > 0 { throw MetadataError.invalidStart }
            let text = pages.count == 1 || page.part.isEmpty ? title : page.part
            let clean = text.replacingOccurrences(of: #"^【(?:官方\s*MV|Official\s*MV|官方音乐视频)】\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
            let names = clean.components(separatedBy: " - ")
            let song = names.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let artist = names.dropFirst().joined(separator: " - ").trimmingCharacters(in: .whitespacesAndNewlines)
            var track = try VideoImport.parse(target, directory: "")[0]
            track.title = song.isEmpty ? title : song
            track.artist = artist.isEmpty ? "未知歌手" : artist
            if selected { suggested?.insert(track.id) }
            return track
        }
        let detail = pages.count == 1 ? "单个视频" : "\(pages.count) 个分 P"
        return VideoPreview(name: title, tracks: tracks, detail: detail + author, suggestedIDs: suggested)
    }
}

// Do not automatically follow a short link or an unexpected API/image redirect.
private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

extension VideoImport {
    static func expandShortLink(_ url: URL) async throws -> Address {
        guard url.scheme == "https", url.host == "b23.tv" else { throw MetadataError.badRedirect }
        return try await VideoClient().resolve(url)
    }
}

final class VideoClient {
    private let session: URLSession
    init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 10
        session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }

    func cancel() { session.invalidateAndCancel() }

    func audioResource(_ url: URL, first: Int?, last: Int?) async throws -> String {
        guard url.scheme == "https", let host = url.host, url.port == nil, url.user == nil,
              url.password == nil else { throw MetadataError.invalidResponse }
        var request = URLRequest(url: url)
        request.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
        request.setValue("Muse/1.0", forHTTPHeaderField: "User-Agent")
        if host == "api.bilibili.com", ["/x/web-interface/view", "/x/player/playurl"].contains(url.path) {
            let data = try await read(request, limit: 2_000_000)
            return String(decoding: data, as: UTF8.self)
        }
        guard host.hasSuffix(".bilivideo.com"), let first, let last, first >= 0, last >= first,
              last - first < 1_048_576 else { throw MetadataError.invalidResponse }
        request.setValue("bytes=\(first)-\(last)", forHTTPHeaderField: "Range")
        let data = try await read(request, limit: last - first + 1, range: "bytes \(first)-\(last)/")
        return data.base64EncodedString()
    }

    func resolve(_ url: URL) async throws -> VideoImport.Address {
        let (stream, response) = try await session.bytes(from: url)
        defer { stream.task.cancel() }
        guard let http = response as? HTTPURLResponse, (300...399).contains(http.statusCode),
              let location = http.value(forHTTPHeaderField: "Location"),
              let dest = try? VideoImport.address(location), dest.id != nil else { throw MetadataError.badRedirect }
        return dest
    }

    private func read(_ url: URL, limit: Int) async throws -> Data {
        try await read(URLRequest(url: url), limit: limit)
    }

    func read(_ request: URLRequest, limit: Int, range: String? = nil) async throws -> Data {
        let (stream, response) = try await session.bytes(for: request)
        defer { stream.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.statusCode == (range == nil ? 200 : 206),
              response.expectedContentLength <= limit else { throw MetadataError.invalidResponse }
        if let range, http.value(forHTTPHeaderField: "Content-Range")?.hasPrefix(range) != true {
            throw MetadataError.invalidResponse
        }
        var bytes = Data()
        for try await byte in stream {
            guard bytes.count < limit else { throw MetadataError.invalidResponse }
            bytes.append(byte)
        }
        return bytes
    }

    func metadata(_ source: VideoImport.Address) async throws -> VideoMetadata {
        guard let id = source.id else { throw MetadataError.badRedirect }
        let query = id.hasPrefix("av") ? "aid=\(id.dropFirst(2))" : "bvid=\(id)"
        guard let url = URL(string: "https://api.bilibili.com/x/web-interface/view?" + query) else { throw ImportFailure.badURL }
        let data = try await read(url, limit: 2_000_000)
        return try VideoMetadata.decode(data, for: id)
    }

    func thumbnail(_ url: URL) async throws -> Data? {
        CoverThumbnail.make(try await read(url, limit: 4_000_000))
    }
}

enum CoverThumbnail {
    static func make(_ data: Data) -> Data? {
        guard data.count <= 8_000_000 else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 360]
        let output = NSMutableData()
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let dest = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.78] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? output as Data : nil
    }
}
