#if os(macOS)
import SwiftUI

// The top of this window belongs in the camera housing strip, above the visible frame.
private final class NotchPanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@MainActor
private final class NotchLayout: ObservableObject {
    @Published var expanded = false
    @Published var camera = CGSize.zero
    static let width: CGFloat = 396
    static let controlsHeight: CGFloat = 148
}

@MainActor
final class NotchPlayer: NSObject {
    private let panel = NotchPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered, defer: true)
    private let layout = NotchLayout()
    private var notch = NSRect.zero
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var pending: Task<Void, Never>?

    init(library: MusicLibrary, showLibrary: @escaping () -> Void) {
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let host = NSHostingView(rootView: NotchControls(library: library, layout: layout) { [weak self] in
            self?.collapse()
            showLibrary()
        })
        host.sizingOptions = []
        panel.contentView = host
        NotificationCenter.default.addObserver(self, selector: #selector(updateScreen),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        updateScreen()
    }

    private func collapse() {
        pending?.cancel()
        pending = nil
        layout.expanded = false
        panel.ignoresMouseEvents = true
    }

    @objc private func updateScreen() {
        collapse()
        panel.orderOut(nil)
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        localMonitor = nil
        globalMonitor = nil
        guard let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }),
              let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea,
              right.minX > left.maxX else { return }
        notch = NSRect(x: left.maxX, y: left.minY, width: right.minX - left.maxX, height: left.height)
        layout.camera = notch.size
        let height = notch.height + NotchLayout.controlsHeight
        panel.setFrame(NSRect(x: notch.midX - NotchLayout.width / 2, y: notch.maxY - height,
                              width: NotchLayout.width, height: height), display: false)
        panel.orderFrontRegardless()
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseUp]) { [weak self] event in
            self?.pointerMoved()
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            self?.pointerMoved()
        }
    }

    private func pointerMoved() {
        let point = NSEvent.mouseLocation
        let overNotch = (notch.minX...notch.maxX).contains(point.x)
            && (notch.minY...notch.maxY).contains(point.y)
        let inside = overNotch || (layout.expanded && panel.frame.contains(point))
        if inside == layout.expanded {
            pending?.cancel()
            pending = nil
            return
        }
        guard pending == nil else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(inside ? 180 : 320))
            guard !Task.isCancelled, let self else { return }
            pending = nil
            panel.ignoresMouseEvents = !inside
            layout.expanded = inside
        }
    }
}

private struct NotchOutline: Shape {
    func path(in rect: CGRect) -> Path {
        let lip = min(12, rect.height / 5)
        let corner = min(26, rect.height / 2.5)
        let right = rect.width - lip
        let bottom = rect.height
        var path = Path()
        path.move(to: .zero)
        path.addQuadCurve(to: CGPoint(x: lip, y: lip), control: CGPoint(x: lip, y: 0))
        path.addLine(to: CGPoint(x: lip, y: bottom - corner))
        path.addQuadCurve(to: CGPoint(x: lip + corner, y: bottom), control: CGPoint(x: lip, y: bottom))
        path.addLine(to: CGPoint(x: right - corner, y: bottom))
        path.addQuadCurve(to: CGPoint(x: right, y: bottom - corner), control: CGPoint(x: right, y: bottom))
        path.addLine(to: CGPoint(x: right, y: lip))
        path.addQuadCurve(to: CGPoint(x: rect.width, y: 0), control: CGPoint(x: right, y: 0))
        path.closeSubpath()
        return path
    }
}

private struct NotchControls: View {
    @ObservedObject var library: MusicLibrary
    @ObservedObject var layout: NotchLayout
    let open: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @MuseState private var preview = false
    @AppStorage("notchAlwaysVisible") private var alwaysVisible = false
    private var track: Track? { library.video ?? library.current }
    private var expanded: Bool { layout.expanded }

