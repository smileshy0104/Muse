import SwiftUI
import UniformTypeIdentifiers

/// The sheet stays bound to the song that opened it, even if the queue advances.
struct SongInfo: View {
    @ObservedObject var library: MusicLibrary
    let trackID: UUID
    @Environment(\.dismiss) private var dismiss
    @MuseState private var picking = false
    @MuseState private var attaching = false
    @MuseState private var removing = false
    @MuseState private var loading = false
    @MuseState private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                if let track = library.track(id: trackID) {
                    Section {
                        HStack(spacing: 16) {
                            PlaylistArt(data: library.art(for: track), size: 80, seed: track.id)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(track.title).font(.title3.bold()).textSelection(.enabled)
                                Text(track.artist.isEmpty ? "未知歌手" : track.artist).foregroundStyle(.secondary)
                            }
                        }
                        if let album = track.album { LabeledContent("专辑", value: album) }
                        let lists = library.displayLists.filter { $0.tracks.contains { $0.id == trackID } }
                        LabeledContent("歌单", value: lists.map(\.name).joined(separator: "、"))
                        LabeledContent("播放次数", value: String(library.playCounts[trackID, default: 0]))
                        if let link = track.link {
                            LabeledContent("来源", value: "B 站")
                            if let position = track.positionLabel { LabeledContent("播放起点", value: position) }
                            Text(link.absoluteString).font(.caption).textSelection(.enabled)
                        } else {
                            LabeledContent("来源", value: "本地音乐")
                            if let name = track.managedFilename {
                                LabeledContent("格式", value: (name as NSString).pathExtension.uppercased())
                            }
                            if library.current?.id == trackID, library.duration > 0 {
                                LabeledContent("时长", value: Duration.seconds(library.duration).formatted(.time(pattern: .minuteSecond)))
                            }
                        }
                    }
                    if track.needsAudio {
                        Section {
                            Button("关联本地音频", systemImage: "folder") {
                                attaching = true
                                picking = true
                            }.disabled(loading)
                        } header: { Text("待关联音频") } footer: {
                            Text("备份不含音频。选择对应歌曲的授权文件，Muse 会复制一份并保留原收藏、封面与歌词。")
                        }
                    }
                    lyricOptions(track)
                } else { Text("歌曲已从资料库移除。") }
            }
            .formStyle(.grouped).navigationTitle("歌曲信息")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() }.disabled(loading) }
            }
        }
        .interactiveDismissDisabled(loading)
        .fileImporter(isPresented: $picking, allowedContentTypes: attaching ? [.audio] : [UTType(filenameExtension: "lrc") ?? .data, .plainText]) { result in
            loading = true
            Task { @MainActor in
                defer { loading = false }
                do {
                    let url = try result.get()
                    if attaching {
                        try await library.attachAudio(url, to: trackID)
                    } else {
                        let lyrics = try await Lyrics.read(url)
                        try library.setLyrics(lyrics, for: trackID)
                    }
                } catch CocoaError.userCancelled { }
                catch { failure = error.localizedDescription }
            }
        }
        .confirmationDialog("从这首歌移除歌词？", isPresented: $removing, titleVisibility: .visible) {
            Button("移除歌词", role: .destructive) {
                do { try library.setLyrics(nil, for: trackID) }
                catch { failure = error.localizedDescription }
            }
        } message: { Text("原始歌词文件和音乐文件不会被删除。") }
        .alert("歌曲未更新", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(failure ?? "") }
        #if os(macOS)
        .frame(width: 480, height: 510)
        #endif
    }

    private func lyricOptions(_ track: Track) -> some View {
        Section {
            if let lyrics = track.lyrics {
                LabeledContent("同步歌词", value: "\(lyrics.lines.count) 个时间点")
                if let first = lyrics.lines.first { Text(first.text).lineLimit(2).foregroundStyle(.secondary) }
            } else if let match = library.matchingLyrics(for: track) {
                Button("使用资料库中同歌名、同歌手的歌词", systemImage: "quote.bubble") {
                    do { try library.setLyrics(match, for: track.id) }
                    catch { failure = error.localizedDescription }
                }.disabled(loading)
            }
            HStack {
                if loading { ProgressView().controlSize(.small) }
                Button(track.lyrics == nil ? "导入 LRC 歌词" : "替换 LRC 歌词", systemImage: "doc.badge.plus") { attaching = false; picking = true }
                Spacer()
                if track.lyrics != nil { Button("移除歌词", role: .destructive) { removing = true } }
            }.buttonStyle(.borderless).disabled(loading)
        } header: { Text("歌词") } footer: {
            Text(track.link == nil ? "选择有权使用的 LRC 或带时间戳的文本文件。播放时可从沉浸页查看。"
                 : "选择这首歌的 LRC 或带时间戳的文本文件。分曲以当前歌曲的起点为 0:00。")
        }
    }
}

