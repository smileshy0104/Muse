import SwiftUI
import WebKit

struct VideoDock: View {
    @ObservedObject var library: MusicLibrary
    let track: Track
    var phoneLayout = false
    @MuseState private var width: CGFloat = 390
    @MuseState private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @MuseState private var showingQueue = false
    @AppStorage("videoAutoplay") private var autoplay = true
    @AppStorage("videoContinuous") private var continuous = true

    var body: some View {
        let progress = library.videoProgress
        let rows = library.videoRows
        let index = rows.firstIndex { $0.id == track.id } ?? 0
        let landscapePhone = phoneLayout && width >= 520
        let stacked = !landscapePhone && (width < 620 || expanded)
        let limit: CGFloat = phoneLayout ? (landscapePhone ? 180 : 288) : (stacked ? 448 : 256)
        let playerWidth = max(1, min(width - 44, limit))
        let artist = track.artist == "B 站" || track.artist.isEmpty ? nil : track.artist
        let details = [artist, "B 站", track.positionLabel, "\(index + 1) / \(rows.count)"].compactMap { $0 }
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 18))
        layout {
            EmbeddedVideo(track: track, progress: progress, audio: library.initialVideoAudio, requestPlay: library.videoPlayRequested,
                          audioChanged: { audio in
                library.videoAudioChanged(audio, session: progress.session)
            }, started: {
                if let current = library.video { library.videoStarted(current, session: progress.session) }
            }, ended: { audio in
                library.videoEnded(session: progress.session, continuous: autoplay && continuous, audio: audio)
            }, retry: library.reloadVideo)
                .id(ObjectIdentifier(progress)).frame(width: playerWidth, height: playerWidth * 9 / 16)
                .clipShape(RoundedRectangle(cornerRadius: 14))
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.title).font(.headline).lineLimit(1)
                        Text(details.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    key("xmark.circle.fill", "关闭视频", library.closeVideo)
                }
                VideoSeekBar(progress: progress)
                HStack(spacing: 1) {
                    key("backward.fill", "上一首") { library.stepVideo(forward: false) }.disabled(index == 0)
                    VideoPlayButton(progress: progress, retry: library.reloadVideo)
                    key("forward.fill", "下一首") { library.stepVideo(forward: true) }.disabled(index + 1 >= rows.count)
                    key("list.bullet", "视频队列") { showingQueue = true }
                    modeMenu(compact: width < 750)
                    Spacer(minLength: 0)
                    key(track.liked ? "heart.fill" : "heart", track.liked ? "取消喜欢" : "喜欢") { library.favorite(track) }
                        .foregroundStyle(track.liked ? Color.muse : .primary)
                    if width >= 620 && !phoneLayout {
                        key(expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", expanded ? "缩小" : "放大") { expanded.toggle() }
                    }
                }
                if !stacked && !phoneLayout {
                    if !autoplay || !continuous {
                        Button("开启自动连播", systemImage: "play.circle") { autoplay = true; continuous = true }
                            .buttonStyle(.borderless)
                    } else if let next = library.nextVideo {
                        let repeating = next.id == track.id
                        Button { library.playVideo(next.id) } label: {
                            Label((repeating ? "再次播放 · " : "下一首 · ") + next.title,
                                  systemImage: repeating ? "repeat.1" : "forward.end.fill")
                                .lineLimit(1).font(.callout)
                        }.buttonStyle(.borderless).help(repeating ? "从头播放当前曲目" : "切换至下一首视频")
                    } else {
                        Text("已到队列末尾")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.padding(.horizontal, 4)
        }
        .padding(phoneLayout ? 6 : 10).playerGlass().padding(.horizontal, 12).padding(.vertical, phoneLayout ? 0 : 12)
        .animation(reduceMotion ? nil : .smooth(duration: 0.32), value: expanded)
        .frame(maxWidth: .infinity)
        .background {
            GeometryReader { proxy in
                Color.clear.onChange(of: proxy.size.width, initial: true) { _, value in width = value }
            }
        }
        .sheet(isPresented: $showingQueue) {
            NavigationStack {
                List(rows) { item in
                    Button {
                        library.playVideo(item.id)
                        showingQueue = false
                    } label: {
                        HStack {
                            if item.id == track.id { Image(systemName: "waveform").foregroundStyle(.tint) }
                            Text(item.title).lineLimit(1)
                            Spacer()
                            Text(item.positionLabel ?? "").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }.navigationTitle("视频队列 · " + (autoplay && continuous ? library.videoMode.title : "手动切换"))
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("重新加载当前视频") { showingQueue = false; library.reloadVideo() }
                        }
                        ToolbarItem(placement: .confirmationAction) { Button("完成") { showingQueue = false } }
                    }
            }
            #if os(macOS)
            .frame(width: 440, height: 460)
            #endif
        }
    }

    private func modeMenu(compact: Bool) -> some View {
        let mode = library.videoMode
        return Menu {
            Picker("播放模式", selection: Binding(get: { library.videoMode }, set: library.setVideoMode)) {
                ForEach(MusicLibrary.VideoMode.allCases, id: \.self) { option in
                    Label(option.title, systemImage: option.symbol).tag(option)
                }
            }.pickerStyle(.inline)
            Divider()
            Toggle("自动连播", isOn: Binding(get: { autoplay && continuous }, set: { enabled in
                if enabled { autoplay = true }
                continuous = enabled
            }))
        } label: {
            HStack(spacing: 6) {
                Image(systemName: mode.symbol).font(.system(size: 16, weight: .medium))
                if !compact {
                    Text(mode.title).font(.callout.weight(.medium))
                    Image(systemName: "chevron.down").font(.caption2)
                }
            }
            .foregroundStyle(autoplay && continuous ? Color.muse : .secondary)
            .padding(.horizontal, compact ? 0 : 10).frame(minWidth: 40, minHeight: phoneLayout ? 44 : 34)
            .background(Color.muse.opacity(autoplay && continuous ? 0.09 : 0), in: Capsule())
            .contentShape(Rectangle())
        }
        #if os(macOS)
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        #endif
        .fixedSize().accessibilityLabel("播放模式").accessibilityValue(mode.title)
        .help("播放模式：\(mode.title) · \(autoplay && continuous ? "自动连播" : "手动切换")")
    }

    private func key(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 16, weight: .medium))
                .frame(width: phoneLayout ? 44 : 40, height: phoneLayout ? 44 : 40).contentShape(Rectangle())
        }.buttonStyle(.plain).help(label).accessibilityLabel(label)
    }
}