    var body: some View {
        let camera = layout.camera
        let compact = (preview || alwaysVisible) && track != nil
        let width = compact ? camera.width + 84 : camera.width
        ZStack(alignment: .top) {
            if expanded {
                controls.padding(.top, camera.height)
                    .frame(width: NotchLayout.width)
                    .transition(.opacity)
            } else if compact, let track {
                HStack(spacing: 0) {
                    PlaylistArt(data: library.art(for: track), size: min(20, camera.height * 0.65), seed: track.id)
                        .frame(width: 32)
                    Color.clear.frame(width: camera.width)
                    PlaybackIndicator(progress: library.videoProgress, localPlaying: library.playing)
                        .frame(width: 32)
                }.frame(height: camera.height)
            }
        }
        .frame(width: expanded ? NotchLayout.width : width,
               height: camera.height + (expanded ? NotchLayout.controlsHeight : 0), alignment: .top)
        .background(.black)
        .clipShape(NotchOutline())
        .opacity(expanded || compact ? 1 : 0)
        .animation(reduceMotion ? nil : .spring(duration: 0.36, bounce: 0.08), value: expanded)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: compact)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .environment(\.colorScheme, .dark)
        .task(id: library.video?.id ?? (library.playing ? library.current?.id : nil)) {
            // Return the menu bar space after each track change.
            preview = library.video != nil || library.playing
            guard preview else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { preview = false }
        }
    }

    private var controls: some View {
        VStack(spacing: 8) {
            if let track {
                HStack(spacing: 12) {
                    Button(action: open) {
                        HStack(spacing: 12) {
                            PlaylistArt(data: library.art(for: track), size: 50, seed: track.id)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(track.title).font(.system(size: 15, weight: .semibold))
                                Text(track.artist).foregroundStyle(.secondary)
                            }.lineLimit(1)
                            Spacer(minLength: 0)
                        }.contentShape(Rectangle())
                    }.help("显示 Muse")
                    Button { library.favorite(track) } label: {
                        Image(systemName: track.liked ? "heart.fill" : "heart")
                            .foregroundStyle(track.liked ? Color.muse : .white)
                            .frame(width: 32, height: 32)
                    }.accessibilityLabel(track.liked ? "取消喜欢" : "喜欢")
                }
                if let video = library.video, let index = library.videoRows.firstIndex(where: { $0.id == video.id }) {
                    VideoSeekBar(progress: library.videoProgress, immersive: true).tint(.white)
                    HStack(spacing: 10) {
                        videoButton(forward: false).disabled(index == 0)
                        VideoPlayButton(progress: library.videoProgress, retry: library.reloadVideo)
                        videoButton(forward: true).disabled(index + 1 >= library.videoRows.count)
                        Spacer(minLength: 0)
                        VideoVolume(progress: library.videoProgress)
                    }.frame(height: 42)
                } else {
                    SeekBar(library: library, immersive: true).id(track.id).tint(.white)
                    HStack(spacing: 10) {
                        Transport(library: library, immersive: true)
                        PlayerVolume(library: library).tint(.white)
                    }
                }
            } else {
                Button(action: open) {
                    VStack(spacing: 10) {
                        Prints.mark.resizable().scaledToFit().frame(width: 54, height: 54)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        Label("打开 Muse 资料库", systemImage: "arrow.up.right")
                    }.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
                }
            }
        }
        .buttonStyle(.plain).padding(.horizontal, 32)
        .frame(height: NotchLayout.controlsHeight, alignment: .center)
    }

    private func videoButton(forward: Bool) -> some View {
        Button {
            library.stepVideo(forward: forward)
        } label: {
            Image(systemName: forward ? "forward.fill" : "backward.fill")
                .frame(width: 36, height: 40).contentShape(Rectangle())
        }.accessibilityLabel(forward ? "下一首" : "上一首")
    }
}

private struct PlaybackIndicator: View {
    @ObservedObject var progress: MusicLibrary.VideoProgress
    let localPlaying: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let active = localPlaying || progress.state == .playing
        Image(systemName: active ? "waveform" : "pause.fill")
            .font(.system(size: 14, weight: .medium)).foregroundStyle(Color.muse)
            .symbolEffect(.variableColor.iterative, options: .repeating, isActive: active && !reduceMotion)
    }
}

private struct VideoVolume: View {
    @ObservedObject var progress: MusicLibrary.VideoProgress

    var body: some View {
        let audio = progress.audio
        HStack(spacing: 5) {
            Button {
                let volume = audio.volume > 0 ? audio.volume : 0.5
                if let value = MusicLibrary.VideoAudio(muted: !audio.startsMuted, volume: volume) {
                    progress.setAudio?(value)
                }
            } label: {
                Image(systemName: audio.startsMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .frame(width: 28, height: 38).contentShape(Rectangle())
            }.accessibilityLabel(audio.startsMuted ? "取消静音" : "静音")
            Slider(value: Binding(get: { audio.startsMuted ? 0 : audio.volume }, set: { volume in
                if let value = MusicLibrary.VideoAudio(muted: false, volume: volume) {
                    progress.setAudio?(value)
                }
            }), in: 0...1).frame(width: 102).controlSize(.small).tint(.white).accessibilityLabel("视频音量")
        }.disabled(progress.duration == 0)
    }
}
#endif
