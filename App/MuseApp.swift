import SwiftUI
import UniformTypeIdentifiers

// Use the property wrapper explicitly. The standalone macOS SDK declares
// a same-named @State macro, but Command Line Tools omit its plugin.
typealias MuseState<Value> = SwiftUI.State<Value>

@main
@MainActor
struct MuseApp: App {
    @StateObject private var library = MusicLibrary()
    var body: some Scene {
        WindowGroup {
            LibraryView(library: library)
                .tint(Color(red: 0.91, green: 0.19, blue: 0.31))
                #if os(macOS)
                .frame(minWidth: 800, minHeight: 540)
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 1180, height: 800)
        #endif
    }
}

private enum SectionID: Hashable {
    case home, liked, local, list(UUID)
}

@MainActor
private struct LibraryView: View {
    @ObservedObject var library: MusicLibrary
    @Environment(\.openURL) private var openURL
    @MuseState private var section: SectionID? = .home
    @MuseState private var columns = NavigationSplitViewVisibility.automatic
    @MuseState private var compactColumn: NavigationSplitViewColumn = .detail
    @MuseState private var search = ""
    @MuseState private var showingVideo = false
    @MuseState private var showingFiles = false
    @MuseState private var importing = false

    private var selected: Playlist? {
        guard case .some(.list(let id)) = section else { return nil }
        return library.lists.first { $0.id == id }
    }
    private var title: String {
        switch section {
        case .liked: return "我喜欢的"
        case .local: return "本地音乐"
        case .some(.list): return selected?.name ?? "歌单"
        default: return "首页"
        }
    }
    private var items: [Track] {
        let tracks: [Track]
        switch section {
        case .liked: tracks = library.songs.filter(\.liked)
        case .local: tracks = library.songs.filter { $0.link == nil }
        case .some(.list): tracks = selected?.tracks ?? []
        default: tracks = library.songs
        }
        guard !search.isEmpty else { return tracks }
        return tracks.filter { ($0.title + " " + $0.artist).localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columns, preferredCompactColumn: $compactColumn) {
            List(selection: $section) {
                Label("首页", systemImage: "house").tag(SectionID.home)
                Section("资料库") {
                    Label("我喜欢的", systemImage: "heart").tag(SectionID.liked)
                    Label("本地音乐", systemImage: "folder").tag(SectionID.local)
                }
                Section("我的歌单") {
                    ForEach(library.lists) { list in
                        Label(list.name, systemImage: "music.note.list").tag(SectionID.list(list.id))
                    }
                }
            }.navigationTitle("Muse")
        } detail: {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if section == .home && search.isEmpty {
                        SunsetHeader(count: library.songs.count, action: { showingVideo = true })
                        Text("最近添加").font(.title2.bold()).padding(.top, 10)
                    }
                    if items.isEmpty {
                        ContentUnavailableView {
                            Label(search.isEmpty ? "这里还没有歌曲" : "未找到歌曲", systemImage: "music.note")
                        } description: {
                            Text(search.isEmpty ? "用右上角的加号导入视频链接或本地音乐。" : "换个歌名或歌手试试。")
                        }.padding(.top, 36)
                    } else {
                        ForEach(items) { song in trackRow(song) }
                    }
                }.padding(22)
            }
            .navigationTitle(title)
            .searchable(text: $search, prompt: "搜索歌名或歌手")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    if importing { ProgressView().controlSize(.small) }
                    else {
                        Menu {
                            Button("B 站链接", systemImage: "link") { showingVideo = true }
                            Button("复制本地音频到资料库", systemImage: "folder") { showingFiles = true }
                        } label: { Label("导入音乐", systemImage: "plus.circle.fill") }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let current = library.current {
                    HStack(spacing: 16) {
                        Image(systemName: "waveform").font(.title2).foregroundStyle(.tint)
                        Text(current.title).lineLimit(1).font(.headline)
                        Spacer()
                        Button(action: library.toggle) {
                            Image(systemName: library.playing ? "pause.fill" : "play.fill").font(.title2).frame(width: 40, height: 40)
                        }.buttonStyle(.plain).accessibilityLabel(library.playing ? "暂停" : "播放")
                    }
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
                    .overlay(RoundedRectangle(cornerRadius: 24).stroke(.white.opacity(0.35)))
                    .shadow(color: .black.opacity(0.12), radius: 14, y: 5).padding(14)
                }
            }
        }
        .onChange(of: section) { _, _ in search = "" }
        .sheet(isPresented: $showingVideo) {
            VideoSheet(existing: Set(library.songs.compactMap(\.link))) { list in
                guard library.add(list) else { return false }
                section = .list(list.id)
                compactColumn = .detail
                return true
            }
        }
        .fileImporter(isPresented: $showingFiles, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
            Task { @MainActor in
                do {
                    let urls = try result.get()
                    importing = true
                    defer { importing = false }
                    if let id = await library.importFiles(urls) {
                        section = .list(id)
                        compactColumn = .detail
                    }
                } catch { library.problem = error.localizedDescription }
            }
        }
        .alert("音乐库提示", isPresented: Binding(get: { library.problem != nil && !showingVideo }, set: { if !$0 { library.problem = nil } })) {
            Button("好", role: .cancel) { library.problem = nil }
        } message: { Text(library.problem ?? "") }
    }

    private func trackRow(_ song: Track) -> some View {
        HStack(spacing: 12) {
            Button {
                if let url = song.link {
                    library.pause()
                    openURL(url)
                } else if song.id == library.current?.id { library.toggle() }
                else { library.play(song) }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: song.link == nil ? "waveform" : "arrow.up.right.square")
                        .frame(width: 46, height: 46)
                        .background(.pink.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                        .foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(song.title).font(.headline).lineLimit(1)
                        Text(song.artist + (song.link == nil ? " · 本地" : " · 在 B 站打开")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        if let position = song.positionLabel {
                            Text(position).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if library.current?.id == song.id && library.playing { Image(systemName: "speaker.wave.2.fill").foregroundStyle(.tint) }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            Button { library.favorite(song) } label: {
                Image(systemName: song.liked ? "heart.fill" : "heart").foregroundStyle(song.liked ? Color.pink : Color.secondary).frame(width: 42, height: 42)
            }.buttonStyle(.plain).accessibilityLabel(song.liked ? "取消喜欢" : "喜欢")
        }
    }
}

private struct SunsetHeader: View {
    let count: Int
    let action: () -> Void
    var body: some View {
        ZStack(alignment: .leading) {
            LinearGradient(colors: [Color(red: 0.32, green: 0.30, blue: 0.59), .orange, .pink], startPoint: .top, endPoint: .bottom)
            Canvas { context, size in
                let w = size.width, h = size.height
                context.fill(Path(ellipseIn: CGRect(x: 0.78 * w - 44, y: h * 0.18, width: 88, height: 88)), with: .color(Color(red: 1, green: 0.93, blue: 0.68)))
                for level in 0..<4 {
                    let k = CGFloat(level)
                    var hills = Path()
                    hills.move(to: CGPoint(x: 0, y: h))
                    for x in stride(from: CGFloat(0), through: w + 3, by: 3) {
                        let wave = sin(x / 76 + k) * 18 + cos(x / 27 + 2 * k) * 7
                        hills.addLine(to: CGPoint(x: x, y: h * (0.55 + 0.105 * k) + wave))
                    }
                    hills.addLine(to: CGPoint(x: w, y: h))
                    hills.closeSubpath()
                    context.fill(hills, with: .color(Color(red: 0.09, green: 0.09, blue: 0.24).opacity(0.35 + Double(level) * 0.14)))
                }
            }
            LinearGradient(colors: [.black.opacity(0.48), .clear], startPoint: .leading, endPoint: .trailing)
            VStack(alignment: .leading, spacing: 14) {
                Label("MUSE", systemImage: "waveform").font(.caption.bold())
                Text("我的音乐库").font(.largeTitle.bold())
                Text("\(count) 首歌曲").font(.subheadline)
                Button("导入 B 站链接", systemImage: "plus", action: action)
                    .buttonStyle(.borderedProminent).tint(.white).foregroundStyle(.black)
            }.padding(24).foregroundStyle(.white)
        }.frame(height: 232).clipShape(RoundedRectangle(cornerRadius: 24))
    }
}
