import SwiftUI

struct PlaybackBar: View {
    @ObservedObject var library: MusicLibrary
    let expand: () -> Void
    private let accent = Color.muse
    @MuseState private var showingQueue = false

    var body: some View {
        if let current = library.current {
            VStack(spacing: 6) {
                if let message = library.playbackNotice {
                    Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.caption)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) {
                        title(current).frame(minWidth: 160, idealWidth: 200, maxWidth: .infinity)
                        Transport(library: library).frame(minWidth: 206)
                        HStack(spacing: 10) { volume; queueButton }.frame(minWidth: 160, idealWidth: 175, maxWidth: .infinity, alignment: .trailing)
                    }
                    VStack(spacing: 6) {
                        HStack(spacing: 10) { title(current); queueButton }
                        HStack(spacing: 8) { Transport(library: library); Spacer(minLength: 0); volumeMenu }
                    }
                }
                SeekBar(library: library).id(current.id)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .playerGlass()
            .padding(.horizontal, 12).padding(.vertical, 10)
            .sheet(isPresented: $showingQueue) { QueueView(library: library) }
        }
    }

    private func title(_ song: Track) -> some View {
        HStack(spacing: 10) {
            Button(action: expand) {
                HStack(spacing: 10) {
                    PlaylistArt(data: library.art(for: song), size: 46, seed: song.id)
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: "arrow.up.left.and.arrow.down.right").font(.caption2.bold())
                                .padding(4).foregroundStyle(.white).background(.black.opacity(0.52), in: Circle())
                        }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(song.title).font(.headline).lineLimit(1)
                        Text(song.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help("展开播放器").accessibilityLabel("展开播放器，\(song.title)")
            key(song.liked ? "heart.fill" : "heart", song.liked ? "取消喜欢" : "喜欢", active: song.liked) {
                library.favorite(song)
            }
        }
    }

    private func key(_ icon: String, _ label: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 16, weight: .medium))
                .foregroundStyle(active ? accent : .primary)
                .frame(width: 34, height: 38).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(label).help(label)
    }

    private var volume: some View { PlayerVolume(library: library) }

    @MuseState private var showingVolume = false
    private var volumeMenu: some View {
        key(library.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", "音量") { showingVolume = true }
            .popover(isPresented: $showingVolume) {
                volume.padding().presentationCompactAdaptation(.popover)
            }
    }

    private var queueButton: some View {
        key("list.bullet", "播放队列，共 \(library.queue.tracks.count) 首") { showingQueue = true }
    }
}

struct Transport: View {
    @ObservedObject var library: MusicLibrary
    var immersive = false
    var large = false
    private var accent: Color { immersive ? .white : .muse }

    private func key(_ icon: String, _ label: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: large ? 20 : 16, weight: .medium))
                .foregroundStyle(immersive ? Color.white : (active ? .muse : .primary))
                .frame(width: large ? 44 : 34, height: large ? 44 : 38)
                .background(.white.opacity(immersive && active ? 0.22 : 0), in: Circle()).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(label).help(label)
    }

    var body: some View {
        let queue = library.queue
        return HStack(spacing: large ? 9 : 5) {
            key("shuffle", queue.shuffled ? "关闭随机播放" : "随机播放", active: queue.shuffled, action: library.toggleShuffle)
            key("backward.fill", "上一首") { library.step(forward: false) }
                .disabled(queue.neighbor(forward: false) == nil)
            Button(action: library.toggle) {
                Image(systemName: library.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: large ? 25 : 19, weight: .bold)).foregroundStyle(immersive ? Color.black : .white)
                    .frame(width: large ? 58 : 42, height: large ? 58 : 42).background(accent.gradient, in: Circle())
            }.buttonStyle(.plain).accessibilityLabel(library.playing ? "暂停" : "播放")
            key("forward.fill", "下一首") { library.step(forward: true) }
                .disabled(queue.neighbor(forward: true) == nil)
            key(queue.repeatMode == .one ? "repeat.1" : "repeat", "\(queue.repeatMode.rawValue)，点击切换", active: queue.repeatMode != .off, action: library.cycleRepeat)
        }
    }
}

