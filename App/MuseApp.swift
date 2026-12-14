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
    @MuseState private var video: VideoSelection?
    @MuseState private var editing: Track?
    @MuseState private var renameTarget: Playlist?
    @MuseState private var newName = ""
    @MuseState private var removal: Removal?

    private struct Removal {
        let list: Playlist
        let song: Track?
        var title: String { song?.title ?? list.name }
        var hasFiles: Bool { (song.map { [$0] } ?? list.tracks).contains { $0.link == nil } }
    }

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

    private func play(_ song: Track) {
        if let link = song.link {
            library.pause()
            if song.embeddedVideoURL != nil {
                video = VideoSelection(id: song.id, rows: items.filter { $0.embeddedVideoURL != nil })
            } else { openURL(link) }
        } else if library.current?.id == song.id {
            library.toggle()
        } else {
            library.play(song, in: items, shuffle: library.queue.shuffled)
        }
    }

    @ViewBuilder private var playActions: some View {
        let local = items.filter { $0.managedFilename != nil }
        if let first = local.first {
            HStack(spacing: 12) {
                Button("播放本地", systemImage: "play.fill") { library.play(first, in: local) }
                    .buttonStyle(.borderedProminent)
                Button("随机", systemImage: "shuffle") {
                    if let item = local.randomElement() { library.play(item, in: local, shuffle: true) }
                }.buttonStyle(.bordered)
                Spacer()
                Text("\(local.count) 首").font(.caption).foregroundStyle(.secondary)
            }.padding(.bottom, 4)
        }
    }

    private func playlistMenu(_ list: Playlist) -> some View {
        Group {
            Button("重命名歌单", systemImage: "pencil") { newName = list.name; renameTarget = list }
            Button("删除歌单", systemImage: "trash", role: .destructive) { removal = Removal(list: list, song: nil) }
        }
    }

    private func playlistHeader(_ list: Playlist) -> some View {
        HStack(spacing: 16) {
            PlaylistArt(data: list.cover, size: 88)
            VStack(alignment: .leading, spacing: 6) {
                Text(list.name).font(.title3.bold()).lineLimit(2)
                Text("\(list.tracks.count) 首歌曲").foregroundStyle(.secondary)
            }
            Spacer()
            Menu { playlistMenu(list) } label: { Image(systemName: "ellipsis.circle").font(.title2) }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("歌单选项")
        }.padding(.bottom, 10)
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
                        Label {
                            Text(list.name).lineLimit(1)
                        } icon: {
                            PlaylistArt(data: list.cover, size: 26)
                        }.tag(SectionID.list(list.id)).contextMenu { playlistMenu(list) }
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
                    if let selected { playlistHeader(selected) }
                    if items.isEmpty {
                        ContentUnavailableView {
                            Label(search.isEmpty ? "这里还没有歌曲" : "未找到歌曲", systemImage: "music.note")
                        } description: {
                            Text(search.isEmpty ? "用右上角的加号导入视频链接或本地音乐。" : "换个歌名或歌手试试。")
                        }.padding(.top, 36)
                    } else {
                        playActions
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
            .safeAreaInset(edge: .bottom) { PlaybackBar(library: library) }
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
        .sheet(item: $video) { selection in VideoPlayerSheet(selection: selection) }
        .sheet(item: $editing) { track in
            TrackEditor(track: track, library: library)
        }
        .alert("重命名歌单", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } }), presenting: renameTarget) { list in
            TextField("歌单名称", text: $newName)
            Button("保存") { library.rename(list, to: newName) }.disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("从资料库移除「\(removal?.title ?? "")」？", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }), titleVisibility: .visible, presenting: removal) { item in
            Button(item.song == nil ? "删除歌单及其中的曲目" : "移除歌曲", role: .destructive) {
                if library.remove(playlistID: item.list.id, trackID: item.song?.id), item.song == nil, selected == nil, section == .list(item.list.id) {
                    section = .home
                }
            }
            Button("取消", role: .cancel) {}
        } message: { item in
            Text(item.hasFiles ? "同时清理应用内不再使用的音频副本。原始文件会保留。" : "将删除关联的收藏记录，原视频不受影响。")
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
            Button { play(song) } label: {
                HStack(spacing: 12) {
                    Image(systemName: song.link == nil ? "waveform" : "play.rectangle")
                        .frame(width: 46, height: 46)
                        .background(.pink.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                        .foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(song.title).font(.headline).lineLimit(1)
                        Text(song.artist + (song.link == nil ? " · 本地" : " · B 站")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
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
            Menu {
                Button("编辑歌曲", systemImage: "pencil") { editing = song }
                if let link = song.link {
                    Button("打开原视频", systemImage: "arrow.up.right.square") { library.pause(); openURL(link) }
                    ShareLink(item: link) { Label("分享原视频", systemImage: "square.and.arrow.up") }
                } else if library.current != nil && library.queue.currentID != song.id {
                    Button("下一首播放", systemImage: "text.insert") { library.enqueueNext(song) }
                }
                Button("从资料库移除", systemImage: "trash", role: .destructive) {
                    if let list = library.lists.first(where: { $0.tracks.contains(where: { $0.id == song.id }) }) {
                        removal = Removal(list: list, song: song)
                    }
                }
            } label: { Image(systemName: "ellipsis").frame(width: 32, height: 40) }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("歌曲选项")
        }
    }
}

private struct TrackEditor: View {
    let track: Track
    @ObservedObject var library: MusicLibrary
    @Environment(\.dismiss) private var dismiss
    @MuseState private var title = ""
    @MuseState private var artist = ""
    @MuseState private var link = ""
    @MuseState private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                TextField("歌名", text: $title)
                TextField("歌手", text: $artist)
                if track.link != nil {
                    Section {
                        TextField("视频链接或 BV 号", text: $link).autocorrectionDisabled()
                    } header: { Text("替换播放来源") } footer: {
                        Text("链接失效时可以换源。新链接的分 P 和起点会替代原位置，原有收藏状态保留。")
                    }
                }
                if let failure { Text(failure).foregroundStyle(.red) }
            }.formStyle(.grouped).navigationTitle("编辑歌曲")
            .onAppear { title = track.title; artist = track.artist; link = track.link?.absoluteString ?? "" }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        do { try library.update(track, title: title, artist: artist, link: link); dismiss() }
                        catch { failure = error.localizedDescription }
                    }.disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(width: 480, height: 350)
        #endif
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
