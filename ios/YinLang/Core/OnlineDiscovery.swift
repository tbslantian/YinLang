import Foundation

@MainActor
final class OnlineDiscovery {
    enum Category: String, CaseIterable, Identifiable {
        case featured, radar, newSongs, playlists, scenes, albums, podcasts, artists, mvs, charts, soda

        var id: Self { self }
        var title: String {
            switch self {
            case .featured: return "精选"
            case .radar: return "衍生雷达"
            case .newSongs: return "新歌速递"
            case .playlists: return "精品歌单"
            case .scenes: return "场景电台"
            case .albums: return "新碟播客"
            case .podcasts: return "播客"
            case .artists: return "歌手广场"
            case .mvs: return "MV 精选"
            case .charts: return "榜单速览"
            case .soda: return "汽水专栏"
            }
        }

        var sources: [String] {
            switch self {
            case .featured, .playlists: return ["tx", "wy", "kg", "kw", "mg", "qishui", "ytm"]
            case .radar: return ["tx", "wy", "kg", "kw", "qishui", "ytm", "deezer"]
            case .newSongs: return ["kg", "tx", "wy", "kw", "mg", "qishui", "apple", "deezer", "ytm", "bili"]
            case .scenes: return ["qishui", "tx", "kg", "ytm", "listenbrainz"]
            case .albums: return ["wy", "tx", "kg", "apple", "deezer", "ytm", "listenbrainz"]
            case .podcasts: return ["wy", "kg"]
            case .artists: return ["wy", "tx", "kg", "kw", "deezer"]
            case .mvs: return ["wy", "tx", "kw", "ytm"]
            case .charts: return ["wy", "tx", "kg", "kw", "mg", "apple", "deezer", "ytm"]
            case .soda: return ["qishui"]
            }
        }
    }

    enum SodaMode: String, CaseIterable, Identifiable {
        case roam, playlists, favorites = "liked", recent

        var id: Self { self }
        var title: String {
            switch self {
            case .roam: return "私人漫游"
            case .playlists: return "我的歌单"
            case .favorites: return "我喜欢"
            case .recent: return "最近播放"
            }
        }
    }

    struct Item: Identifiable {
        var id: String { "\(kind.rawValue):\(source):\(remoteID)" }
        let remoteID: String
        let title: String
        let subtitle: String
        let artwork: URL?
        let source: String
        let kind: Category
        let track: MediaItem?
        let videoURL: URL?
        let externalURL: URL?
        fileprivate let raw: JSONObject
        fileprivate let served: Bool
        fileprivate let featuredEpisode: Bool
    }

    private struct Connection: Equatable {
        let base: URL
        let username: String
        let password: String
    }

    private static let catalogSources = ["wy", "tx", "kg", "kw", "mg"]
    private static let netease = URL(string: "https://music.163.com")!
    private unowned let store: AppStore
    private let session: URLSession
    private var token: (connection: Connection, value: String)?
    private var signingIn: (id: UUID, connection: Connection, task: Task<String, Error>)?
    private var matches: [String: Item] = [:]
    private var noMatches: Set<String> = []
    private var lastMatchServer: URL?

    init(store: AppStore, session: URLSession = .shared) {
        self.store = store
        self.session = session
    }

    var isServerConfigured: Bool { connection != nil }

    private var connection: Connection? {
        let defaults = UserDefaults.standard
        let address = defaults.string(forKey: "discovery-server")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !address.isEmpty,
              var parts = URLComponents(string: address.contains("://") ? address : "http://" + address),
              let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil else { return nil }
        parts.query = nil
        parts.fragment = nil
        guard let base = parts.url else { return nil }
        return Connection(base: base, username: defaults.string(forKey: "discovery-user") ?? "",
                          password: Keychain.read("discovery-password"))
    }

    func availableSources(for category: Category) -> [String] {
        if isServerConfigured { return category.sources }
        switch category {
        case .scenes: return ["tx", "kg"]
        case .albums, .podcasts, .artists, .mvs: return ["wy"]
        case .soda: return []
        case .radar: return category.sources.filter(Self.catalogSources.contains)
        default: return Self.catalogSources
        }
    }

