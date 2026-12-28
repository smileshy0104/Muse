import SwiftUI
import UniformTypeIdentifiers

// Use the property wrapper explicitly. The standalone macOS SDK declares
// a same-named @State macro, but Command Line Tools omit its plugin.
typealias MuseState<Value> = SwiftUI.State<Value>

@main
@MainActor
struct MuseApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(MuseAppDelegate.self) private var appDelegate
    @AppStorage("desktopLyrics") private var desktopLyrics = false
    #endif
    @StateObject private var playback = SystemPlayback(library: MusicLibrary())
    private var library: MusicLibrary { playback.library }
    var body: some Scene {
        #if os(macOS)
        Window("Muse", id: "library") {
            LibraryView(library: library, phoneLayout: false).tint(.muse).frame(minWidth: 800, minHeight: 540)
                .background(LibraryWindowBridge(appDelegate: appDelegate))
                .onAppear { appDelegate.installNotchPlayer(library: library) }
                .onChange(of: desktopLyrics, initial: true) { _, enabled in
                    appDelegate.showLyrics(enabled, library: library)
                }
                .task { await library.checkForUpdates(automatic: true) }
        }.defaultSize(width: 1180, height: 800)
        MenuBarExtra("Muse", systemImage: "music.note.list") {
            Button("显示 Muse") { appDelegate.showLibrary() }
            Toggle("桌面歌词", isOn: $desktopLyrics)
            Divider()
            Button("退出 Muse") { NSApp.terminate(nil) }
        }
        Settings { MuseSettings(library: library).tint(.muse) }
        #else
        WindowGroup { LibraryView(library: library, phoneLayout: true).tint(.muse) }
        #endif
    }
}

#if os(macOS)
@MainActor
final class MuseAppDelegate: NSObject, NSApplicationDelegate {
    weak var libraryWindow: NSWindow?
    private var notchPlayer: NotchPlayer?
    private var lyricsPanel: NSPanel?

    func showLyrics(_ enabled: Bool, library: MusicLibrary) {
        guard enabled else {
            lyricsPanel?.orderOut(nil)
            lyricsPanel = nil
            return
        }
        if let lyricsPanel { lyricsPanel.orderFrontRegardless(); return }
        guard let screen = (libraryWindow?.screen ?? NSScreen.main)?.visibleFrame else { return }
        let width = min(760, screen.width - 32)
        let frame = NSRect(x: screen.midX - width / 2, y: screen.minY + 56, width: width, height: 100)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovableByWindowBackground = true
        panel.setFrameAutosaveName("MuseDesktopLyrics")
        let host = NSHostingView(rootView: DesktopLyrics(library: library))
        host.sizingOptions = []
        panel.contentView = host
        lyricsPanel = panel
        panel.orderFrontRegardless()
    }

    func installNotchPlayer(library: MusicLibrary) {
        guard notchPlayer == nil else { return }
        notchPlayer = NotchPlayer(library: library) { [weak self] in self?.showLibrary() }
    }

    func showLibrary() {
        NSApp.activate()
        libraryWindow?.makeKeyAndOrderFront(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let libraryWindow, !libraryWindow.isVisible else { return true }
        showLibrary()
        return false
    }
}

private struct DesktopLyrics: View {
    @ObservedObject var library: MusicLibrary
    @AppStorage("desktopLyricsSize") private var size = 26.0
    @AppStorage("desktopLyrics") private var enabled = false
    @MuseState private var hovering = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.2)) { _ in
            let song = library.video ?? library.current
            let elapsed = library.video == nil ? library.elapsed : library.videoProgress.elapsed
            let lyrics = song?.lyrics
            let line = lyrics?.activeIndex(at: elapsed).flatMap { lyrics?.lines[$0].text }
            Text(line ?? song?.title ?? "等待播放")
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.white).shadow(color: .black, radius: 3, y: 1)
                .lineLimit(2).minimumScaleFactor(0.6).multilineTextAlignment(.center)
                .padding(.horizontal, 40).frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black.opacity(hovering ? 0.7 : 0.42), in: RoundedRectangle(cornerRadius: 18))
        }
        .overlay(alignment: .topTrailing) {
            if hovering {
                Button { enabled = false } label: { Image(systemName: "xmark.circle.fill").font(.title2) }
                    .buttonStyle(.plain).foregroundStyle(.white).padding(10).accessibilityLabel("关闭桌面歌词")
            }
        }
        .onHover { hovering = $0 }
    }
}

private struct LibraryWindowBridge: NSViewRepresentable {
    let appDelegate: MuseAppDelegate

    func makeNSView(context: Context) -> WindowView {
        WindowView(appDelegate: appDelegate)
    }

    func updateNSView(_ view: WindowView, context: Context) {}

    // Keep SwiftUI's window delegate in charge of everything except user close requests.
    final class WindowView: NSView, NSWindowDelegate {
        private let appDelegate: MuseAppDelegate
        private weak var originalDelegate: NSWindowDelegate?

        init(appDelegate: MuseAppDelegate) {
            self.appDelegate = appDelegate
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if let window, window.delegate === self { window.delegate = originalDelegate }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, window.delegate !== self else { return }
            appDelegate.libraryWindow = window
            originalDelegate = window.delegate
            window.delegate = self
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            // Preserve the embedded player and its current WebKit session.
            sender.orderOut(nil)
            return false
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || originalDelegate?.responds(to: selector) == true
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            originalDelegate?.responds(to: selector) == true ? originalDelegate : super.forwardingTarget(for: selector)
        }
    }
}
#endif

@MainActor
private struct PlaylistSelection: View {
    @ObservedObject var library: MusicLibrary
    let playlist: Playlist
    @Environment(\.dismiss) private var dismiss
    @MuseState private var selection = Set<UUID>()
    @MuseState private var query = ""
    @MuseState private var failure: String?

    var body: some View {
        let owned = Set(library.lists.first { $0.id == playlist.id }?.tracks.map(\.id) ?? [])
        let result = query.isEmpty ? library.songs : library.search(query).tracks
        let rows = result.filter { !owned.contains($0.id) }
        let visible = Set(rows.map(\.id))
        let allSelected = visible.isSubset(of: selection)
        NavigationStack {
            List {
                Section {
                    Button(allSelected ? "取消全选" : "全选当前结果") {
                        if allSelected { selection.subtract(visible) } else { selection.formUnion(visible) }
                    }.disabled(rows.isEmpty)
                } footer: {
                    Text("已选 \(selection.count) 首共享歌曲。此歌单原有的 \(owned.count) 首导入曲目会保留。")
                }
                if let failure { Text(failure).foregroundStyle(.red) }
                ForEach(rows) { song in
                    Button {
                        if !selection.insert(song.id).inserted { selection.remove(song.id) }
                    } label: {
                        HStack {
                            Image(systemName: selection.contains(song.id) ? "checkmark.circle.fill" : "circle").foregroundStyle(Color.muse)
                            Text(song.title).lineLimit(1)
                            Spacer()
                            Text(song.artist).foregroundStyle(.secondary).lineLimit(1)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }.navigationTitle(playlist.name)
            .searchable(text: $query, prompt: "搜索资料库")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let prior = playlist.linkedIDs ?? []
                        let added = selection.subtracting(prior)
                        let ordered = prior.filter(selection.contains) + library.songs.map(\.id).filter(added.contains)
                        do { try library.setLinks(ordered, on: playlist.id); dismiss() }
                        catch { failure = error.localizedDescription }
                    }
                }
            }
        }
        .onAppear { selection = Set(playlist.linkedIDs ?? []) }
        #if os(macOS)
        .frame(width: 500, height: 540)
        #endif
    }
}

