import Foundation
import AVFoundation
import CryptoKit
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

    func scan(_ urls: [URL], failures: inout [Failure]) -> [URL] {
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

    // A short sample narrows equal-size buckets. A match still requires byte equality.
    private func sample(_ url: URL, size: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(max(0, size / 2 - 2048)))
        let bytes = try handle.read(upToCount: 4096) ?? Data()
        return Data(SHA256.hash(data: bytes))
    }

    static func digest(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let bytes = try handle.read(upToCount: 512 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    struct Stamp: Codable, Equatable {
        let size: Int
        let modified: Date
    }

    struct Changes {
        var files: [URL] = []
        var stamps: [String: Stamp] = [:]
        var failures: [Failure] = []
    }

    func changes(since previous: [String: Stamp]) async -> Changes {
        var changes = Changes()
        let files = scan(roots, failures: &changes.failures)
        for file in files {
            if Task.isCancelled { break }
            do {
                let info = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let stamp = Stamp(size: info.fileSize ?? 0, modified: info.contentModificationDate ?? .distantPast)
                changes.stamps[file.path] = stamp
                if previous[file.path] != stamp { changes.files.append(file) }
            } catch { changes.failures.append(Failure(url: file, reason: error.localizedDescription)) }
        }
        return changes
    }

    static func validateAudio(_ url: URL) throws {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 2048),
              (try? file.read(into: buffer)) != nil, buffer.frameLength > 0,
              let player = try? AVAudioPlayer(contentsOf: url), player.duration > 0 else {
            throw LibraryArchive.Failure.audio
        }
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
        var buckets: [Int: [Data: [URL]]] = [:]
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
                    var matches = bySize[size] ?? []
                    if matches.count >= 4 {
                        if buckets[size] == nil {
                            var index: [Data: [URL]] = [:]
                            for url in matches {
                                if Task.isCancelled { break }
                                if let key = try? sample(url, size: size) { index[key, default: []].append(url) }
                            }
                            buckets[size] = index
                        }
                        if Task.isCancelled { break }
                        matches = buckets[size]?[try sample(source, size: size)] ?? []
                    }
                    if matches.contains(where: { manager.contentsEqual(atPath: source.path, andPath: $0.path) }) {
                        result.duplicates += 1
                        continue
                    }
                    try manager.copyItem(at: source, to: copy)
                    try Self.validateAudio(copy)
                    if buckets[size] != nil {
                        let key = try sample(copy, size: size)
                        buckets[size]?[key, default: []].append(copy)
                    }
                    bySize[size, default: []].append(copy)
                    if active >= 3, let (index, track) = await group.next() {
                        ordered[index] = track
                        active -= 1
                    }
                    group.addTask {
                        var track = await read(copy, source.deletingPathExtension().lastPathComponent)
                        track.audioDigest = try? Self.digest(copy)
                        return (index, track)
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

extension AudioImport {
    struct Association: Identifiable {
        let track: Track
        let file: URL
        let previewDigest: String?
        var id: UUID { track.id }
        var exact: Bool { track.audioDigest != nil && track.audioDigest == previewDigest }
    }

    struct AssociationPlan: Identifiable {
        let id = UUID()
        let roots: [URL]
        var matches: [Association] = []
        var conflicts = 0
        var unreadable = 0
    }

    // Scan without creating copies. A known fingerprint never falls back to the title.
    func associations(for tracks: [Track], progress: @MainActor (Progress) -> Void) async throws -> AssociationPlan {
        let scopes = roots.filter { $0.startAccessingSecurityScopedResource() }
        defer { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
        var plan = AssociationPlan(roots: roots)
        var failures: [Failure] = []
        var seen = Set<URL>()
        let files = scan(roots, failures: &failures).filter { seen.insert($0.standardizedFileURL).inserted }
        plan.unreadable = failures.count
        func key(_ title: String) -> String {
            title.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        var byDigest: [String: [Track]] = [:]
        var byName: [String: [Track]] = [:]
        for track in tracks {
            if let digest = track.audioDigest { byDigest[digest, default: []].append(track) }
            else { byName[key(track.title), default: []].append(track) }
        }
        var suggestions: [UUID: [Association]] = [:]
        var conflicts = Set<UUID>()
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            await progress(Progress(completed: index, total: files.count, filename: file.lastPathComponent))
            let title = key(file.deletingPathExtension().lastPathComponent)
            if byDigest.isEmpty && byName[title] == nil { continue }
            do {
                let digest = try Self.digest(file)
                guard let rows = byDigest[digest] ?? byName[title] else { continue }
                guard rows.count == 1, let track = rows.first else {
                    conflicts.formUnion(rows.map(\.id))
                    continue
                }
                try Self.validateAudio(file)
                suggestions[track.id, default: []].append(Association(track: track, file: file, previewDigest: digest))
            } catch is CancellationError { throw CancellationError() }
            catch { plan.unreadable += 1 }
        }
        for track in tracks {
            guard let options = suggestions[track.id], let first = options.first else { continue }
            if options.allSatisfy({ $0.previewDigest == first.previewDigest }) {
                plan.matches.append(first)
            } else { conflicts.insert(track.id) }
        }
        plan.conflicts = conflicts.count
        try Task.checkCancellation()
        return plan
    }

    func copyAssociations(_ matches: [Association], progress: @MainActor (Progress) -> Void) async throws -> [Track] {
        let scopes = roots.filter { $0.startAccessingSecurityScopedResource() }
        defer { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
        var copies: [URL] = []
        var updated: [Track] = []
        do {
            for (index, match) in matches.enumerated() {
                try Task.checkCancellation()
                let file = match.file
                await progress(Progress(completed: index, total: matches.count, filename: file.lastPathComponent))
                let ext = file.pathExtension.lowercased()
                guard !ext.isEmpty, ext.count <= 12, ext.allSatisfy({ $0.isLetter || $0.isNumber }) else {
                    throw LibraryArchive.Failure.audio
                }
                _ = try fileSize(file)
                let copy = destination.appending(path: UUID().uuidString + "." + ext)
                copies.append(copy)
                try FileManager.default.copyItem(at: file, to: copy)
                _ = try fileSize(copy)
                try Self.validateAudio(copy)
                let digest = try Self.digest(copy)
                if let expected = match.previewDigest, expected != digest { throw LibraryArchive.Failure.stale }
                var track = match.track
                track.source = .file(copy.lastPathComponent)
                track.audioDigest = digest
                updated.append(track)
            }
            return updated
        } catch {
            for copy in copies { try? FileManager.default.removeItem(at: copy) }
            throw error
        }
    }
}
