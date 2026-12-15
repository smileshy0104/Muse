import SwiftUI
import WebKit

struct VideoDock: View {
    @ObservedObject var library: MusicLibrary
    let track: Track
    var phoneLayout = false
    @MuseState private var width: CGFloat = 390
    @Environment(\.openURL) private var openURL
    @MuseState private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @MuseState private var showingQueue = false
    @AppStorage("videoAutoplay") private var autoplay = true
    @AppStorage("videoContinuous") private var continuous = true

    var body: some View {
        let session = library.videoSession
        let rows = library.videoRows
        let index = rows.firstIndex { $0.id == track.id } ?? 0
        let landscapePhone = phoneLayout && width >= 520
        let stacked = !landscapePhone && (width < 540 || expanded)
        let limit: CGFloat = phoneLayout ? (landscapePhone ? 180 : 288) : (stacked ? 448 : 256)
        let playerWidth = max(1, min(width - 44, limit))
        let artist = track.artist == "B 站" || track.artist.isEmpty ? nil : track.artist
        let details = [artist, "B 站", track.positionLabel, "\(index + 1) / \(rows.count)"].compactMap { $0 }
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 18))
        layout {
            EmbeddedVideo(track: track, started: {
                library.videoStarted(track, session: session)
            }, ended: {
                library.videoEnded(session: session, continuous: autoplay && continuous)
            })
                .id(session).frame(width: playerWidth, height: playerWidth * 9 / 16)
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
                HStack(spacing: 1) {
                    key("backward.fill", "上一首") { select(index - 1) }.disabled(index == 0)
                    key("forward.fill", "下一首") { select(index + 1) }.disabled(index + 1 >= rows.count)
                    key("list.bullet", "视频队列") { showingQueue = true }
                    Spacer(minLength: 0)
                    key(track.liked ? "heart.fill" : "heart", track.liked ? "取消喜欢" : "喜欢") { library.favorite(track) }
                        .foregroundStyle(track.liked ? Color.muse : .primary)
                    if width >= 540 && !phoneLayout {
                        key(expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", expanded ? "缩小" : "放大") { expanded.toggle() }
                    }
                    key("arrow.up.right.square", "打开原视频") {
                        if let url = track.link { library.closeVideo(); openURL(url) }
                    }
                }
                if !stacked && !phoneLayout {
                    if rows.indices.contains(index + 1) {
                        Button { select(index + 1) } label: {
                            Label("下一首 · \(rows[index + 1].title)", systemImage: "forward.end.fill")
                                .lineLimit(1).font(.callout)
                        }.buttonStyle(.borderless).help("手动切换至下一首视频")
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
                        library.openVideo(item, in: rows)
                        showingQueue = false
                    } label: {
                        HStack {
                            if item.id == track.id { Image(systemName: "waveform").foregroundStyle(.tint) }
                            Text(item.title).lineLimit(1)
                            Spacer()
                            Text(item.positionLabel ?? "").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }.navigationTitle(autoplay && continuous ? "视频队列 · 连续播放" : "视频队列 · 手动切换")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("重新加载当前视频") { showingQueue = false; select(index) }
                        }
                        ToolbarItem(placement: .confirmationAction) { Button("完成") { showingQueue = false } }
                    }
            }
            #if os(macOS)
            .frame(width: 440, height: 460)
            #endif
        }
    }

    private func select(_ index: Int) {
        guard library.videoRows.indices.contains(index) else { return }
        library.openVideo(library.videoRows[index], in: library.videoRows)
    }

    private func key(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 16, weight: .medium))
                .frame(width: phoneLayout ? 44 : 40, height: phoneLayout ? 44 : 40).contentShape(Rectangle())
        }.buttonStyle(.plain).help(label).accessibilityLabel(label)
    }
}

private struct EmbeddedVideo: View {
    let track: Track
    let started: () -> Void
    let ended: () -> Void
    @MuseState private var url: URL?
    @MuseState private var failed = false
    @MuseState private var retry = 0
    @AppStorage("videoAutoplay") private var autoplay = true
    @AppStorage("videoDanmaku") private var danmaku = false

    var body: some View {
        ZStack {
            Color.black
            if failed {
                VStack(spacing: 10) {
                    Text("无法加载，请检查网络或更换链接").font(.caption).foregroundStyle(.white)
                    Button("重新加载") { url = nil; failed = false; retry += 1 }.buttonStyle(.borderedProminent)
                }
            } else if let url {
                OfficialPlayer(url: url, failed: $failed, started: started, ended: ended).id(retry)
            } else { ProgressView().tint(.white).accessibilityLabel("正在准备播放") }
        }.task(id: retry) {
            do {
                let target = try await track.playerURL(autoplay: autoplay, danmaku: danmaku)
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
    @Binding var failed: Bool
    let started: () -> Void
    let ended: () -> Void

    private static let eventScript = """
    (() => {
        let active = null;
        const report = name => window.webkit.messageHandlers.museMedia.postMessage(name);
        document.addEventListener('playing', event => {
            const video = event.target;
            if (!event.isTrusted || !(video instanceof HTMLVideoElement) || video === active) return;
            active = video;
            report('playing');
        }, true);
        document.addEventListener('ended', event => {
            const video = event.target;
            if (!event.isTrusted || video !== active || !video.ended || video.error || video.loop) return;
            active = null;
            report('ended');
        }, true);
    })();
    """

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let failed: Binding<Bool>
        let started: () -> Void
        let ended: () -> Void
        var disposed = false

        init(_ player: OfficialPlayer) {
            failed = player.$failed
            started = player.started
            ended = player.ended
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            let frame = message.frameInfo
            guard !disposed, !failed.wrappedValue, frame.isMainFrame,
                  frame.securityOrigin.protocol == "https", frame.securityOrigin.host == "player.bilibili.com",
                  let event = message.body as? String else { return }
            if event == "playing" { started() }
            if event == "ended" { ended() }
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
        controller.addUserScript(WKUserScript(source: Self.eventScript, injectionTime: .atDocumentStart,
                                             forMainFrameOnly: true, in: .defaultClient))
        if URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: {
            $0.name == "autoplay" && $0.value == "1"
        }) == true { config.mediaTypesRequiringUserActionForPlayback = [] }
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif
        let view = WKWebView(frame: .zero, configuration: config)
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
