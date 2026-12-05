import Foundation

// Store the album identity on the server so the category survives reinstalls.
// Keep the user's editable description separate from this versioned suffix.
enum AlbumPlaylistTag {
    private static let prefix = "[YinLang:album:v1:"
    static func albumID(_ comment: String) -> String? {
        guard comment.hasSuffix("]"), let range = comment.range(of: prefix, options: .backwards),
              let data = Data(base64Encoded: String(comment[range.upperBound...].dropLast())),
              let id = String(data: data, encoding: .utf8), !id.isEmpty else { return nil }
        return id
    }
    static func description(_ comment: String) -> String {
        guard albumID(comment) != nil, let range = comment.range(of: prefix, options: .backwards) else { return comment }
        return String(comment[..<range.lowerBound]).trimmingCharacters(in: .newlines)
    }
    static func comment(_ description: String, albumID: String?) -> String {
        guard let albumID, !albumID.isEmpty else { return description }
        let marker = prefix + Data(albumID.utf8).base64EncodedString() + "]"
        return description.isEmpty ? marker : description + "\n\n" + marker
    }
    private static func key(_ account: String) -> String { "library-album-playlists:" + account }
    static func localIDs(_ account: String) -> [String: String] { UserDefaults.standard.dictionary(forKey: key(account)) as? [String: String] ?? [:] }
    static func remember(_ playlistID: String, albumID: String, account: String) {
        var ids = localIDs(account); ids[playlistID] = albumID; UserDefaults.standard.set(ids, forKey: key(account))
    }
    static func isAlbum(_ item: MediaItem) -> Bool {
        albumID(item.raw.string("comment")) != nil || localIDs(item.raw.string("_account"))[item.key] != nil
    }
}

@MainActor private enum LibraryPlaylistWrites {
    static var albums: Set<String> = []
}

