import Foundation
import SwiftUI
import UniformTypeIdentifiers
import AVFoundation

@MainActor
final class AppStore: ObservableObject {
    lazy var discovery = OnlineDiscovery(store: self)
    @Published var plugins: [Plugin] = (Disk.read("plugins.json", fallback: []) as [Plugin]).map(PluginArchive.restoreMusicMetadata) { didSet { Disk.save(plugins, "plugins.json"); resolutionRevision += 1 } }
    private(set) var resolutionRevision = 0
    @Published var liked: [MediaItem] = Disk.read("liked.json", fallback: []) { didSet { Disk.save(liked, "liked.json") } }
    @Published var followed: [MediaItem] = Disk.read("followed.json", fallback: []) { didSet { Disk.save(followed, "followed.json") } }
    @Published var onlinePlaylists: [OnlinePlaylist] = Disk.read("online-playlists.json", fallback: []) { didSet { Disk.save(onlinePlaylists, "online-playlists.json") } }
    @Published private var musicCardCovers: [String: String] = Disk.read("music-card-covers.json", fallback: [:])
    @Published var bookshelf: [MediaItem] = Disk.read("bookshelf.json", fallback: []) { didSet { Disk.save(bookshelf, "bookshelf.json") } }
    @Published var downloads: [DownloadedItem] = Disk.read("downloads.json", fallback: []) { didSet { Disk.save(downloads, "downloads.json") } }
    @Published var scanMusicFolder: MusicFolder? = Disk.read("music-scan-folder.json", fallback: nil) {
        didSet { Disk.save(scanMusicFolder, "music-scan-folder.json") }
    }
    @Published var downloadMusicFolder: MusicFolder? = Disk.read("music-download-folder.json", fallback: nil) {
        didSet { Disk.save(downloadMusicFolder, "music-download-folder.json") }
    }
    @Published private(set) var movingDownloads: Set<String> = []
    @Published private(set) var downloadActivity: [MediaItem] = []
    @Published private(set) var downloadFailures: [String: String] = [:]
    @Published private(set) var localMusicRevision = 0
    private var scannedMusic: (folder: String, files: [MediaItem])?
    @Published var message: String?
    @Published var activity = ""
    @Published var connectionRevision = 0
    @Published private(set) var libraryPlaylistRevision = 0
    @Published var downloading: Set<String> = []
    @Published private var serverStars: [String: Bool] = Disk.read("server-stars.json", fallback: [:])
    @Published var nowBook: MediaItem? = Disk.read("last-book.json", fallback: Optional<MediaItem>.none)
    private var runtimes: [String: ScriptRuntime] = [:]
    private var starts: [String: Task<ScriptRuntime, Error>] = [:]
    private var coverRequests: [String: Task<JSONObject, Error>] = [:]
    private var lyricRequests: [String: Task<PlaybackLyrics, Never>] = [:]
    private var lyricResults: [String: (date: Date, document: PlaybackLyrics)] = [:]
    private var searchTipCache: [String: (stored: TimeInterval, tips: [String])] = [:]
    private var chapterDownloadQueue: [MediaItem] = []
    private var chapterDownloadTask: Task<Void, Never>?
    private let defaults = UserDefaults.standard
    init() { Disk.save(plugins, "plugins.json") }
    var nav: Navidrome? {
        let base = defaults.string(forKey: "nav-url") ?? "", user = defaults.string(forKey: "nav-user") ?? ""
        guard !base.isEmpty, !user.isEmpty else { return nil }
        return Navidrome(base: base, user: user, password: Keychain.read("nav-password:" + Disk.hash(base + "|" + user)))
    }
    func connect(base: String, user: String, password: String) async throws {
        let candidate = Navidrome(base: base, user: user, password: password); _ = try await candidate.get("ping")
        try Keychain.write("nav-password:" + Disk.hash(base + "|" + user), password)
        defaults.set(base, forKey: "nav-url"); defaults.set(user, forKey: "nav-user"); connectionRevision += 1
    }
    func disconnect() { defaults.removeObject(forKey: "nav-url"); defaults.removeObject(forKey: "nav-user"); connectionRevision += 1 }
    func libraryItem(_ row: JSONObject, kind: String = "song") -> MediaItem { var row = row; row["_account"] = nav?.identity ?? ""; return MediaItem(row, source: "library", kind: kind) }
    func libraryPlaylistsChanged() { libraryPlaylistRevision += 1 }
    func changePlaylistCover(_ item: MediaItem, jpeg: Data?) async throws -> MediaItem {
        guard let nav, item.source == "library", item.kind == "playlist", item.raw.string("_account") == nav.identity else { throw AppFailure.message("音乐库账号已变更，请重新打开歌单") }
        let refreshed = try await nav.changePlaylistCover(item.key, jpeg: jpeg)
        guard self.nav?.identity == nav.identity else { throw AppFailure.message("封面已提交到原服务器，当前音乐库账号已变更") }
        let revision = UUID().uuidString
        for id in Set([item.cover, refreshed.string("coverArt"), "pl-" + item.key]) where !id.isEmpty {
            defaults.set(revision, forKey: "nav-cover-revision:" + nav.identity + ":" + id)
        }
        libraryPlaylistRevision += 1
        return libraryItem(refreshed, kind: "playlist")
    }
    func artwork(_ item: MediaItem) -> URL? {
        if item.source == "library" && item.raw.string("_account") != nav?.identity { return nil }
        guard !item.cover.isEmpty else { return nil }
        return URL(string: item.source == "library" ? nav?.cover(item.cover) ?? "" : item.cover.replacingOccurrences(of: "{size}", with: "400"))
    }
    func isLiked(_ item: MediaItem) -> Bool {
        if item.source == "library" { return serverStars[item.id] ?? !(item.raw.string("starred").isEmpty) }
        return liked.contains { $0.id == item.id }
    }
    func toggleLike(_ item: MediaItem) {
        if item.source == "library", let nav {
            guard item.raw.string("_account") == nav.identity else { message = "音乐库账号已变更"; return }
            let enabled = !isLiked(item)
            Task { do { _ = try await nav.get(enabled ? "star" : "unstar", [.init(name: "id", value: item.key)]); serverStars[item.id] = enabled; Disk.save(serverStars, "server-stars.json") } catch { message = error.localizedDescription } }; return
        }
        if let index = liked.firstIndex(where: { $0.id == item.id }) { liked.remove(at: index) } else { liked.insert(item, at: 0) }
    }
    func toggleShelf(_ item: MediaItem) {
        if let index = bookshelf.firstIndex(where: { $0.id == item.id }) { bookshelf.remove(at: index) } else { bookshelf.insert(item, at: 0) }
    }
    func toggleFollow(_ item: MediaItem) {
        if let index = followed.firstIndex(where: { $0.id == item.id }) { followed.remove(at: index) } else { followed.insert(item, at: 0) }
    }
    func createOnlinePlaylist(_ name: String, firstSong: MediaItem? = nil) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, firstSong.map(OnlinePlaylist.accepts) != false else { return }
        onlinePlaylists.append(OnlinePlaylist(id: UUID().uuidString, title: title, songs: firstSong.map { [$0] } ?? []))
    }
    func addToOnlinePlaylist(_ item: MediaItem, id: String) {
        guard OnlinePlaylist.accepts(item), let index = onlinePlaylists.firstIndex(where: { $0.id == id }) else { return }
        guard !onlinePlaylists[index].songs.contains(where: { $0.id == item.id }) else { message = "歌曲已在歌单中"; return }
        onlinePlaylists[index].songs.append(item)
        message = "已加入在线歌单"
    }
    func removeFromOnlinePlaylist(_ item: MediaItem, id: String) {
        guard let index = onlinePlaylists.firstIndex(where: { $0.id == id }) else { return }
        onlinePlaylists[index].songs.removeAll { $0.id == item.id }
    }
    func musicCardCover(_ card: MusicCardCover) -> URL? {
        guard let name = musicCardCovers[card.rawValue], name.hasPrefix(card.rawValue + "-"),
              !name.contains("/"), !name.contains("\\") else { return nil }
        let file = MusicCardCover.directory.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }
    func saveMusicCardCover(_ card: MusicCardCover, jpeg: Data?) throws {
        let previous = musicCardCover(card)
        var updated = musicCardCovers
        var newFile: URL?
        if let jpeg {
            let name = card.rawValue + "-" + UUID().uuidString + ".jpg"
            let file = Disk.directory(MusicCardCover.directory).appendingPathComponent(name)
            try jpeg.write(to: file, options: .atomic)
            newFile = file
            updated[card.rawValue] = name
        } else { updated.removeValue(forKey: card.rawValue) }
        do {
            let index = Disk.directory(Disk.support).appendingPathComponent("music-card-covers.json")
            try JSONEncoder().encode(updated).write(to: index, options: .atomic)
        } catch {
            if let newFile { try? FileManager.default.removeItem(at: newFile) }
            throw error
        }
        musicCardCovers = updated
        if let previous { try? FileManager.default.removeItem(at: previous) }
    }
    private func runtime(_ key: String, scripts: String) async throws -> ScriptRuntime {
        if let runtime = runtimes[key] { return runtime }
        if let start = starts[key] { return try await start.value }
        let task = Task { @MainActor in
            let runtime = ScriptRuntime(scope: key)
            runtime.update = { [weak self] log, url in self?.message = "音源更新：\(log)\n\(url)" }
            do { try await runtime.start(scripts); return runtime } catch { runtime.close(); throw error }
        }
        starts[key] = task
        do { let runtime = try await task.value; runtimes[key] = runtime; starts.removeValue(forKey: key); return runtime }
        catch { starts.removeValue(forKey: key); throw error }
    }
    func invalidate(_ id: String) { runtimes.removeValue(forKey: id)?.close(); starts.removeValue(forKey: id)?.cancel() }
    func onlineSearchTips(_ query: String, source: String, update: ([String]) -> Void) async {
#if DEBUG
        if UITestFixtures.active { return }
#endif
        guard !Task.isCancelled else { return }
        let keyword = SearchSuggestions.key(query)
        let allSources = SearchSuggestions.sources
        let sources = source == "all" ? allSources : allSources.filter { $0 == source }
        guard !keyword.isEmpty, query.count <= 100, !sources.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        var values: [String: [String]] = [:]
        var missing: [String] = []
        for provider in sources {
            if let entry = searchTipCache[provider + ":" + keyword], now - entry.stored < 60 { values[provider] = entry.tips }
            else { missing.append(provider) }
        }
        update(SearchSuggestions.merge(values, query: query, sources: sources))
        guard !missing.isEmpty, let runtime = try? await catalogRuntime(), !Task.isCancelled else { return }
        await withTaskGroup(of: (String, [String]).self) { group in
            for provider in missing {
                group.addTask { @MainActor in
                    let requestID = UUID().uuidString
                    let args: JSONObject = ["source": provider, "query": query, "requestID": requestID]
                    let cancel = "SoundShelfCatalog('cancel-search-tips', {requestID: \(quote(requestID))})"
                    let result = try? await runtime.call("SoundShelfCatalog('search-tips', \(jsonText(args)))", timeout: 2, onAbort: cancel)
                    let tips = (result as? JSONObject)?["tips"] as? [String] ?? []
                    return (provider, tips.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
                }
            }
            for await (provider, tips) in group {
                guard !Task.isCancelled else { group.cancelAll(); return }
                guard !tips.isEmpty else { continue }
                if searchTipCache.count >= 100, let oldest = searchTipCache.min(by: { $0.value.stored < $1.value.stored })?.key {
                    searchTipCache.removeValue(forKey: oldest)
                }
                searchTipCache[provider + ":" + keyword] = (ProcessInfo.processInfo.systemUptime, tips)
                values[provider] = tips
                update(SearchSuggestions.merge(values, query: query, sources: sources))
            }
        }
    }
    private func catalogRuntime(fresh: ScriptRuntime? = nil) async throws -> ScriptRuntime {
        if fresh == nil, let existing = runtimes["catalog"] { return existing }
        if fresh == nil, let starting = starts["catalog"] { return try await starting.value }
        guard let url = Bundle.main.url(forResource: "catalog.bundle", withExtension: "js", subdirectory: "Runtime") else {
            throw AppFailure.message("音乐目录资源缺失")
        }
        let scripts = try String(contentsOf: url, encoding: .utf8)
        if let fresh { try await fresh.start(scripts); return fresh }
        return try await runtime("catalog", scripts: scripts)
    }
    func startSongComments(in runtime: ScriptRuntime) async throws {
        _ = try await catalogRuntime(fresh: runtime)
    }
    func songCommentTrack(_ item: MediaItem, playbackDuration: Double) -> JSONObject {
        var track = item
        if item.source == "offline" {
            let local = item.raw
            if let original = downloads.first(where: {
                $0.storageID == local.string("_musicFolder") && $0.filename == local.string("filename")
            }) {
                track = original.item
            }
        }
        let raw = track.raw
        let artist = raw.string("artist", "displayArtist", "singer")
        let duration = max(track.duration, playbackDuration)
        let match: JSONObject = [
            "title": track.title,
            "artist": artist.isEmpty ? track.subtitle : artist,
            "album": raw.string("album", "albumName"),
            "duration": duration.isFinite ? duration : 0
        ]
        if let platform = Platform(rawValue: track.source), platform != .all {
            return ["source": platform.rawValue, "music": track.onlineMusicInfo, "match": match]
        }
        return ["match": match]
    }
    func catalog(_ operation: String, _ args: JSONObject, refresh: Bool = false) async throws -> JSONObject {
        if operation == "chart-cover", !ChartArtworkSettings.topCoverEnabled { return ["list": [JSONObject]()] }
        guard !refresh, operation == "chart-cover" || operation == "chart-covers" else {
            return try await loadCatalog(operation, args, refresh: refresh)
        }
        let key = operation + jsonText(args)
        if let request = coverRequests[key] { return try await request.value }
        let request = Task { try await self.loadCatalog(operation, args, refresh: false) }
        coverRequests[key] = request
        defer { coverRequests.removeValue(forKey: key) }
        return try await request.value
    }
    private func loadCatalog(_ operation: String, _ args: JSONObject, refresh: Bool, cacheIdentity: String? = nil) async throws -> JSONObject {
#if DEBUG
        if UITestFixtures.active { return UITestFixtures.catalog(operation, args: args, refresh: refresh) }
#endif
        let artworkLookup = operation == "chart-cover" || operation == "chart-covers"
        let wyPlaylistDetail = operation == "list" && args.string("source") == "wy"
        // A new namespace bypasses the old cached empty Migu artwork responses.
        // Keep first-song artwork separate from platform board artwork, also
        // bypassing older Migu responses that stored a board image as top art.
        let prefix = operation == "chart-cover" ? "chart-top-v3-" : artworkLookup ? "artwork-v2-" : operation == "charts" && args.string("source") == "mg" ? "charts-v2-" : "catalog-"
        let key = prefix + Disk.hash(operation + (cacheIdentity ?? jsonText(args))) + ".json"
        let file = Disk.directory(Disk.cache.appendingPathComponent("catalog")).appendingPathComponent(key)
        func validPlaylist(_ result: JSONObject) -> Bool {
            guard wyPlaylistDetail else { return true }
            guard let songs = result["list"] as? [JSONObject] else { return false }
            let total = Int(result.string("total"))
            let page = Int(args.string("page")) ?? 1
            return !songs.isEmpty || total == 0 || (page > 1 && result["more"] as? Bool == false)
        }
        if !refresh, let info = try? file.resourceValues(forKeys: [.contentModificationDateKey]), Date().timeIntervalSince(info.contentModificationDate ?? .distantPast) < 10800,
           let bytes = try? Data(contentsOf: file), let cached = try? JSONSerialization.jsonObject(with: bytes) as? JSONObject,
           operation != "lyric" || cached["lxlyric"] != nil,
           !artworkLookup || !cached.rows("list").isEmpty, validPlaylist(cached) { return cached }
        // A forced refresh also resets adapter memory (for example a cached QQ
        // chart period). Keep other pages' in-flight catalog requests intact.
        let fresh = refresh ? ScriptRuntime(scope: "catalog-refresh-" + UUID().uuidString) : nil
        defer { fresh?.close() }
        let runtime = try await catalogRuntime(fresh: fresh)
        do {
            guard let result = try await runtime.call("SoundShelfCatalog(\(quote(operation)),\(jsonText(args)))") as? JSONObject else { throw AppFailure.message("音乐平台未返回有效内容") }
            guard validPlaylist(result) else { throw AppFailure.message("暂时无法读取网易云歌单，请刷新重试。") }
            let hasArtwork = !artworkLookup || !result.rows("list").isEmpty
            let lyricLookup = operation == "lyric" || operation == "library-lyric"
            let completeMVCheck = operation != "song-mv-check" || result.object("result").count == args.rows("songs").count
            if hasArtwork && completeMVCheck && (!lyricLookup || !result.string("lyric", "lxlyric").isEmpty) {
                try JSONSerialization.data(withJSONObject: result).write(to: file, options: .atomic)
            }
            return result
        } catch {
            if !refresh, let bytes = try? Data(contentsOf: file), let cached = try? JSONSerialization.jsonObject(with: bytes) as? JSONObject,
               !artworkLookup || !cached.rows("list").isEmpty, validPlaylist(cached) { return cached }; throw error
        }
    }
    func install(_ data: Data, name: String, address: String, books: Bool) async throws {
        var plugin = try PluginArchive.read(data, name: name, address: address, books: books)
        let runtime = try await runtime(plugin.id, scripts: plugin.runtimeScript)
        do {
            if books {
                guard let sources = try await runtime.call("bookSources()") as? [JSONObject], !sources.isEmpty else { throw AppFailure.message("插件没有注册听书源") }
            } else { _ = try await runtime.call("lxInstallation()", timeout: 20) }
        } catch { invalidate(plugin.id); throw error }
        if let index = plugins.firstIndex(where: { ((!address.isEmpty && $0.address == address) || $0.name == plugin.name) && $0.books == plugin.books }) {
            let previous = plugins[index]; invalidate(previous.id); invalidate(plugin.id)
            plugin.id = previous.id; plugin.enabled = previous.enabled; plugins[index] = plugin
        } else { plugins.append(plugin) }
    }
    func updateSources() async {
        let installed = plugins.filter { $0.enabled && !$0.address.isEmpty }
        var failures: [String] = []
        for plugin in installed {
            do { try await installFromURL(plugin.address, books: plugin.books) }
            catch { failures.append(plugin.name + "：" + error.localizedDescription) }
        }
        defaults.set(Date(), forKey: "source-update-date")
        if !failures.isEmpty { message = failures.joined(separator: "\n") }
    }
    func refreshFollowed() async {
        for item in followed { _ = try? await catalog(item.kind == "chart" ? "chart" : "list", ["source": item.source, "id": item.catalogID, "page": 1], refresh: true) }
        if let nav { _ = try? await nav.get("getPlaylists") }
        defaults.set(Date(), forKey: "playlist-update-date")
    }
    func refreshIfDue() async {
#if DEBUG
        if UITestFixtures.active { return }
#endif
        let now = Date()
        if defaults.bool(forKey: "auto-source-updates"), now.timeIntervalSince(defaults.object(forKey: "source-update-date") as? Date ?? .distantPast) >= 86400 { await updateSources() }
        let interval = defaults.object(forKey: "playlist-update-hours") as? Int ?? 6
        if interval >= 0, now.timeIntervalSince(defaults.object(forKey: "playlist-update-date") as? Date ?? .distantPast) >= Double(interval * 3600) { await refreshFollowed() }
    }
    func installFromURL(_ address: String, books: Bool) async throws {
        guard let url = URL(string: address), ["https", "http"].contains(url.scheme ?? "") else { throw AppFailure.message("请填写 HTTP/HTTPS 插件直链") }
        let (bytes, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw AppFailure.message("插件下载失败") }
        try await install(bytes, name: url.lastPathComponent, address: address, books: books)
    }
    func installBundledBooks() async {
#if DEBUG
        if UITestFixtures.active { return }
#endif
        guard !defaults.bool(forKey: "bundled-books-installed") else { return }
        guard let url = Bundle.main.url(forResource: "Sources-v5.7", withExtension: "zip", subdirectory: "Runtime") else { return }
        do {
            try await install(Data(contentsOf: url), name: "ShunSources", address: "https://github.com/whykang/ssts--Android/releases/download/v5.7/Sources-v5.7.zip", books: true)
            defaults.set(true, forKey: "bundled-books-installed")
        } catch { message = error.localizedDescription }
    }
    func bookSources() async throws -> [JSONObject] {
#if DEBUG
        if UITestFixtures.active { return UITestFixtures.bookSources }
#endif
        await installBundledBooks()
        var sources: [JSONObject] = []
        for plugin in plugins where plugin.books && plugin.enabled {
            let runtime = try await runtime(plugin.id, scripts: plugin.runtimeScript)
            let rows = try await runtime.call("bookSources()") as? [JSONObject] ?? []
            sources += rows.filter { !$0.string("name").contains("网易云音乐") }.map { row in var row = row; row["_plugin"] = plugin.id; return row }
        }
        return sources
    }
    func bookCall(_ source: String, pluginID: String, action: String, args: [Any]) async throws -> Any {
#if DEBUG
        if UITestFixtures.active { return UITestFixtures.bookCall(action) }
#endif
        guard let plugin = plugins.first(where: { $0.id == pluginID && $0.enabled }) else { throw AppFailure.message("听书插件已停用或移除") }
        let runtime = try await runtime(plugin.id, scripts: plugin.runtimeScript)
        return try await runtime.call("bookCall(\(quote(source)),\(quote(action)),\(jsonText(args)))")
    }
    func cacheKey(_ item: MediaItem, quality: String? = nil) -> String {
        if OnlineDiscovery.podcastAudio(item) != nil { return item.id + ":podcast" }
        if item.source == "library", let nav {
            let settings = nav.playbackSettings(original: DSDAudioFormat.matches(item))
            return item.id + ":\(nav.identity):\(settings.bitrate):\(settings.format)"
        }
        return item.id + (item.kind == "episode" ? "" : ":\(quality ?? defaults.string(forKey: "quality") ?? "320k")")
    }
    var resolutionConfiguration: String {
        jsonText([String(resolutionRevision), String(connectionRevision), nav.map { $0.playbackSettings().bitrate } ?? ""] + ["quality", "nav-url", "nav-user", "nav-bitrate", "nav-bitrate-wifi", "nav-bitrate-mobile", "nav-format"].map { defaults.string(forKey: $0) ?? "" })
    }
    func cacheResolved(_ item: MediaItem, url: URL, headers: [String: String], source: String,
                       beforeTransfer: (@Sendable () async throws -> Void)? = nil) async -> URL? {
        let key: String
        let scope: CacheDownloadScope
        let allowsRanges: Bool
        if item.source == "library" {
            let account = item.raw.string("_account")
            guard nav?.identity == account, let variant = Navidrome.requestedAudioVariant(url) else { return nil }
            key = item.id + ":\(account):\(variant.bitrate):\(variant.format)"
            scope = .navidrome
            allowsRanges = variant.bitrate == "0" && variant.format == "raw"
        } else {
            let quality = item.kind == "song" ? source.components(separatedBy: " · ").last : nil
            key = cacheKey(item, quality: quality)
            scope = .online
            allowsRanges = true
        }
        let limit = defaults.object(forKey: item.kind == "episode" ? "book-cache" : "music-cache") as? Int ?? 512
        return await MediaCache.shared.store(key, url: url, headers: headers,
                                            books: item.kind == "episode", limitMB: limit, scope: scope,
                                            allowsRanges: allowsRanges, beforeTransfer: beforeTransfer)
    }
    func resolve(_ item: MediaItem, fallback: Bool = true, useLocal: Bool = true, quality requestedQuality: String? = nil, downloadOnly: Bool = false, resolvedSize: ((Int64?) -> Void)? = nil, progress: ((ResolutionNotice) -> Void)? = nil) async throws -> (URL, [String: String], String) {
        try Task.checkCancellation()
        if item.source == "library", item.raw.string("_account") != nav?.identity { throw AppFailure.message("音乐库账号已变更，请从当前音乐库选择歌曲") }
        if useLocal, let download = downloads.first(where: { $0.item.id == item.id && $0.folderID == nil }), FileManager.default.fileExists(atPath: Disk.documents.appendingPathComponent(download.filename).path) { return (Disk.documents.appendingPathComponent(download.filename), [:], "本机下载") }
        if useLocal, let cached = await MediaCache.shared.cached(cacheKey(item, quality: requestedQuality), books: item.kind == "episode") { return (cached, [:], "离线缓存") }
        if useLocal, item.source == "library", let nav, !DSDAudioFormat.matches(item) {
            // Wi-Fi and mobile data can use different quality settings. A
            // network change should not hide audio we already have on disk.
            let prefix = item.id + ":" + nav.identity + ":"
            let preferred = cacheKey(item)
            let keys = [prefix + "0:raw"] + ["320", "256", "192", "128"].flatMap { rate in
                ["mp3", "aac", "opus"].map { prefix + rate + ":" + $0 }
            }
            for key in keys where key != preferred {
                try Task.checkCancellation()
                if let cached = await MediaCache.shared.cached(key, books: false) {
                    guard self.nav?.identity == nav.identity else { throw AppFailure.message("音乐库账号已变更，请从当前音乐库选择歌曲") }
                    return (cached, [:], "离线缓存")
                }
            }
        }
        if useLocal && fallback && item.kind == "song" && item.source != "library" {
            for quality in ["master", "atmos_plus", "atmos", "hires", "flac24bit", "flac", "320k", "192k", "128k"] {
                if let cached = await MediaCache.shared.cached(cacheKey(item, quality: quality), books: false) { return (cached, [:], "离线缓存 · " + quality) }
            }
        }
        if item.source == "library" {
            guard let nav else { throw AppFailure.message("请先连接音乐库") }; return (try nav.stream(item), [:], "Navidrome")
        }
        if item.kind == "episode" {
            let result = try await bookCall(item.source, pluginID: item.raw.string("_plugin"), action: "audio", args: [item.key]) as? JSONObject ?? [:]
            guard let url = URL(string: result.string("url")) else { throw AppFailure.message("插件没有返回音频地址") }; return (url, result["headers"] as? [String: String] ?? [:], "听书插件")
        }
        if let url = OnlineDiscovery.podcastAudio(item) {
            let headers = ["Referer": "https://music.163.com/"]
            let label = "网易云播客"
            progress?(ResolutionNotice(phase: .validating, detail: label))
            let probe = AudioProbe(quality: "", downloadOnly: downloadOnly)
            try await probe.verify(url, headers: headers)
            resolvedSize?(probe.totalBytes)
            progress?(ResolutionNotice(phase: .success, detail: label))
            return (url, headers, label)
        }
        let quality = requestedQuality ?? defaults.string(forKey: "quality") ?? "320k"
        let ladder = ["master", "atmos_plus", "atmos", "hires", "flac24bit", "flac", "320k", "192k", "128k"]
        let qualities = fallback ? Array(ladder.dropFirst(ladder.firstIndex(of: quality) ?? 6)) : [quality]
        let sources = plugins.filter { !$0.books && $0.enabled }
        guard !sources.isEmpty else { throw AppFailure.message("请在音乐设置导入 LX JavaScript 音源") }
        var lastError = "音源解析失败"
        var capabilities: [String: JSONObject] = [:]
        func platforms(_ plugin: Plugin) async throws -> JSONObject {
            if let saved = capabilities[plugin.id] { return saved }
            try Task.checkCancellation()
            let runtime = try await runtime(plugin.id, scripts: plugin.runtimeScript)
            let value = try await runtime.call("lxPlatforms()", timeout: 20) as? JSONObject ?? [:]
            try Task.checkCancellation()
            capabilities[plugin.id] = value
            return value
        }
        var matches: [String: [MediaItem]] = [item.source: [item]]
        // Search other supported platforms lazily after the original recording fails.
        let alternatives = fallback ? Platform.allCases.map(\.rawValue).filter { $0 != "all" && $0 != item.source } : []
        for quality in qualities {
            for platform in [item.source] + alternatives {
                try Task.checkCancellation()
                if matches[platform] == nil {
                    var supported = false
                    for plugin in sources {
                        do { if try await platforms(plugin)[platform] != nil { supported = true; break } }
                        catch { try Task.checkCancellation(); lastError = error.localizedDescription; capabilities[plugin.id] = [:] }
                    }
                    guard supported else { matches[platform] = []; continue }
                    do {
                        progress?(ResolutionNotice(phase: .resolving, detail: "\(Platform(rawValue: platform)?.title ?? platform) · 正在查找同名歌曲"))
                        let result = try await catalog("search", ["source": platform, "query": item.title + " " + item.subtitle, "page": 1])
                        matches[platform] = result.rows("list").map { MediaItem($0) }.filter { SongMatch.same(item, $0) }.sorted { abs($0.duration - item.duration) < abs($1.duration - item.duration) }
                    } catch { try Task.checkCancellation(); matches[platform] = [] }
                }
                for candidate in matches[platform] ?? [] {
                    for plugin in sources {
                        try Task.checkCancellation()
                        let attempt = "\(plugin.name) · \(Platform(rawValue: platform)?.title ?? platform) · \(quality)"
                        do {
                            // Load sources only as needed. A verified winner returns
                            // immediately, before later scripts are initialized.
                            guard let advertised = try await platforms(plugin)[platform] as? JSONObject else { continue }
                            let supported = advertised["qualitys"] as? [String] ?? []
                            guard supported.isEmpty || supported.contains(quality) else { continue }
                            activity = attempt
                            progress?(ResolutionNotice(phase: .resolving, detail: attempt))
                            let runtime = try await runtime(plugin.id, scripts: plugin.runtimeScript)
                            let result = try await runtime.call("lxResolve(\(quote(platform)),\(quote(quality)),\(jsonText(candidate.onlineMusicInfo)))", timeout: 35) as? JSONObject ?? [:]
                            try Task.checkCancellation()
                            guard let url = URL(string: result.string("url")), ["http", "https"].contains(url.scheme ?? "") else { throw AppFailure.message("音源没有返回有效音频地址") }
                            let headers = result["headers"] as? [String: String] ?? [:]
                            progress?(ResolutionNotice(phase: .validating, detail: attempt))
                            let probe = AudioProbe(quality: quality, downloadOnly: downloadOnly)
                            try await probe.verify(url, headers: headers); try Task.checkCancellation()
                            resolvedSize?(probe.totalBytes)
                            progress?(ResolutionNotice(phase: .success, detail: attempt))
                            return (url, headers, attempt)
                        } catch {
                            try Task.checkCancellation()
                            lastError = error.localizedDescription
                            progress?(ResolutionNotice(phase: .failure, detail: attempt + " · " + lastError))
                        }
                    }
                }
            }
        }
        throw AppFailure.message(lastError)
    }
    func lyrics(_ item: MediaItem) async -> String {
        let document = await lyricDocument(item, preferWordTiming: PlayerLyricPreferences.prefersWordTiming)
        return document.text.isEmpty ? document.lines.map(\.text).joined(separator: "\n") : document.text
    }

    func embeddedLyrics(for item: MediaItem) -> PlaybackLyrics {
        let raw = item.raw
        let meta = raw.object("meta")
        let text = raw.string("lrc", "lyric")
        let embedded = (text.isEmpty ? meta.string("lrc", "lyric") : text).trimmingCharacters(in: .whitespacesAndNewlines)
        let isLink = embedded.lowercased().hasPrefix("http://") || embedded.lowercased().hasPrefix("https://")
        let timed = raw.string("lxlyric")
        return PlaybackLyrics(text: isLink ? "" : embedded, wordTimed: timed.isEmpty ? meta.string("lxlyric") : timed)
    }

    private func sharedLyrics(_ key: String, fetch: @escaping @MainActor () async -> PlaybackLyrics) async -> PlaybackLyrics {
        if let saved = lyricResults[key], Date().timeIntervalSince(saved.date) < (saved.document.hasContent ? 10_800 : 30) {
            return saved.document
        }
        if let request = lyricRequests[key] { return await request.value }
        guard !Task.isCancelled else { return PlaybackLyrics(text: "") }
        let request = Task(priority: .utility) { await fetch() }
        lyricRequests[key] = request
        let document = await request.value
        lyricRequests.removeValue(forKey: key)
        rememberLyrics(document, key: key)
        return document
    }

    private func rememberLyrics(_ document: PlaybackLyrics, key: String) {
        if lyricResults[key] == nil, lyricResults.count >= 128,
           let oldest = lyricResults.min(by: { $0.value.date < $1.value.date })?.key {
            lyricResults.removeValue(forKey: oldest)
        }
        lyricResults[key] = (Date(), document)
    }

    private func storedLibraryLyrics(_ key: String, online: Bool = false) async -> PlaybackLyrics? {
        if let saved = lyricResults[key]?.document, saved.hasContent { return saved }
        guard let document = await LibraryLyricCache.shared.read(key, migrateOnline: online) else { return nil }
        rememberLyrics(document, key: key)
        return document
    }

    private func matchedLyricsKey(_ item: MediaItem, preferWordTiming: Bool, excluding source: String = "") -> String {
        "matched-lyrics:\(item.id):\(preferWordTiming):\(source)"
    }

    private func libraryLyricRank(_ document: PlaybackLyrics, online: Bool, preferWordTiming: Bool) -> Int {
        guard document.hasContent else { return 0 }
        // With word timing enabled, timed server lyrics outrank untimed online lyrics.
        return (preferWordTiming && document.hasWordTiming ? 2 : 0) + (online ? 2 : 1)
    }

    func cachedLibraryLyrics(_ item: MediaItem, preferWordTiming: Bool) async -> (document: PlaybackLyrics, rank: Int, complete: Bool)? {
        guard item.source == "library", let account = nav?.identity,
              item.raw.string("_account") == account else { return nil }
        let onlineEnabled = PlayerLyricPreferences.usesOnlineLibraryLyrics
        var online: PlaybackLyrics?
        if onlineEnabled {
            for preference in [preferWordTiming, !preferWordTiming] {
                let key = matchedLyricsKey(item, preferWordTiming: preference)
                if let saved = await storedLibraryLyrics(key, online: true) {
                    if !preferWordTiming || saved.hasWordTiming {
                        guard !Task.isCancelled, nav?.identity == account, PlayerLyricPreferences.usesOnlineLibraryLyrics else { return nil }
                        return (saved, libraryLyricRank(saved, online: true, preferWordTiming: preferWordTiming), true)
                    }
                    if online == nil { online = saved }
                }
            }
        }
        let native = await storedLibraryLyrics("navidrome-lyrics:" + item.id)
        guard !Task.isCancelled, nav?.identity == account,
              onlineEnabled == PlayerLyricPreferences.usesOnlineLibraryLyrics else { return nil }
        if preferWordTiming, let native, native.hasWordTiming { return (native, 3, !onlineEnabled) }
        if let online { return (online, 2, false) }
        return native.map { ($0, 1, !onlineEnabled) }
    }

    func lyricDocument(_ item: MediaItem, preferWordTiming: Bool, showEmbedded: ((PlaybackLyrics) -> Void)? = nil) async -> PlaybackLyrics {
        var fallback = embeddedLyrics(for: item)
        if item.source == "offline" { return await LocalMusicFolder.lyrics(for: item) ?? fallback }
        if item.kind == "song", let saved = downloads.first(where: { $0.id == item.id && $0.lyricFilename != nil }),
           let local = await LocalMusicFolder.lyrics(for: saved.localSong), local.hasContent {
            if item.source != "library" || !PlayerLyricPreferences.usesOnlineLibraryLyrics { return local }
            if !fallback.hasWordTiming || local.hasWordTiming { fallback = local }
        }
        if item.source == "library" {
            return await libraryLyrics(item, embedded: fallback, preferWordTiming: preferWordTiming, showFallback: showEmbedded)
        }
        if fallback.hasWordTiming || (!preferWordTiming && !fallback.text.isEmpty) { return fallback }
        guard let platform = Platform(rawValue: item.source), platform != .all, !Task.isCancelled else { return fallback }

        // Chart and playlist entries can embed only ordinary LRC even when
        // the provider has a word-timed version for the same track.
        if fallback.hasContent { showEmbedded?(fallback) }
        var preferred = fallback
        let key = "provider-lyrics:" + item.id
        let fetched = await sharedLyrics(key) {
            guard let result = try? await self.loadCatalog("lyric", ["source": item.source, "music": item.onlineMusicInfo],
                                                           refresh: false, cacheIdentity: key) else { return PlaybackLyrics(text: "") }
            let text = result.string("lyric"), timed = result.string("lxlyric")
            return PlaybackLyrics(text: text.isEmpty && !timed.isEmpty ? fallback.text : text, wordTimed: timed)
        }
        if fetched.hasContent, fetched.hasWordTiming || !fallback.hasContent { preferred = fetched }
        guard preferWordTiming, !preferred.hasWordTiming, !Task.isCancelled else { return preferred }
        if !fallback.hasContent, preferred.hasContent { showEmbedded?(preferred) }
        let matched = await matchedOnlineLyrics(item, preferWordTiming: true, excluding: item.source)
        return matched.hasWordTiming ? matched : preferred
    }
    private func matchedOnlineLyrics(_ item: MediaItem, preferWordTiming: Bool, excluding source: String = "") async -> PlaybackLyrics {
        let library = item.source == "library"
        let info = library ? item.raw : item.onlineMusicInfo
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = (library ? info.string("artist", "displayArtist", "singer") : info.string("singer", "artist", "displayArtist"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !artist.isEmpty, !Task.isCancelled else { return PlaybackLyrics(text: "") }
        let key = matchedLyricsKey(item, preferWordTiming: preferWordTiming, excluding: source)
        if library, let saved = await storedLibraryLyrics(key, online: true) { return saved }
        let album = library ? info.string("album", "albumName") : info.string("albumName", "album")
        return await sharedLyrics(key) {
            let result = try? await self.loadCatalog("library-lyric", [
                "title": title, "artist": artist, "album": album, "duration": item.duration,
                "preferWordTiming": preferWordTiming, "excludeSource": source
            ], refresh: false, cacheIdentity: key)
            let document = PlaybackLyrics(text: result?.string("lyric") ?? "", wordTimed: result?.string("lxlyric") ?? "")
            if library { await LibraryLyricCache.shared.write(document, key: key) }
            return document
        }
    }
    private func navidromeLyrics(_ item: MediaItem, from server: Navidrome) async -> PlaybackLyrics {
        let key = "navidrome-lyrics:" + item.id
        if let saved = await storedLibraryLyrics(key) { return saved }
        return await sharedLyrics(key) {
            let document = await server.lyricDocument(item)
            await LibraryLyricCache.shared.write(document, key: key)
            return document
        }
    }
    private func libraryLyrics(_ item: MediaItem, embedded: PlaybackLyrics, preferWordTiming: Bool,
                               showFallback: ((PlaybackLyrics) -> Void)?) async -> PlaybackLyrics {
        guard let server = nav, item.raw.string("_account") == server.identity else { return embedded }
        let onlineEnabled = PlayerLyricPreferences.usesOnlineLibraryLyrics
        if !onlineEnabled, preferWordTiming, embedded.hasWordTiming { return embedded }
        let cached = await cachedLibraryLyrics(item, preferWordTiming: preferWordTiming)
        guard !Task.isCancelled, nav?.identity == server.identity,
              onlineEnabled == PlayerLyricPreferences.usesOnlineLibraryLyrics else { return embedded }
        if let cached, cached.complete { return cached.document }
        if !onlineEnabled {
            let document = await navidromeLyrics(item, from: server)
            guard !Task.isCancelled, nav?.identity == server.identity,
                  !PlayerLyricPreferences.usesOnlineLibraryLyrics else { return embedded }
            return document.hasContent ? document : embedded
        }
        let embeddedRank = libraryLyricRank(embedded, online: false, preferWordTiming: preferWordTiming)
        let available = cached.flatMap { $0.rank >= embeddedRank ? $0.document : nil } ?? embedded
        let availableRank = max(cached?.rank ?? 0, embeddedRank)
        if availableRank > 0 { showFallback?(available) }
        return await withTaskGroup(of: (online: Bool, document: PlaybackLyrics).self) { group in
            group.addTask { @MainActor in (false, await self.navidromeLyrics(item, from: server)) }
            group.addTask { @MainActor in
                (true, await self.matchedOnlineLyrics(item, preferWordTiming: preferWordTiming))
            }
            var best = available
            var bestRank = availableRank
            let highestRank = preferWordTiming ? 4 : 2
            for await result in group {
                guard !Task.isCancelled, nav?.identity == server.identity,
                      PlayerLyricPreferences.usesOnlineLibraryLyrics else { group.cancelAll(); return embedded }
                let rank = libraryLyricRank(result.document, online: result.online, preferWordTiming: preferWordTiming)
                guard rank > bestRank else { continue }
                best = result.document
                bestRank = rank
                showFallback?(best)
                if rank == highestRank { group.cancelAll(); break }
            }
            return best
        }
    }
    func hasDownload(_ item: MediaItem) -> Bool {
        downloads.contains { $0.id == item.id && ($0.folderID != nil || FileManager.default.fileExists(atPath: Disk.documents.appendingPathComponent($0.filename).path)) }
    }
    var localMusicFolder: MusicFolder? { scanMusicFolder ?? downloadMusicFolder }
    var downloadedSongs: [MediaItem] {
        downloads.filter { entry in
            entry.item.kind == "song" && (entry.folderID != nil ||
                FileManager.default.fileExists(atPath: Disk.documents.appendingPathComponent(entry.filename).path))
        }.map(\.localSong)
    }
    func localFolderSongs(_ folder: MusicFolder, refresh: Bool = false) async throws -> [MediaItem] {
        let files: [MediaItem]
        if !refresh, let scan = scannedMusic, scan.folder == folder.id { files = scan.files }
        else {
            let revision = localMusicRevision
            files = try await LocalMusicFolder.scan(folder)
            try Task.checkCancellation()
            if localMusicRevision == revision { scannedMusic = (folder.id, files) }
        }
        let known = Dictionary(downloads.filter { $0.folderID == folder.id }.map { ($0.filename, $0.item) }, uniquingKeysWith: { first, _ in first })
        return files.map { file in
            guard let original = known[file.raw.string("filename")] else { return file }
            var song = file
            song.title = original.title
            song.subtitle = original.subtitle
            if song.cover.isEmpty && original.source != "library" { song.cover = original.cover }
            return song
        }
    }
    func externalMusicFile(_ item: MediaItem, useDownloads: Bool) async throws -> ScopedMusicFile? {
        if item.source == "library", item.raw.string("_account") != nav?.identity { return nil }
        if item.source == "offline" {
            let raw = item.raw
            let folderID = raw.string("_musicFolder"), filename = raw.string("filename")
            if folderID == LocalMusicFolder.documentsID,
               !downloads.contains(where: { $0.item.kind == "song" && $0.folderID == nil && $0.filename == filename }) {
                throw AppFailure.message("本机歌曲已移除")
            }
            return try await LocalMusicFolder.open(folderID: folderID, filename: filename)
        }
        guard useDownloads, item.kind == "song",
              let entry = downloads.first(where: { $0.id == item.id }), let folderID = entry.folderID else { return nil }
        let file = try? await LocalMusicFolder.open(folderID: folderID, filename: entry.filename)
        if item.source == "library", item.raw.string("_account") != nav?.identity { return nil }
        return file
    }
    func hasExternalMusicFile(_ item: MediaItem) -> Bool {
        item.source == "offline" || downloads.contains { $0.id == item.id && $0.folderID != nil }
    }
    func moveDownload(_ entry: DownloadedItem, to folder: MusicFolder) async throws {
        guard entry.folderID == nil, entry.item.kind == "song", !downloading.contains(entry.id),
              downloads.contains(where: { $0.id == entry.id && $0.filename == entry.filename }),
              movingDownloads.insert(entry.id).inserted else { return }
        defer { movingDownloads.remove(entry.id) }
        let source = Disk.documents.appendingPathComponent(entry.filename)
        let name = LocalMusicFolder.filename(for: entry.item, fileExtension: source.pathExtension)
        let sidecars = entry.sidecarFilenames.map { Disk.documents.appendingPathComponent($0) }.filter {
            FileManager.default.fileExists(atPath: $0.path)
        }
        let filename = try await LocalMusicFolder.copy(source, sidecars: sidecars, to: folder, filename: name)
        // Keep the original listing when it cannot be removed. The exported copy is complete.
        do { try FileManager.default.removeItem(at: source) }
        catch { throw AppFailure.message("歌曲已复制到所选文件夹，原文件未能移除：\(error.localizedDescription)") }
        for sidecar in sidecars { try? FileManager.default.removeItem(at: sidecar) }
        if let index = downloads.firstIndex(where: { $0.id == entry.id }) {
            var moved = entry.relocated(filename: filename, folderID: folder.id)
            if !sidecars.contains(where: { $0.pathExtension == "jpg" }) { moved.coverFilename = nil }
            if !sidecars.contains(where: { $0.pathExtension == "lrc" }) { moved.lyricFilename = nil }
            downloads[index] = moved
        }
        localMusicFolderChanged()
    }
    func localMusicFolderChanged() {
        scannedMusic = nil
        localMusicRevision += 1
    }
    func removeDownloadFailure(_ id: String) {
        guard downloadFailures.removeValue(forKey: id) != nil else { return }
        downloadActivity.removeAll { $0.id == id }
    }
    private func beginDownload(_ item: MediaItem) {
        downloadFailures.removeValue(forKey: item.id)
        if !downloadActivity.contains(where: { $0.id == item.id }) { downloadActivity.append(item) }
        downloading.insert(item.id)
    }
    private func endDownload(_ item: MediaItem, error: Error? = nil) {
        if let error { downloadFailures[item.id] = error.localizedDescription }
        else { downloadActivity.removeAll { $0.id == item.id } }
        downloading.remove(item.id)
    }
    func downloadEpisodes(_ items: [MediaItem]) {
        var seen = Set<String>()
        let pending = items.filter { $0.kind == "episode" && seen.insert($0.id).inserted && !downloading.contains($0.id) && !hasDownload($0) }
        guard !pending.isEmpty else { message = "所选章节已下载或正在下载"; return }
        chapterDownloadQueue += pending
        for item in pending { beginDownload(item) }
        message = "已加入下载 \(pending.count) 个章节"
        guard chapterDownloadTask == nil else { return }
        // Resolve and save one chapter at a time. A large selection must not
        // open hundreds of plugin/audio requests or replace the playing queue.
        chapterDownloadTask = Task {
            var completed = 0, failures = 0, firstFailure = ""
            while !chapterDownloadQueue.isEmpty {
                let item = chapterDownloadQueue.removeFirst()
                do { try await saveDownload(item); completed += 1; endDownload(item) }
                catch {
                    failures += 1
                    endDownload(item, error: error)
                    if firstFailure.isEmpty { firstFailure = item.title + "：" + error.localizedDescription }
                }
            }
            chapterDownloadTask = nil
            message = failures == 0 ? "已保存 \(completed) 个章节到本机" : "已保存 \(completed) 个章节，\(failures) 个下载失败\n" + firstFailure
        }
    }
    func download(_ item: MediaItem) async {
        if item.kind == "episode" { downloadEpisodes([item]); return }
        guard canStartMusicDownload(item) else { return }
        beginDownload(item)
        await finishMusicDownload(item, folder: downloadMusicFolder, option: nil)
    }
    func enqueueMusicDownload(_ item: MediaItem, option: MusicDownloadOption) throws {
        guard option.itemID == item.id, canStartMusicDownload(item) else { throw AppFailure.message("歌曲正在下载或移动，请稍后重试") }
        beginDownload(item)
        let folder = downloadMusicFolder
        Task { await finishMusicDownload(item, folder: folder, option: option) }
    }
    private func canStartMusicDownload(_ item: MediaItem) -> Bool {
        item.kind == "song" && item.source != "offline" && !downloading.contains(item.id) && !movingDownloads.contains(item.id)
    }
    private func finishMusicDownload(_ item: MediaItem, folder: MusicFolder?, option: MusicDownloadOption?) async {
        do {
            try await saveDownload(item, folder: folder, option: option)
            endDownload(item)
            message = folder == nil ? "已保存到本机" : "已保存到指定目录"
        }
        catch { endDownload(item, error: error); message = error.localizedDescription }
    }
    private func saveDownload(_ item: MediaItem, folder: MusicFolder? = nil, option: MusicDownloadOption? = nil) async throws {
        let quality = defaults.string(forKey: "quality") ?? "320k"
        let resolved: (URL, [String: String], String)
        if let option {
            let ready = try await readyDownload(item, option: option)
            resolved = (ready.url, ready.headers, "")
        } else if item.source == "library", item.kind != "episode" {
            guard let nav, item.raw.string("_account") == nav.identity else { throw AppFailure.message("音乐库账号已变更，请从当前音乐库选择歌曲") }
            resolved = (try nav.stream(item, original: true), [:], "Navidrome")
        } else { resolved = try await resolve(item, fallback: false, useLocal: false, quality: quality) }
        guard resolved.0.isFileURL || ["http", "https"].contains(resolved.0.scheme?.lowercased() ?? "") else { throw AppFailure.message("下载地址无效") }
        guard resolved.0.pathExtension.lowercased() != "m3u8" else { throw AppFailure.message("该音频为流媒体，此书源暂不支持本机下载") }
        var request = URLRequest(url: resolved.0); request.allHTTPHeaderFields = resolved.1
        request.setValue(nil, forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.timeoutInterval = 90
        let temp: URL
        var temporaryFile: URL?
        defer { if let temporaryFile { try? FileManager.default.removeItem(at: temporaryFile) } }
        if resolved.0.isFileURL { temp = resolved.0 }
        else {
            let (file, response) = try await URLSession.shared.download(for: request)
            temporaryFile = file
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  !(http.mimeType ?? "").contains("text"), !(http.mimeType ?? "").contains("json"),
                  !(http.mimeType ?? "").contains("mpegurl") else { throw AppFailure.message("下载返回了无效音频") }
            let length = Int64((try file.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0)
            guard length > 0, response.expectedContentLength <= 0 || length == response.expectedContentLength else { throw AppFailure.message("音频下载不完整，请重试") }
            temp = file
        }
        let handle = try FileHandle(forReadingFrom: temp); let header = try handle.read(upToCount: 32) ?? Data(); try handle.close()
        let ext: String
        if let dsd = DSDAudioFormat.container(temp) {
            guard DSDAudioFormat.validOriginal(temp) else { throw AppFailure.message("DSD 原文件下载不完整，请重试") }
            ext = dsd
        }
        else if header.starts(with: Data("fLaC".utf8)) { ext = "flac" }
        else if header.starts(with: Data("OggS".utf8)) { ext = "ogg" }
        else if header.starts(with: Data("RIFF".utf8)) { ext = "wav" }
        else if header.count >= 8 && String(decoding: header[4..<8], as: UTF8.self) == "ftyp" { ext = "m4a" }
        else if header.count >= 2 && header[0] == 255 && header[1] & 246 == 240 { ext = "aac" }
        else if header.starts(with: Data("ID3".utf8)) || (header.count >= 2 && header[0] == 255 && header[1] & 224 == 224) { ext = "mp3" }
        else { throw AppFailure.message(item.kind == "episode" ? "此书源的音频格式暂不支持本机下载" : "下载格式暂不支持；HLS 请使用服务器下载") }
        // Write the replacement before retiring the previous download, including same-format upgrades.
        let filename = Disk.hash(item.id) + "-" + UUID().uuidString + "." + ext
        let target = Disk.documents.appendingPathComponent(filename)
        let asset = AVURLAsset(url: target)
        try FileManager.default.copyItem(at: temp, to: target)
        var saved = DownloadedItem(item: item, filename: filename)
        var sidecars: [URL] = []
        do {
            if ext != "dsf", ext != "dff" {
                let playable = try await asset.load(.isPlayable)
                let tracks = try await asset.loadTracks(withMediaType: .audio)
                guard playable, !tracks.isEmpty else { throw AppFailure.message("下载音频无法播放，请重试") }
            }
            if item.kind == "song" {
                async let cover = musicDownloadCover(item, asset: asset)
                async let lyrics = musicDownloadLyrics(item, asset: asset)
                let assets: [(String, Data?)] = [("jpg", await cover), ("lrc", await lyrics)]
                for (suffix, data) in assets {
                    guard let data else { continue }
                    let file = target.deletingPathExtension().appendingPathExtension(suffix)
                    try data.write(to: file, options: .atomic)
                    sidecars.append(file)
                    if suffix == "jpg" { saved.coverFilename = file.lastPathComponent }
                    else { saved.lyricFilename = file.lastPathComponent }
                }
            }
            if let folder {
                let name = LocalMusicFolder.filename(for: item, fileExtension: ext)
                let exported = try await LocalMusicFolder.copy(target, sidecars: sidecars, to: folder, filename: name)
                saved = saved.relocated(filename: exported, folderID: folder.id)
                try? FileManager.default.removeItem(at: target)
                for file in sidecars { try? FileManager.default.removeItem(at: file) }
            }
        } catch {
            try? FileManager.default.removeItem(at: target)
            for file in sidecars { try? FileManager.default.removeItem(at: file) }
            throw error
        }
        let previous = downloads.filter { $0.item.id == item.id && $0.folderID == nil }
        downloads = downloads.filter { $0.id != item.id } + [saved]
        for old in previous {
            for name in [old.filename] + old.sidecarFilenames {
                try? FileManager.default.removeItem(at: Disk.documents.appendingPathComponent(name))
            }
        }
        if item.kind == "song" { localMusicFolderChanged() }
    }
    private func musicDownloadCover(_ item: MediaItem, asset: AVURLAsset) async -> Data? {
        let previous = downloads.first { $0.id == item.id && $0.coverFilename != nil }
        let urls = [previous.flatMap { artwork($0.localSong) }, artwork(item)].compactMap { $0 }
        for url in urls {
            if let image = await ArtworkCache.shared.image(url),
               let jpeg = await Task.detached(priority: .utility, operation: { image.jpegData(compressionQuality: 0.88) }).value {
                return jpeg
            }
        }
        guard let metadata = try? await asset.load(.commonMetadata),
              let entry = metadata.first(where: { $0.identifier == .commonIdentifierArtwork }),
              let data = try? await entry.load(.dataValue) else { return nil }
        return await Task.detached(priority: .utility) { try? PlaylistCoverImage.prepareCard(data) }.value
    }
    private func musicDownloadLyrics(_ item: MediaItem, asset: AVURLAsset) async -> Data? {
        let document = await lyricDocument(item, preferWordTiming: true)
        let text: String
        if document.hasContent { text = document.localLRC }
        else { text = (try? await asset.load(.lyrics)) ?? "" }
        let data = Data(text.utf8)
        return data.isEmpty || data.count > 1_048_576 ? nil : data
    }
    func deleteLocalSong(_ song: MediaItem) async throws {
        let raw = song.raw
        let folderID = raw.string("_musicFolder"), filename = raw.string("filename")
        guard song.source == "offline", !folderID.isEmpty, !filename.isEmpty else { return }
        let entry = downloads.first { $0.item.kind == "song" && $0.storageID == folderID && $0.filename == filename }
        if folderID == LocalMusicFolder.documentsID, entry == nil { return }
        if let entry {
            guard !downloading.contains(entry.id), movingDownloads.insert(entry.id).inserted else {
                throw AppFailure.message("歌曲正在下载或移动，请稍后重试")
            }
        }
        defer { if let entry { movingDownloads.remove(entry.id) } }
        try await LocalMusicFolder.delete(folderID: folderID, filename: filename, sidecars: entry?.sidecarFilenames ?? [])
        if let entry { downloads.removeAll { $0.id == entry.id && $0.filename == filename } }
    }
    func deleteDownload(_ id: String) {
        guard !movingDownloads.contains(id), !downloading.contains(id),
              let item = downloads.first(where: { $0.id == id && $0.folderID == nil }) else { return }
        let url = Disk.documents.appendingPathComponent(item.filename)
        do {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            for name in item.sidecarFilenames {
                try? FileManager.default.removeItem(at: Disk.documents.appendingPathComponent(name))
            }
            downloads.removeAll { $0.id == id }
        } catch { message = error.localizedDescription }
    }
    func server(_ path: String, method: String = "GET", body: JSONObject? = nil) async throws -> JSONObject {
#if DEBUG
        if UITestFixtures.active { return ["jobs": []] }
#endif
        guard let url = URL(string: (defaults.string(forKey: "server-url") ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/")) + path), ["https", "http"].contains(url.scheme ?? "") else { throw AppFailure.message("请先配置下载服务器") }
        var request = URLRequest(url: url); request.httpMethod = method; request.setValue("Bearer " + Keychain.read("server-token"), forHTTPHeaderField: "Authorization")
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body); request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw AppFailure.message("下载服务器请求失败") }
        return (try JSONSerialization.jsonObject(with: data)) as? JSONObject ?? [:]
    }
    func downloadQualities(_ item: MediaItem, destination: MusicDownloadDestination) async throws -> [String] {
        if destination == .local, item.kind == "song", item.source == "library" {
            _ = try originalLibraryDownloadURL(item)
            return ["original"]
        }
        guard item.kind == "song", Platform(rawValue: item.source) != nil, item.source != "all" else { throw AppFailure.message("请从在线音乐列表选择歌曲") }
        if destination == .server {
            guard let url = URL(string: defaults.string(forKey: "server-url") ?? ""), ["http", "https"].contains(url.scheme ?? ""), url.host != nil else { throw AppFailure.message("请先配置下载服务器") }
        }
        let sources = plugins.filter { !$0.books && $0.enabled }
        guard !sources.isEmpty else { throw AppFailure.message("请在音乐设置导入 LX JavaScript 音源") }
        var supported: Set<String> = []
        var lastError = "没有音源支持此音乐平台"
        for plugin in sources {
            do {
                try Task.checkCancellation()
                let runtime = try await runtime(plugin.id, scripts: plugin.runtimeScript)
                let platforms = try await runtime.call("lxPlatforms()", timeout: 20) as? JSONObject ?? [:]
                guard let advertised = platforms[item.source] as? JSONObject else { continue }
                let qualities = advertised["qualitys"] as? [String] ?? []
                supported.formUnion(qualities.isEmpty ? MusicDownloadOption.platformQualities(item.source) : qualities)
            } catch { try Task.checkCancellation(); lastError = error.localizedDescription }
        }
        let ordered = MusicDownloadOption.qualities.filter { supported.contains($0) }
        guard !ordered.isEmpty else { throw AppFailure.message(lastError) }
        return ordered
    }
    private func originalLibraryDownloadURL(_ item: MediaItem) throws -> URL {
        guard let nav, item.raw.string("_account") == nav.identity else { throw AppFailure.message("音乐库账号已变更，请从当前音乐库选择歌曲") }
        return try nav.stream(item, original: true)
    }
    func prepareDownload(_ item: MediaItem, quality: String) async throws -> MusicDownloadOption {
        if item.source == "library", quality == "original" {
            let url = try originalLibraryDownloadURL(item)
            let probe = AudioProbe(quality: quality, downloadOnly: true)
            try await probe.verify(url, headers: [:])
            _ = try originalLibraryDownloadURL(item)
            return MusicDownloadOption(itemID: item.id, quality: quality, url: url, headers: [:], bytes: probe.totalBytes)
        }
        var bytes: Int64?
        let (url, headers, _) = try await resolve(item, fallback: false, useLocal: false, quality: quality, downloadOnly: true, resolvedSize: { bytes = $0 })
        guard !url.isFileURL, !url.pathExtension.lowercased().contains("m3u8") else { throw AppFailure.message("此音质未返回可下载的音频文件") }
        return MusicDownloadOption(itemID: item.id, quality: quality, url: url, headers: headers, bytes: bytes)
    }
    private func readyDownload(_ item: MediaItem, option: MusicDownloadOption) async throws -> MusicDownloadOption {
        try Task.checkCancellation()
        guard option.itemID == item.id else { throw AppFailure.message("歌曲已变更，请重新选择下载音质") }
        if item.source == "library" { _ = try originalLibraryDownloadURL(item) }
        if Date().timeIntervalSince(option.preparedAt) < 120 { return option }
        return try await prepareDownload(item, quality: option.quality)
    }
    func push(_ item: MediaItem, option: MusicDownloadOption) async throws {
        let ready = try await readyDownload(item, option: option)
        _ = try await server("/v1/jobs", method: "POST", body: ["kind": "music", "url": ready.url.absoluteString, "headers": ready.headers, "title": item.title, "artist": item.subtitle, "quality": ready.quality, "album": item.raw.string("albumName", "album"), "source": item.source, "songId": item.key])
    }
}
