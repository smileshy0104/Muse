import SwiftUI

struct MuseSettings: View {
    @ObservedObject var library: MusicLibrary
    @Environment(\.dismiss) private var dismiss
    @AppStorage("readVideoMetadata") private var online = true
    @AppStorage("readVideoChapters") private var chapters = true
    @AppStorage("videoAutoplay") private var autoplay = true
    @AppStorage("videoDanmaku") private var danmaku = false
    @AppStorage("videoContinuous") private var continuous = true
    @AppStorage("animateArtwork") private var animateArtwork = true
    #if os(macOS)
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
                    Toggle("沉浸页动态背景", isOn: $animateArtwork)
                    #if os(macOS)
                    Toggle("刘海两侧常驻封面和播放状态", isOn: $alwaysVisible)
                    #endif
                } header: { Text("播放") } footer: {
                    Text("恢复后保持暂停。关闭续播会删除本机的续播记录，不会中断当前播放。")
                }
                Section {
                    Toggle("预览时联网读取视频信息", isOn: $online)
                    Toggle("按简介时间戳分曲", isOn: $chapters).disabled(!online)
                    Toggle("加载视频后尝试自动播放", isOn: $autoplay)
                    Toggle("视频结束后自动连播", isOn: $continuous).disabled(!autoplay)
                    Picker("播放模式", selection: Binding(get: { library.videoMode }, set: library.setVideoMode)) {
                        ForEach(MusicLibrary.VideoMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    Toggle("显示弹幕", isOn: $danmaku)
                } header: { Text("B 站") } footer: {
                    Text("连播需要开启自动播放。分 P 播完或到达已知分曲终点时，按所选模式尝试切换。是否能自动开播取决于原站和系统。关闭联网预览不影响点播时联网。")
                }
                Section {
                    Toggle("记录最近播放", isOn: Binding(get: { library.historyEnabled }, set: library.setHistoryEnabled))
                    Button("清空最近播放（\(library.recentTrackIDs.count)）", role: .destructive) { clearHistory = true }
                        .disabled(library.recentTrackIDs.isEmpty)
                    NavigationLink { privacy } label: { Label("隐私与数据", systemImage: "hand.raised") }
                } header: { Text("隐私") } footer: {
                    Text("关闭记录不会清除之前的历史。最近播放和本地续播分别保存。")
                }
                Section("关于") {
                    HStack(spacing: 12) {
                        Prints.mark.resizable().frame(width: 46, height: 46).clipShape(RoundedRectangle(cornerRadius: 12))
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Muse · 缪斯").font(.headline)
                            Text(version).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                    LabeledContent("资料库", value: "\(library.lists.count) 个歌单 · \(library.songs.count) 首")
                    NavigationLink { guide } label: { Label("使用指南与播放限制", systemImage: "book") }
                }
            }.formStyle(.grouped).navigationTitle("设置与关于")
                #if os(iOS)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
                #endif
        }
        .confirmationDialog("清空最近播放？", isPresented: $clearHistory, titleVisibility: .visible) {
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
                Text("音频副本、封面、歌词、歌单和播放记录保存在本机。系统媒体控件可能显示本地曲目的标题与歌手。Muse 不设账号，也没有自建服务器或统计 SDK。")
                Text("删除本地歌曲不会删除原文件。自动备份保留上一版清单，导出的 JSON 未加密，包含收藏、链接和歌词。请只分享给可信设备。")
            }
            Section("联网范围") {
                Text("联网预览会请求 b23.tv、api.bilibili.com 和 hdslb.com。手填目录和本地音频不随预览请求发送。")
                Text("播放使用临时 WebKit 会话加载官方播放器及其资源，第三方可接收 IP 地址、视频编号与播放请求。打开原视频后适用浏览器或原站应用的隐私设置。")
            }
        }.formStyle(.grouped).navigationTitle("隐私与数据")
    }

    private var guide: some View {
        Form {
            Section("导入") { Text("右上角 ＋ 可导入 B 站链接或复制授权音频。核对目录和分 P 后再保存；无目录的视频可整段收藏。") }
            Section("本地音乐") { Text("点播放条的封面展开。通过歌曲信息导入 LRC，再点歌词气泡。暂停时点歌词可定位而不会出声。") }
            Section("B 站视频") { Text("可在底部面板控制播放、暂停和进度。点视频队列按钮旁的播放模式可选顺序、随机或单曲循环。分 P 或带结束时间的分曲可尝试连播，未能自动切换时请点下一首。卡住时从视频队列重新加载。Muse 不下载视频或提取音频。") }
            Section("备份") { Text("＋ → 备份与迁移。导出的清单不含音频，请另存原件。在另一台设备导入后，可为待关联曲目选择对应文件。") }
        }.formStyle(.grouped).navigationTitle("使用指南")
    }
}