struct LyricsView: View {
    @ObservedObject var library: MusicLibrary
    let trackID: UUID
    let lyrics: Lyrics
    var body: some View {
        TimelineView(.animation(minimumInterval: 0.1, paused: !library.playing)) { _ in
            LyricLines(lyrics: lyrics, elapsed: library.elapsed, duration: library.duration) { line in
                library.seekToLyric(line, trackID: trackID)
            }
        }
    }
}

struct LyricLines: View {
    let lyrics: Lyrics
    let elapsed: Double
    let duration: Double
    var heading = "同步歌词"
    let seek: (Lyrics.Line) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @MuseState private var follow = true

    var body: some View {
        let index = lyrics.activeIndex(at: elapsed)
        let active = index.map { lyrics.lines[$0].id }
        ScrollViewReader { reader in
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(heading).font(.headline).lineLimit(1)
                    Spacer()
                    Button {
                        follow.toggle()
                        if follow { center(active, reader: reader) }
                    } label: {
                        Label(follow ? "自动跟随" : "回到当前行", systemImage: follow ? "scope" : "arrow.uturn.backward")
                            .font(.caption.bold()).padding(.horizontal, 10).frame(minHeight: 34)
                            .background(.white.opacity(follow ? 0.14 : 0.26), in: Capsule())
                    }.buttonStyle(.plain).accessibilityHint(follow ? "关闭后可自由滚动" : "开启自动滚动")
                }
                GeometryReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(lyrics.lines) { line in
                                let selected = line.id == active
                                Button {
                                    seek(line)
                                    follow = true
                                    center(line.id, reader: reader)
                                } label: {
                                    Text(line.text).font(proxy.size.width > 340 ? .title.bold() : .title3.bold())
                                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                        .foregroundStyle(.white.opacity(selected ? 1 : 0.56))
                                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                        .padding(.horizontal, 12).padding(.vertical, 4)
                                        .background(.white.opacity(selected ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 12))
                                        .contentShape(Rectangle())
                                }.buttonStyle(.plain).id(line.id)
                                    .disabled(line.seconds >= duration)
                                    .accessibilityAddTraits(selected ? .isSelected : [])
                                    .accessibilityHint("跳转到这一行")
                            }
                        }.padding(.vertical, max(0, proxy.size.height / 2 - 26))
                    }.scrollIndicators(.hidden)
                        .simultaneousGesture(DragGesture(minimumDistance: 12).onChanged { gesture in
                            if follow && abs(gesture.translation.height) > abs(gesture.translation.width) { follow = false }
                        })
                        .onChange(of: proxy.size) { _, _ in
                            if follow { center(active, reader: reader) }
                        }
                        .onChange(of: active, initial: true) { _, id in
                            if follow && (id != nil || elapsed < (lyrics.lines.first?.seconds ?? 0)) {
                                center(id, reader: reader)
                            }
                        }
                }
            }
        }
    }

    private func center(_ id: Int?, reader: ScrollViewProxy) {
        guard let target = id ?? lyrics.lines.first?.id else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.26)) { reader.scrollTo(target, anchor: .center) }
    }
}