struct VideoPlayButton: View {
    @ObservedObject var progress: MusicLibrary.VideoProgress
    let retry: () -> Void

    private var action: (icon: String, label: String) {
        switch progress.state {
        case .loading: return ("hourglass", "加载中")
        case .playing: return ("pause.fill", "暂停")
        case .buffering: return ("pause.fill", "缓冲中，点击暂停")
        case .paused: return ("play.fill", "播放")
        case .ended: return ("arrow.counterclockwise", "重新播放")
        case .failed: return ("arrow.clockwise", "播放失败，点击重试")
        }
    }

    var body: some View {
        Button {
            if progress.state == .failed { retry() }
            else { progress.toggle?() }
        } label: {
            ZStack {
                Circle().fill(.primary).frame(width: 36, height: 36)
                Image(systemName: action.icon).font(.system(size: 16, weight: .bold))
                    .blendMode(.destinationOut)
            }.compositingGroup().frame(width: 40, height: 40).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(progress.state == .loading)
            .help(action.label).accessibilityLabel(action.label)
            .overlay {
                if progress.state == .buffering {
                    ProgressView().controlSize(.small).offset(x: 17, y: -14).allowsHitTesting(false)
                }
            }
            .task(id: progress.state) {
                guard progress.state == .loading || progress.state == .buffering else { return }
                let session = progress.session
                do { try await Task.sleep(for: .seconds(18)) } catch { return }
                if progress.session == session && (progress.state == .loading || progress.state == .buffering) {
                    progress.state = .failed
                }
            }
    }
}

private struct EmbeddedVideo: View {
    let track: Track
    let progress: MusicLibrary.VideoProgress
    let audio: MusicLibrary.VideoAudio?
    let requestPlay: Bool
    let audioChanged: (MusicLibrary.VideoAudio) -> Void
    let started: () -> Void
    let ended: (MusicLibrary.VideoAudio) -> Void
    @MuseState private var url: URL?
    @MuseState private var failed = false
    let retry: () -> Void
    @AppStorage("videoAutoplay") private var autoplay = true
    @AppStorage("videoDanmaku") private var danmaku = false

    private var chapterEnd: Int? {
        guard case let .video(_, start, end?) = track.source, end > start else { return nil }
        return end
    }

