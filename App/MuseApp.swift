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
        #if os(macOS)
        Window("Muse", id: "library") {
            LibraryView(library: library).tint(.muse).frame(minWidth: 800, minHeight: 540)
        }.defaultSize(width: 1180, height: 800)
        #else
        WindowGroup { LibraryView(library: library).tint(.muse) }
        #endif
    }
}

private enum SectionID: Hashable {
    case home, recent, all, playlists, liked, local, list(UUID)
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
    @MuseState private var clearingHistory = false
    @MuseState private var immersive = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @MuseState private var editing: Track?
    @MuseState private var info: Track?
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
        case .recent: return "最近播放"
        case .all: return "全部歌曲"
        case .playlists: return "歌单"
        case .liked: return "我喜欢的"
        case .local: return "本地音乐"
        case .some(.list): return selected?.name ?? "歌单"
        default: return "首页"
        }
    }
    private var items: [Track] {
        switch section {
        case .recent: return library.recentSongs
        case .liked: return library.songs.filter(\.liked)
        case .local: return library.songs.filter { $0.link == nil }
        case .some(.list): return selected?.tracks ?? []
        default: return library.songs
        }
    }

    private func navigate(_ destination: SectionID) {
        search = ""
        section = destination
        compactColumn = .detail
    }

    private func play(_ song: Track, in items: [Track]) {
        if song.link != nil {
            library.openVideo(song, in: items)
        } else if library.current?.id == song.id && library.video == nil {
            library.toggle()
        } else {
            library.play(song, in: items, shuffle: library.queue.shuffled)
        }
    }

    private func start(_ rows: [Track], shuffle: Bool = false) {
        guard let first = shuffle ? rows.randomElement() : rows.first else { return }
        if first.link != nil { library.openVideo(first, in: shuffle ? [first] + rows.filter { $0.id != first.id }.shuffled() : rows) }
        else { library.play(first, in: rows, shuffle: shuffle) }
    }

    private func playActions(_ rows: [Track]) -> some View {
        HStack(spacing: 10) {
            Button("播放", systemImage: "play.fill") { start(rows) }.buttonStyle(.borderedProminent)
            Button("随机", systemImage: "shuffle") { start(rows, shuffle: true) }.buttonStyle(.bordered)
        }.buttonBorderShape(.capsule).controlSize(.large).disabled(rows.isEmpty)
    }

    private func playlistMenu(_ list: Playlist) -> some View {
        Group {
            Button("重命名歌单", systemImage: "pencil") { newName = list.name; renameTarget = list }
            Button("删除歌单", systemImage: "trash", role: .destructive) { removal = Removal(list: list, song: nil) }
        }
    }

    private func playlistHeader(_ list: Playlist, compact: Bool) -> some View {
        let layout = compact ? AnyLayout(VStackLayout(spacing: 16)) : AnyLayout(HStackLayout(spacing: 26))
        return layout {
            PlaylistArt(data: list.displayCover, size: compact ? 158 : 178, seed: list.id)
                .shadow(color: .black.opacity(0.17), radius: 12, y: 6)
            VStack(alignment: compact ? .center : .leading, spacing: 12) {
                Text(list.name).font(.system(size: compact ? 24 : 30, weight: .bold)).lineLimit(3)
                Text("\(list.tracks.count) 首歌曲").foregroundStyle(.secondary)
                HStack {
                    playActions(list.tracks)
                    Menu { playlistMenu(list) } label: { Image(systemName: "ellipsis.circle").font(.title2) }
                        .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("歌单选项")
                }
            }
        }.frame(maxWidth: .infinity, alignment: compact ? .center : .leading).padding(.vertical, 16)
    }

    private func heading(_ name: String, _ destination: SectionID) -> some View {
        Button { navigate(destination) } label: {
            HStack(spacing: 6) {
                Text(name).font(.title2.bold())
                Image(systemName: "chevron.right").font(.headline).foregroundStyle(.secondary)
            }
        }.buttonStyle(.plain).padding(.top, 12)
    }

    private func grid(_ lists: [Playlist], width: CGFloat) -> some View {
        let columns = max(2, Int((width + 18) / 174))
        let size = max(1, (width + 18) / CGFloat(columns) - 18)
        return LazyVGrid(columns: Array(repeating: GridItem(.fixed(size), spacing: 18), count: columns), spacing: 24) {
            ForEach(lists) { list in
                CoverCard(title: list.name, subtitle: "\(list.tracks.count) 首歌曲", data: list.displayCover, id: list.id, size: size) {
                    navigate(.list(list.id))
                }.contextMenu { playlistMenu(list) }
            }
        }
    }

    @ViewBuilder private func home(width: CGFloat, songs: [Track]) -> some View {
        let featured = library.lists.first { !$0.tracks.isEmpty }
        Spotlight(playlist: featured, compact: width < 510) {
            if let featured { start(featured.tracks) } else { showingVideo = true }
        } browse: {
            if let featured { navigate(.list(featured.id)) }
        } addFiles: { showingFiles = true }
        let recent = library.recentSongs
        if !recent.isEmpty {
            heading("最近播放", .recent)
            ScrollView(.horizontal) {
                LazyHStack(spacing: 16) {
                    ForEach(recent.prefix(10)) { song in
                        CoverCard(title: song.title, subtitle: song.artist, data: library.art(for: song), id: song.id,
                                  size: min(178, max(130, (width - 64) / 5))) { play(song, in: recent) }
                    }
                }.padding(.vertical, 6)
            }.scrollIndicators(.hidden)
        } else if !library.lists.isEmpty {
            heading("我的歌单", .playlists)
            grid(Array(library.lists.prefix(max(2, Int((width + 18) / 174)))), width: width)
        }
        if !songs.isEmpty {
            heading("最近添加", .all)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 28), count: width > 740 ? 2 : 1), spacing: 0) {
                ForEach(songs.prefix(8)) { trackRow($0, rows: songs) }
            }
        }
    }

    @ViewBuilder private func content(width: CGFloat) -> some View {
        let searching = !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let results = library.search(search)
        let rows = searching ? results.tracks : items
        if !searching && section == .home {
            home(width: width, songs: rows)
        } else if !searching && section == .playlists {
            if library.lists.isEmpty { ContentUnavailableView("还没有歌单", systemImage: "square.stack") }
            else { grid(library.lists, width: width) }
        } else {
            if searching && !results.playlists.isEmpty {
                Text("歌单").font(.title2.bold())
                grid(results.playlists, width: width)
            }
            if !searching, let selected { playlistHeader(selected, compact: width < 510) }
            else if !rows.isEmpty {
                HStack {
                    playActions(rows)
                    Spacer()
                    if !searching && section == .recent {
                        Button("清空记录") { clearingHistory = true }.buttonStyle(.borderless)
                    } else { Text("\(rows.count) 首").foregroundStyle(.secondary) }
                }
            }
            if rows.isEmpty && results.playlists.isEmpty {
                ContentUnavailableView {
                    Label(searching ? "没有匹配项" : "这里还没有歌曲", systemImage: "music.note")
                } description: {
                    Text(searching ? "试试其他歌名、歌手或歌单。" : section == .recent ? "开始播放后，最近听过的歌会出现在这里。" : "从右上角导入音乐，或返回首页浏览歌曲。")
                }.padding(.top, 24)
            }
            ForEach(rows) { trackRow($0, rows: rows) }
        }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columns, preferredCompactColumn: $compactColumn) {
            List(selection: $section) {
                HStack(spacing: 10) {
                    Prints.mark.resizable().frame(width: 33, height: 33).clipShape(RoundedRectangle(cornerRadius: 9))
                    Text("Muse").font(.system(size: 24, weight: .bold, design: .rounded))
                }.foregroundStyle(.primary).padding(.vertical, 12).selectionDisabled()
                Label("首页", systemImage: "house").tag(SectionID.home)
                Label("最近播放", systemImage: "clock").tag(SectionID.recent)
                Section("资料库") {
                    Label("全部歌曲", systemImage: "music.note").tag(SectionID.all)
                    Label("歌单", systemImage: "square.stack").tag(SectionID.playlists)
                    Label("我喜欢的", systemImage: "heart").tag(SectionID.liked)
                    Label("本地音乐", systemImage: "folder").tag(SectionID.local)
                }
                Section("我的歌单") {
                    ForEach(library.lists) { list in
                        Label {
                            Text(list.name).lineLimit(1)
                        } icon: {
                            PlaylistArt(data: list.displayCover, size: 26, seed: list.id)
                        }.tag(SectionID.list(list.id)).contextMenu { playlistMenu(list) }
                    }
                }
            }.listStyle(.sidebar).environment(\.defaultMinListRowHeight, 39)
                .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 300)
        } detail: {
            GeometryReader { proxy in
                let margin: CGFloat = proxy.size.width > 620 ? 32 : 16
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        content(width: max(1, proxy.size.width - 2 * margin))
                    }.padding(.horizontal, margin).padding(.vertical, 16)
                }.id(search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? section : nil)
            }
            .navigationTitle(search.isEmpty ? title : "搜索资料库")
            .searchable(text: $search, prompt: "搜索歌曲、歌手、专辑或歌单")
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
        }
        // NavigationSplitView may replace its entire detail when the selection changes.
        // Own the player outside it so browsing never tears down the WebKit session.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let track = library.video {
                VideoDock(library: library, track: track)
            } else { PlaybackBar(library: library) { immersive = true } }
        }
        .disabled(immersive).accessibilityHidden(immersive)
        .overlay {
            if immersive, let song = library.current, library.video == nil {
                PlayerStage(library: library, song: song) { immersive = false }
                    .transition(reduceMotion ? .identity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: immersive)
        .onChange(of: library.current?.id) { _, id in if id == nil { immersive = false } }
        .onChange(of: library.video?.id) { _, id in if id != nil { immersive = false } }
        .onChange(of: section) { _, _ in search = "" }
        .confirmationDialog("清空最近播放？", isPresented: $clearingHistory, titleVisibility: .visible) {
            Button("清空记录", role: .destructive) { library.clearRecent() }
        } message: { Text("不会删除歌曲或更改播放队列。") }
        .sheet(isPresented: $showingVideo) {
            VideoSheet(existing: Set(library.songs.compactMap(\.link))) { list in
                guard library.add(list) else { return false }
                section = .list(list.id)
                compactColumn = .detail
                return true
            }
        }
        .sheet(item: $info) { track in
            SongInfo(library: library, trackID: track.id)
        }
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

    private func trackRow(_ song: Track, rows: [Track]) -> some View {
        let active = (library.video?.id ?? library.current?.id) == song.id
        let source = song.album ?? (song.link == nil ? "本地" : "B 站")
        let subtitle = song.artist.isEmpty || song.artist == source ? source : "\(song.artist) · \(source)"
        return HStack(spacing: 6) {
            Button { play(song, in: rows) } label: {
                HStack(spacing: 12) {
                    PlaylistArt(data: library.art(for: song), size: 46, seed: song.id)
                        .overlay {
                            if active {
                                RoundedRectangle(cornerRadius: 8).fill(.black.opacity(0.44))
                                Image(systemName: "waveform").foregroundStyle(.white)
                            }
                        }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(song.title).font(.headline).lineLimit(1).foregroundStyle(active ? Color.muse : .primary)
                        Text(subtitle)
                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        if let position = song.positionLabel {
                            Text(position).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            Button { library.favorite(song) } label: {
                Image(systemName: song.liked ? "heart.fill" : "heart").foregroundStyle(song.liked ? Color.muse : Color.secondary).frame(width: 42, height: 42)
            }.buttonStyle(.plain).accessibilityLabel(song.liked ? "取消喜欢" : "喜欢")
            Menu {
                Button("歌曲信息", systemImage: "info.circle") { info = song }
                Button("编辑歌曲", systemImage: "pencil") { editing = song }
                if let link = song.link {
                    Button("打开原视频", systemImage: "arrow.up.right.square") { library.pause(); library.closeVideo(); openURL(link) }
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
        }.padding(.vertical, 5).overlay(alignment: .bottom) { Divider().padding(.leading, 58).opacity(0.52) }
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
