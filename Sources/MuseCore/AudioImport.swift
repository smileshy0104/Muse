import Foundation
import UniformTypeIdentifiers

/// A picked folder grants access to its descendants only while its scope is held.
struct AudioImport {
    struct Failure {
        let url: URL
        let reason: String
    }

    struct Result {
        var tracks: [Track] = []
        var duplicates = 0
        var failures: [Failure] = []
        var playlistID: UUID?
    }

    struct Progress {
        var completed = 0
        var total = 0
        var filename = ""
    }

    let destination: URL
    let existing: [URL]
    let roots: [URL]

    private func scan(_ urls: [URL], failures: inout [Failure]) -> [URL] {
        let manager = FileManager.default
        var files: [URL] = []
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .contentTypeKey]
        func visit(_ url: URL, picked: Bool) {
            guard !Task.isCancelled else { return }
            do {
                let values = try url.resourceValues(forKeys: keys)
                if values.isSymbolicLink == true { return }
                if values.isDirectory == true {
                    guard url.standardizedFileURL != destination.standardizedFileURL else { return }
                    let children = try manager.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys),
                                                                   options: [.skipsHiddenFiles])
                    for child in children.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                        if Task.isCancelled { return }
                        visit(child, picked: false)
                    }
                } else if values.isRegularFile == true, values.contentType?.conforms(to: .audio) == true ||
                            UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) == true {
                    files.append(url)
                } else if picked {
                    failures.append(Failure(url: url, reason: "请选择音频文件或文件夹。"))
                }
            } catch {
                failures.append(Failure(url: url, reason: error.localizedDescription))
            }
        }
        for url in urls { visit(url, picked: true) }
        return files
    }

    // Compare bytes only for matching sizes, including managed copies from older versions.
    private func fileSize(_ url: URL) throws -> Int {
        let attributes = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true, let size = attributes.fileSize,
              size > 0 else { throw CocoaError(.fileReadCorruptFile) }
        return size
    }

    func run(_ urls: [URL], progress: @MainActor (Progress) -> Void,
             read: @escaping @Sendable (URL, String) async -> Track) async -> Result {
        let scopes = roots.filter { $0.startAccessingSecurityScopedResource() }
        defer { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
        let manager = FileManager.default
        var result = Result()
        let files = scan(urls, failures: &result.failures)
        guard !files.isEmpty, !Task.isCancelled else { return result }
        var bySize: [Int: [URL]] = [:]
        for url in existing {
            if Task.isCancelled { return result }
            if let size = try? fileSize(url) { bySize[size, default: []].append(url) }
        }
        await withTaskGroup(of: (Int, Track).self) { group in
            var ordered = [Track?](repeating: nil, count: files.count)
            var active = 0
            for (index, source) in files.enumerated() {
                if Task.isCancelled { break }
                await progress(Progress(completed: index, total: files.count, filename: source.lastPathComponent))
                if Task.isCancelled { break }
                let copy = destination.appending(path: UUID().uuidString + "." + source.pathExtension)
                do {
                    let size = try fileSize(source)
                    if bySize[size]?.contains(where: { manager.contentsEqual(atPath: source.path, andPath: $0.path) }) == true {
                        result.duplicates += 1
                        continue
                    }
                    try manager.copyItem(at: source, to: copy)
                    bySize[size, default: []].append(copy)
                    if active >= 3, let (index, track) = await group.next() {
                        ordered[index] = track
                        active -= 1
                    }
                    group.addTask {
                        (index, await read(copy, source.deletingPathExtension().lastPathComponent))
                    }
                    active += 1
                } catch {
                    try? manager.removeItem(at: copy)
                    result.failures.append(Failure(url: source, reason: error.localizedDescription))
                }
            }
            for await (index, track) in group { ordered[index] = track }
            result.tracks = ordered.compactMap { $0 }
        }
        return result
    }
}