    var body: some View {
        ZStack {
            Color.black
            if failed {
                VStack(spacing: 10) {
                    Text("无法加载，请检查网络或更换链接").font(.caption).foregroundStyle(.white)
                    Button("重新加载", action: retry).buttonStyle(.borderedProminent)
                }
            } else if let url {
                OfficialPlayer(url: url, chapterEnd: chapterEnd, progress: progress, audio: audio,
                               requestPlay: requestPlay || (autoplay && audio != nil),
                               audioChanged: audioChanged, failed: $failed,
                               started: started, ended: ended)
            } else { ProgressView().tint(.white).accessibilityLabel("正在准备播放") }
        }.onChange(of: failed) { _, failed in
            if failed {
                progress.state = .failed
                progress.disconnect()
                progress.update(elapsed: 0, duration: 0)
            }
        }.task {
            do {
                let target = try await track.playerURL(autoplay: requestPlay || autoplay, danmaku: danmaku,
                                                       muted: audio?.startsMuted ?? (requestPlay ? false : nil))
                try Task.checkCancellation()
                url = target
            } catch { if !Task.isCancelled { failed = true } }
        }
    }
}

#if os(macOS)
private typealias PlatformWebView = NSViewRepresentable
#else
private typealias PlatformWebView = UIViewRepresentable
#endif

/// Observe native media events in an isolated world. The visible official player
/// still owns playback; no stream URL, cookies or page content cross the bridge.
private struct OfficialPlayer: PlatformWebView {
    let url: URL
    let chapterEnd: Int?
    let progress: MusicLibrary.VideoProgress
    let audio: MusicLibrary.VideoAudio?
    let requestPlay: Bool
    let audioChanged: (MusicLibrary.VideoAudio) -> Void
    @Binding var failed: Bool
    let started: () -> Void
    let ended: (MusicLibrary.VideoAudio) -> Void