    static func sourceTitle(_ source: String) -> String {
        switch source {
        case "qishui": return "汽水音乐"
        case "apple": return "Apple Music"
        case "deezer": return "Deezer"
        case "ytm": return "YouTube Music"
        case "listenbrainz": return "ListenBrainz"
        case "bili": return "B 站"
        case "", "all": return "全部"
        default: return Platform(rawValue: source)?.title ?? source
        }
    }

    func sections(for category: Category, source: String? = nil, seeds: [MediaItem] = [], page: Int = 1,
                  refresh: Bool = false, featuredPodcasts: Bool = false, sodaMode: SodaMode = .roam) async throws -> [Item] {
        let category = category == .featured ? Category.playlists : category
        let selected = availableSources(for: category).filter { source == nil || source == "all" || source == $0 }
        let seeds = Array(seeds.prefix(5)).map(radarSeed)
        if category == .radar && seeds.isEmpty { return [] }
        if category == .soda {
            guard let connection else { throw AppFailure.message("请在设置中连接 LXServer 并绑定汽水音乐账号") }
            return try await soda(sodaMode, connection: connection)
        }
        guard !selected.isEmpty else { return [] }
        if let connection, !(category == .podcasts && featuredPodcasts) {
            do {
                let items = try await serverSection(category, sources: selected, seeds: seeds,
                                                    page: page, refresh: refresh, connection: connection)
                if !items.isEmpty { return items }
            } catch {
                try Task.checkCancellation()
                if !selected.contains(where: { directSource($0, for: category) }) { throw error }
            }
        }
        let direct = selected.filter { directSource($0, for: category) }
        guard !direct.isEmpty else { return [] }
        return try await directSection(category, sources: direct, seeds: seeds, page: page,
                                       refresh: refresh, featuredPodcasts: featuredPodcasts)
    }

    func tracks(for item: Item, page: Int = 1) async throws -> [MediaItem] {
        if let track = item.track { return page == 1 ? [track] : [] }
        let id = item.remoteID
        let source = item.source
        let args: JSONObject = ["source": source, "id": id, "page": page]
        let parameters = ["source": source, "id": id, "page": String(page)]
        let native = Self.catalogSources.contains(source)
        let connected = item.served ? connection : nil
        var result: JSONObject
        switch item.kind {
        case .playlists where native:
            result = try await store.catalog("list", args)
        case .charts where native:
            result = try await store.catalog("chart", args)
        case .scenes:
            guard page == 1 else { return [] }
            if let connected {
                result = try await server("discover/scene", ["sceneId": id, "count": "25"], connection: connected)
            } else {
                let query = item.raw.string("query")
                result = try await store.catalog("discovery-scene", ["keyword": query.isEmpty ? item.title : query, "sources": [source]])
            }
        case .albums, .artists:
            let artist = item.kind == .artists
            if let connected {
                result = try await server("discover/explore", parameters.merging(["kind": artist ? "artist_songs" : "album_detail"]) { _, new in new },
                                          connection: connected)
            } else {
                guard page == 1 else { return [] }
                let data = try await netease(artist ? "api/artist/top/song" : "api/v1/album/" + id, artist ? ["id": id] : [:])
                result = ["list": data.rows("songs").map(neteaseTrack)]
            }
        case .podcasts where source == "wy":
            if item.featuredEpisode {
                guard page == 1 else { return [] }
                let data = try await netease("api/dj/program/detail", ["id": id])
                result = ["list": [episodeTrack(data.object("program"))].compactMap { $0 }]
            } else {
                let data = try await netease("api/dj/program/byradio", ["radioId": id, "limit": "50", "offset": String((page - 1) * 50)])
                result = ["list": data.rows("programs").compactMap(episodeTrack)]
            }
        case .playlists, .charts, .soda:
            guard let connected else { return [] }
            if item.kind == .soda {
                guard page == 1 else { return [] }
                result = try await server("qishui/playlist/detail", ["id": id, "ownerId": item.raw.string("ownerId"), "count": "50"],
                                          connection: connected)
            } else if item.kind == .charts, source != "ytm" {
                result = try await server("discover/explore", parameters.merging(["kind": source == "apple" ? "apple_toplist_songs" : "deezer_toplist_songs"]) { _, new in new },
                                          connection: connected)
            } else {
                result = try await server("discover/playlist", parameters, connection: connected)
            }
        case .podcasts where native:
            result = try await store.catalog("search", ["source": source, "query": item.title, "page": page])
        default:
            return []
        }
        return result.rows("list").compactMap { track($0, base: connected?.base) }
    }

