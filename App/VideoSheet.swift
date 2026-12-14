import SwiftUI

struct VideoSheet: View {
    @Environment(\.dismiss) private var dismiss
    @MuseState private var link = ""
    @MuseState private var cues = ""
    @MuseState private var name = ""
    @MuseState private var tracks: [Track] = []
    @MuseState private var selected: Set<UUID> = []
    @MuseState private var error: String?
    @MuseState private var duplicates: Set<UUID> = []
    let existing: Set<URL>
    let save: (Playlist) -> Bool

    private var valid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !selected.isEmpty &&
        tracks.filter { selected.contains($0.id) }.allSatisfy { !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var body: some View {
        NavigationStack {
            Form {
                if tracks.isEmpty {
                    Section("视频链接或 BV 号") {
                        TextField("粘贴 B 站视频链接", text: $link)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
                    }
                    Section {
                        TextEditor(text: $cues).frame(minHeight: 130).font(.body.monospacedDigit())
                        Menu("填入示例目录") {
                            Button("多分 P") { cues = "P1 暮色列车 - 林屿\nP2 松林深处 - 弥山\nP3 微醺星期五 - 橘子电台" }
                            Button("时间戳") { cues = "00:00 暮色列车 - 林屿\n04:06 松林深处 - 弥山\n07:44 微醺星期五 - 橘子电台" }
                        }.disabled(!cues.isEmpty)
                    } header: { Text("曲目目录（可选）") } footer: {
                        Text("每行用 P2 或 04:06 开头，空格后填歌名和可选歌手。一次使用一种格式。留空时整段收藏，点击曲目会打开 B 站。")
                    }
                } else {
                    Section("新歌单") { TextField("歌单名称", text: $name) }
                    Section {
                        if !duplicates.isEmpty {
                            Text("\(duplicates.count) 个播放位置已收藏，默认跳过。仍可手动勾选。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Button(selected.count == tracks.count ? "取消全选" : "全选") {
                            selected = selected.count == tracks.count ? [] : Set(tracks.map(\.id))
                        }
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
                                    if duplicates.contains(track.id) {
                                        Text("已入库").font(.caption2).foregroundStyle(.orange)
                                    }
                                }
                            }
                        }
                    } header: { Text("已选 \(selected.count) / \(tracks.count) 首") }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            .navigationTitle(tracks.isEmpty ? "导入 B 站音乐" : "确认曲目")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(tracks.isEmpty ? "取消" : "上一步") {
                        if tracks.isEmpty { dismiss() } else { tracks = []; error = nil }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if tracks.isEmpty {
                        Button("预览") {
                            do {
                                tracks = try VideoImport.parse(link, timestamps: cues)
                                duplicates = VideoImport.duplicateIDs(in: tracks, existing: existing)
                                selected = Set(tracks.map(\.id)).subtracting(duplicates)
                                name = tracks.count == 1 ? tracks[0].title : "B 站音乐合集"
                                error = nil
                            } catch { self.error = error.localizedDescription }
                        }.disabled(link.isEmpty)
                    } else {
                        Button("导入") {
                            let list = Playlist(name: name, tracks: tracks.filter { selected.contains($0.id) })
                            if save(list) { dismiss() } else { error = "无法保存，请检查本地音乐库。" }
                        }.disabled(!valid)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 490, idealHeight: 580)
        #endif
    }
}
