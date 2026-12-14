// Standalone sanity checks for macOS Command Line Tools without XCTest.
// Compile together with Sources/MuseCore/*.swift, outside the package targets.
import Foundation

@main
enum CoreSmoke {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func expect(_ condition: Bool, _ label: String) throws {
        guard condition else { throw Failure(description: label) }
        print("✓ \(label)")
    }

    static func run() throws {
        let bv = "BV1B7411m7LV"
        let whole = try VideoImport.parse(bv)
        try expect(whole.count == 1 && whole.first?.link?.query == "p=1&t=0", "无目录时整段收藏")
        let address = "https://m.bilibili.com/video/\(bv)?p=2&t=99&share_source=copy"
        let shared = try VideoImport.parse(address)
        try expect(shared.first?.link?.absoluteString == "https://www.bilibili.com/video/\(bv)/?p=2&t=99", "保留分 P 与起点，去掉分享参数")
        let cues = try VideoImport.parse(address, timestamps: "00:00 暮色列车 - 林屿\n04:06 松林深处\n1:02:03 晚潮")
        try expect(cues.map(\.title) == ["暮色列车", "松林深处", "晚潮"] && cues.last?.link?.query == "p=2&t=3723", "时间戳和曲名")
        let parts = try VideoImport.parse(bv, timestamps: "P2 甲\nP1 乙")
        try expect(parts.compactMap { $0.link?.query } == ["p=2&t=0", "p=1&t=0"], "分 P 目录顺序")
        let duplicates = VideoImport.duplicateIDs(in: parts, existing: Set(whole.compactMap(\.link)))
        try expect(duplicates == Set(parts.suffix(1).map(\.id)), "仅跳过已有播放位置")
        do {
            _ = try VideoImport.parse(bv, timestamps: "01:00 甲\n00:30 乙")
            throw Failure(description: "未拒绝逆序时间戳")
        } catch ImportFailure.nonIncreasing(2) { print("✓ 逆序时间戳报错行号") }
        let playlist = Playlist(name: "示例", tracks: cues)
        let data = try JSONEncoder().encode(playlist)
        let decoded = try JSONDecoder().decode(Playlist.self, from: data)
        try expect(playlist == decoded, "歌单 JSON 读写")
    }

    static func main() {
        do { try run() }
        catch {
            print("独立检查失败，\(error)")
            exit(1)
        }
    }
}