extension AppStore {
    func playlistServer(account: String) throws -> Navidrome {
        guard !account.isEmpty else { throw AppFailure.message("缺少所选歌曲的音乐库信息，请返回重新选择") }
        guard let nav else { throw AppFailure.message("请先连接音乐库") }
        guard nav.identity == account else { throw AppFailure.message("音乐库账号已变更，请重新打开页面") }
        try Task.checkCancellation()
        return nav
    }
    func playlistSongIDs(_ items: [MediaItem], account: String) async throws -> [String] {
        let server = try playlistServer(account: account)
        var ids: [String] = []; var seen: Set<String> = []
        for item in items {
            guard item.source == "library", item.raw.string("_account") == account else { throw AppFailure.message("请选择当前音乐库中的歌曲或专辑") }
            _ = try playlistServer(account: account)
            let tracks: [String]
            if item.kind == "album" {
                tracks = try await server.get("getAlbum", [.init(name: "id", value: item.key)]).object("album").rows("song").map { $0.string("id") }
            } else { tracks = [item.key] }
            _ = try playlistServer(account: account)
            for id in tracks where !id.isEmpty && seen.insert(id).inserted { ids.append(id) }
        }
        guard !ids.isEmpty else { throw AppFailure.message("没有可加入歌单的歌曲") }
        return ids
    }
    func saveLibrarySongs(_ ids: [String], account: String, playlist: MediaItem? = nil, name: String = "") async throws -> Int {
        let server = try playlistServer(account: account)
        guard !ids.isEmpty else { throw AppFailure.message("没有可加入歌单的歌曲") }
        if let playlist {
            guard playlist.raw.string("_account") == account else { throw AppFailure.message("歌单不属于当前音乐库") }
            let current = try await server.playlist(playlist.key)
            _ = try playlistServer(account: account)
            guard server.canEdit(current) else { throw AppFailure.message("没有修改此歌单的权限") }
            var existing = Set(current.rows("entry").map { $0.string("id") })
            let additions = ids.filter { !$0.isEmpty && existing.insert($0).inserted }
            guard !additions.isEmpty else { return 0 }
            return try await appendLibrarySongs(additions, playlistID: playlist.key, account: account)
        }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw AppFailure.message("请输入歌单名称") }
        let first = Array(ids.prefix(50))
        let created = try await server.post("createPlaylist", [.init(name: "name", value: title)] + first.map { .init(name: "songId", value: $0) })
        if nav?.identity == account { libraryPlaylistsChanged() }
        if ids.count > first.count {
            let id = created.object("playlist").string("id")
            guard !id.isEmpty else { throw AppFailure.message("已创建歌单并加入前 \(first.count) 首，但服务器没有返回标识，请刷新检查") }
            do { _ = try await appendLibrarySongs(Array(ids.dropFirst(first.count)), playlistID: id, account: account) }
            catch { throw AppFailure.message("歌单“\(title)”已创建且已加入前 \(first.count) 首；\(error.localizedDescription)。请从已有歌单中选择它继续加入，避免重复新建") }
        }
        return ids.count
    }
    private func appendLibrarySongs(_ ids: [String], playlistID: String, account: String) async throws -> Int {
        var saved = 0
        do {
            for start in stride(from: 0, to: ids.count, by: 50) {
                let server = try playlistServer(account: account)
                let batch = Array(ids[start..<min(start + 50, ids.count)])
                _ = try await server.post("updatePlaylist", [.init(name: "playlistId", value: playlistID)] + batch.map { .init(name: "songIdToAdd", value: $0) })
                saved += batch.count
                if nav?.identity == account { libraryPlaylistsChanged() }
            }
        } catch {
            throw AppFailure.message("本次已确认加入 \(saved) 首，其余未完成：\(error.localizedDescription)。请刷新后重试，已存在的歌曲会跳过")
        }
        return saved
    }
    func saveAlbumPlaylist(_ item: MediaItem) async throws -> String {
        let account = item.raw.string("_account")
        let server = try playlistServer(account: account)
        guard item.kind == "album", item.source == "library" else { throw AppFailure.message("请选择音乐库专辑") }
        let operation = account + ":" + item.key
        guard LibraryPlaylistWrites.albums.insert(operation).inserted else { throw AppFailure.message("此专辑正在保存，请稍候") }
        defer { LibraryPlaylistWrites.albums.remove(operation) }
        let lists = try await server.get("getPlaylists").object("playlists").rows("playlist")
        _ = try playlistServer(account: account)
        let local = AlbumPlaylistTag.localIDs(account)
        let songs = try await playlistSongIDs([item], account: account)
        if let existing = lists.first(where: { server.ownsPlaylist($0) && (AlbumPlaylistTag.albumID($0.string("comment")) == item.key || local[$0.string("id")] == item.key) }) {
            let count = try await saveLibrarySongs(songs, account: account, playlist: libraryItem(existing, kind: "playlist"))
            if AlbumPlaylistTag.albumID(existing.string("comment")) != item.key {
                let latest = try await server.playlist(existing.string("id"))
                _ = try playlistServer(account: account)
                guard server.canEdit(latest) else { throw AppFailure.message("专辑歌曲已保存，但当前账号没有修改专辑分类的权限") }
                let comment = AlbumPlaylistTag.comment(AlbumPlaylistTag.description(latest.string("comment")), albumID: item.key)
                _ = try await server.post("updatePlaylist", [.init(name: "playlistId", value: existing.string("id")), .init(name: "comment", value: comment)])
                if nav?.identity == account { libraryPlaylistsChanged() }
            }
            return count == 0 ? "此专辑已在专辑歌单中" : "已为专辑歌单补齐 \(count) 首歌曲"
        }
        _ = try playlistServer(account: account)
        let first = Array(songs.prefix(50))
        let result = try await server.post("createPlaylist", [.init(name: "name", value: item.title)] + first.map { .init(name: "songId", value: $0) })
        let id = result.object("playlist").string("id")
        guard !id.isEmpty else {
            if nav?.identity == account { libraryPlaylistsChanged() }
            throw AppFailure.message("服务器已创建歌单，但没有返回标识，请刷新歌单检查")
        }
        AlbumPlaylistTag.remember(id, albumID: item.key, account: account)
        if nav?.identity == account { libraryPlaylistsChanged() }
        var classificationError = ""
        do {
            _ = try playlistServer(account: account)
            _ = try await server.post("updatePlaylist", [.init(name: "playlistId", value: id), .init(name: "comment", value: AlbumPlaylistTag.comment("", albumID: item.key))])
        } catch {
            classificationError = error.localizedDescription
        }
        if songs.count > first.count {
            do { _ = try await appendLibrarySongs(Array(songs.dropFirst(first.count)), playlistID: id, account: account) }
            catch { throw AppFailure.message("专辑歌单已建立并保存前 \(first.count) 首；\(error.localizedDescription)。再次点击加入可补齐剩余歌曲") }
        }
        if nav?.identity == account { libraryPlaylistsChanged() }
        if !classificationError.isEmpty { return "已保存整张专辑（\(songs.count) 首）；专辑分类暂存本机，服务器分类同步失败：\(classificationError)" }
        return "已加入专辑歌单（\(songs.count) 首）"
    }
}
