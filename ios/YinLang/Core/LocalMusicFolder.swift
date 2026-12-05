import Foundation

struct MusicFolder: Codable, Equatable {
    let id: String
    let name: String

    static func remember(_ url: URL) throws -> MusicFolder {
        guard url.startAccessingSecurityScopedResource() else { throw AppFailure.message("无法取得文件夹权限，请重新选择") }
        defer { url.stopAccessingSecurityScopedResource() }
        let bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        let folder = MusicFolder(id: Disk.hash(url.standardizedFileURL.path), name: url.lastPathComponent)
        UserDefaults.standard.set(bookmark, forKey: bookmarkKey(folder.id))
        return folder
    }

    static func bookmarkKey(_ id: String) -> String { "music-folder-bookmark:" + id }
}

final class MusicFolderAccess: @unchecked Sendable {
    let directory: URL

    init(id: String) throws {
        guard let data = UserDefaults.standard.data(forKey: MusicFolder.bookmarkKey(id)) else {
            throw AppFailure.message("文件夹授权已失效，请重新选择文件夹")
        }
        var stale = false
        let url = try URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale)
        guard !stale, url.startAccessingSecurityScopedResource() else {
            throw AppFailure.message("文件夹授权已失效，请重新选择文件夹")
        }
        directory = url
    }

    deinit { directory.stopAccessingSecurityScopedResource() }

    func file(_ relativePath: String) throws -> URL { try Self.file(relativePath, in: directory) }

    static func file(_ relativePath: String, in directory: URL, followSymlink: Bool = true) throws -> URL {
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw AppFailure.message("无法读取本机文件")
        }
        let candidate = directory.appendingPathComponent(relativePath)
        let url = followSymlink ? candidate.resolvingSymlinksInPath() :
            candidate.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(candidate.lastPathComponent)
        guard url.path.hasPrefix(directory.resolvingSymlinksInPath().path + "/") else {
            throw AppFailure.message("文件不在授权目录内")
        }
        return url
    }
}

struct ScopedMusicFile: Sendable {
    let url: URL
    let access: MusicFolderAccess?
}

enum LocalMusicFolder {
    private static let audioExtensions: Set<String> = ["mp3", "m4a", "m4b", "aac", "flac", "ogg", "wav", "wave", "aiff", "aif", "caf", "alac", "mp4", "ac3", "eac3", "amr", "au", "dsf", "dff"]
    private static let coverExtensions = ["jpg", "jpeg", "png", "webp"]
    static let coverScheme = "yinlang-local-cover"
    static let documentsID = "yinlang-documents"

    static func open(folderID: String, filename: String) async throws -> ScopedMusicFile {
        try await Task.detached(priority: .userInitiated) {
            let access: MusicFolderAccess? = try folderID == documentsID ? nil : MusicFolderAccess(id: folderID)
            let url = try MusicFolderAccess.file(filename, in: access?.directory ?? Disk.documents)
            guard FileManager.default.isReadableFile(atPath: url.path) else {
                throw AppFailure.message("本机歌曲已移动或无法访问，请重新扫描")
            }
            return ScopedMusicFile(url: url, access: access)
        }.value
    }