struct PlayerVolume: View {
    @ObservedObject var library: MusicLibrary
    var body: some View {
        HStack(spacing: 2) {
            Button(action: library.toggleMute) {
                Image(systemName: library.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .frame(width: 34, height: 38).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel(library.volume == 0 ? "取消静音" : "静音")
            Slider(value: Binding(get: { library.volume }, set: library.setVolume), in: 0...1)
                .controlSize(.small).frame(minWidth: 80, maxWidth: 112).accessibilityLabel("应用音量")
        }
    }
}

struct SeekBar: View {
    @ObservedObject var library: MusicLibrary
    var immersive = false

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.25, paused: !library.playing)) { _ in
            PlaybackSlider(elapsed: library.elapsed, length: library.duration, immersive: immersive, seek: library.seek)
        }
    }
}

struct VideoSeekBar: View {
    @ObservedObject var progress: MusicLibrary.VideoProgress
    var immersive = false

    var body: some View {
        let session = progress.session
        PlaybackSlider(elapsed: progress.elapsed, length: progress.duration, immersive: immersive) { target in
            guard session == progress.session else { return }
            progress.seek(to: target)
        }.id(session)
    }
}

private struct PlaybackSlider: View {
    let elapsed: Double
    let length: Double
    let immersive: Bool
    let seek: (Double) -> Void
    @MuseState private var dragging: Double?

    private func time(_ seconds: Double) -> String {
        let value = Int(max(0, seconds))
        return String(format: "%ld:%02ld", value / 60, value % 60)
    }

    var body: some View {
        let value = min(dragging ?? elapsed, length)
        HStack(spacing: 10) {
            Text(time(value))
            Slider(value: Binding(get: { value }, set: { dragging = $0 }), in: 0...max(0.01, length)) { active in
                if !active, let target = dragging {
                    seek(min(target, length))
                    dragging = nil
                }
            }.controlSize(.small).disabled(length <= 0).accessibilityLabel("播放进度")
            Text(length > 0 ? time(length) : "--:--")
        }.font(.caption.monospacedDigit()).foregroundStyle(immersive ? Color.white.opacity(0.85) : .secondary)
    }
}

struct QueueView: View {
    @ObservedObject var library: MusicLibrary
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(library.queue.tracks) { track in
                        let active = library.queue.currentID == track.id
                        HStack {
                            Button {
                                if active { library.toggle() } else { library.choose(track) }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: active && library.playing ? "waveform" : "music.note").frame(width: 22)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(track.title).font(.headline).lineLimit(1)
                                        Text(track.link == nil ? track.artist : "B 站 · " + track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain).foregroundStyle(active ? Color.accentColor : .primary)
                            if !active {
                                Button { library.enqueueNext(track) } label: { Image(systemName: "text.insert").frame(width: 30, height: 36) }
                                    .help("下一首播放").accessibilityLabel("下一首播放")
                                Button { library.removeFromQueue(track.id) } label: { Image(systemName: "minus.circle").frame(width: 30, height: 36) }
                                    .help("从队列移除").accessibilityLabel("从队列移除")
                            }
                        }.buttonStyle(.borderless)
                    }.onMove(perform: library.moveQueue)
                } header: {
                    Text("\(library.queue.shuffled ? "随机 · " : "")\(library.queue.repeatMode.rawValue) · \(library.queue.tracks.count) 首歌曲")
                } footer: { Text("队列调整不会改变歌单或删除文件。") }
            }
            .navigationTitle("播放队列")
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .primaryAction) { EditButton() }
                #endif
                ToolbarItem(placement: .cancellationAction) {
                    Button("只留当前歌曲", action: library.clearOthers).disabled(library.queue.tracks.count <= 1)
                }
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(width: 470, height: 520)
        #endif
    }
}
