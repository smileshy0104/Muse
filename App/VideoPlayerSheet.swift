import SwiftUI
import WebKit

struct VideoSelection: Identifiable {
    let id: UUID
    let rows: [Track]
}

struct VideoPlayerSheet: View {
    let selection: VideoSelection
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @MuseState private var selected: UUID?

    private var index: Int { selection.rows.firstIndex { $0.id == (selected ?? selection.id) } ?? 0 }
    private func show(_ row: Int) {
        guard selection.rows.indices.contains(row) else { return }
        selected = selection.rows[row].id
    }

    var body: some View {
        let track = selection.rows[index]
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                EmbeddedVideo(track: track).id(track.id)
                HStack {
                    Text(track.title).font(.headline).lineLimit(1)
                    Spacer()
                    Button { show(index - 1) } label: { Image(systemName: "backward.fill") }
                        .disabled(index == 0).accessibilityLabel("上一首视频")
                    Button { show(index + 1) } label: { Image(systemName: "forward.fill") }
                        .disabled(index + 1 >= selection.rows.count).accessibilityLabel("下一首视频")
                }
                Text("播放和进度由 B 站控制。若未自动播放，请点视频内的播放键。到达下一首时请手动切换。")
                    .font(.caption).foregroundStyle(.secondary)
                List {
                    ForEach(Array(selection.rows.enumerated()), id: \.element.id) { position, row in
                        Button { show(position) } label: {
                            HStack {
                                if position == index { Image(systemName: "play.circle.fill") }
                                Text(row.title).lineLimit(1)
                                Spacer()
                                Text(row.positionLabel ?? "").monospacedDigit().font(.caption)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).foregroundStyle(position == index ? Color.accentColor : .primary)
                    }
                }.listStyle(.plain)
            }.padding(.horizontal, 16).padding(.top, 8)
            .navigationTitle("B 站播放")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .automatic) {
                    Button("打开原视频", systemImage: "arrow.up.right.square") {
                        if let link = track.link { dismiss(); openURL(link) }
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 580, idealWidth: 730, minHeight: 610, idealHeight: 740)
        #endif
    }
}

// A separate identity per track cancels in-flight short-link resolution on skip or dismissal.
private struct EmbeddedVideo: View {
    let track: Track
    @MuseState private var url: URL?
    @MuseState private var failed = false
    @MuseState private var retry = 0

    var body: some View {
        Group {
            if failed {
                ContentUnavailableView {
                    Label("暂时无法在 Muse 中播放", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(url == nil ? "请检查网络，或在编辑歌曲中换用完整的 B 站视频链接。" : "请检查网络后重试。")
                } actions: {
                    Button("重新加载") { url = nil; failed = false; retry += 1 }
                }
            } else if let url {
                OfficialPlayer(url: url, failed: $failed)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .background(.black).clipShape(RoundedRectangle(cornerRadius: 14))
            } else {
                ProgressView("正在准备播放…").frame(maxWidth: .infinity, minHeight: 150)
            }
        }.task(id: retry) {
            do {
                let target = try await track.playerURL()
                try Task.checkCancellation()
                url = target
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

#if os(macOS)
private typealias PlatformWebView = NSViewRepresentable
#else
private typealias PlatformWebView = UIViewRepresentable
#endif

/// The official external player owns its media controls. No script injection or stream extraction.
private struct OfficialPlayer: PlatformWebView {
    let url: URL
    @Binding var failed: Bool

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        let failed: Binding<Bool>
        init(_ failed: Binding<Bool>) { self.failed = failed }

        func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let target = action.request.url
            if action.targetFrame?.isMainFrame == false || (target?.scheme == "https" && target?.host == "player.bilibili.com") {
                decisionHandler(.allow)
            } else { decisionHandler(.cancel) }
        }

        func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { failed.wrappedValue = true }
        }
        func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { failed.wrappedValue = true }
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { failed.wrappedValue = true }
    }

    func makeCoordinator() -> Coordinator { Coordinator($failed) }

    private func makePlayer(_ context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: url, timeoutInterval: 15))
        return view
    }

    private static func stop(_ view: WKWebView) {
        view.navigationDelegate = nil
        view.stopLoading()
        view.pauseAllMediaPlayback(completionHandler: nil)
    }

    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView { makePlayer(context) }
    func updateNSView(_ view: WKWebView, context: Context) {}
    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) { stop(view) }
    #else
    func makeUIView(context: Context) -> WKWebView { makePlayer(context) }
    func updateUIView(_ view: WKWebView, context: Context) {}
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) { stop(view) }
    #endif
}
