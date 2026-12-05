import Foundation
import Security
import CryptoKit
import AVFoundation

enum Disk {
    static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    static var support: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("YinLang") }
    static var cache: URL { FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("YinLang") }
    static func directory(_ url: URL) -> URL { try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); return url }
    static func hash(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    static func save<T: Encodable>(_ value: T, _ name: String) { if let data = try? JSONEncoder().encode(value) { try? data.write(to: directory(support).appendingPathComponent(name), options: .atomic) } }
    static func read<T: Decodable>(_ name: String, fallback: T) -> T {
        guard let data = try? Data(contentsOf: support.appendingPathComponent(name)), let value = try? JSONDecoder().decode(T.self, from: data) else { return fallback }; return value
    }
}

enum Keychain {
    private static func query(_ key: String) -> [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "app.yinlang.ios", kSecAttrAccount as String: key] }
    static func read(_ key: String) -> String {
        var q = query(key); q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?; guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
    static func write(_ key: String, _ value: String) throws {
        let q = query(key)
        if value.isEmpty { SecItemDelete(q as CFDictionary); return }
        let changes: [String: Any] = [kSecValueData as String: Data(value.utf8)]
        var status = SecItemUpdate(q as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound {
            var insert = q; insert.merge(changes) { _, new in new }; insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(insert as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw AppFailure.message("无法保存凭据（\(status)）") }
    }
}

actor LibraryLyricCache {
    static let shared = LibraryLyricCache()
    private var lastTrim = Date.distantPast
    private var directory: URL { Disk.cache.appendingPathComponent("library-lyrics-v1") }

    func read(_ key: String, migrateOnline: Bool = false) -> PlaybackLyrics? {
        let file = directory.appendingPathComponent(Disk.hash(key) + ".json")
        if let data = try? Data(contentsOf: file),
           let document = try? JSONDecoder().decode(PlaybackLyrics.self, from: data), document.hasContent {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            return document
        }
        guard migrateOnline else { return nil }
        let previous = Disk.cache.appendingPathComponent("catalog")
            .appendingPathComponent("catalog-" + Disk.hash("library-lyric" + key) + ".json")
        guard let data = try? Data(contentsOf: previous),
              let result = try? JSONSerialization.jsonObject(with: data) as? JSONObject else { return nil }
        let document = PlaybackLyrics(text: result.string("lyric"), wordTimed: result.string("lxlyric"))
        guard document.hasContent else { return nil }
        write(document, key: key)
        return document
    }

    func write(_ document: PlaybackLyrics, key: String) {
        guard document.hasContent,
              let data = try? JSONEncoder().encode(document), data.count <= 512 * 1024 else { return }
        let file = Disk.directory(directory).appendingPathComponent(Disk.hash(key) + ".json")
        try? data.write(to: file, options: .atomic)
        let now = Date()
        guard now.timeIntervalSince(lastTrim) >= 30 else { return }
        lastTrim = now
        let files = (try? FileManager.default.contentsOfDirectory(at: directory,
                         includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
        let entries = files.compactMap { candidate -> (file: URL, size: Int, date: Date)? in
            guard let values = try? candidate.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize else { return nil }
            return (candidate, size, values.contentModificationDate ?? .distantPast)
        }.sorted { $0.date < $1.date }
        var size = entries.reduce(0) { $0 + $1.size }
        for entry in entries where size > 16 * 1_048_576 {
            if (try? FileManager.default.removeItem(at: entry.file)) != nil { size -= entry.size }
        }
    }
}

actor MediaCache {
    static let shared = MediaCache()
    private var pending: [String: (id: UUID, task: Task<URL?, Never>)] = [:]
    private var knownBytes: [Bool: Int64] = [:]
    struct AudioFileFingerprint: Codable, Equatable, Sendable {
        let created: Date
        let size: Int
    }
    private struct StoredAudioInfo: Codable {
        let fingerprint: AudioFileFingerprint
        let info: AudioStreamInfo
    }
    func cached(_ key: String, books: Bool) -> URL? {
        let base = folder(books).appendingPathComponent(Disk.hash(key))
        // AVFoundation needs the container suffix for local files. Keep reading
        // legacy entries as well; a failed legacy read still falls back to parsing.
        let candidates = Self.audioExtensions.map { base.appendingPathExtension($0) } + [base]
        guard let url = candidates.first(where: { Self.hasAudioData($0) }) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return url
    }
    private func folder(_ books: Bool) -> URL { Disk.directory(Disk.cache.appendingPathComponent(books ? "books" : "music")) }
    func byteCount(of url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
    private var infoFolder: URL { Disk.cache.appendingPathComponent("music-file-info-v1") }
    private func infoFile(_ audio: URL) -> URL { infoFolder.appendingPathComponent(audio.lastPathComponent + ".json") }
    func audioFingerprint(for audio: URL) -> AudioFileFingerprint? {
        guard audio.isFileURL, audio.deletingLastPathComponent().standardizedFileURL.path == folder(false).standardizedFileURL.path,
              let stat = try? audio.resourceValues(forKeys: [.creationDateKey, .fileSizeKey]),
              let created = stat.creationDate, let size = stat.fileSize, size > 0 else { return nil }
        return AudioFileFingerprint(created: created, size: size)
    }
    func audioInfo(for audio: URL) -> AudioStreamInfo? {
        guard let fingerprint = audioFingerprint(for: audio),
              let data = try? Data(contentsOf: infoFile(audio)),
              let record = try? JSONDecoder().decode(StoredAudioInfo.self, from: data),
              record.fingerprint == fingerprint else { return nil }
        return record.info
    }
    func rememberAudioInfo(_ info: AudioStreamInfo, for audio: URL, expected: AudioFileFingerprint? = nil) {
        guard !info.format.isEmpty, info.sampleRate > 0,
              let fingerprint = audioFingerprint(for: audio), expected == nil || expected == fingerprint,
              let data = try? JSONEncoder().encode(StoredAudioInfo(fingerprint: fingerprint, info: info)) else { return }
        _ = Disk.directory(infoFolder)
        try? data.write(to: infoFile(audio), options: .atomic)
    }
    private static let audioExtensions = ["flac", "wav", "m4a", "aac", "mp3", "aiff", "caf", "dsf", "dff"]
    private static func hasAudioData(_ url: URL) -> Bool {
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), info.isRegularFile == true, (info.fileSize ?? 0) >= 32,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: 512), !prefix.isEmpty else { return false }
        let text = String(decoding: prefix, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["<", "{", "[", "#extm3u"].contains(where: { text.hasPrefix($0) })
    }
    func store(_ key: String, url: URL, headers: [String: String], books: Bool, limitMB: Int,
               scope: CacheDownloadScope = .online, allowsRanges: Bool = true,
               beforeTransfer: (@Sendable () async throws -> Void)? = nil) async -> URL? {
        guard limitMB > 0, !url.pathExtension.lowercased().contains("m3u8") else { return nil }
        if let found = cached(key, books: books) { return found }
        let pendingKey = (books ? "books:" : "music:") + key
        if let entry = pending[pendingKey] { return await entry.task.value }
        let destination = folder(books).appendingPathComponent(Disk.hash(key))
        // Preserve an unreadable existing entry until the user clears the cache.
        guard !FileManager.default.fileExists(atPath: destination.path) else { return nil }
        let id = UUID()
        let task = Task<URL?, Never> {
            do {
                let (temp, response) = try await CacheDownloader.download(url, headers: headers, maximumBytes: Int64(limitMB) * 1_048_576,
                                                                          scope: scope, allowsRanges: allowsRanges,
                                                                          beforeTransfer: beforeTransfer)
                defer { try? FileManager.default.removeItem(at: temp) }
                let http = response
                guard http.statusCode == 200,
                      !((http.mimeType ?? "").contains("text") || (http.mimeType ?? "").contains("json") || (http.mimeType ?? "").contains("mpegurl")) else { return nil }
                let size = (try temp.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
                guard size > 0, size <= limitMB * 1_048_576, Self.hasAudioData(temp),
                      response.expectedContentLength <= 0 || Int64(size) == response.expectedContentLength else { return nil }
                // URLSession download files have an arbitrary .tmp suffix. Give
                // AVFoundation the detected container before validating locally.
                let staged = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(Self.audioExtension(temp, response: http, remote: url))
                try FileManager.default.moveItem(at: temp, to: staged)
                defer { try? FileManager.default.removeItem(at: staged) }
                let metadata: AudioStreamInfo?
                if DSDAudioFormat.container(staged) != nil {
                    // AVFoundation cannot validate DSD containers. Preserve the
                    // original bytes; the DSD backend performs actual decoding.
                    guard DSDAudioFormat.validOriginal(staged) else { return nil }
                    metadata = nil
                } else {
                    let asset = AVURLAsset(url: staged)
                    guard (try? await asset.load(.isPlayable)) == true,
                          let track = (try await asset.loadTracks(withMediaType: .audio)).first else { return nil }
                    if books { metadata = nil }
                    else { metadata = await AudioStreamInfo.read(track, asset: asset, url: staged, knownBytes: Int64(size)) }
                }
                try Task.checkCancellation()
                let playableDestination = destination.appendingPathExtension(staged.pathExtension)
                try FileManager.default.moveItem(at: staged, to: playableDestination)
                if let total = knownBytes[books] { knownBytes[books] = total + Int64(size) }
                if let metadata { rememberAudioInfo(metadata, for: playableDestination) }
                return playableDestination
            } catch { return nil }
        }
        pending[pendingKey] = (id, task)
        let result = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
        if pending[pendingKey]?.id == id { pending.removeValue(forKey: pendingKey) }
        if result != nil, knownBytes[books].map({ $0 > Int64(limitMB) * 1_048_576 }) ?? true {
            trim(books: books, limitMB: limitMB)
        }
        return result
    }
    private static func audioExtension(_ file: URL, response: HTTPURLResponse, remote: URL) -> String {
        if let dsd = DSDAudioFormat.container(file) { return dsd }
        let handle = try? FileHandle(forReadingFrom: file)
        defer { try? handle?.close() }
        let bytes = (try? handle?.read(upToCount: 16)) ?? Data()
        if bytes.starts(with: Data("fLaC".utf8)) { return "flac" }
        if bytes.starts(with: Data("RIFF".utf8)) { return "wav" }
        if bytes.count >= 8, String(decoding: bytes[4..<8], as: UTF8.self) == "ftyp" { return "m4a" }
        let mime = response.mimeType ?? ""
        if mime.contains("aac") { return "aac" }
        if mime.contains("flac") { return "flac" }
        if mime.contains("mp4") { return "m4a" }
        if ["mp3", "flac", "wav", "m4a", "aac", "aiff", "caf"].contains(remote.pathExtension.lowercased()) { return remote.pathExtension.lowercased() }
        return "mp3"
    }
    func trim(books: Bool, limitMB: Int) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder(books), includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
        let entries = files.compactMap { url -> (url: URL, size: Int64, date: Date)? in
            guard let info = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
            return (url, Int64(info.fileSize ?? 0), info.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(Int64(0)) { $0 + $1.size }
        let limit = Int64(limitMB) * 1_048_576
        if total > limit {
            for entry in entries.sorted(by: { $0.date < $1.date }) {
                if total <= limit { break }
                guard (try? FileManager.default.removeItem(at: entry.url)) != nil else { continue }
                if !books { try? FileManager.default.removeItem(at: infoFile(entry.url)) }
                total -= entry.size
            }
        }
        knownBytes[books] = total
    }
    func size(books: Bool) -> Int64 {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder(books), includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let total = files.reduce(Int64(0)) { $0 + byteCount(of: $1) }
        knownBytes[books] = total
        return total
    }
    func clear(books: Bool) {
        for key in Array(pending.keys) where key.hasPrefix(books ? "books:" : "music:") { pending.removeValue(forKey: key)?.task.cancel() }
        let url = folder(books); try? FileManager.default.removeItem(at: url)
        knownBytes.removeValue(forKey: books)
        if !books { try? FileManager.default.removeItem(at: infoFolder) }
    }
}