    func matches(for tracks: [MediaItem]) async -> [String: Item] {
        let connection = connection
        if connection?.base != lastMatchServer || matches.count + noMatches.count > 500 {
            matches.removeAll()
            noMatches.removeAll()
            lastMatchServer = connection?.base
        }
        var output: [String: Item] = [:]
        var pending: [(track: MediaItem, query: JSONObject)] = []
        var seen: Set<String> = []
        for track in tracks where Self.catalogSources.contains(track.source) && seen.insert(track.id).inserted {
            if let item = matches[track.id] {
                output[track.id] = item
                continue
            }
            let raw = track.onlineMusicInfo
            let mvID = raw.string("mvId", "mvid", "mv_id", "mvHash", "mvhash", "MvHash", "vid", "mv")
            let advertised = ["", "0", "-1", "false", "true", "null"].contains(mvID.lowercased()) ? "" : mvID
            if !advertised.isEmpty && (track.source == "wy" || connection != nil),
               let item = matchItem(track, id: advertised, source: track.source, base: connection?.base) {
                matches[track.id] = item
                output[track.id] = item
            } else if !noMatches.contains(track.id) {
                let key = raw.string("songmid", "songId").replacingOccurrences(of: "^(wy|tx|kg|kw|mg)_+", with: "",
                                                                                options: [.regularExpression, .caseInsensitive])
                pending.append((track, ["key": track.id, "source": track.source, "songmid": key,
                                        "name": track.title, "singer": track.subtitle]))
            }
        }
        for start in stride(from: 0, to: pending.count, by: 20) {
            if Task.isCancelled { return output }
            let chunk = pending[start..<min(start + 20, pending.count)]
            var direct: [(track: MediaItem, query: JSONObject)] = []
            var supplied: JSONObject = [:]
            if let connection {
                supplied = (try? await server("mv/check", body: ["songs": chunk.map { $0.query }], connection: connection))?.object("result") ?? [:]
            }
            for (track, query) in chunk {
                let value = supplied.object(track.id)
                let id = value.string("mvId")
                if value["hasMv"] as? Bool == true, let item = matchItem(track, id: id, source: track.source, base: connection?.base) {
                    matches[track.id] = item
                    output[track.id] = item
                } else {
                    direct.append((track, query))
                }
            }
            guard !direct.isEmpty, !Task.isCancelled else { continue }
            let local = (try? await store.catalog("song-mv-check", ["songs": direct.map { $0.query }]))?.object("result") ?? [:]
            for (track, _) in direct {
                let value = local.object(track.id)
                if value["hasMv"] as? Bool == true,
                   let item = matchItem(track, id: value.string("mvId"), source: value.string("mvSource"), base: nil) {
                    matches[track.id] = item
                    output[track.id] = item
                } else if value["hasMv"] as? Bool == false {
                    noMatches.insert(track.id)
                }
            }
        }
        return output
    }

    private func matchItem(_ track: MediaItem, id: String, source: String, base: URL?) -> Item? {
        guard !id.isEmpty else { return nil }
        return makeItem(["id": id, "name": track.title, "artist": track.subtitle, "source": source,
                         "img": track.cover], category: .mvs, base: base)
    }