    private var eventScript: String {
        let initial = audio.map { "{ muted: \($0.muted), volume: \($0.volume) }" } ?? "null"
        let start = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "t" })?.value.flatMap(Int.init) ?? 0
        return """
    (() => {
        if (location.origin !== 'https://player.bilibili.com') return;
        let active = null;
        let start = \(start);
        let chapterEnd = \(chapterEnd.map(String.init) ?? "null");
        let boundarySent = false;
        let session = "\(progress.session.uuidString)";
        const report = message => window.webkit.messageHandlers.museMedia.postMessage({ ...message, session });
        const reportAudio = (video, event) => report({ event, muted: video.muted, volume: video.volume });
        // Keep the UI timeline relative to the selected chapter, including resolved short links.
        let timeline = null;
        const lengthOf = video => {
            const end = Math.min(chapterEnd ?? Infinity, video.duration);
            return Number.isFinite(end) ? Math.max(0, end - start) : 0;
        };
        const updateProgress = event => {
            const video = event.target;
            if (!event.isTrusted || !(video instanceof HTMLVideoElement)) return;
            if (active && active !== video && active.isConnected) return;
            if (video.seeking) return;
            timeline = video;
            report({ event: 'progress', elapsed: video.currentTime - start, duration: lengthOf(video) });
        };
        for (const name of ['loadedmetadata', 'durationchange', 'timeupdate', 'seeked', 'pause', 'emptied']) {
            document.addEventListener(name, updateProgress, true);
        }
        window.museSeek = (seconds, request, token) => {
            const video = timeline;
            if (session !== token || !video?.isConnected || !Number.isFinite(seconds)) return false;
            const duration = lengthOf(video);
            if (duration <= 0) return false;
            // Keep a drag to the right edge inside this song, even when paused.
            boundarySent = false;
            const target = Math.max(0, Math.min(seconds, duration - 0.05));
            video.currentTime = start + target;
            // Acknowledge in order with progress messages, even if playback is paused.
            report({ event: 'progress', elapsed: target, duration, seekRequest: request });
            return true;
        };
        const play = video => {
            const selection = session;
            video.play().catch(error => {
                if (session === selection && error.name !== 'AbortError') report({ event: 'blocked' });
            });
        };
        window.museToggle = () => {
            const video = timeline;
            if (!video?.isConnected) return;
            if (!video.paused) { video.pause(); return; }
            requested = false;
            if (boundarySent || video.ended || video.currentTime < start) {
                boundarySent = false;
                video.currentTime = start;
            }
            play(video);
        };
        window.museAudio = (muted, volume) => {
            if (!timeline?.isConnected) return;
            initial = null;
            timeline.volume = volume;
            timeline.muted = muted;
        };
        window.museChapter = (offset, end, token) => {
            const video = timeline;
            if (!video?.isConnected || offset >= video.duration) {
                video?.pause();
                return false;
            }
            session = token;
            start = offset;
            chapterEnd = end;
            boundarySent = false;
            requested = false;
            initial = null;
            video.pause();
            video.currentTime = start;
            play(video);
            return true;
        };
        // A hidden player may start muted even when the URL requests sound.
        // Hand off the previous settings only during startup, never after user input.
        let initial = \(initial);
        let requested = \(requestPlay);
        if (initial || requested) {
            let pendingVideo = null;
            const cancel = event => {
                if (!event.isTrusted) return;
                initial = null;
                requested = false;
                pendingVideo = null;
            };
            // Only the native response to a manual skip may start this exact element.
            if (requested) window.musePlaySelection = () => {
                const video = pendingVideo;
                pendingVideo = null;
                if (requested && video?.isConnected && video.paused && !video.ended) {
                    play(video);
                }
            };
            document.addEventListener('pointerdown', cancel, true);
            document.addEventListener('keydown', cancel, true);
            const restore = event => {
                const video = event.target;
                if (!event.isTrusted || !(video instanceof HTMLVideoElement)) return;
                if (!initial && !requested) return;
                // Some devices only allow system volume controls.
                if (initial) {
                    try { video.volume = initial.volume; } catch {}
                    video.muted = initial.muted || (initial.volume === 0 && video.volume > 0);
                } else if (requested) {
                    video.muted = false;
                }
                if (event.type === 'playing') cancel(event);
                if (requested && event.type === 'canplay' && video.paused && !video.ended) {
                    pendingVideo = video;
                    report({ event: 'ready' });
                }
            };
            document.addEventListener('loadedmetadata', restore, true);
            document.addEventListener('canplay', restore, true);
            document.addEventListener('play', restore, true);
            document.addEventListener('playing', restore, true);
        }
        for (const name of ['pause', 'waiting', 'canplay', 'error']) {
            document.addEventListener(name, event => {
                const video = event.target;
                if (!event.isTrusted || !(video instanceof HTMLVideoElement)) return;
                if (timeline && video !== timeline) return;
                if (boundarySent || video.ended || video.seeking) return;
                if (name === 'error') report({ event: 'error' });
                else if (video.paused) reportAudio(video, 'paused');
                else if (name === 'waiting') report({ event: 'waiting' });
            }, true);
        }
        document.addEventListener('playing', event => {
            const video = event.target;
            if (!event.isTrusted || !(video instanceof HTMLVideoElement)) return;
            if (boundarySent) {
                boundarySent = false;
                if (video.currentTime >= chapterEnd) video.currentTime = start;
            }
            active = video;
            updateProgress(event);
            reportAudio(video, 'playing');
        }, true);
        document.addEventListener('volumechange', event => {
            if (event.isTrusted && event.target === timeline) reportAudio(timeline, 'volume');
        }, true);
        document.addEventListener('timeupdate', event => {
            const video = event.target;
            if (chapterEnd === null || !event.isTrusted || video !== active || video.paused || video.seeking ||
                video.error || video.readyState < 2) return;
            if (video.currentTime < chapterEnd) { boundarySent = false; return; }
            if (boundarySent) return;
            boundarySent = true;
            video.pause();
            if (video.currentTime > chapterEnd) video.currentTime = chapterEnd;
            reportAudio(video, 'ended');
        }, true);
        document.addEventListener('ended', event => {
            const video = event.target;
            if (boundarySent || !event.isTrusted || video !== active || !video.ended || video.error || video.loop) return;
            active = null;
            reportAudio(video, 'ended');
        }, true);
    })();
    """
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let failed: Binding<Bool>
        let progress: MusicLibrary.VideoProgress
        let audioChanged: (MusicLibrary.VideoAudio) -> Void
        let started: () -> Void
        let ended: (MusicLibrary.VideoAudio) -> Void
        private var pendingPlay: Bool
        var disposed = false