private struct BatchRows: Identifiable {
    let id = UUID()
    let songs: [Track]
}

@MainActor
private struct BatchEditor: View {
    @ObservedObject var library: MusicLibrary
    let rows: [Track]
    @Environment(\.dismiss) private var dismiss
    @MuseState private var selection = Set<UUID>()
    @MuseState private var deleting = false
    @MuseState private var editing = false
    @MuseState private var creating = false
    @MuseState private var artist = ""
    @MuseState private var album = ""
    @MuseState private var name = ""
    @MuseState private var failure: String?

    private var ordered: [UUID] { rows.map(\.id).filter(selection.contains) }

    private func apply(_ change: MusicLibrary.BatchEdit) {
        do {
            try library.editTracks(selection, change: change)
            dismiss()
        } catch { failure = error.localizedDescription }
    }

    private var actions: some View {
        Menu("操作", systemImage: "ellipsis.circle") {
            Button("加入喜欢", systemImage: "heart") { apply(.favorite(true)) }
            Button("取消喜欢", systemImage: "heart.slash") { apply(.favorite(false)) }
            Menu("添加到歌单", systemImage: "text.badge.plus") {
                Button("新建歌单", systemImage: "plus") { creating = true }
                ForEach(library.displayLists) { list in
                    Button(list.name) {
                        if library.link(ordered, to: list.id) { dismiss() }
                        else { failure = library.problem ?? "请重新选择歌单。" }
                    }
                }
            }
            Button("编辑歌手和专辑", systemImage: "pencil") { editing = true }
            Divider()
            Button("从资料库删除", systemImage: "trash", role: .destructive) { deleting = true }
        }.disabled(selection.isEmpty)
    }

    var body: some View {
        NavigationStack {
            List {
                Button(selection.count == rows.count ? "取消全选" : "全选当前结果") {
                    selection = selection.count == rows.count ? [] : Set(rows.map(\.id))
                }
                if let failure { Text(failure).foregroundStyle(.red) }
                ForEach(rows) { track in
                    Button {
                        if !selection.insert(track.id).inserted { selection.remove(track.id) }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: selection.contains(track.id) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(Color.muse)
                            PlaylistArt(data: library.art(for: track), size: 36, seed: track.id)
                            VStack(alignment: .leading) {
                                Text(track.title).lineLimit(1)
                                Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
            .navigationTitle("已选 \(selection.count) 首")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { actions }
            }
        }
        .alert("编辑 \(selection.count) 首歌曲", isPresented: $editing) {
            TextField("歌手", text: $artist)
            TextField("专辑", text: $album)
            Button("保存") { apply(.metadata(artist: artist, album: album)) }
                .disabled((artist + album).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("取消", role: .cancel) {}
        } message: { Text("只更新填写的字段，所有引用这些歌曲的歌单都会同步更新。") }
        .alert("新建歌单", isPresented: $creating) {
            TextField("歌单名称", text: $name)
            Button("创建") {
                var list = Playlist(name: name.trimmingCharacters(in: .whitespacesAndNewlines), tracks: [])
                list.linkedIDs = ordered
                if library.add(list) { dismiss() } else { failure = library.problem }
            }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("从资料库删除所选的 \(selection.count) 首歌曲？", isPresented: $deleting, titleVisibility: .visible) {
            Button("删除歌曲", role: .destructive) { apply(.remove) }
        } message: { Text("将移除所有歌单中的引用并清理专用音频副本。原始文件会保留。") }
        #if os(macOS)
        .frame(width: 510, height: 560)
        #endif
    }
}

@MainActor
private struct AudioAssociationPreview: View {
    let plan: AudioImport.AssociationPlan
    let confirm: ([AudioImport.Association]) -> Void
    @Environment(\.dismiss) private var dismiss
    @MuseState private var selected = Set<UUID>()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("找到 \(plan.matches.count) 首 · 冲突 \(plan.conflicts) 首 · 读取失败 \(plan.unreadable) 项")
                    Text("已勾选内容一致的文件。仅歌名匹配的歌曲请逐首核对，冲突项可从歌曲信息手动关联。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                ForEach(plan.matches) { match in
                    Toggle(isOn: Binding(get: { selected.contains(match.id) }, set: { enabled in
                        if enabled { selected.insert(match.id) } else { selected.remove(match.id) }
                    })) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(match.track.title) · \(match.track.artist)").font(.headline)
                            Text(match.file.path(percentEncoded: false)).lineLimit(2).truncationMode(.middle)
                                .font(.caption).foregroundStyle(.secondary)
                            Text(match.exact ? "内容一致" : "仅歌名匹配").font(.caption)
                                .foregroundStyle(match.exact ? Color.secondary : Color.orange)
                        }
                    }
                }
            }
            .navigationTitle("批量关联音频")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("关联 \(selected.count) 首") {
                        confirm(plan.matches.filter { selected.contains($0.id) })
                    }.disabled(selected.isEmpty)
                }
            }
        }
        .onAppear { selected = Set(plan.matches.filter(\.exact).map(\.id)) }
        #if os(macOS)
        .frame(width: 530, height: 520)
        #endif
    }
}

@MainActor
private struct AudioHealthView: View {
    @ObservedObject var library: MusicLibrary
    let report: AudioImport.Health
    let repair: () -> Void
    @Environment(\.dismiss) private var dismiss
    @MuseState private var selection = Set<URL>()
    @MuseState private var cleaning = false
    @MuseState private var merge: Merge?
    @MuseState private var merged = Set<UUID>()
    @MuseState private var busy = false
    @MuseState private var failure: String?
    @MuseState private var cleaned = Set<URL>()

    private struct Merge {
        let group: [Track]
        let keeper: Track
    }

    private func issueSection(_ title: String, tracks: [Track]) -> some View {
        Section("\(title) · \(tracks.count)") {
            ForEach(tracks) { track in
                LabeledContent(track.title, value: track.artist)
            }
        }
    }

