import SwiftUI
import UniformTypeIdentifiers

struct MuseSettings: View {
    @ObservedObject var library: MusicLibrary
    @Environment(\.dismiss) private var dismiss
    @AppStorage("readVideoMetadata") private var online = true
    @AppStorage("readVideoChapters") private var chapters = true
    @AppStorage("videoAutoplay") private var autoplay = true
    @AppStorage("videoDanmaku") private var danmaku = false
    @AppStorage("videoContinuous") private var continuous = true
    @AppStorage("biliSource") private var source = MusicLibrary.BiliSource.preferAudio
    @AppStorage("biliQuality") private var quality = MusicLibrary.BiliQuality.best
    @AppStorage("mixedPlayback") private var mixedPlayback = false
    @AppStorage("animateArtwork") private var animateArtwork = true
    #if os(macOS)
    @MuseState private var choosingFolder = false
    @AppStorage("desktopLyrics") private var desktopLyrics = false
    @AppStorage("desktopLyricsSize") private var lyricsSize = 26.0
    @AppStorage("automaticUpdateChecks") private var automaticUpdates = false
    @AppStorage("notchAlwaysVisible") private var alwaysVisible = false
    #endif
    @MuseState private var clearHistory = false
    @MuseState private var failure: String?

    private var version: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "—"
        let channel = info["MuseChannel"] as? String ?? ""
        let build = info["CFBundleVersion"] as? String ?? "—"
        return version + (channel.isEmpty ? "" : "-" + channel) + " (\(build))"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("启动时恢复本地队列和进度", isOn: Binding(get: { library.restoreEnabled }, set: { value in
                        do { try library.setRestoreEnabled(value) }
                        catch { failure = error.localizedDescription }
                    }))
                    Toggle("本地音乐与 B 站混合连播", isOn: $mixedPlayback)
                    if mixedPlayback {
                        Text("下次选歌时按列表顺序混合排队。播放 B 站曲目需要联网，自动切换受 B 站自动播放和连播设置控制。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle("沉浸页动态背景", isOn: $animateArtwork)
                    #if os(macOS)
                    Toggle("刘海两侧常驻封面和播放状态", isOn: $alwaysVisible)
                    Toggle("桌面歌词", isOn: $desktopLyrics)
                    if desktopLyrics {
                        Slider(value: $lyricsSize, in: 16...36, step: 1) { Text("歌词字号 \(Int(lyricsSize))") }
                        Text("使用歌曲的本地 LRC 歌词，空白时段显示歌名。").font(.caption)
                    }
                    #endif
                } header: { Text("播放") } footer: {
                    Text("恢复后保持暂停。关闭续播会删除本机的续播记录，不会中断当前播放。")
                }
                Section {
                    Toggle("预览时联网读取视频信息", isOn: $online)
                    Toggle("按简介时间戳分曲", isOn: $chapters).disabled(!online)
                    Picker("播放来源", selection: $source) {
                        ForEach(MusicLibrary.BiliSource.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    if source != .video {
                        Picker("纯音频音质", selection: $quality) {
                            ForEach(MusicLibrary.BiliQuality.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                    }
                    Toggle("加载后尝试自动播放", isOn: $autoplay)
                    Toggle("曲目结束后自动连播", isOn: $continuous).disabled(!autoplay)
                    Picker("播放模式", selection: Binding(get: { library.activeVideoMode }, set: library.setVideoMode)) {
                        ForEach(MusicLibrary.VideoMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    Toggle("视频显示弹幕", isOn: $danmaku).disabled(source == .audioOnly)
                } header: { Text("B 站") } footer: {
                    Text("来源和音质在下次加载时生效。优先纯音频在开播前无法加载音轨时会转为视频。仅纯音频可避免视频流量。播放中断时可点重试。")
                }
                Section {
                    Toggle("记录最近播放和播放次数", isOn: Binding(get: { library.historyEnabled }, set: library.setHistoryEnabled))
                    Button("清空播放记录与统计（\(library.recentTrackIDs.count)）", role: .destructive) { clearHistory = true }
                        .disabled(library.recentTrackIDs.isEmpty && library.playCounts.isEmpty)
                    NavigationLink { privacy } label: { Label("隐私与数据", systemImage: "hand.raised") }
                } header: { Text("隐私") } footer: {
                    Text("关闭记录不会清除之前的历史。最近播放和本地续播分别保存。")
                }
                #if os(macOS)
                Section {
                    if let name = library.syncedFolderName {
                        LabeledContent("音乐文件夹", value: name)
                        if !library.syncMessage.isEmpty { Text(library.syncMessage).font(.callout).foregroundStyle(.secondary) }
                        if library.syncing { Button("取消本次同步") { library.cancelSync() } }
                        else {
                            Button("立即同步") { library.syncNow() }.disabled(library.importProgress != nil)
                            Button("停止同步", role: .destructive) {
                                do { try library.setSyncFolder(nil) } catch { failure = error.localizedDescription }
                            }
                        }
                    }
                    Button(library.syncedFolderName == nil ? "选择音乐文件夹" : "更换文件夹") { choosingFolder = true }
                        .disabled(library.syncing || library.readOnly)
                } header: { Text("文件夹同步") } footer: {
                    Text("启动时和运行期间每 5 分钟检查一次，在歌单中添加新音频。移动或删除源文件后，已导入的副本会保留。")
                }
                .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
                    do { try library.setSyncFolder(result.get()) }
                    catch CocoaError.userCancelled { }
                    catch { failure = error.localizedDescription }
                }
                #endif
                Section("关于") {
                    HStack(spacing: 12) {
                        Prints.mark.resizable().frame(width: 46, height: 46).clipShape(RoundedRectangle(cornerRadius: 12))
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Muse · 缪斯").font(.headline)
                            Text(version).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                    LabeledContent("资料库", value: "\(library.lists.count) 个歌单 · \(library.songs.count) 首")
                    #if os(macOS)
                    Toggle("启动时自动检查 GitHub 更新", isOn: $automaticUpdates)
                    Button("检查更新") { Task { await library.checkForUpdates(automatic: false) } }
                        .disabled(library.checkingUpdates)
                    if let tag = library.newRelease {
                        Link("前往 GitHub 下载 \(tag)", destination: library.releasePage)
                    } else if !library.updateMessage.isEmpty { Text(library.updateMessage).font(.callout) }
                    #endif
                    NavigationLink { guide } label: { Label("使用指南与播放限制", systemImage: "book") }
                }
            }.formStyle(.grouped).navigationTitle("设置与关于")
                #if os(iOS)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
                #endif
        }
        .confirmationDialog("清空最近播放和播放统计？", isPresented: $clearHistory, titleVisibility: .visible) {
            Button("清空记录", role: .destructive) { library.clearRecent() }
        } message: { Text("不会删除音乐、歌单或续播队列。") }
        .alert("设置未保存", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(failure ?? "") }
        #if os(macOS)
        .frame(width: 530, height: 590)
        #endif
    }

    private var privacy: some View {
        Form {
            Section("本机存储") {
                Text("音频副本、封面、歌词、歌单和播放记录保存在本机。系统媒体控件可能显示本地音乐和 B 站纯音频的标题与歌手。Muse 不设账号，也没有自建服务器或统计 SDK。")
                Text("删除本地歌曲不会删除原文件。自动备份最多保留最近 3 版清单，导出的 JSON 未加密，包含收藏、链接、歌词和可用的音频指纹。请只分享给可信设备。")
            }
            Section("联网范围") {
                Text("联网预览会请求 b23.tv、api.bilibili.com 和 hdslb.com。手填目录和本地音频不随预览请求发送。")
                Text("打开歌词面板时，缺少本地歌词的 B 站曲目会联网查询字幕。可在 B 站官方页面登录，退出 Muse 后清除登录状态。在线字幕仅在内存中显示。")
                Text("纯音频通过 api.bilibili.com 查询独立音轨，向 bilivideo.com 请求音频片段。视频模式使用临时 WebKit 会话加载官方播放器。第三方可接收 IP 地址、视频编号与播放请求。")
            }
        }.formStyle(.grouped).navigationTitle("隐私与数据")
    }

    private var guide: some View {
        Form {
            Section("导入") { Text("右上角 ＋ 可导入 B 站链接或复制授权音频。核对目录和分 P 后再保存；无目录的视频可整段收藏。") }
            Section("本地音乐") { Text("点播放条的封面展开。通过歌曲信息导入 LRC，再点歌词气泡。暂停时点歌词可定位而不会出声。") }
            Section("B 站歌词") { Text("点播放条的引号气泡，Muse 会优先显示本地歌词，否则自动读取当前分 P 的独立字幕。需要登录时，登录后点「完成并重试」。画面内嵌文字需要另配歌词。") }
            Section("B 站播放") { Text("可在底部面板控制播放、暂停和进度。点视频队列按钮旁的播放模式可选顺序、随机或单曲循环。分 P 或带结束时间的分曲可尝试连播，未能自动切换时请点下一首。卡住时从视频队列重新加载。纯音频按需读取可用的 AAC 音轨。选择「仅纯音频」和「省流音质」可减少流量。") }
            Section("备份") { Text("＋ → 备份与迁移。导出的清单不含音频，请另存原件。在另一台设备导入后，在「待关联音频」中点「批量关联音频」选择文件夹或多首原音频。") }
        }.formStyle(.grouped).navigationTitle("使用指南")
    }
}