    func videoStreams(for item: Item) async throws -> [Int: URL] {
        if let direct = item.videoURL { return [0: direct] }
        if let connection, item.served || item.source != "wy" {
            do {
                let result = try await server("mv/url", ["source": item.source, "id": item.remoteID], connection: connection)
                let streams = videoStreams(result.object("detail"), server: connection.base)
                if !streams.isEmpty { return streams }
            } catch {
                try Task.checkCancellation()
                if item.source != "wy" { throw error }
            }
        }
        if item.source == "wy" {
            let result = try await netease("api/mv/detail", ["id": item.remoteID])
            let streams = videoStreams(result.object("data"), server: nil)
            if !streams.isEmpty { return streams }
        }
        throw AppFailure.message("此 MV 暂无可用的播放地址")
    }

    private func videoStreams(_ detail: JSONObject, server base: URL?) -> [Int: URL] {
        let hls = detail.string("streamType").lowercased() == "hls"
        func streamURL(_ value: String) -> URL? {
            guard let url = media(value, base: base) else { return nil }
            let path = url.path.lowercased()
            guard let base, url.host != base.host,
                  path.hasSuffix(".m3u8") || (hls && !path.hasSuffix(".mp4")) else { return url }
            var proxy = URLComponents(url: base.appendingPathComponent("api/music/mv/proxy"), resolvingAgainstBaseURL: false)
            proxy?.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
            if let query = proxy?.percentEncodedQuery { proxy?.percentEncodedQuery = query.replacingOccurrences(of: "+", with: "%2B") }
            return proxy?.url
        }
        var streams: [Int: URL] = [:]
        for (name, address) in detail.object("brs") {
            guard let height = Int(name.trimmingCharacters(in: CharacterSet(charactersIn: "pP"))),
                  let value = address as? String, let url = streamURL(value) else { continue }
            streams[height] = url
        }
        if let url = streamURL(detail.string("url")), !streams.values.contains(url) { streams[0] = url }
        return streams
    }

    private func directSource(_ source: String, for category: Category) -> Bool {
        switch category {
        case .scenes: return source == "tx" || source == "kg"
        case .albums, .podcasts, .artists, .mvs: return source == "wy"
        default: return Self.catalogSources.contains(source)
        }
    }

    private func directSection(_ category: Category, sources: [String], seeds: [JSONObject], page: Int,
                               refresh: Bool, featuredPodcasts: Bool) async throws -> [Item] {
        var rows: [JSONObject]
        switch category {
        case .newSongs, .radar:
            let operation = category == .newSongs ? "discovery-new-songs" : "discovery-radar"
            rows = try await store.catalog(operation, ["sources": sources, "page": page, "seeds": seeds], refresh: refresh).rows("list")
        case .playlists, .charts:
            let operation = category == .charts ? "charts" : "lists"
            rows = try await store.catalog(operation, [
                "source": sources.count == 1 ? sources[0] : "all", "sources": sources, "page": page, "sort": "@hot"
            ], refresh: refresh).rows("list")
            if category == .charts { rows = await chartArtwork(rows, sources: sources, refresh: refresh) }
        case .scenes:
            rows = try await directScenes(sources)
        case .albums:
            let data = try await netease("api/album/new", ["area": "ALL", "limit": "12", "offset": String((page - 1) * 12)])
            rows = data.rows("albums").map { [
                "id": $0.string("id"), "name": $0.string("name"), "img": $0.string("picUrl"), "source": "wy",
                "singer": artistNames($0.rows("artists"), fallback: $0.object("artist").string("name"))
            ] }
        case .podcasts:
            rows = try await directPodcasts(featured: featuredPodcasts, page: page)
        case .artists:
            let data = try await netease("api/v1/artist/list", ["type": "-1", "area": "7", "limit": "18", "offset": String((page - 1) * 18)])
            rows = data.rows("artists").map { [
                "id": $0.string("id"), "name": $0.string("name"), "img": $0.string("img1v1Url", "picUrl"), "source": "wy"
            ] }
        case .mvs:
            let data = try await netease("api/mv/first", ["limit": "12", "offset": String((page - 1) * 12)])
            rows = data.rows("data").map { [
                "id": $0.string("id"), "name": $0.string("name"), "img": $0.string("cover", "picUrl"),
                "artist": $0.string("artistName"), "source": "wy"
            ] }
        case .featured, .soda: return []
        }
        return rows.compactMap { makeItem($0, category: category, featuredEpisode: featuredPodcasts) }
    }

