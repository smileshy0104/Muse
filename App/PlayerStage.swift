import SwiftUI
import ImageIO

extension View {
    func playerGlass() -> some View { modifier(PlayerGlass()) }
}

private struct PlayerGlass: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var solid
    private let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)

    @ViewBuilder func body(content: Content) -> some View {
        if solid {
            content.background(.background, in: shape).overlay(shape.stroke(.secondary.opacity(0.35)))
        } else {
            #if compiler(>=6.2)
            if #available(macOS 26, iOS 26, *) {
                content.glassEffect(.regular, in: shape)
            } else { material(content) }
            #else
            material(content)
            #endif
        }
    }

    private func material(_ content: Content) -> some View {
        content.background(.regularMaterial, in: shape)
            .overlay(shape.stroke(.white.opacity(0.32)))
            .shadow(color: .black.opacity(0.14), radius: 14, y: 5)
    }
}

/// Reduce a cover to four area samples. No artwork or color data leaves the device.
struct CoverPalette: Equatable, Sendable {
    struct RGB: Equatable, Sendable {
        let red, green, blue: Double
        var color: Color { Color(red: red, green: green, blue: blue) }
    }
    let top, bottom, glow: RGB
    static let fallback = CoverPalette(top: RGB(red: 0.48, green: 0.22, blue: 0.4),
                                       bottom: RGB(red: 0.12, green: 0.14, blue: 0.3),
                                       glow: RGB(red: 0.91, green: 0.25, blue: 0.38))

    static func sample(_ data: Data) -> Self? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 48,
                                        kCGImageSourceCreateThumbnailWithTransform: true]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              context.bytesPerRow == 8 else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: 2, height: 2))
        guard let bytes = context.data else { return nil }
        let pixels = withExtendedLifetime(context) { Array(UnsafeRawBufferPointer(start: bytes, count: 16)) }
        func pixel(_ i: Int) -> RGB {
            RGB(red: Double(pixels[i]) / 255, green: Double(pixels[i+1]) / 255, blue: Double(pixels[i+2]) / 255)
        }
        let samples = [pixel(0), pixel(4), pixel(8), pixel(12)]
        func chroma(_ c: RGB) -> Double { max(c.red, c.green, c.blue) - min(c.red, c.green, c.blue) }
        let vivid = samples.max { chroma($0) < chroma($1) } ?? samples[0]
        return Self(top: samples[1], bottom: samples[2], glow: vivid)
    }

    static func load(data: Data?, id: UUID) async -> Self {
        if let data, let palette = sample(data) { return palette }
        let name = "print\(Int(id.uuid.0) % 6 + 1)"
        guard let url = Bundle.main.url(forResource: name, withExtension: "jpg", subdirectory: "Artwork"),
              let bytes = try? Data(contentsOf: url) else { return .fallback }
        return sample(bytes) ?? .fallback
    }
}

private struct AmbientBackground: View {
    let palette: CoverPalette
    let playing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @AppStorage("animateArtwork") private var animateArtwork = true

    var body: some View {
        GeometryReader { proxy in
            let radius = max(proxy.size.width, proxy.size.height)
            LinearGradient(colors: [palette.top.color, palette.bottom.color, .black], startPoint: .topLeading, endPoint: .bottomTrailing)
            TimelineView(.animation(minimumInterval: 1.0 / 12, paused: !playing || !animateArtwork || reduceMotion || phase != .active)) { time in
                let t = reduceMotion || !animateArtwork ? 0 : time.date.timeIntervalSinceReferenceDate / 8
                RadialGradient(colors: [palette.glow.color, .clear], center: UnitPoint(x: 0.4 + 0.33 * sin(t), y: 0.45 + 0.3 * cos(t)), startRadius: 0, endRadius: radius * 0.8)
            }
            Color.black.opacity(0.48)
        }.ignoresSafeArea().accessibilityHidden(true)
    }
}

