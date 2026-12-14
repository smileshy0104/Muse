import SwiftUI

extension Color {
    static let muse = Color(red: 233/255, green: 50/255, blue: 80/255)
}

extension Playlist {
    var displayCover: Data? { cover ?? tracks.lazy.compactMap(\.cover).first }
}

enum Prints {
    private static func load(_ name: String, _ type: String) -> Image {
        if let url = Bundle.main.url(forResource: name, withExtension: type, subdirectory: "Artwork") {
            #if os(macOS)
            if let image = NSImage(contentsOf: url) { return Image(nsImage: image) }
            #else
            if let image = UIImage(contentsOfFile: url.path) { return Image(uiImage: image) }
            #endif
        }
        return Image(systemName: "music.note")
    }
    static let sunset = load("print0", "jpg")
    static let mark = load("mark", "png")
    private static let sleeves = (1...6).map { load("print\($0)", "jpg") }
    static func sleeve(_ id: UUID?) -> Image {
        sleeves[Int(id?.uuid.0 ?? 0) % sleeves.count]
    }
}

// Shares album art across rows and player controls. Evict decoded images under pressure.
private enum ArtworkCache {
    #if os(macOS)
    typealias Bitmap = NSImage
    #else
    typealias Bitmap = UIImage
    #endif
    static let images: NSCache<NSData, Bitmap> = {
        let cache = NSCache<NSData, Bitmap>()
        cache.countLimit = 96
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    static func image(_ data: Data) -> Image? {
        let key = data as NSData
        let bitmap: Bitmap
        if let hit = images.object(forKey: key) { bitmap = hit }
        else {
            guard let decoded = Bitmap(data: data) else { return nil }
            bitmap = decoded
            images.setObject(decoded, forKey: key, cost: data.count + 360 * 360 * 4)
        }
        #if os(macOS)
        return Image(nsImage: bitmap)
        #else
        return Image(uiImage: bitmap)
        #endif
    }
}

struct PlaylistArt: View {
    let data: Data?
    let size: CGFloat
    var seed: UUID? = nil
    private var image: Image? {
        data.flatMap(ArtworkCache.image)
    }
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: min(size * 0.17, 16), style: .continuous)
        (image ?? Prints.sleeve(seed)).resizable().scaledToFill()
            .frame(width: size, height: size).clipShape(shape)
            .overlay(shape.strokeBorder(.primary.opacity(0.07)))
            .accessibilityHidden(true)
    }
}

struct CoverCard: View {
    let title: String
    let subtitle: String
    let data: Data?
    let id: UUID
    let size: CGFloat
    let action: () -> Void
    @MuseState private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                PlaylistArt(data: data, size: size, seed: id)
                    .shadow(color: .black.opacity(0.12), radius: 6, y: 3)
                    .offset(y: hovering && !reduceMotion ? -3 : 0).padding(.bottom, 5)
                Text(title).font(.system(.body, weight: .semibold))
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
            }.lineLimit(1).frame(width: size, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hovering = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: hovering)
    }
}

struct Spotlight: View {
    let playlist: Playlist?
    let compact: Bool
    let play: () -> Void
    let browse: () -> Void
    let addFiles: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(playlist == nil ? "M U S E" : "精选歌单", systemImage: "waveform")
                .font(.subheadline.weight(.semibold)).tracking(1.4)
            Text(playlist?.name ?? "我的音乐库").font(.system(size: compact ? 30 : 42, weight: .bold))
                .lineLimit(2).minimumScaleFactor(0.72).multilineTextAlignment(.leading)
            if let playlist {
                Text("\(playlist.tracks.count) 首歌曲  ·  \(playlist.tracks.first?.link == nil ? "本地音乐" : "B 站合集")")
                    .font(.subheadline)
            }
            HStack(spacing: 12) {
                Button(action: play) {
                    Label(playlist == nil ? "导入 B 站链接" : "播放", systemImage: playlist == nil ? "link" : "play.fill")
                        .font(.headline).padding(.horizontal, 20).frame(height: 40)
                        .foregroundStyle(.black).background(.white, in: Capsule())
                }
                Button(action: playlist == nil ? addFiles : browse) {
                    Image(systemName: playlist == nil ? "folder.fill" : "list.bullet")
                        .frame(width: 40, height: 40).background(.white.opacity(0.21), in: Circle())
                        .overlay(Circle().stroke(.white.opacity(0.38)))
                }.accessibilityLabel(playlist == nil ? "导入本地音乐" : "查看歌单")
            }.buttonStyle(.plain).padding(.top, 8)
        }.foregroundStyle(.white).padding(compact ? 20 : 34)
            .frame(maxWidth: .infinity, minHeight: compact ? 216 : 246, alignment: .leading)
            .background {
                GeometryReader { proxy in
                    let width = max(proxy.size.width, proxy.size.height * 3.75)
                    Prints.sunset.resizable().frame(width: width, height: proxy.size.height)
                        .offset(x: (proxy.size.width - width) * 0.72)
                    LinearGradient(colors: [Color(red: 0.07, green: 0.07, blue: 0.18).opacity(0.78), .black.opacity(0.28), .clear], startPoint: .leading, endPoint: .trailing)
                }
            }.clipShape(RoundedRectangle(cornerRadius: 23, style: .continuous))
            .shadow(color: .black.opacity(0.10), radius: 9, y: 4)
    }
}