    private func serverSection(_ category: Category, sources: [String], seeds: [JSONObject], page: Int,
                               refresh: Bool, connection: Connection) async throws -> [Item] {
        let rows: [JSONObject]
        switch category {
        case .radar:
            rows = try await server("discover/recommend", body: ["seeds": seeds, "sources": sources, "limit": 30],
                                    connection: connection).rows("list")
        case .scenes, .charts:
            let key = category == .scenes ? "scenes" : "toplists"
            let data = try await server("discover/stream", [
                "sections": key, (category == .scenes ? "sceneSources" : "toplistSources"): sources.joined(separator: ","),
                "refresh": refresh ? "1" : "0"
            ], connection: connection)
            rows = data.rows(key).filter {
                let source = $0.string("_discoverSource", "source")
                return source.isEmpty || sources.contains(source)
            }
        default:
            let kind: String
            switch category {
            case .newSongs: kind = "more_songs"
            case .playlists: kind = "more_playlists"
            case .podcasts: kind = "wy_dj"
            default: kind = category.rawValue
            }
            let rowsBySource = await withTaskGroup(of: (Int, [JSONObject]).self) { group in
                for (index, source) in sources.enumerated() {
                    group.addTask { @MainActor in
                        var query = ["kind": kind, "source": source, "page": String(page)]
                        if category == .podcasts { query["type"] = "hot" }
                        if category == .mvs { query["type"] = "first" }
                        let result = try? await self.server("discover/explore", query, connection: connection)
                        return (index, (result?.rows("list") ?? []).map { row in
                            var row = row
                            if row.string("source").isEmpty { row["source"] = source }
                            return row
                        })
                    }
                }
                var buckets = Array(repeating: [JSONObject](), count: sources.count)
                for await (index, list) in group { buckets[index] = list }
                return buckets
            }
            try Task.checkCancellation()
            rows = interleave(rowsBySource)
            if rows.isEmpty, sources.count == 1, let source = sources.first {
                throw AppFailure.message(Self.sourceTitle(source) + "暂未返回发现内容")
            }
        }
        var result = rows.compactMap { makeItem($0, category: category, base: connection.base) }
        if category == .podcasts, sources.contains("wy"), !result.contains(where: { $0.source == "wy" }),
           let netease = try? await directPodcasts(featured: false, page: page) {
            result.append(contentsOf: netease.compactMap { makeItem($0, category: .podcasts) })
        }
        return result
    }

    private func soda(_ mode: SodaMode, connection: Connection) async throws -> [Item] {
        let result: JSONObject
        if mode == .roam {
            result = try await server("discover/scene", ["sceneId": "__qishui_personal__", "preference": "familiar", "count": "30"],
                                      connection: connection)
        } else {
            result = try await server("qishui/" + mode.rawValue, ["count": "50"], connection: connection)
        }
        return result.rows("list").compactMap { row in
            var row = row
            if mode == .playlists && row.string("source").isEmpty { row["source"] = "qishui" }
            return makeItem(row, category: .soda, base: connection.base, sodaPlaylist: mode == .playlists)
        }
    }

    private func interleave(_ buckets: [[JSONObject]]) -> [JSONObject] {
        let longest = buckets.map(\.count).max() ?? 0
        return (0..<longest).flatMap { index in buckets.compactMap { $0.indices.contains(index) ? $0[index] : nil } }
    }

    private func radarSeed(_ track: MediaItem) -> JSONObject {
        ["name": track.title, "singer": track.subtitle, "source": track.source, "id": track.key, "songmid": track.key,
         "songId": track.onlineMusicInfo.string("songId")]
    }

