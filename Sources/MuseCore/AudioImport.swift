import Foundation
import Darwin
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
        var reusable: [String: (URL, FileIdentity)] = [:]
        var repaired = 0
        var ambiguous = 0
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
        let identity: FileIdentity?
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
                let info = try Self.stamp(file)
                let stamp = Stamp(size: Int(info.size), modified: Date(timeIntervalSince1970: Double(info.modified)), identity: info)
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

    struct Health: Identifiable {
        let id = UUID()
        var verified: [String: Fingerprint] = [:]
        var reused = 0
        var unreadable = Set<String>()
        var changed = Set<String>()
        var missingTracks: [Track] = []
        var unreadableTracks: [Track] = []
        var changedTracks: [Track] = []
        var groups: [[Track]] = []
        var unused: [UnusedCopy] = []
        var missing: Int { missingTracks.count }
        var duplicates: Int { groups.reduce(0) { $0 + $1.count - 1 } }
    }

    struct FileIdentity: Codable, Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modified: Int
        let modifiedNanos: Int
        let changed: Int
        let changedNanos: Int
    }

    struct Fingerprint: Codable, Equatable {
        let stamp: FileIdentity
        let digest: String
    }

    struct UnusedCopy: Identifiable, Equatable {
        let url: URL
        let fingerprint: Fingerprint
        var id: URL { url }
    }

    static func stamp(_ url: URL) throws -> FileIdentity {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw LibraryArchive.Failure.audio
        }
        return FileIdentity(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                            modified: info.st_mtimespec.tv_sec, modifiedNanos: info.st_mtimespec.tv_nsec,
                            changed: info.st_ctimespec.tv_sec, changedNanos: info.st_ctimespec.tv_nsec)
    }

    static func fingerprint(_ url: URL, playable: Bool = true) throws -> Fingerprint {
        let before = try stamp(url)
        if playable { try validateAudio(url) }
        let hash = try digest(url)
        guard try stamp(url) == before else { throw LibraryArchive.Failure.stale }
        return Fingerprint(stamp: before, digest: hash)
    }

    // Only consider app-generated filenames. Retain files referenced by any readable local backup.
    func unusedCopies(excluding active: Set<String>, selecting: Set<URL>? = nil) async throws -> [UnusedCopy] {
        let manager = FileManager.default
        var protected = active
        for version in LibraryArchive.Backup.allCases {
            let url = destination.appending(path: version.rawValue)
            guard manager.fileExists(atPath: url.path) else { continue }
            guard let lists = try? LibraryArtwork(folder: destination).decode(Data(contentsOf: url)) else { return [] }
            for list in lists { protected.formUnion(list.tracks.compactMap(\.managedFilename)) }
        }
        var result: [UnusedCopy] = []
        for directory in [destination, destination.appending(path: "ReplacedAudio")] {
            guard let properties = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  properties.isDirectory == true, properties.isSymbolicLink != true else { continue }
            for url in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                try Task.checkCancellation()
                let name = url.lastPathComponent
                guard !protected.contains(name) || directory != destination,
                      UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil,
                      UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) == true,
                      selecting?.contains(url) != false,
                      let fingerprint = try? Self.fingerprint(url, playable: false) else { continue }
                result.append(UnusedCopy(url: url, fingerprint: fingerprint))
            }
        }
        return result.sorted { $0.url.path < $1.url.path }
    }

    var cacheURL: URL { destination.appending(path: "audio-fingerprints-v1.json") }

    func inspect(_ tracks: [Track], full: Bool, progress: @MainActor (Progress) -> Void) async throws -> Health {
        var result = Health()
        var cache: [String: Fingerprint] = [:]
        if !full, let data = try? Data(contentsOf: cacheURL) {
            cache = (try? JSONDecoder().decode([String: Fingerprint].self, from: data)) ?? [:]
        }
        var groups: [String: [Track]] = [:]
        let files = try Set(FileManager.default.contentsOfDirectory(atPath: destination.path))
        for (index, track) in tracks.enumerated() {
            try Task.checkCancellation()
            await progress(Progress(completed: index, total: tracks.count, filename: track.title))
            guard let name = track.managedFilename, files.contains(name) else {
                var missing = track
                missing.source = .missingAudio
                result.missingTracks.append(missing)
                continue
            }
            let file = destination.appending(path: name)
            do {
                let verified: Fingerprint
                if let previous = result.verified[name] ?? cache[name], previous.digest == track.audioDigest,
                   try Self.stamp(file) == previous.stamp {
                    verified = previous
                    result.reused += 1
                } else {
                    verified = try Self.fingerprint(file)
                }
                result.verified[name] = verified
                let digest = verified.digest
                if let expected = track.audioDigest, expected != digest {
                    result.changed.insert(name)
                    result.changedTracks.append(track)
                } else {
                    var resolved = track
                    resolved.audioDigest = digest
                    groups[digest, default: []].append(resolved)
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                result.unreadable.insert(name)
                result.unreadableTracks.append(track)
            }
        }
        for track in result.missingTracks {
            if let digest = track.audioDigest, groups[digest] != nil { groups[digest]?.append(track) }
        }
        result.groups = groups.values.filter { $0.count > 1 }.sorted { $0[0].title < $1[0].title }
        result.unused = try await unusedCopies(excluding: Set(tracks.compactMap(\.managedFilename)))
        try Task.checkCancellation()
        return result
    }

    func verifyDuplicates(_ tracks: [Track]) async throws -> Track.Source {
        guard let digest = tracks.first?.audioDigest, tracks.allSatisfy({ $0.audioDigest == digest }),
              let source = tracks.first(where: { $0.managedFilename != nil })?.source else {
            throw LibraryArchive.Failure.stale
        }
        for name in Set(tracks.compactMap(\.managedFilename)) {
            try Task.checkCancellation()
            guard try Self.fingerprint(destination.appending(path: name)).digest == digest else {
                throw LibraryArchive.Failure.stale
            }
        }
        return source
    }

    func run(_ urls: [URL], pending: Set<String>, progress: @MainActor (Progress) -> Void,
             read: @escaping @Sendable (URL, String) async -> Track) async -> Result {
        let scopes = roots.filter { $0.startAccessingSecurityScopedResource() }
        defer { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
        let manager = FileManager.default
        var result = Result()
        let files = scan(urls, failures: &result.failures)
        guard !files.isEmpty, !Task.isCancelled else { return result }
        var bySize: [Int: [URL]] = [:]
        let managed = Set(existing)
        for url in managed {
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
                    if let match = matches.first(where: { manager.contentsEqual(atPath: source.path, andPath: $0.path) }) {
                        if !pending.isEmpty, managed.contains(match), let verified = try? Self.fingerprint(match),
                           pending.contains(verified.digest), result.reusable[verified.digest] == nil {
                            result.reusable[verified.digest] = (match, verified.stamp)
                        } else { result.duplicates += 1 }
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

    struct Attachments {
        var tracks: [Track] = []
        var created = Set<URL>()
        var verified: [URL: FileIdentity] = [:]
    }

    func copyAssociations(_ matches: [Association], local: [Track],
                          progress: @MainActor (Progress) -> Void) async throws -> Attachments {
        var candidates: [String: Set<String>] = [:]
        for track in local {
            if let name = track.managedFilename, let digest = track.audioDigest {
                candidates[digest, default: []].insert(name)
            }
        }
        let scopes = roots.filter { $0.startAccessingSecurityScopedResource() }
        defer { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
        var result = Attachments()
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
                try FileManager.default.copyItem(at: file, to: copy)
                result.created.insert(copy)
                let verified = try Self.fingerprint(copy)
                let digest = verified.digest
                if let expected = match.previewDigest, expected != digest { throw LibraryArchive.Failure.stale }
                var track = match.track
                track.audioDigest = digest
                if let names = candidates[digest], names.count == 1, let name = names.first,
                   let existing = try? Self.fingerprint(destination.appending(path: name)), existing.digest == digest {
                    track.source = .file(name)
                    result.verified[destination.appending(path: name)] = existing.stamp
                } else {
                    track.source = .file(copy.lastPathComponent)
                    result.verified[copy] = verified.stamp
                    candidates[digest] = [copy.lastPathComponent]
                }
                result.tracks.append(track)
            }
            return result
        } catch {
            for copy in result.created { try? FileManager.default.removeItem(at: copy) }
            throw error
        }
    }
}