    static func scan(_ folder: MusicFolder) async throws -> [MediaItem] {
        let task = Task.detached(priority: .utility) {
            let access = try MusicFolderAccess(id: folder.id)
            defer { withExtendedLifetime(access) {} }
            let base = access.directory.resolvingSymlinksInPath().path + "/"
            let folderPath = access.directory.standardizedFileURL.path + "/"
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
            var scanError: Error?
            let files = FileManager.default.enumerator(at: access.directory, includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants]) { url, error in
                    if url == access.directory { scanError = error; return false }
                    return true
                }
            guard let files else { throw AppFailure.message("无法扫描所选文件夹") }
            var audio: [(path: String, stem: String, suffix: String, bytes: Int)] = []
            var sidecars: [String: String] = [:]
            for case let file as URL in files {
                try Task.checkCancellation()
                let suffix = file.pathExtension.lowercased()
                guard audioExtensions.contains(suffix) || coverExtensions.contains(suffix) || suffix == "lrc",
                      let info = try? file.resourceValues(forKeys: keys), info.isRegularFile == true, info.isSymbolicLink != true else { continue }
                let path = file.standardizedFileURL.path
                // Enumerator paths may use /private/var or /var for the same folder.
                let prefix = path.hasPrefix(folderPath) ? folderPath : base
                guard path.hasPrefix(prefix) else { continue }
                let relative = String(path.dropFirst(prefix.count))
                if audioExtensions.contains(suffix) {
                    let stem = String(relative.dropLast(suffix.count + 1))
                    audio.append((relative, stem, suffix, info.fileSize ?? 0))
                } else if sidecars[relative.lowercased()] == nil { sidecars[relative.lowercased()] = relative }
            }
            if let scanError { throw scanError }
            return audio.map { file in
                let cover = coverExtensions.lazy.compactMap { sidecars[file.stem.lowercased() + "." + $0] }.first
                let lyric = sidecars[file.stem.lowercased() + ".lrc"] ?? ""
                return MediaItem([
                    "id": Disk.hash(folder.id + "/" + file.path),
                    "name": file.stem.components(separatedBy: "/").last ?? file.stem,
                    "cover": cover.flatMap { coverURL(folderID: folder.id, path: $0)?.absoluteString } ?? "",
                    "filename": file.path, "suffix": file.suffix, "size": file.bytes,
                    "_musicFolder": folder.id, "_localLyric": lyric,
                ], source: "offline")
            }.sorted { first, second in
                let order = first.title.localizedStandardCompare(second.title)
                return order == .orderedSame ? first.key < second.key : order == .orderedAscending
            }
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    static func coverURL(folderID: String, path: String) -> URL? {
        var url = URLComponents()
        url.scheme = coverScheme
        url.host = folderID
        url.queryItems = [.init(name: "path", value: path)]
        return url.url
    }

    static func coverData(_ url: URL) async -> Data? {
        guard let folderID = url.host, let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "path" })?.value else { return nil }
        return await sidecar(folderID: folderID, path: path, limit: 10 * 1_048_576)
    }

    static func lyrics(for item: MediaItem) async -> PlaybackLyrics? {
        let path = item.raw.string("_localLyric")
        guard !path.isEmpty, let data = await sidecar(folderID: item.raw.string("_musicFolder"), path: path, limit: 1_048_576),
              let content = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else { return nil }
        return PlaybackLyrics(text: content)
    }

    private static func sidecar(folderID: String, path: String, limit: Int) async -> Data? {
        await Task.detached(priority: .utility) {
            let access: MusicFolderAccess?
            if folderID == documentsID {
                let name = URL(fileURLWithPath: path)
                guard name.lastPathComponent == path,
                      (coverExtensions + ["lrc"]).contains(name.pathExtension.lowercased()) else { return nil }
                access = nil
            } else {
                guard let scoped = try? MusicFolderAccess(id: folderID) else { return nil }
                access = scoped
            }
            guard let file = try? MusicFolderAccess.file(path, in: access?.directory ?? Disk.documents),
                  let handle = try? FileHandle(forReadingFrom: file) else { return nil as Data? }
            defer { try? handle.close(); withExtendedLifetime(access) {} }
            let data = try? handle.read(upToCount: limit + 1)
            return data.flatMap { $0.count <= limit ? $0 : nil }
        }.value
    }

    static func copy(_ source: URL, sidecars: [URL], to folder: MusicFolder, filename: String) async throws -> String {
        try await Task.detached(priority: .utility) {
            let access = try MusicFolderAccess(id: folder.id)
            defer { withExtendedLifetime(access) {} }
            let manager = FileManager.default
            let proposed = URL(fileURLWithPath: filename)
            let ext = proposed.pathExtension
            let stem = proposed.deletingPathExtension().lastPathComponent
            var result = filename
            var writeError: Error?
            var coordinationError: NSError?
            NSFileCoordinator().coordinate(writingItemAt: access.directory, options: .forMerging, error: &coordinationError) { directory in
                let staging = directory.appendingPathComponent(".yinlang-" + UUID().uuidString + ".tmp")
                defer { try? manager.removeItem(at: staging) }
                do {
                    try manager.copyItem(at: source, to: staging)
                    var index = 2
                    let extensions = audioExtensions.union(coverExtensions + ["lrc", ext])
                    func occupied(_ name: String) -> Bool {
                        let base = directory.appendingPathComponent(name).deletingPathExtension()
                        return extensions.contains { manager.fileExists(atPath: base.appendingPathExtension($0).path) }
                    }
                    while occupied(result) {
                        result = stem + " (\(index))" + (ext.isEmpty ? "" : "." + ext)
                        index += 1
                    }
                    let target = directory.appendingPathComponent(result)
                    var copied: [URL] = []
                    do {
                        for sidecar in sidecars {
                            let destination = target.deletingPathExtension().appendingPathExtension(sidecar.pathExtension)
                            try manager.copyItem(at: sidecar, to: destination)
                            copied.append(destination)
                        }
                        try manager.moveItem(at: staging, to: target)
                    } catch {
                        for file in copied { try? manager.removeItem(at: file) }
                        throw error
                    }
                } catch { writeError = error }
            }
            if let coordinationError { throw coordinationError }
            if let writeError { throw writeError }
            return result
        }.value
    }

    static func delete(folderID: String, filename: String, sidecars: [String]) async throws {
        try await Task.detached(priority: .utility) {
            let access: MusicFolderAccess? = try folderID == documentsID ? nil : MusicFolderAccess(id: folderID)
            defer { withExtendedLifetime(access) {} }
            let directory = access?.directory ?? Disk.documents
            let audio = try MusicFolderAccess.file(filename, in: directory, followSymlink: false)
            let manager = FileManager.default
            let files = try sidecars.map { try MusicFolderAccess.file($0, in: directory, followSymlink: false) }
            func removeAudioAndSidecars(_ target: URL) throws {
                if manager.fileExists(atPath: target.path) {
                    let info = try target.resourceValues(forKeys: [.isRegularFileKey])
                    guard info.isRegularFile == true else { throw AppFailure.message("所选项目不是音频文件") }
                    try manager.removeItem(at: target)
                }
                for file in files where (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    try? manager.removeItem(at: file)
                }
            }
            if access == nil {
                try removeAudioAndSidecars(audio)
            } else {
                var removalError: Error?
                var coordinationError: NSError?
                NSFileCoordinator().coordinate(writingItemAt: audio, options: .forDeleting, error: &coordinationError) { file in
                    do { try removeAudioAndSidecars(file) }
                    catch { removalError = error }
                }
                if let coordinationError { throw coordinationError }
                if let removalError { throw removalError }
            }
        }.value
    }

    static func filename(for item: MediaItem, fileExtension ext: String) -> String {
        let title = [item.subtitle, item.title].filter { !$0.isEmpty }.joined(separator: " - ")
        let safe = title.components(separatedBy: CharacterSet(charactersIn: "/\\:\0").union(.newlines)).joined(separator: "_")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return (safe.isEmpty ? "歌曲" : String(safe.prefix(75))) + "." + ext
    }
}