    private func makeItem(_ row: JSONObject, category: Category, base: URL? = nil,
                          featuredEpisode: Bool = false, sodaPlaylist: Bool = false) -> Item? {
        let title = row.string("name", "title", "label")
        guard !title.isEmpty else { return nil }
        let source = row.string("source", "_discoverSource")
        let isSong = category == .radar || category == .newSongs || (category == .soda && !sodaPlaylist)
        let song = isSong ? track(row, base: base) : featuredEpisode ? episodeTrack(row.object("program")).flatMap { track($0, base: base) } : nil
        let external: URL?
        if category == .mvs && source == "ytm" {
            var page = URLComponents(string: "https://www.youtube.com/watch")
            page?.queryItems = [URLQueryItem(name: "v", value: row.string("id"))]
            external = page?.url
        } else if isSong && source == "bili" {
            external = media(row.string("url", "link"), base: base)
        } else {
            external = nil
        }
        if isSong && song == nil && external == nil { return nil }
        let id = category == .charts && Self.catalogSources.contains(source)
            ? MediaItem(row, kind: "chart").catalogID
            : row.string("id", "listId", "playlistId", "targetId", "bangid", "songmid", "songId", "hash", "videoId")
        let details = row.string("singer", "artist", "author", "creator", "group", "subtitle", "updateFrequency", "desc")
        let subtitle = [details, source.isEmpty ? "" : Self.sourceTitle(source)].filter { !$0.isEmpty }.joined(separator: " · ")
        let artwork = media(row.string("img", "cover", "pic", "coverUrl", "coverImgUrl", "imgurl"), base: base)
            ?? song.flatMap { media($0.cover, base: base) }
        return Item(remoteID: id.isEmpty ? title : id, title: title, subtitle: subtitle, artwork: artwork,
                    source: source, kind: category, track: song,
                    videoURL: category == .mvs ? media(row.string("videoUrl", "playUrl"), base: base) : nil,
                    externalURL: external, raw: row, served: base != nil, featuredEpisode: featuredEpisode)
    }

    private func track(_ row: JSONObject, base: URL?) -> MediaItem? {
        guard Self.catalogSources.contains(row.string("source")), row["needsConvert"] as? Bool != true else { return nil }
        var row = row
        let primary = row.string("img", "pic", "cover", "coverUrl", "coverArt", "imgurl")
        let cover = primary.isEmpty ? row.object("meta").string("picUrl", "img", "cover") : primary
        if let url = media(cover, base: base) { row["img"] = url.absoluteString }
        let song = MediaItem(row)
        return song.key.isEmpty || song.title.isEmpty ? nil : song
    }

