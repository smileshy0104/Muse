import Foundation

struct Lyrics: Codable, Equatable, Sendable {
    struct Line: Codable, Equatable, Identifiable, Sendable {
        let milliseconds: Int
        let text: String
        var endMilliseconds: Int? = nil
        var id: Int { milliseconds }
        var seconds: Double { Double(milliseconds) / 1000 }
    }
    let lines: [Line]
    static let byteLimit = 512 * 1024

    enum Failure: LocalizedError {
        case tooLarge, encoding, noLines, unavailable
        var errorDescription: String? {
            switch self {
            case .tooLarge: return "歌词文件过大，请选择不超过 512 KB、最多 5000 个时间点的 LRC 文件。"
            case .encoding: return "无法读取文字，请将歌词保存为 UTF-8 或带 BOM 的 UTF-16。"
            case .noLines: return "没有找到带时间的歌词。请使用 [00:12.34] 歌词 这样的格式。"
            case .unavailable: return "这首歌已从资料库移除。"
            }
        }
    }

    static func read(_ url: URL) async throws -> Self {
        try await readFile(url).lyrics
    }

    struct File: Sendable {
        let name: String
        let title: String?
        let artist: String?
        let lyrics: Lyrics

        var matchKey: String { title ?? name }
    }

    static func key(_ value: String) -> String {
        value.precomposedStringWithCompatibilityMapping.lowercased().filter { !$0.isWhitespace }
    }

    static func readFile(_ url: URL) async throws -> File {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: byteLimit + 1) ?? Data()
        return try parseFile(data, name: key(url.deletingPathExtension().lastPathComponent))
    }

    static func parse(_ data: Data) throws -> Self {
        try parseFile(data, name: "").lyrics
    }

    private static func parseFile(_ data: Data, name: String) throws -> File {
        guard data.count <= byteLimit else { throw Failure.tooLarge }
        let utf16 = data.starts(with: [0xfe, 0xff]) || data.starts(with: [0xff, 0xfe])
        guard let text = String(data: data, encoding: utf16 ? .utf16 : .utf8), !text.contains("\0") else { throw Failure.encoding }
        let timestamp = try NSRegularExpression(pattern: #"\[([0-9]{1,4}):([0-5][0-9])(?:[.:]([0-9]{1,3}))?\]"#)
        let offsetTag = try NSRegularExpression(pattern: #"^\[offset:\s*([+-]?[0-9]{1,8})\]$"#, options: .caseInsensitive)
        var offset = 0
        var title: String?, artist: String?
        var entries: [(Int, String)] = []
        var expandedBytes = 0
        for raw in text.drop(while: { $0 == "\u{feff}" }).split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces) as NSString
            if line.hasSuffix("]") && line.length >= 5 {
                let tag = line.substring(to: 4).lowercased()
                if tag == "[ti:" || tag == "[ar:" {
                    let value = key(line.substring(with: NSRange(location: 4, length: line.length - 5)))
                    guard !value.isEmpty else { continue }
                    if tag == "[ti:" { title = value } else { artist = value }
                    continue
                }
            }
            let range = NSRange(location: 0, length: line.length)
            if let tag = offsetTag.firstMatch(in: line as String, range: range) {
                offset = Int(line.substring(with: tag.range(at: 1))) ?? 0
                continue
            }
            var times: [Int] = []
            var cursor = 0
            while cursor < line.length, let tag = timestamp.firstMatch(in: line as String, options: .anchored,
                range: NSRange(location: cursor, length: line.length - cursor)) {
                let minutes = Int(line.substring(with: tag.range(at: 1))) ?? 0
                let seconds = Int(line.substring(with: tag.range(at: 2))) ?? 0
                let fraction = tag.range(at: 3)
                let digits = fraction.location == NSNotFound ? "" : line.substring(with: fraction)
                let millis = Int((digits + "000").prefix(3)) ?? 0
                times.append((minutes * 60 + seconds) * 1000 + millis)
                guard entries.count + times.count <= 5000 else { throw Failure.tooLarge }
                cursor = NSMaxRange(tag.range)
                while cursor < line.length && (line.character(at: cursor) == 32 || line.character(at: cursor) == 9) { cursor += 1 }
            }
            guard !times.isEmpty else { continue }
            let words = line.substring(from: cursor).trimmingCharacters(in: .whitespaces)
            guard !words.isEmpty else { continue }
            expandedBytes += words.utf8.count * times.count
            guard expandedBytes <= byteLimit else { throw Failure.tooLarge }
            for time in times { entries.append((time, words)) }
        }
        guard !entries.isEmpty else { throw Failure.noLines }
        // Positive LRC offsets display lyrics earlier. Group translations at one instant.
        var groups: [Int: [String]] = [:]
        for (time, words) in entries { groups[max(0, time - offset), default: []].append(words) }
        let lines = groups.keys.sorted().map { Line(milliseconds: $0, text: groups[$0, default: []].joined(separator: "\n")) }
        guard lines.reduce(0, { $0 + $1.text.utf8.count }) <= byteLimit else { throw Failure.tooLarge }
        return File(name: name, title: title, artist: artist, lyrics: Self(lines: lines))
    }

    /// Upper bound works for forward playback, looping and backwards seeks alike.
    func activeIndex(at seconds: Double) -> Int? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        var low = 0, high = lines.count
        while low < high {
            let middle = low + (high - low) / 2
            if lines[middle].seconds <= seconds { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return nil }
        if let end = lines[low - 1].endMilliseconds, seconds >= Double(end) / 1000 { return nil }
        return low - 1
    }
}