struct PlayerStage: View {
    @ObservedObject var library: MusicLibrary
    let song: Track
    let collapse: () -> Void
    @MuseState private var queue = false
    @MuseState private var showLyrics = false
    @MuseState private var info: Track?
    @MuseState private var palette = CoverPalette.fallback
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let short = proxy.size.height < 460
            let wide = proxy.size.width >= 690 || (short && proxy.size.width >= 520)
            let margin: CGFloat = wide && !short ? 44 : 16
            let available = proxy.size.width - 2 * margin
            let artSize = wide ? min(460, available * 0.45, max(180, proxy.size.height - 136)) : min(340, available, max(128, proxy.size.height - 402))
            let layout = wide ? AnyLayout(HStackLayout(spacing: short ? 16 : 42)) : AnyLayout(VStackLayout(spacing: 18))
            VStack(spacing: 0) {
                HStack {
                    Button(action: collapse) {
                        Image(systemName: "chevron.down").font(.headline).frame(width: 44, height: 44).playerGlass()
                    }.buttonStyle(.plain).accessibilityLabel("收起播放器").help("收起播放器")
                        .keyboardShortcut(.cancelAction)
                    Spacer()
                    if wide {
                        Label("正在播放", systemImage: "waveform").font(.subheadline.weight(.semibold))
                        Spacer()
                    }
                    Button { showLyrics.toggle() } label: {
                        Image(systemName: showLyrics ? "quote.bubble.fill" : "quote.bubble")
                            .font(.headline).frame(width: 44, height: 44).playerGlass()
                    }.buttonStyle(.plain).accessibilityLabel(showLyrics ? "显示封面" : "显示歌词")
                        .help(showLyrics ? "显示封面" : "显示歌词")
                    Button { info = song } label: {
                        Image(systemName: "info.circle").font(.headline).frame(width: 44, height: 44).playerGlass()
                    }.buttonStyle(.plain).accessibilityLabel("歌曲信息").help("歌曲信息与歌词导入")
                    Button { queue = true } label: {
                        Image(systemName: "list.bullet").font(.headline).frame(width: 44, height: 44).playerGlass()
                    }.buttonStyle(.plain).accessibilityLabel("播放队列").help("播放队列")
                }.padding(.horizontal, margin).padding(.vertical, short ? 3 : 10)
                    .contentShape(Rectangle())
                    .simultaneousGesture(DragGesture(minimumDistance: 16).onEnded { gesture in
                        if PlayerSwipe.accepts(gesture.translation, up: false) { collapse() }
                    })
                ScrollView {
                    layout {
                        if showLyrics {
                            lyricPanel.id(song.id)
                                .frame(width: wide ? min(560, available * 0.48) : max(1, available),
                                       height: max(164, proxy.size.height - (wide ? 112 : 402)))
                        } else {
                            PlaylistArt(data: library.art(for: song), size: max(1, artSize), seed: song.id)
                                .contentShape(Rectangle())
                                .simultaneousGesture(DragGesture(minimumDistance: 16).onEnded { gesture in
                                    if PlayerSwipe.accepts(gesture.translation, up: false) { collapse() }
                                })
                                .shadow(color: .black.opacity(0.38), radius: 22, y: 14)
                                .scaleEffect(library.playing || reduceMotion ? 1 : 0.92)
                                .animation(reduceMotion ? nil : .smooth(duration: 0.4), value: library.playing)
                                .id(song.id).transition(.opacity)
                                .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: song.id)
                        }
                        deck(short: short).frame(maxWidth: 430)
                    }.padding(.horizontal, margin).padding(.vertical, short ? 4 : 16)
                        .frame(maxWidth: .infinity, minHeight: max(0, proxy.size.height - (short ? 50 : 64)))
                }.scrollBounceBehavior(.basedOnSize)
            }
        }
        .foregroundStyle(.white).tint(.white).environment(\.colorScheme, .dark)
        .background { AmbientBackground(palette: palette, playing: library.playing) }
        .task(id: song.id) {
            let next = await CoverPalette.load(data: library.art(for: song), id: song.id)
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.65)) { palette = next }
        }
        .sheet(isPresented: $queue) { QueueView(library: library).tint(.muse) }
        .sheet(item: $info) { track in SongInfo(library: library, trackID: track.id).tint(.muse) }
    }

    @ViewBuilder private var lyricPanel: some View {
        if let lyrics = song.lyrics, !lyrics.lines.isEmpty {
            LyricsView(library: library, trackID: song.id, lyrics: lyrics)
        } else {
            VStack(spacing: 14) {
                Image(systemName: "quote.bubble").font(.largeTitle)
                Text("这首歌还没有歌词").font(.headline)
                Button("歌曲信息与歌词导入") { info = song }.buttonStyle(.bordered)
            }
        }
    }

    private func deck(short: Bool) -> some View {
        VStack(spacing: short ? 6 : 18) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(song.title).font(short ? .headline : .title.bold()).lineLimit(short ? 1 : 2)
                    Text(song.artist).font(short ? .caption : .title3).foregroundStyle(.white.opacity(0.82)).lineLimit(1)
                    if !short, let album = song.album { Text(album).font(.subheadline).foregroundStyle(.white.opacity(0.72)).lineLimit(1) }
                }.id(song.id).transition(.opacity).animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: song.id)
                Spacer(minLength: 0)
                Button { library.favorite(song) } label: {
                    Image(systemName: song.liked ? "heart.fill" : "heart").font(.title2)
                        .foregroundStyle(song.liked ? Color.muse : .white).frame(width: 44, height: 44).playerGlass()
                }.buttonStyle(.plain).accessibilityLabel(song.liked ? "取消喜欢" : "喜欢")
            }
            if let message = library.playbackNotice {
                Label(message, systemImage: "exclamationmark.triangle").font(.callout)
            }
            VStack(spacing: short ? 3 : 12) {
                SeekBar(library: library, immersive: true).id(song.id)
                ViewThatFits(in: .horizontal) {
                    Transport(library: library, immersive: true, large: true)
                    Transport(library: library, immersive: true)
                }
                HStack {
                    PlayerVolume(library: library)
                    Spacer()
                    Text("\((library.queue.index ?? 0) + 1) / \(library.queue.tracks.count)").font(.caption.monospacedDigit())
                }
            }.padding(short ? 8 : 16)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 26))
                .playerGlass()
                .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(.white.opacity(0.16)).allowsHitTesting(false))
            if !short, let next = library.queue.neighbor(forward: true, automatic: true) {
                Button { library.choose(next) } label: {
                    HStack {
                        PlaylistArt(data: library.art(for: next), size: 36, seed: next.id)
                        Text(next.id == song.id ? "再次播放" : "下一首").font(.caption).foregroundStyle(.white.opacity(0.75))
                        Text(next.title).lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "forward.end.fill")
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
    }
}
