import Foundation
import XCTest
@testable import MuseCore

final class VideoImportTests: XCTestCase {
    private let bv = "BV1B7411m7LV"

    func testWholeVideoWithoutDirectory() throws {
        let items = try VideoImport.parse(bv)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.link?.absoluteString, "https://www.bilibili.com/video/\(bv)/?p=1&t=0")
    }

    func testShareTextPreservesPageAndTimeButDropsTracking() throws {
        let t = try XCTUnwrap(VideoImport.parse("【收藏】 https://m.bilibili.com/video/\(bv)?p=3&t=45&share_source=x").first)
        XCTAssertEqual(t.link?.absoluteString, "https://www.bilibili.com/video/\(bv)/?p=3&t=45")
    }

    func testChapterStartEndAndMetadata() throws {
        let tracks = try VideoImport.parse("https://www.bilibili.com/video/\(bv)/?p=2&t=75", timestamps: "[00:00] 暮色列车 - 林屿\r\n\n04：06 松林深处\n1:02:03 晚潮 - 拾海")
        XCTAssertEqual(tracks.map(\.title), ["暮色列车", "松林深处", "晚潮"])
        XCTAssertEqual(tracks.map(\.artist), ["林屿", "未知歌手", "拾海"])
        guard tracks.count == 3 else { return XCTFail("Expected three tracks") }
        guard case .video(_, 0, .some(246)) = tracks[0].source,
              case .video(_, 246, .some(3723)) = tracks[1].source,
              case .video(_, 3723, nil) = tracks[2].source else { return XCTFail("Unexpected boundaries") }
        XCTAssertEqual(tracks[1].link?.query, "p=2&t=246")
    }

    func testShortLinkIsNotResolved() throws {
        XCTAssertEqual(try VideoImport.parse("https://b23.tv/abc123?from=x").first?.link?.absoluteString, "https://b23.tv/abc123")
        XCTAssertThrowsError(try VideoImport.parse("https://b23.tv/abc123", timestamps: "00:00 A")) { XCTAssertEqual($0 as? ImportFailure, .shortLink) }
    }

    func testBadLinks() {
        for url in ["", "BV1", "file:///etc/hosts", "https://www.bilibili.com.invalid/video/\(bv)", "https://user@bilibili.com/video/\(bv)", "https://www.bilibili.com/video/abc"] {
            XCTAssertThrowsError(try VideoImport.parse(url))
        }
    }

    func testErrorLineNumbers() {
        let examples: [(String, ImportFailure)] = [("04:60 A", .badLine(1)), ("00:01 A\n\n00:01 B", .nonIncreasing(3)), ("00:09 A\n00:02 B", .nonIncreasing(2)), ("00:00", .noTitle(1)), ("1:60:00 A", .badLine(1))]
        for (text, error) in examples {
            XCTAssertThrowsError(try VideoImport.parse(bv, timestamps: text)) { XCTAssertEqual($0 as? ImportFailure, error) }
        }
    }

    func testPageDirectoryKeepsOrderAndResetsStart() throws {
        let source = "https://www.bilibili.com/video/\(bv)?p=8&t=271"
        let items = try VideoImport.parse(source, timestamps: "P3 晚潮 - 拾海\n[p01] 松林深处\nP20 暮色列车")
        XCTAssertEqual(items.compactMap { $0.link?.query }, ["p=3&t=0", "p=1&t=0", "p=20&t=0"])
        XCTAssertEqual(items.compactMap(\.positionLabel), ["P3 · 0:00", "P1 · 0:00", "P20 · 0:00"])
        for item in items {
            guard case .video(_, 0, nil) = item.source else { return XCTFail("Parts have independent timelines") }
        }
    }

    func testInvalidAndMixedDirectories() {
        let cases: [(String, ImportFailure)] = [
            ("P0 A", .badPage(1)), ("P-1 A", .badPage(1)), ("P1 A\n\np01 B", .repeatedPage(3)),
            ("00:00 A\nP2 B", .mixedDirectory(2)), ("P1 A\n00:03 B", .mixedDirectory(2)), ("P2", .noTitle(1))
        ]
        for (text, expected) in cases {
            XCTAssertThrowsError(try VideoImport.parse(bv, timestamps: text)) { XCTAssertEqual($0 as? ImportFailure, expected) }
        }
    }

    func testDuplicatePositionsIgnoreShareParametersAndTitles() throws {
        let stored = try VideoImport.parse("https://m.bilibili.com/video/\(bv)?p=2&share_source=copy")
        let incoming = try VideoImport.parse(bv, timestamps: "P1 同名\nP2 改名后")
        let otherTime = try VideoImport.parse("https://www.bilibili.com/video/\(bv)?p=2&t=3723")
        let duplicate = try XCTUnwrap(incoming.last)
        let matches = VideoImport.duplicateIDs(in: incoming + otherTime, existing: Set(stored.compactMap(\.link)))
        XCTAssertEqual(matches, Set([duplicate.id]))
        XCTAssertEqual(otherTime.first?.positionLabel, "P2 · 1:02:03")
    }

    func testShortLinksAndLocalFilesDoNotInventPageLabels() throws {
        let input = try VideoImport.parse("https://b23.tv/AbcDE")
        let local = Track(title: "一首歌", artist: "作者", source: .file("music.m4a"))
        XCTAssertNil(input.first?.positionLabel)
        XCTAssertNil(local.positionLabel)
        XCTAssertTrue(VideoImport.duplicateIDs(in: [local], existing: []).isEmpty)
    }

    func testLibraryRoundTrip() throws {
        var list = Playlist(name: "测试", tracks: try VideoImport.parse(bv))
        list.tracks.append(Track(title: "本地", artist: "作者", source: .file("audio.m4a")))
        list.tracks[0].liked = true
        let encoded = try JSONEncoder().encode([list])
        XCTAssertEqual(try JSONDecoder().decode([Playlist].self, from: encoded), [list])
    }
}