    private func media(_ reference: String, base: URL? = nil) -> URL? {
        let address = reference.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "{size}", with: "400")
        guard !address.isEmpty else { return nil }
        let url = URL(string: address.hasPrefix("//") ? "https:" + address : address, relativeTo: base)?.absoluteURL
        guard let url, let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              url.host != nil, url.user == nil, url.password == nil else { return nil }
        return url
    }

    private func directScenes(_ sources: [String]) async throws -> [JSONObject] {
        var rows: [JSONObject] = []
        if sources.contains("tx"),
           let response = try? await request(URL(string: "https://c.y.qq.com/v8/fcg-bin/fcg_v8_radiolist.fcg")!,
                                             query: ["format": "json", "outCharset": "utf-8", "channel": "radio",
                                                     "page": "index", "tpl": "wk", "new": "1", "p": "1"],
                                             headers: ["Referer": "https://y.qq.com/"], timeout: 6),
           response.string("code") == "0" {
            for group in response.object("data").object("data").rows("groupList") {
                rows += group.rows("radioList").prefix(5).map {
                    ["name": $0.string("radioName"), "img": $0.string("radioImg"), "group": group.string("name"), "source": "tx"]
                }.filter { !$0.string("name").isEmpty }
            }
            rows = Array(rows.prefix(24))
        }
        try Task.checkCancellation()
        let themes = [("专注学习", "学习"), ("通勤路上", "通勤"), ("跑步运动", "跑步"),
                      ("轻松咖啡馆", "咖啡"), ("夜晚放松", "夜晚"), ("安静助眠", "助眠")]
        for source in sources where source != "tx" || rows.isEmpty {
            rows += themes.map { ["name": $0.0, "query": $0.1, "group": "主题歌单", "source": source] }
        }
        return rows
    }

    private func directPodcasts(featured: Bool, page: Int) async throws -> [JSONObject] {
        let raw: [JSONObject]
        if featured {
            guard page == 1 else { return [] }
            raw = try await netease("api/personalized/djprogram").rows("result")
        } else if page == 1 {
            let hot = try? await netease("api/djradio/hot/v1", ["limit": "24", "offset": "0"])
            try Task.checkCancellation()
            if let rows = hot?.rows("djRadios"), !rows.isEmpty {
                raw = rows
            } else {
                raw = try await netease("api/djradio/recommend/v1").rows("djRadios")
            }
        } else {
            raw = try await netease("api/djradio/hot/v1", ["limit": "24", "offset": String((page - 1) * 24)]).rows("djRadios")
        }
        return raw.filter { !$0.string("id").isEmpty }.map { row in
            var row = row
            let details = featured ? row.object("program") : row
            let author = details.object("dj").string("nickname")
            row["source"] = "wy"
            row["img"] = row.string("picUrl")
            row["author"] = author.isEmpty ? row.string("copywriter") : author
            return row
        }
    }

    private func artistNames(_ rows: [JSONObject], fallback: String = "") -> String {
        let name = rows.map { $0.string("name") }.filter { !$0.isEmpty }.joined(separator: "、")
        return name.isEmpty ? fallback : name
    }

    private func neteaseTrack(_ row: JSONObject) -> JSONObject {
        let album = row.object("al").isEmpty ? row.object("album") : row.object("al")
        let artists = row.rows("ar").isEmpty ? row.rows("artists") : row.rows("ar")
        return ["songmid": row.string("id"), "name": row.string("name"), "singer": artistNames(artists),
                "source": "wy", "album": album.string("name"), "img": album.string("picUrl"),
                "mvId": row.string("mvid", "mv"), "duration": (Double(row.string("dt", "duration")) ?? 0) / 1000]
    }

    private func episodeTrack(_ episode: JSONObject) -> JSONObject? {
        let track = episode.object("mainSong")
        let id = track.string("id")
        guard !id.isEmpty, id != "0" else { return nil }
        let name = episode.string("name")
        return ["songmid": id, "name": name.isEmpty ? track.string("name") : name,
                "source": "wy", "img": episode.string("coverUrl"), "singer": episode.object("dj").string("nickname"),
                "duration": (Double(track.string("duration")) ?? 0) / 1000, "_onlinePodcast": track.string("fee") == "0"]
    }

    static func podcastAudio(_ item: MediaItem) -> URL? {
        guard item.source == "wy", item.raw["_onlinePodcast"] as? Bool == true,
              let id = Int64(item.key), id > 0 else { return nil }
        var url = URLComponents(url: netease.appendingPathComponent("song/media/outer/url"), resolvingAgainstBaseURL: false)
        url?.queryItems = [URLQueryItem(name: "id", value: "\(id).mp3")]
        return url?.url
    }

    private func chartArtwork(_ rows: [JSONObject], sources: [String], refresh: Bool) async -> [JSONObject] {
        let covers = await withTaskGroup(of: (String, [String: String]).self) { group in
            for source in sources {
                group.addTask { @MainActor in
                    let result = try? await self.store.catalog("chart-covers", ["source": source], refresh: refresh)
                    let images = (result?.rows("list") ?? []).reduce(into: [String: String]()) { values, row in
                        values[row.string("id")] = row.string("cover")
                    }
                    return (source, images)
                }
            }
            var all: [String: [String: String]] = [:]
            for await (source, images) in group { all[source] = images }
            return all
        }
        return rows.map { row in
            let board = MediaItem(row, kind: "chart")
            guard board.cover.isEmpty, let cover = covers[board.source]?[board.catalogID], !cover.isEmpty else { return row }
            var updated = row
            updated["img"] = cover
            return updated
        }
    }

    private func netease(_ path: String, _ query: [String: String] = [:]) async throws -> JSONObject {
        let data = try await request(Self.netease.appendingPathComponent(path), query: query,
                                     headers: ["Referer": Self.netease.absoluteString + "/"], timeout: 8)
        guard data.string("code") == "200" else { throw AppFailure.message("网易云暂未返回发现内容") }
        return data
    }

    private func sessionToken(_ connection: Connection) async throws -> String {
        if connection.username.isEmpty { return "" }
        if let token, token.connection == connection { return token.value }
        if let signingIn, signingIn.connection == connection { return try await signingIn.task.value }
        let id = UUID()
        let task = Task {
            let data = try await request(connection.base.appendingPathComponent("api/user/login"),
                                         body: ["username": connection.username, "password": connection.password],
                                         timeout: 15, authorized: true)
            let value = data.string("token")
            guard data["success"] as? Bool == true, !value.isEmpty else {
                throw AppFailure.message("请检查 LXServer 同步账号和密码")
            }
            return value
        }
        signingIn = (id, connection, task)
        defer { if signingIn?.id == id { signingIn = nil } }
        let value = try await task.value
        if signingIn?.id == id { token = (connection, value) }
        return value
    }

    private func server(_ route: String, _ query: [String: String] = [:], body: JSONObject? = nil,
                        connection: Connection) async throws -> JSONObject {
        let url = connection.base.appendingPathComponent("api/music/" + route)
        let stream = route == "discover/stream"
        var headers: [String: String] = stream ? ["Accept": "application/x-ndjson"] : [:]
        let value = try await sessionToken(connection)
        if !value.isEmpty {
            headers["x-user-name"] = connection.username
            headers["x-user-token"] = value
        }
        do {
            return try await request(url, query: query, body: body, headers: headers, timeout: 25, stream: stream, authorized: true)
        } catch NetworkFailure.unauthorized where !value.isEmpty {
            if token?.value == value { token = nil }
            headers["x-user-token"] = try await sessionToken(connection)
            return try await request(url, query: query, body: body, headers: headers, timeout: 25, stream: stream, authorized: true)
        }
    }

    private enum NetworkFailure: LocalizedError {
        case unauthorized
        var errorDescription: String? { "请检查 LXServer 同步账号和密码" }
    }

    private func request(_ url: URL, query: [String: String] = [:], body: JSONObject? = nil, headers: [String: String] = [:],
                         timeout: TimeInterval, stream: Bool = false, authorized: Bool = false) async throws -> JSONObject {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw URLError(.badURL) }
        if !query.isEmpty {
            parts.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let finalURL = parts.url else { throw URLError(.badURL) }
        var request = URLRequest(url: finalURL, timeoutInterval: timeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.data(for: request, delegate: authorized ? DiscoveryRedirects() : nil)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if authorized && [401, 403].contains(response.statusCode) { throw NetworkFailure.unauthorized }
        guard (200..<300).contains(response.statusCode) else { throw AppFailure.message("发现内容加载失败（HTTP \(response.statusCode)）") }
        if stream {
            var output: JSONObject = [:]
            for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) where !line.isEmpty {
                let item = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? JSONObject ?? [:]
                let key = item.string("key")
                if key == "_error" { throw AppFailure.message(item.string("error")) }
                if !key.isEmpty && !key.hasPrefix("_") { output[key] = item["data"] }
            }
            return output
        }
        guard let result = try JSONSerialization.jsonObject(with: data) as? JSONObject else { throw URLError(.cannotParseResponse) }
        if result["success"] as? Bool == false {
            let message = result.string("message", "error")
            throw AppFailure.message(message.isEmpty ? "加载发现内容失败" : message)
        }
        return result
    }
}

private final class DiscoveryRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let origin = response.url
        let destination = request.url
        let sameOrigin = origin?.scheme == destination?.scheme && origin?.host == destination?.host && origin?.port == destination?.port
        completionHandler(sameOrigin ? request : nil)
    }
}
