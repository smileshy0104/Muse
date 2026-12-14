import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct PlaylistArt: View {
    let data: Data?
    let size: CGFloat
    private var image: Image? {
        guard let data else { return nil }
        #if os(macOS)
        return NSImage(data: data).map { Image(nsImage: $0) }
        #else
        return UIImage(data: data).map { Image(uiImage: $0) }
        #endif
    }
    var body: some View {
        ZStack {
            if let image { image.resizable().scaledToFill() }
            else {
                LinearGradient(colors: [.indigo, .pink, .orange], startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "music.note.list").font(.system(size: size * 0.39)).foregroundStyle(.white)
            }
        }.frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: size * 0.19))
            .accessibilityHidden(true)
    }
}

@MainActor
struct VideoSheet: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("readVideoMetadata") private var online = true
    @MuseState private var readChapters = true
    @MuseState private var link = ""
    @MuseState private var cues = ""
    @MuseState private var name = ""
    @MuseState private var tracks: [Track] = []
    @MuseState private var selected: Set<UUID> = []
    @MuseState private var error: String?
    @MuseState private var duplicates: Set<UUID> = []
    @MuseState private var detail = ""
    @MuseState private var cover: Data?
    @MuseState private var warning: String?
    @MuseState private var request: Task<Void, Never>?
    let existing: Set<URL>
    let save: (Playlist) -> Bool

    private var valid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !selected.isEmpty &&
        tracks.allSatisfy { !selected.contains($0.id) || !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private func load() {
        error = nil
        request = Task {
            defer { if !Task.isCancelled { request = nil } }
            do {
                let result = try await VideoPreview.load(link, directory: cues, online: online, readChapters: readChapters)
                guard !Task.isCancelled else { return }
                tracks = result.tracks
                name = result.name
                cover = result.cover
                warning = result.warning
                detail = result.detail
                duplicates = VideoImport.duplicateIDs(in: tracks, existing: existing)
                selected = (result.suggestedIDs ?? Set(tracks.map(\.id))).subtracting(duplicates)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    @ViewBuilder private var entry: some View {
        Section {
            TextField("粘贴 B 站视频链接", text: $link)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
            Toggle("联网读取标题、封面和目录", isOn: $online)
            if online && cues.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Toggle("按简介时间戳分曲", isOn: $readChapters)
            }
        } header: { Text("视频链接、分享文本或 BV 号") } footer: {
            Text(online ? "预览时向 B 站查询公开信息。短链接会先尝试展开，不使用登录信息。" : "仅整理粘贴的文字，不联网。短链接只能整段收藏。")
        }
        Section {
            TextEditor(text: $cues).frame(minHeight: 100).font(.body.monospacedDigit())
            Menu("填入示例目录") {
                Button("多分 P") { cues = "P1 暮色列车 - 林屿\nP2 松林深处 - 弥山\nP3 微醺星期五 - 橘子电台" }
                Button("时间戳") { cues = "00:00 暮色列车 - 林屿\n04:06 松林深处 - 弥山\n07:44 微醺星期五 - 橘子电台" }
            }.disabled(!cues.isEmpty)
        } header: { Text("手动目录（可选）") } footer: {
            Text("每行用 P2 或 04:06 开头，空格后填歌名和可选歌手。手动目录优先。没有目录时整段收藏，可用 B 站内嵌播放器或打开原视频。")
        }
    }

    @ViewBuilder private var confirmation: some View {
        Section("新歌单") {
            HStack(spacing: 14) {
                PlaylistArt(data: cover, size: 68)
                VStack(alignment: .leading, spacing: 6) {
                    TextField("歌单名称", text: $name).font(.headline)
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let warning { Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
        }
        Section {
            if !duplicates.isEmpty {
                Text("\(duplicates.count) 个播放位置已入库，默认跳过。仍可手动勾选。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button(selected.count == tracks.count ? "取消全选" : "全选") {
                    selected = selected.count == tracks.count ? [] : Set(tracks.map(\.id))
                }
                Spacer()
                if !duplicates.isEmpty {
                    Button("只选未入库") { selected = Set(tracks.map(\.id)).subtracting(duplicates) }
                }
            }.buttonStyle(.borderless)
            ForEach($tracks) { $track in
                HStack(spacing: 12) {
                    Button {
                        if selected.contains(track.id) { selected.remove(track.id) } else { selected.insert(track.id) }
                    } label: {
                        Image(systemName: selected.contains(track.id) ? "checkmark.circle.fill" : "circle")
                            .font(.title2).foregroundStyle(Color.accentColor)
                    }.buttonStyle(.plain).accessibilityLabel("选择\(track.title)")
                    VStack(alignment: .leading) {
                        TextField("歌名", text: $track.title)
                        TextField("歌手", text: $track.artist).foregroundStyle(.secondary).font(.caption)
                    }.textFieldStyle(.plain)
                    VStack(alignment: .trailing, spacing: 4) {
                        if let label = track.positionLabel {
                            Text(label).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        if duplicates.contains(track.id) { Text("已入库").font(.caption2).foregroundStyle(.orange) }
                    }
                }
            }
        } header: { Text("已选 \(selected.count) / \(tracks.count) 首") }
    }

    var body: some View {
        NavigationStack {
            Form {
                if let error { Text(error).foregroundStyle(.red) }
                if tracks.isEmpty { entry.disabled(request != nil) } else { confirmation }
            }
            .formStyle(.grouped)
            .navigationTitle(tracks.isEmpty ? "导入 B 站音乐" : "确认曲目")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(request != nil ? "停止" : (tracks.isEmpty ? "取消" : "上一步")) {
                        if let request { request.cancel(); self.request = nil }
                        else if tracks.isEmpty { dismiss() } else { tracks = []; error = nil }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if request != nil { ProgressView().controlSize(.small).accessibilityLabel("正在读取视频信息") }
                    else if tracks.isEmpty {
                        Button("预览", action: load).disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else {
                        Button("导入 \(selected.count) 首") {
                            let list = Playlist(name: name, tracks: tracks.filter { selected.contains($0.id) }, cover: cover)
                            if save(list) { dismiss() } else { error = "无法保存，请检查本地音乐库。" }
                        }.disabled(!valid)
                    }
                }
            }
        }.onDisappear { request?.cancel() }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 570, minHeight: 510, idealHeight: 610)
        #endif
    }
}