        init(_ player: OfficialPlayer) {
            failed = player.$failed
            progress = player.progress
            audioChanged = player.audioChanged
            pendingPlay = player.requestPlay
            started = player.started
            ended = player.ended
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            let frame = message.frameInfo
            guard !disposed, !failed.wrappedValue, frame.isMainFrame,
                  frame.securityOrigin.protocol == "https", frame.securityOrigin.host == "player.bilibili.com" else { return }
            guard let event = message.body as? [String: Any], let kind = event["event"] as? String,
                  event["session"] as? String == progress.session.uuidString else { return }
            // A background page's own autoplay can be denied even with autoplay=1.
            if pendingPlay, kind == "ready", let view = message.webView {
                pendingPlay = false
                view.evaluateJavaScript("window.musePlaySelection?.()", in: frame, in: .defaultClient)
                return
            }
            switch kind {
            case "waiting": progress.state = .buffering; return
            case "blocked", "error": progress.state = .failed; return
            default: break
            }
            if kind == "progress" {
                guard let elapsed = event["elapsed"] as? Double, let duration = event["duration"] as? Double else { return }
                let request = (event["seekRequest"] as? String).flatMap(UUID.init(uuidString:))
                progress.update(elapsed: elapsed, duration: duration, request: request)
                return
            }
            guard let muted = event["muted"] as? Bool, let volume = event["volume"] as? Double,
                  let audio = MusicLibrary.VideoAudio(muted: muted, volume: volume) else { return }
            switch kind {
            case "playing":
                pendingPlay = false
                audioChanged(audio)
                started()
            case "paused":
                progress.state = .paused
                audioChanged(audio)
            case "volume": audioChanged(audio)
            case "ended": ended(audio)
            default: break
            }
        }

        func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let target = action.request.url
            if action.targetFrame?.isMainFrame == false || (target?.scheme == "https" && target?.host == "player.bilibili.com") {
                decisionHandler(.allow)
            } else { decisionHandler(.cancel) }
        }

        func webView(_ view: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if response.isForMainFrame, let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
                decisionHandler(.cancel)
                failed.wrappedValue = true
            } else { decisionHandler(.allow) }
        }

        func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { failed.wrappedValue = true }
        }
        func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { failed.wrappedValue = true }
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { failed.wrappedValue = true }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    private func makePlayer(_ context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let controller = config.userContentController
        controller.add(context.coordinator, contentWorld: .defaultClient, name: "museMedia")
        controller.addUserScript(WKUserScript(source: eventScript, injectionTime: .atDocumentStart,
                                             forMainFrameOnly: true, in: .defaultClient))
        if URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: {
            $0.name == "autoplay" && $0.value == "1"
        }) == true { config.mediaTypesRequiringUserActionForPlayback = [] }
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif
        let view = WKWebView(frame: .zero, configuration: config)
        progress.sendSeek = { [weak view, weak progress] seconds, request in
            guard let progress else { return }
            guard let view else { progress.seekFailed(request); return }
            let arguments: [String: Any] = ["seconds": seconds, "request": request.uuidString, "token": progress.session.uuidString]
            view.callAsyncJavaScript("return window.museSeek?.(seconds, request, token)", arguments: arguments,
                                     in: nil, in: .defaultClient) { [weak progress] result in
                if (try? result.get() as? Bool) != true { progress?.seekFailed(request) }
            }
        }
        progress.toggle = { [weak view] in
            view?.evaluateJavaScript("window.museToggle?.()", in: nil, in: .defaultClient)
        }
        progress.setAudio = { [weak view] audio in
            view?.callAsyncJavaScript("window.museAudio?.(muted, volume)",
                arguments: ["muted": audio.muted, "volume": audio.volume], in: nil, in: .defaultClient, completionHandler: nil)
        }
        progress.changeChapter = { [weak view, weak progress] start, end, session in
            let arguments: [String: Any] = ["offset": start, "end": end as Any? ?? NSNull(), "token": session.uuidString]
            view?.callAsyncJavaScript("return window.museChapter?.(offset, end, token)", arguments: arguments,
                                      in: nil, in: .defaultClient) { result in
                guard let progress, progress.session == session else { return }
                if (try? result.get() as? Bool) != true { progress.state = .failed }
            }
        }
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: url, timeoutInterval: 15))
        return view
    }

    private static func stop(_ view: WKWebView, _ coordinator: Coordinator) {
        coordinator.disposed = true
        view.configuration.userContentController.removeScriptMessageHandler(forName: "museMedia", contentWorld: .defaultClient)
        view.navigationDelegate = nil
        view.stopLoading()
        // A page may resume after pauseAllMediaPlayback. Suspend it until the
        // empty document replaces the player, even if SwiftUI retains the view.
        view.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        view.loadHTMLString("<html></html>", baseURL: nil)
    }

    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView { makePlayer(context) }
    func updateNSView(_ view: WKWebView, context: Context) {}
    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) { stop(view, coordinator) }
    #else
    func makeUIView(context: Context) -> WKWebView { makePlayer(context) }
    func updateUIView(_ view: WKWebView, context: Context) {}
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) { stop(view, coordinator) }
    #endif
}