    private func duplicateSection(_ group: [Track]) -> some View {
        Section {
            ForEach(group) { track in
                HStack {
                    VStack(alignment: .leading) {
                        Text(track.title).font(.headline)
                        if track.needsAudio { Text("待关联音频").font(.caption).foregroundStyle(.secondary) }
                        Text([track.artist, track.album, library.displayLists.filter { list in
                            list.tracks.contains { $0.id == track.id }
                        }.map(\.name).joined(separator: "、")].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if track.liked { Image(systemName: "heart.fill").foregroundStyle(.pink) }
                    Button("保留这首") { merge = Merge(group: group, keeper: track) }.buttonStyle(.bordered)
                }
            }
        } header: { Text("内容相同 · \(group.count) 首") }
    }

    private var selected: [AudioImport.UnusedCopy] { report.unused.filter { selection.contains($0.url) } }
    private var unusedSection: some View {
        Section {
            ForEach(report.unused.filter { !cleaned.contains($0.url) }) { copy in
                Toggle(isOn: Binding(get: { selection.contains(copy.url) }, set: { enabled in
                    if enabled { selection.insert(copy.url) } else { selection.remove(copy.url) }
                })) {
                    VStack(alignment: .leading) {
                        Text(copy.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Text(ByteCountFormatter.string(fromByteCount: Int64(copy.fingerprint.stamp.size), countStyle: .file))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            let bytes = selected.reduce(Int64(0)) { $0 + Int64($1.fingerprint.stamp.size) }
            Button("清理所选副本 · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))", role: .destructive) {
                cleaning = true
            }.disabled(selection.isEmpty)
        } header: { Text("未使用的音频副本") } footer: {
            Text("包含修复时隔离的旧副本。请确认所选文件可以永久删除。")
        }
    }

    var body: some View {
        let missing = report.missingTracks.filter { !merged.contains($0.id) }
        let pending = missing.count + report.unreadableTracks.count + report.changedTracks.count
        let groups = report.groups.filter { !merged.contains($0[0].id) }
        NavigationStack {
            Form {
                if report.reused > 0 {
                    Text("\(report.reused) 首音频未变化，已复用上次检查结果。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if pending == 0 && groups.isEmpty && cleaned.count == report.unused.count {
                    Label("没有待处理的音频问题", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
                if pending > 0 {
                    Button("前往待关联音频 · \(pending) 首", systemImage: "link") { dismiss(); repair() }
                    if !missing.isEmpty { issueSection("缺少文件", tracks: missing) }
                    if !report.unreadableTracks.isEmpty { issueSection("无法读取", tracks: report.unreadableTracks) }
                    if !report.changedTracks.isEmpty { issueSection("文件内容已变化", tracks: report.changedTracks) }
                }
                ForEach(groups.indices, id: \.self) { index in duplicateSection(groups[index]) }
                if report.unused.count > cleaned.count { unusedSection }
            }.formStyle(.grouped).disabled(busy)
            .navigationTitle("资料库健康检查")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    if busy { ProgressView().controlSize(.small) }
                    else { Button("完成") { dismiss() } }
                }
            }
        }
        .interactiveDismissDisabled(busy)
        .confirmationDialog("保留「\(merge?.keeper.title ?? "")」并合并这组歌曲？", isPresented: Binding(
            get: { merge != nil }, set: { if !$0 { merge = nil } }), titleVisibility: .visible, presenting: merge) { choice in
            Button("合并歌曲", role: .destructive) {
                busy = true
                Task {
                    defer { busy = false }
                    do {
                        try await library.mergeDuplicates(choice.group, keeping: choice.keeper.id)
                        merged.formUnion(choice.group.map(\.id))
                    } catch { failure = error.localizedDescription }
                }
            }
        } message: { _ in
            Text("合并收藏、播放次数和歌单关联，优先保留所选歌曲的名称、封面和歌词。其他记录会从资料库移除。")
        }
        .confirmationDialog("永久删除所选的 \(selection.count) 份副本？", isPresented: $cleaning, titleVisibility: .visible) {
            Button("删除所选副本", role: .destructive) {
                busy = true
                Task {
                    defer { busy = false }
                    do {
                        try await library.cleanUnused(selected)
                        cleaned.formUnion(selection)
                        selection.removeAll()
                    } catch { failure = error.localizedDescription }
                }
            }
        }
        .alert("请重新检查资料库", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好") { dismiss() }
        } message: { Text(failure ?? "") }
        #if os(macOS)
        .frame(width: 520, height: 540)
        #endif
    }
}

@MainActor
struct LibraryView: View {
    @ObservedObject var library: MusicLibrary
    let phoneLayout: Bool
    @MuseState private var phone = PhoneNavigation()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @MuseState private var section: SectionID? = .home
    @MuseState private var columns = NavigationSplitViewVisibility.automatic
    @MuseState private var compactColumn: NavigationSplitViewColumn = .detail
    @MuseState private var search = ""
    @MuseState private var showingVideo = false
    #if os(iOS)
    @MuseState private var showingSettings = false
    #endif
    @MuseState private var showingFiles = false
    @MuseState private var pickingFolder = false
    @MuseState private var associating = false
    @MuseState private var associationPlan: AudioImport.AssociationPlan?
    @MuseState private var audioTask: Task<Void, Never>?
    @MuseState private var importReport: ImportReport?
    @MuseState private var healthReport: AudioImport.Health?
    @MuseState private var dragTarget = false
    private struct ImportReport: Identifiable {
        let id = UUID()
        let batch: AudioImport.Result
        let roots: [URL]
        let playlistID: UUID?
    }
    @MuseState private var matchingLyrics = false
    @MuseState private var transfer: TransferRequest?
    private struct TransferRequest: Identifiable {
        let id = UUID()
        let playlistID: UUID?
    }
    @MuseState private var importing = false
    @MuseState private var clearingHistory = false
    @MuseState private var immersive = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @MuseState private var editing: Track?
    @MuseState private var info: Track?
    @MuseState private var renameTarget: Playlist?
    @MuseState private var newName = ""
    @MuseState private var removal: Removal?
    @MuseState private var creating = false
    @MuseState private var batchSelection: Playlist?
    @MuseState private var batchRows: BatchRows?
    @MuseState private var sortOrders: [SectionID: MusicLibrary.SongOrder] = [:]
    @MuseState private var sources: [SectionID: MusicLibrary.SongSource] = [:]
    @MuseState private var initialSelection: [UUID] = []

    private func createList(_ ids: [UUID] = []) {
        initialSelection = ids
        newName = ""
        creating = true
    }

    private struct Removal {
        let list: Playlist
        let song: Track?
        var title: String { song?.title ?? list.name }
        var hasFiles: Bool { (song.map { [$0] } ?? list.tracks).contains { $0.managedFilename != nil } }
    }

    private func playlist(_ section: SectionID) -> Playlist? {
        guard case .list(let id) = section else { return nil }
        return library.displayLists.first { $0.id == id }
    }
    private func title(_ section: SectionID) -> String {
        switch section {
        case .artists: return "歌手"
        case .albums: return "专辑"
        case .collection(let key): return key.title
        case .added: return "最近添加"
        case .neverPlayed: return "未播放"
        case .withoutCover: return "缺少封面"
        case .videos: return "B 站音乐"
        case .library: return "资料库"
        case .search: return "搜索"
        case .frequent: return "最常播放"
        case .missing: return "待关联音频"
        case .withoutLyrics: return "缺少本地歌词"
        case .recent: return "最近播放"
        case .all: return "全部歌曲"
        case .playlists: return "歌单"
        case .liked: return "我喜欢的"
        case .local: return "本地音乐"
        case .list: return playlist(section)?.name ?? "歌单"
        default: return "首页"
        }
    }
    private func items(_ section: SectionID) -> [Track] {
        switch section {
        case .home, .added: return library.recentlyAdded
        case .collection(let key):
            let groups = key.album == nil ? library.artists : library.albums
            return groups.first { $0.id == key }?.tracks ?? []
        case .neverPlayed: return library.songs.filter { library.playCounts[$0.id] == nil }
        case .withoutCover: return library.songs.filter { library.art(for: $0) == nil }
        case .videos: return library.songs.filter { $0.link != nil }
        case .frequent: return library.frequentSongs
        case .missing: return library.localSongs.filter(\.needsAudio)
        case .withoutLyrics: return library.songs.filter { $0.lyrics == nil }
        case .recent: return library.recentSongs
        case .liked: return library.likedSongs
        case .local: return library.localSongs
        case .list: return playlist(section)?.tracks ?? []
        default: return library.songs
        }
    }

    private func navigate(_ destination: SectionID) {
        if phoneLayout { phone.path.append(destination); return }
        search = ""
        section = destination
        compactColumn = .detail
    }

    private func showImport(_ id: UUID) {
        if phoneLayout { phone.showImport(id) }
        else { navigate(.list(id)) }
    }

    private func play(_ song: Track, in items: [Track]) {
        if song.needsAudio {
            info = song
        } else if song.link != nil {
            library.openVideo(song, in: items)
        } else if library.current?.id == song.id && library.video == nil {
            library.toggle()
        } else {
            library.play(song, in: items, shuffle: library.queue.shuffled)
        }
    }

    private func start(_ rows: [Track], shuffle: Bool = false) {
        let playable = rows.filter { !$0.needsAudio }
        guard let first = shuffle ? playable.randomElement() : playable.first else {
            info = rows.first
            return
        }
        if first.link != nil { library.openVideo(first, in: rows, mode: shuffle ? .shuffle : nil) }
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
            Button("批量管理歌曲", systemImage: "checklist") { batchSelection = list }
            Button("导出歌单", systemImage: "square.and.arrow.up") { transfer = TransferRequest(playlistID: list.id) }
            Button("重命名歌单", systemImage: "pencil") { newName = list.name; renameTarget = list }
            Button("删除歌单", systemImage: "trash", role: .destructive) { removal = Removal(list: list, song: nil) }
        }
    }

    private func playlistHeader(_ list: Playlist, rows: [Track], compact: Bool) -> some View {
        let layout = compact ? AnyLayout(VStackLayout(spacing: 16)) : AnyLayout(HStackLayout(spacing: 26))
        return layout {
            PlaylistArt(data: list.displayCover, size: compact ? 158 : 178, seed: list.id)
                .shadow(color: .black.opacity(0.17), radius: 12, y: 6)
            VStack(alignment: compact ? .center : .leading, spacing: 12) {
                Text(list.name).font(.system(size: compact ? 24 : 30, weight: .bold)).lineLimit(3)
                Text("\(list.tracks.count) 首歌曲").foregroundStyle(.secondary)
                HStack {
                    playActions(rows)
                    Menu { playlistMenu(list) } label: { Image(systemName: "ellipsis.circle").font(.title2).frame(minWidth: 32, minHeight: 44) }
                        #if os(macOS)
                        .menuStyle(.borderlessButton)
                        #endif
                        .fixedSize().accessibilityLabel("歌单选项")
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
        let featured = library.displayLists.first { !$0.tracks.isEmpty }
        Spotlight(playlist: featured, compact: width < 510) {
            if let featured { start(featured.tracks) } else { showingVideo = true }
        } browse: {
            if let featured { navigate(.list(featured.id)) }
        } addFiles: { pickMusic() }
        let recent = library.recentSongs
        if !recent.isEmpty {
            heading("最近播放", .recent)
            ScrollView(.horizontal) {
                LazyHStack(spacing: 16) {
                    ForEach(recent.prefix(10)) { song in
                        CoverCard(title: song.title, subtitle: song.artist, data: library.art(for: song), id: song.id,
                                  size: min(178, max(130, (width - 64) / 5))) { play(song, in: recent) }
                            .contextMenu { deleteSongButton(song) }
                    }
                }.padding(.vertical, 6)
            }.scrollIndicators(.hidden)
        } else if !library.displayLists.isEmpty {
            heading("我的歌单", .playlists)
            grid(Array(library.displayLists.prefix(max(2, Int((width + 18) / 174)))), width: width)
        }
        if !songs.isEmpty {
            heading("最近添加", .added)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 28), count: width > 740 ? 2 : 1), spacing: 0) {
                ForEach(songs.prefix(8)) { trackRow($0, rows: songs) }
            }
        }
    }

    private func collectionGrid(_ groups: [MusicLibrary.SongCollection], width: CGFloat) -> some View {
        let columns = max(2, Int((width + 18) / 174))
        let size = max(1, (width + 18) / CGFloat(columns) - 18)
        return LazyVGrid(columns: Array(repeating: GridItem(.fixed(size), spacing: 18), count: columns), spacing: 24) {
            ForEach(groups) { group in
                if let first = group.tracks.first {
                    let subtitle = group.id.album == nil ? "\(group.tracks.count) 首歌曲" : "\(group.id.artist) · \(group.tracks.count) 首"
                    let cover = group.tracks.lazy.compactMap { library.art(for: $0) }.first
                    CoverCard(title: group.id.title, subtitle: subtitle, data: cover, id: first.id, size: size) {
                        navigate(.collection(group.id))
                    }
                }
            }
        }
    }

    private func rowTools(_ rows: [Track], scope: SectionID) -> some View {
        let source = sources[scope, default: .all]
        let order = sortOrders[scope, default: .original]
        return HStack {
            Menu {
                Picker("排序", selection: Binding(get: { order }, set: { sortOrders[scope] = $0 })) {
                    ForEach(MusicLibrary.SongOrder.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if ![.local, .missing, .videos].contains(scope) {
                    Picker("来源", selection: Binding(get: { source }, set: { sources[scope] = $0 })) {
                        ForEach(MusicLibrary.SongSource.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                }
            } label: {
                Label(source == .all ? order.rawValue : "\(source.rawValue) · \(order.rawValue)", systemImage: "line.3.horizontal.decrease.circle")
            }.fixedSize()
            Spacer()
            Button("多选", systemImage: "checkmark.circle") { batchRows = BatchRows(songs: rows) }
                .disabled(rows.isEmpty || library.readOnly)
        }.buttonStyle(.borderless)
    }

    @ViewBuilder private func content(width: CGFloat, section: SectionID, rows: [Track], results: MusicLibrary.SearchResults, searching: Bool) -> some View {
        let scope: SectionID = searching ? .search : section
        if !searching && section == .library {
            libraryShortcut(.all, icon: "music.note", count: library.songs.count)
            libraryShortcut(.artists, icon: "music.mic", count: library.artists.count)
            libraryShortcut(.albums, icon: "square.stack.fill", count: library.albums.count)
            libraryShortcut(.added, icon: "clock.badge.plus", count: library.recentlyAdded.count)
            libraryShortcut(.videos, icon: "play.rectangle", count: items(.videos).count)
            libraryShortcut(.neverPlayed, icon: "play.circle", count: items(.neverPlayed).count)
            libraryShortcut(.withoutCover, icon: "photo", count: items(.withoutCover).count)
            libraryShortcut(.frequent, icon: "chart.bar.fill", count: library.playCounts.count)
            libraryShortcut(.missing, icon: "link.badge.plus", count: library.localSongs.filter(\.needsAudio).count)
            libraryShortcut(.withoutLyrics, icon: "quote.bubble", count: library.songs.filter { $0.lyrics == nil }.count)
            libraryShortcut(.recent, icon: "clock", count: library.recentTrackIDs.count)
            libraryShortcut(.local, icon: "folder", count: library.localSongs.count)
            heading("我的歌单", .playlists)
            if library.displayLists.isEmpty { importActions(localOnly: false) }
            else { grid(library.displayLists, width: width) }
        } else if !searching && section == .home {
            home(width: width, songs: rows)
        } else if !searching && (section == .artists || section == .albums) {
            collectionGrid(section == .artists ? library.artists : library.albums, width: width)
        } else if !searching && section == .playlists {
            grid(library.displayLists, width: width)
        } else {
            if searching && !results.collections.isEmpty {
                Text("歌手与专辑").font(.title2.bold())
                collectionGrid(Array(results.collections.prefix(max(2, Int(width / 174)))), width: width)
            }
            if searching && !results.playlists.isEmpty {
                Text("歌单").font(.title2.bold())
                grid(results.playlists, width: width)
            }
            if !searching, let selected = playlist(section) { playlistHeader(selected, rows: rows, compact: width < 510) }
            else if !rows.isEmpty {
                HStack {
                    if !searching && section == .missing {
                        associationMenu.disabled(importing || library.importProgress != nil)
                    } else { playActions(rows) }
                    Spacer()
                    if !searching && section == .recent {
                        Button("清空记录") { clearingHistory = true }.buttonStyle(.borderless)
                    } else { Text("\(rows.count) 首").foregroundStyle(.secondary) }
                }
            }
            if !rows.isEmpty || sources[scope, default: .all] != .all { rowTools(rows, scope: scope) }
            if rows.isEmpty && sources[scope, default: .all] != .all {
                Button("当前来源没有歌曲，显示全部来源") { sources[scope] = .all }
            } else if rows.isEmpty, !searching, case .list = section {
                Button("从资料库选择歌曲", systemImage: "plus") { batchSelection = playlist(section) }
                    .frame(maxWidth: .infinity).padding(.vertical, 24)
            }
            ForEach(rows) { trackRow($0, rows: rows, listID: searching ? nil : playlist(section)?.id) }
        }
    }

    @ViewBuilder private func libraryShortcut(_ page: SectionID, icon: String, count: Int) -> some View {
        Button { navigate(page) } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).foregroundStyle(Color.muse).frame(width: 24)
                Text(title(page)).font(.headline)
                Spacer()
                Text("\(count)").foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }.frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain)
        Divider().padding(.leading, 36)
    }

    private var associationMenu: some View {
        Menu("批量关联音频", systemImage: "link") {
            Button("选择文件夹", systemImage: "folder") { pickMusic(folder: true, associate: true) }
            Button("选择音频文件", systemImage: "music.note") { pickMusic(associate: true) }
        }
    }

    private func checkAudio(full: Bool = false) {
        importing = true
        audioTask = Task {
            defer { importing = false; audioTask = nil }
            do {
                healthReport = try await library.checkAudio(full: full)
            } catch is CancellationError { }
            catch { library.problem = error.localizedDescription }
        }
    }

    private func runAssociation(_ roots: [URL], matches: [AudioImport.Association]? = nil) {
        guard !importing, !roots.isEmpty else { return }
        importing = true
        audioTask = Task {
            defer { importing = false; audioTask = nil }
            do {
                if let matches {
                    try await library.attachAudio(matches, roots: roots)
                    library.problem = "已关联 \(matches.count) 首本地歌曲。"
                } else {
                    let plan = try await library.previewAssociations(roots)
                    if plan.matches.isEmpty {
                        library.problem = "没有找到可唯一匹配的音频。冲突 \(plan.conflicts) 首，读取失败 \(plan.unreadable) 项。可在歌曲信息中手动关联。"
                    } else { associationPlan = plan }
                }
            } catch is CancellationError { }
            catch { library.problem = error.localizedDescription }
        }
    }

    private func pickMusic(folder: Bool = false, associate: Bool = false) {
        guard !importing else { return }
        associating = associate
        pickingFolder = folder
        showingFiles = true
    }

    private func beginImport(_ urls: [URL], roots: [URL]? = nil, appendingTo playlistID: UUID? = nil) {
        guard !importing, library.importProgress == nil, !urls.isEmpty else { return }
        importing = true
        audioTask = Task {
            defer { importing = false; audioTask = nil }
            let batch = await library.importBatch(urls, roots: roots, appendingTo: playlistID)
            if let id = batch.playlistID, id != playlistID { showImport(id) }
            guard !Task.isCancelled, library.problem == nil else { return }
            if !batch.failures.isEmpty || batch.duplicates > 0 || batch.repaired > 0 || batch.ambiguous > 0 {
                importReport = ImportReport(batch: batch, roots: roots ?? urls, playlistID: batch.playlistID ?? playlistID)
            } else if batch.tracks.isEmpty {
                library.problem = "没有找到可导入的音频文件。"
            }
        }
    }

    private func resultsView(_ report: ImportReport) -> some View {
        let batch = report.batch
        return VStack(alignment: .leading, spacing: 16) {
            Text("导入结果").font(.title2.bold())
            Text("新增 \(batch.tracks.count) 首 · 修复 \(batch.repaired) 首 · 重复 \(batch.duplicates) 首 · 失败 \(batch.failures.count) 项")
            if batch.ambiguous > 0 {
                Text("已跳过 \(batch.ambiguous) 个与多首歌曲匹配的文件，请在「待关联音频」中逐首关联。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !batch.failures.isEmpty {
                List(batch.failures.indices, id: \.self) { index in
                    let failure = batch.failures[index]
                    VStack(alignment: .leading) {
                        Text(failure.url.lastPathComponent).font(.headline)
                        Text(failure.reason).foregroundStyle(.secondary).font(.callout)
                    }
                }.frame(minHeight: 150, maxHeight: 320)
            }
            HStack {
                Spacer()
                if !batch.failures.isEmpty {
                    Button("重试失败项") {
                        importReport = nil
                        beginImport(batch.failures.map(\.url), roots: report.roots, appendingTo: report.playlistID)
                    }
                }
                Button("完成") { importReport = nil }.keyboardShortcut(.defaultAction)
            }
        }.padding(22)
        #if os(macOS)
        .frame(width: 440)
        #endif
    }

    private var sleepMenu: some View {
        Menu {
            if let timer = library.sleepTimer {
                switch timer {
                case .deadline(let end): Text("将在 \(end.formatted(date: .omitted, time: .shortened)) 停止播放")
                case .endOfTrack: Text("本曲结束后停止播放")
                }
                Button("取消定时") { library.setSleepTimer(nil) }
                Divider()
            }
            ForEach([15, 30, 60], id: \.self) { minutes in
                Button("\(minutes) 分钟后停止") {
                    library.setSleepTimer(.deadline(Date().addingTimeInterval(Double(minutes * 60))))
                }
            }
            Button("本曲结束后停止") { library.setSleepTimer(.endOfTrack) }
        } label: {
            Label("睡眠定时", systemImage: library.sleepTimer == nil ? "moon" : "moon.fill")
        }.help("睡眠定时")
    }

    private func importActions(localOnly: Bool) -> some View {
        VStack(spacing: 12) {
            if !localOnly {
                Button("粘贴 B 站链接", systemImage: "link") { showingVideo = true }
                    .buttonStyle(.borderedProminent)
            }
            Button("选择本地音频文件", systemImage: "folder") { pickMusic() }
                .buttonStyle(.bordered)
            Button("导入文件夹", systemImage: "folder.badge.plus") { pickMusic(folder: true) }
                .buttonStyle(.borderless)
            #if os(macOS)
            Text("也可以把音频或文件夹拖到窗口中").font(.callout).foregroundStyle(.secondary)
            #endif
            DisclosureGroup("哪里可以获取音频文件？") {
                Text("可以使用自己录制的音乐，或从音乐人提供的下载页保存 MP3、M4A 等文件，再回到这里选择。")
                    .foregroundStyle(.secondary).padding(.top, 4)
            }
            .font(.callout).frame(maxWidth: 300)
        }
        .buttonBorderShape(.capsule).controlSize(.large).tint(.muse).disabled(importing)
    }

    private func emptyMessage(_ page: SectionID, searching: Bool, rows: [Track], matches: [Playlist])
        -> (icon: String, title: String, hint: String)? {
        if searching {
            return rows.isEmpty && matches.isEmpty ? ("magnifyingglass", "没有匹配项", "试试其他歌名、歌手或歌单。") : nil
        }
        switch page {
        case .artists where library.artists.isEmpty: return ("music.mic", "暂无歌手", "添加歌曲后可按歌手浏览。")
        case .albums where library.albums.isEmpty: return ("square.stack", "暂无专辑", "可在歌曲列表中多选歌曲并填写专辑。")
        case .collection where rows.isEmpty: return ("music.note", "此分组已更新", "返回后可查看最新的歌手和专辑。")
        case .added where rows.isEmpty: return ("clock", "暂无新歌", "这里会显示最近添加的 100 首歌曲。")
        case .neverPlayed where rows.isEmpty: return ("play.circle", "暂无未播放的歌曲", "按资料库中保存的播放次数统计。")
        case .withoutCover where rows.isEmpty: return ("photo", "暂无缺少封面的歌曲", "歌曲封面和歌单封面均可用于显示。")
        case .videos where rows.isEmpty: return ("play.rectangle", "暂无 B 站音乐", "通过加号添加 B 站链接。")
        case .frequent where rows.isEmpty: return ("chart.bar", "暂无播放统计", "开启播放记录后，听过的歌曲会按播放次数排列。")
        case .missing where rows.isEmpty: return ("checkmark.circle", "暂无待关联曲目", "从备份恢复或缺少文件的歌曲可以在这里关联音频。")
        case .withoutLyrics where rows.isEmpty: return ("quote.bubble", "暂无缺少歌词的曲目", "导入歌曲后可以通过加号批量匹配 LRC。")
        case .local where rows.isEmpty: return ("folder.badge.plus", "还没有本地音乐", "选择设备上已保存的 MP3、M4A 等音频文件，可一次选择多首。")
        case .liked where rows.isEmpty: return ("heart", "还没有喜欢的歌曲", "点歌曲旁的爱心，就能在这里找到它。")
        case .recent where rows.isEmpty: return ("clock", "暂无播放记录", library.historyEnabled ? "最近听过的歌曲会出现在这里。" : "最近播放记录已在设置中关闭。")
        case .all where rows.isEmpty: return ("music.note", "还没有歌曲", "用 B 站视频链接创建歌单，或从设备添加音频文件。")
        case .playlists where library.displayLists.isEmpty: return ("square.stack", "还没有歌单", "导入音乐后，新歌单会出现在这里。")
        case .search: return ("magnifyingglass", "搜索资料库", "输入歌曲、歌手、专辑、歌单、歌词或拼音名称。")
        default: return nil
        }
    }

    private func page(_ destination: SectionID) -> some View {
        let query = !phoneLayout || destination == .search ? search.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let searching = !query.isEmpty
        let results = library.search(query)
        let scope: SectionID = searching ? .search : destination
        let available = searching ? results.tracks : items(destination)
        let rows = library.arranged(available, order: sortOrders[scope, default: .original], source: sources[scope, default: .all])
        return GeometryReader { proxy in
            let margin: CGFloat = proxy.size.width > 620 ? 32 : 16
            ScrollView {
                if results.collections.isEmpty, let message = emptyMessage(destination, searching: searching, rows: available, matches: results.playlists) {
                    // Center in the visible detail column, not in a leading-aligned lazy row.
                    VStack(spacing: 10) {
                        Image(systemName: message.icon).font(.system(size: 32, weight: .medium))
                            .foregroundStyle(Color.muse).frame(width: 74, height: 74)
                            .background(Color.muse.opacity(0.11), in: Circle()).accessibilityHidden(true)
                            .padding(.bottom, 6)
                        Text(message.title).font(.title2.bold()).foregroundStyle(.primary)
                        Text(message.hint).font(.body).foregroundStyle(.secondary)
                        if !searching && [.all, .local, .playlists].contains(destination) {
                            importActions(localOnly: destination == .local).padding(.top, 10)
                        }
                    }.multilineTextAlignment(.center).frame(maxWidth: 380).padding(20)
                        .frame(maxWidth: .infinity, minHeight: max(0, proxy.size.height - proxy.safeAreaInsets.top - proxy.safeAreaInsets.bottom), alignment: .center)
                } else {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        content(width: max(1, proxy.size.width - 2 * margin), section: destination,
                                rows: rows, results: results, searching: searching)
                    }.padding(.horizontal, margin).padding(.vertical, 16)
                }
            }.scrollDismissesKeyboard(.interactively)
                .id(searching ? nil : destination)
        }
        .navigationTitle(query.isEmpty ? title(destination) : "搜索资料库")
        .toolbar {
            if !phoneLayout, !searching, case .collection(let key) = destination {
                ToolbarItem(placement: .navigation) {
                    Button(key.album == nil ? "歌手" : "专辑", systemImage: "chevron.left") {
                        navigate(key.album == nil ? .artists : .albums)
                    }
                }
            }
            ToolbarItem(placement: .primaryAction) { sleepMenu }
            ToolbarItem(placement: .primaryAction) {
                if importing || library.importProgress != nil { ProgressView().controlSize(.small) }
                else {
                    Menu {
                        Button("新建歌单", systemImage: "music.note.list") { createList() }
                        Button("B 站链接", systemImage: "link") { showingVideo = true }
                        Button("复制本地音频到资料库", systemImage: "folder") { pickMusic() }
                        Button("导入文件夹", systemImage: "folder.badge.plus") { pickMusic(folder: true) }
                        if library.localSongs.contains(where: \.needsAudio) { associationMenu }
                        Button("批量匹配 LRC 歌词", systemImage: "quote.bubble") { matchingLyrics = true }
                            .disabled(library.songs.isEmpty)
                        Divider()
                        Menu("资料库健康检查", systemImage: "stethoscope") {
                            Button("检查新增和变化的音频") { checkAudio() }
                            Button("重新检查全部音频") { checkAudio(full: true) }
                        }.disabled(library.readOnly)
                        Button("备份与迁移", systemImage: "arrow.left.arrow.right") { transfer = TransferRequest(playlistID: nil) }
                        #if os(macOS)
                        SettingsLink { Label("设置与关于", systemImage: "gearshape") }
                        #else
                        Button("设置与关于", systemImage: "gearshape") { showingSettings = true }
                        #endif
                    } label: { Label("导入音乐", systemImage: "plus.circle.fill") }
                }
            }
        }
    }

    private var phoneBrowser: some View {
        NavigationStack(path: $phone.path) {
            Group {
                if phone.tab == .search {
                    page(.search).searchable(text: $search, prompt: "歌曲、歌手、专辑、歌单、歌词或拼音")
                } else { page(phone.tab.root) }
            }.navigationDestination(for: SectionID.self) { destination in page(destination) }
        }.id(phone.tab)
    }

    #if os(macOS)
    private var desktopBrowser: some View {
        NavigationSplitView(columnVisibility: $columns, preferredCompactColumn: $compactColumn) {
            List(selection: $section) {
                HStack(spacing: 10) {
                    Prints.mark.resizable().frame(width: 33, height: 33).clipShape(RoundedRectangle(cornerRadius: 9))
                    Text("Muse").font(.system(size: 24, weight: .bold, design: .rounded))
                }.foregroundStyle(.primary).padding(.vertical, 12).selectionDisabled()
                Label("首页", systemImage: "house").tag(SectionID.home)
                Label("最近播放", systemImage: "clock").tag(SectionID.recent)
                Section("资料库") {
                    Label("歌手", systemImage: "music.mic").tag(SectionID.artists)
                    Label("专辑", systemImage: "square.stack.fill").tag(SectionID.albums)
                    Label("最近添加", systemImage: "clock.badge.plus").tag(SectionID.added)
                    Label("最常播放", systemImage: "chart.bar.fill").tag(SectionID.frequent)
                    Label("未播放", systemImage: "play.circle").tag(SectionID.neverPlayed)
                    Label("缺少封面", systemImage: "photo").tag(SectionID.withoutCover)
                    Label("B 站音乐", systemImage: "play.rectangle").tag(SectionID.videos)
                    Label("待关联音频", systemImage: "link.badge.plus").tag(SectionID.missing)
                    Label("缺少本地歌词", systemImage: "quote.bubble").tag(SectionID.withoutLyrics)
                    Label("全部歌曲", systemImage: "music.note").tag(SectionID.all)
                    Label("歌单", systemImage: "square.stack").tag(SectionID.playlists)
                    Label("我喜欢的", systemImage: "heart").tag(SectionID.liked)
                    Label("本地音乐", systemImage: "folder").tag(SectionID.local)
                }
                Section("我的歌单") {
                    ForEach(library.displayLists) { list in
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
            page(section ?? .home).searchable(text: $search, prompt: "搜索歌曲、歌手、专辑、歌单、歌词或拼音")
        }
    }
    #endif

    @ViewBuilder private var browser: some View {
        #if os(macOS)
        if phoneLayout { phoneBrowser } else { desktopBrowser }
        #else
        phoneBrowser
        #endif
    }

    private var playbackInset: some View {
        VStack(spacing: phoneLayout ? 6 : 0) {
            if let progress = library.importProgress {
                HStack(spacing: 12) {
                    if progress.total == 0 {
                        ProgressView().controlSize(.small)
                        Text("正在查找音频…")
                    } else {
                        ProgressView(value: Double(progress.completed), total: Double(progress.total)).frame(maxWidth: 120)
                        Text("\(progress.completed + 1) / \(progress.total)").monospacedDigit()
                        Text(progress.filename).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Button("取消") {
                        #if os(macOS)
                        if audioTask == nil { library.cancelSync() }
                        #endif
                        audioTask?.cancel()
                    }
                }.padding(12).background(.regularMaterial)
            }
            if let track = library.video {
                VideoDock(library: library, track: track, phoneLayout: phoneLayout)
                    .contextMenu { deleteSongButton(track) }
            } else if phoneLayout {
                if let song = library.current {
                    PhoneMiniPlayer(library: library, song: song) { immersive = true }
                }
            } else {
                PlaybackBar(library: library) { immersive = true }
                    .contextMenu { if let song = library.current { deleteSongButton(song) } }
            }
            if phoneLayout { PhoneTabs(selected: phone.tab) { phone.select($0) } }
        }
    }

    private var playerBrowser: some View {
        // The player lives outside the navigation tree, even during tab changes.
        browser.safeAreaInset(edge: .bottom, spacing: 0) { playbackInset }
        #if os(iOS)
        .sheet(isPresented: $showingSettings) { MuseSettings(library: library).tint(.muse) }
        .fullScreenCover(isPresented: $immersive) {
            PhonePlayer(library: library) { immersive = false }
        }
        #else
        .dropDestination(for: URL.self) { urls, _ in
            guard !importing, library.importProgress == nil, !immersive, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            beginImport(urls)
            return true
        } isTargeted: { dragTarget = $0 }
        .overlay {
            if dragTarget && !importing && !immersive {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Color.muse, style: StrokeStyle(lineWidth: 3, dash: [8, 5]))
                    .padding(8).allowsHitTesting(false)
            }
        }
        .disabled(immersive).accessibilityHidden(immersive)
        .overlay {
            if immersive, let song = library.current, library.video == nil {
                PlayerStage(library: library, song: song) { immersive = false }
                    .transition(reduceMotion ? .identity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: immersive)
        #endif
        #if os(macOS)
        .safeAreaInset(edge: .top) {
            if let tag = library.newRelease, !library.updateDismissed {
                HStack {
                    Text("Muse \(tag) 已发布")
                    Link("查看更新", destination: library.releasePage)
                    Spacer()
                    Button("稍后") { library.updateDismissed = true }
                }.padding(12).background(.regularMaterial)
            }
        }
        #endif
        .onChange(of: library.current?.id) { _, id in if id == nil { immersive = false } }
        .onChange(of: library.video?.id) { _, id in if id != nil { immersive = false } }
        .onChange(of: scenePhase) { _, phase in if phase != .active { library.checkpoint() } }
        .onChange(of: section) { _, _ in search = "" }
    }

    private var librarySheets: some View {
        playerBrowser
        .confirmationDialog("清空最近播放和播放统计？", isPresented: $clearingHistory, titleVisibility: .visible) {
            Button("清空记录", role: .destructive) { library.clearRecent() }
        } message: { Text("不会删除歌曲或更改播放队列。") }
        .sheet(isPresented: $showingVideo) {
            VideoSheet(existing: Set(library.songs.compactMap(\.link))) { list in
                guard library.add(list) else { return false }
                showImport(list.id)
                return true
            }
        }
        .sheet(item: $transfer) { request in
            TransferSheet(library: library, playlistID: request.playlistID)
        }
        .sheet(item: $info) { track in
            SongInfo(library: library, trackID: track.id)
        }
        .sheet(item: $editing) { track in
            TrackEditor(track: track, library: library)
        }
        .sheet(item: $batchRows) { batch in
            BatchEditor(library: library, rows: batch.songs)
        }
        .sheet(item: $batchSelection) { list in
            PlaylistSelection(library: library, playlist: list)
        }
        .alert("新建歌单", isPresented: $creating) {
            TextField("歌单名称", text: $newName)
            Button("创建") {
                var list = Playlist(name: newName.trimmingCharacters(in: .whitespacesAndNewlines), tracks: [])
                if !initialSelection.isEmpty { list.linkedIDs = initialSelection.filter { library.track(id: $0) != nil } }
                if library.add(list) { showImport(list.id) }
            }.disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("取消", role: .cancel) {}
        }
        .alert("重命名歌单", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } }), presenting: renameTarget) { list in
            TextField("歌单名称", text: $newName)
            Button("保存") { library.rename(list, to: newName) }.disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("从资料库删除「\(removal?.title ?? "")」？", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }), titleVisibility: .visible, presenting: removal) { item in
            Button(item.song == nil ? "删除歌单及未共享曲目" : "删除歌曲", role: .destructive) {
                if library.remove(playlistID: item.list.id, trackID: item.song?.id), item.song == nil {
                    phone.removeList(item.list.id)
                    if section == .list(item.list.id) { section = .home }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { item in
            if item.song == nil { Text("其他歌单中仍在使用的曲目会保留。") }
            else { Text("这首歌曲将从所有歌单移除。") }
            Text(item.hasFiles ? "同时清理应用内不再使用的音频副本。原始文件会保留。" : "同时清除相关的收藏和最近播放记录。")
        }
    }

    var body: some View {
        librarySheets
        .fileImporter(isPresented: $matchingLyrics, allowedContentTypes: [UTType(filenameExtension: "lrc") ?? .data, .plainText], allowsMultipleSelection: true) { result in
            Task { @MainActor in
                do {
                    let urls = try result.get()
                    importing = true
                    defer { importing = false }
                    let count = try await library.matchLyrics(urls)
                    let hint = count < urls.count ? "\n已跳过已有歌词、匹配不唯一或无法读取的文件。可从「歌曲信息」单独导入。" : ""
                    library.problem = "已为 \(count) 首歌匹配歌词。" + hint
                } catch CocoaError.userCancelled { }
                catch { library.problem = error.localizedDescription }
            }
        }
        .sheet(item: $importReport) { resultsView($0) }
        .sheet(item: $healthReport) { report in
            AudioHealthView(library: library, report: report) { navigate(.missing) }
        }
        .sheet(item: $associationPlan) { plan in
            AudioAssociationPreview(plan: plan) { selected in
                associationPlan = nil
                runAssociation(plan.roots, matches: selected)
            }
        }
        .fileImporter(isPresented: $showingFiles, allowedContentTypes: pickingFolder ? [.folder] : [.audio],
                      allowsMultipleSelection: true) { result in
            do {
                let urls = try result.get()
                if associating { runAssociation(urls) }
                else { beginImport(urls) }
            }
            catch CocoaError.userCancelled { }
            catch { library.problem = error.localizedDescription }
        }
        .alert("音乐库提示", isPresented: Binding(get: { library.problem != nil && !showingVideo }, set: { if !$0 { library.problem = nil } })) {
            Button("好", role: .cancel) { library.problem = nil }
        } message: { Text(library.problem ?? "") }
    }

    private func deleteSongButton(_ song: Track) -> some View {
        Button("从资料库删除", systemImage: "trash", role: .destructive) {
            if let list = library.lists.first(where: { $0.tracks.contains(where: { $0.id == song.id }) }) {
                removal = Removal(list: list, song: song)
            }
        }
    }

    private func trackRow(_ song: Track, rows: [Track], listID: UUID? = nil) -> some View {
        let active = (library.video?.id ?? library.current?.id) == song.id
        let source = song.needsAudio ? "待关联音频" : (song.album ?? (song.link == nil ? "本地" : "B 站"))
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
            if let count = library.playCounts[song.id] {
                Text("\(count) 次").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Button { library.favorite(song) } label: {
                Image(systemName: song.liked ? "heart.fill" : "heart").foregroundStyle(song.liked ? Color.muse : Color.secondary).frame(width: 44, height: 44)
            }.buttonStyle(.plain).accessibilityLabel(song.liked ? "取消喜欢" : "喜欢")
            Menu {
                Menu("添加到歌单", systemImage: "text.badge.plus") {
                    Button("新建歌单") { createList([song.id]) }
                    ForEach(library.displayLists) { list in
                        Button(list.name) { library.link([song.id], to: list.id) }
                            .disabled(list.tracks.contains { $0.id == song.id })
                    }
                }
                if let listID, library.lists.first(where: { $0.id == listID })?.linkedIDs?.contains(song.id) == true {
                    Button("从当前歌单移除", systemImage: "minus.circle") { library.unlink([song.id], from: listID) }
                }
                Button("歌曲信息", systemImage: "info.circle") { info = song }
                Button("编辑歌曲", systemImage: "pencil") { editing = song }
                if let link = song.link {
                    Button("打开原视频", systemImage: "arrow.up.right.square") { library.pause(); library.closeVideo(); openURL(link) }
                    ShareLink(item: link) { Label("分享原视频", systemImage: "square.and.arrow.up") }
                } else if song.needsAudio {
                    Button("关联本地音频", systemImage: "folder") { info = song }
                }
                if !song.needsAudio, library.queue.currentID != nil, library.queue.currentID != song.id,
                   song.link == nil || library.queue.includesOnline {
                    Button("下一首播放", systemImage: "text.insert") { library.enqueueNext(song) }
                }
                Divider()
                deleteSongButton(song)
            } label: { Image(systemName: "ellipsis").frame(width: phoneLayout ? 44 : 32, height: 44) }
                #if os(macOS)
                .menuStyle(.borderlessButton)
                #endif
                .fixedSize().accessibilityLabel("歌曲选项")
        }.padding(.vertical, 5).overlay(alignment: .bottom) { Divider().padding(.leading, 58).opacity(0.52) }
            .contextMenu { deleteSongButton(song) }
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
