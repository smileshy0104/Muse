import SwiftUI
import UniformTypeIdentifiers

struct ArchiveDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw LibraryArchive.Failure.invalid }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct TransferSheet: View {
    @ObservedObject var library: MusicLibrary
    let playlistID: UUID?
    @Environment(\.dismiss) private var dismiss
    @MuseState private var picking = false
    @MuseState private var includeArtwork = true
    @MuseState private var exporting = false
    @MuseState private var busy = false
    @MuseState private var document: ArchiveDocument?
    @MuseState private var archive: LibraryArchive?
    @MuseState private var snapshot: [Playlist] = []
    @MuseState private var preferIncoming = false
    @MuseState private var localBackup = false
    @MuseState private var failure: String?
    @MuseState private var message: String?

    private var selection: [Playlist] {
        guard let playlistID else { return library.lists }
        return library.lists.filter { $0.id == playlistID }
    }

    var body: some View {
        NavigationStack {
            Form {
                if let archive { preview(archive) }
                else {
                    Section {
                        if let message { Label(message, systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                        if playlistID != nil, let list = selection.first { Text(list.name).font(.headline) }
                        LabeledContent("导出范围", value: "\(selection.count) 个歌单 · \(selection.reduce(0) { $0 + $1.tracks.count }) 首")
                        Toggle("包含封面", isOn: $includeArtwork).disabled(busy)
                        Button(playlistID == nil ? "导出资料库备份" : "导出这个歌单", systemImage: "square.and.arrow.up", action: export)
                            .disabled(selection.isEmpty || busy)
                    } header: { Text("保存 JSON 文件") } footer: {
                        Text("包含歌单、歌曲信息、收藏、视频链接和歌词。关闭封面可减小文件。文件未加密，不包含音频文件、文件路径或播放历史。分享前请确认内容。")
                    }
                    if playlistID == nil {
                        if library.hasLocalBackup {
                            Section {
                                Button("预览上一版资料库", systemImage: "clock.arrow.circlepath") { loadPrevious() }
                                    .disabled(busy)
                            } header: { Text("本机自动备份") } footer: {
                                Text("保留上次修改之前的清单，不复制音频。已删除的音频需要重新关联。")
                            }
                        }
                        Section {
                            Button("选择 Muse 备份或歌单", systemImage: "square.and.arrow.down") { picking = true }
                                .disabled(busy || library.readOnly)
                        } header: { Text("导入与合并") } footer: {
                            Text("可通过 iCloud Drive 或隔空投送传递文件。选择后先预览，确认前不会修改资料库。不会自动同步或删除本机歌曲。")
                        }
                    }
                }
                if busy { ProgressView("正在处理…") }
                if let failure { Text(failure).foregroundStyle(.red) }
            }
            .formStyle(.grouped).navigationTitle(archive == nil ? "备份与迁移" : "预览合并")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(archive == nil ? "完成" : "取消") { dismiss() }.disabled(busy)
                }
            }
        }
        .interactiveDismissDisabled(busy)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.json]) { result in
            busy = true
            failure = nil
            message = nil
            Task { @MainActor in
                defer { busy = false }
                do {
                    let input = try await LibraryArchive.read(result.get())
                    localBackup = false
                    snapshot = library.lists
                    preferIncoming = false
                    archive = input
                } catch CocoaError.userCancelled { }
                catch { failure = error.localizedDescription }
            }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .json,
                      defaultFilename: playlistID == nil ? "Muse-Library.muse.json" : "Muse-Playlist.muse.json") { result in
            do { _ = try result.get(); message = "已导出，可在另一台设备导入。" }
            catch CocoaError.userCancelled { }
            catch { failure = error.localizedDescription }
        }
        #if os(macOS)
        .frame(width: 510, height: 550)
        #endif
    }

    private func loadPrevious() {
        busy = true
        message = nil
        failure = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                let input = try await library.previousLibrary()
                snapshot = library.lists
                preferIncoming = false
                localBackup = true
                archive = input
            } catch { failure = error.localizedDescription }
        }
    }

    private func export() {
        let lists = selection
        let withArtwork = includeArtwork
        busy = true
        failure = nil
        message = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                let data = try await Task.detached(priority: .userInitiated) { try LibraryArchive.encode(lists, includeArtwork: withArtwork) }.value
                document = ArchiveDocument(data: data)
                exporting = true
            } catch { failure = error.localizedDescription }
        }
    }

    @ViewBuilder private func preview(_ input: LibraryArchive) -> some View {
        let plan = input.plan(against: snapshot, preferIncoming: preferIncoming)
        Section {
            LabeledContent("新增", value: "\(plan.addedLists) 个歌单 · \(plan.addedSongs) 首")
            LabeledContent("相同曲目", value: "\(plan.unchanged) 首")
            LabeledContent("待关联本地音频", value: "\(plan.missing) 首")
            if plan.skipped > 0 { Text("跳过 \(plan.skipped) 首：位置重复、来源不同或已属于其他歌单。") }
            if plan.conflicts > 0 {
                Toggle("用文件中的信息更新 \(plan.conflicts) 项差异", isOn: $preferIncoming)
                Text("默认保留本机信息。开启后，文件中的歌单名称、歌曲信息、收藏、封面和歌词会覆盖对应记录，包括取消收藏或清空歌词。不会替换音源。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if localBackup && library.readOnly {
                Text("当前清单无法读取。恢复会保留损坏文件的副本，并以上一版清单重新启用写入。")
                Button("确认恢复上一版") {
                    busy = true
                    Task { @MainActor in
                        defer { busy = false }
                        do {
                            try await library.recoverPrevious(input)
                            failure = nil
                            message = "已恢复上一版，原文件已单独保留。"
                            archive = nil
                        } catch { failure = error.localizedDescription }
                    }
                }.buttonStyle(.borderedProminent).disabled(busy)
            } else {
                Button(plan.hasChanges ? "确认合并" : "没有可合并的变更", action: applyMerge)
                    .buttonStyle(.borderedProminent).disabled(!plan.hasChanges)
            }
        } header: { Text(localBackup ? "上一版 · 本次变更" : "本次变更") }
        Section("文件内的歌单") {
            ForEach(input.playlists) { list in LabeledContent(list.name, value: "\(list.tracks.count) 首") }
        }
    }

    private func applyMerge() {
        guard let input = archive else { return }
        let plan = input.plan(against: snapshot, preferIncoming: preferIncoming)
        do {
            try library.merge(input, previewedAgainst: snapshot, preferIncoming: preferIncoming)
            message = "已新增 \(plan.addedSongs) 首，更新 \(plan.updated) 项。\(plan.missing) 首待关联音频。"
            archive = nil
            snapshot = []
            failure = nil
        } catch { failure = error.localizedDescription }
    }
}
