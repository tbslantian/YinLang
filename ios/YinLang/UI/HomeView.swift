import SwiftUI

struct MusicView: View {
    @EnvironmentObject private var store: AppStore
    @State private var chartsCover: URL?
    @AppStorage(ChartArtworkSettings.topCoverKey) private var topChartCover = true
    @State private var listsCover: URL?
    @State private var localCovers: [URL] = []
    @State private var libraryCovers: [URL] = []
    @State private var localSongCovers: [URL] = []
    @State private var editingCardCover: MusicCardCover?
    private let columns = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
    var body: some View {
        GeometryReader { proxy in
            let cardHeight: CGFloat = proxy.size.width >= 600 ? max(144, min(224, (proxy.size.width - 40) / 2 * 0.43)) : 96
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    NavigationLink { CatalogView(mode: "search") } label: { SearchEntry(title: "搜索在线音乐或资料库") }
                    SectionTitle(title: "在线音乐")
                    LazyVGrid(columns: columns, spacing: 8) {
                        NavigationLink { CatalogView(mode: "charts") } label: { ModuleCard(title: "在线排行榜", subtitle: "五个平台的榜单", icon: "chart.bar", color: Color(rgb: 0x843c42), image: chartsCover, height: cardHeight) }.accessibilityIdentifier("music-charts-card")
                        NavigationLink { CatalogView(mode: "lists") } label: { ModuleCard(title: "在线歌单", subtitle: "按来源和分类浏览", icon: "square.stack", color: Color(rgb: 0x77501d), image: listsCover, height: cardHeight) }.accessibilityIdentifier("music-playlists-card")
                        editableCard(.myPlaylists, subtitle: "", icon: "bookmark", color: 0x245b5b, height: cardHeight,
                                     alternatives: onlinePlaylistCovers, identifier: "music-followed-card") { OnlinePlaylistsView() }
                        NavigationLink { SavedView(title: "我喜欢的音乐", type: "liked") } label: { ModuleCard(title: "我喜欢的音乐", subtitle: "", icon: "heart", color: Color(rgb: 0x62466d), image: store.liked.first.flatMap { store.artwork($0) }, height: cardHeight) }.accessibilityIdentifier("music-liked-card")
                    }
                    SectionTitle(title: "个人音乐库")
                    LazyVGrid(columns: columns, spacing: 8) {
                        editableCard(.localPlaylists, subtitle: "Navidrome 歌单", icon: "music.note.list", color: 0x2d4e76, height: cardHeight,
                                     alternatives: localCovers, identifier: "music-local-card") { LibraryListView(kind: "playlists", title: "本地歌单") }
                        NavigationLink { LibraryView() } label: { ModuleCard(title: "音乐库", subtitle: "浏览 Navidrome", icon: "opticaldisc", color: Color(rgb: 0x405665), height: cardHeight, alternatives: libraryCovers) }.accessibilityIdentifier("music-library-card")
                        editableCard(.deviceSongs, subtitle: "已下载的歌曲与本机文件夹", icon: "folder", color: 0x245b5b, height: cardHeight,
                                     alternatives: localSongCovers, identifier: "music-device-songs-card") { LocalMusicView() }
                    }
                    RecentMusicSection()
                }.padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 22)
            }
        }.androidPage("发现音乐", category: "音乐").buttonStyle(.plain).task {
            if listsCover == nil, let rows = try? await store.catalog("lists", ["source": "wy", "sort": "@hot", "page": 1]).rows("list"), let first = rows.first { listsCover = store.artwork(MediaItem(first)) }
        }.task(id: topChartCover) { await loadChartCover() }
            .task(id: "\(store.connectionRevision):\(store.libraryPlaylistRevision)") { await loadLibraryCovers() }
            .task(id: "\(store.localMusicFolder?.id ?? ""):\(store.localMusicRevision):\(store.musicCardCover(.deviceSongs) != nil)") { await loadLocalSongCovers() }
            .sheet(item: $editingCardCover) { MusicCardCoverEditor(card: $0).environmentObject(store) }
    }
    private func editableCard<Destination: View>(_ card: MusicCardCover, subtitle: String, icon: String, color: UInt32,
                                                 height: CGFloat, alternatives: [URL], identifier: String,
                                                 @ViewBuilder destination: () -> Destination) -> some View {
        let custom = store.musicCardCover(card)
        return NavigationLink { destination() } label: {
            ModuleCard(title: card.title, subtitle: subtitle, icon: icon, color: Color(rgb: color),
                       image: custom, height: height, alternatives: custom == nil ? alternatives : [])
        }
        .accessibilityIdentifier(identifier)
        .contextMenu {
            Button("更换卡片封面", systemImage: "photo") { editingCardCover = card }
        }
    }
    private var onlinePlaylistCovers: [URL] {
        let followed = store.followed.compactMap { store.artwork($0) }
        let covers = followed.isEmpty ? store.onlinePlaylists.compactMap { list in
            list.songs.lazy.compactMap { store.artwork($0) }.first
        } : followed
        var seen = Set<URL>()
        return Array(covers.filter { seen.insert($0).inserted }.prefix(6))
    }
    private func loadLocalSongCovers() async {
        localSongCovers = []
        guard store.musicCardCover(.deviceSongs) == nil else { return }
        let folder = store.localMusicFolder
        var songs = store.downloadedSongs
        if let folder, let scanned = try? await store.localFolderSongs(folder) {
            songs += scanned
        }
        guard !Task.isCancelled, store.localMusicFolder == folder else { return }
        var seen = Set<URL>()
        localSongCovers = Array(songs.lazy.compactMap { store.artwork($0) }.filter { seen.insert($0).inserted }.prefix(6))
    }
    private func loadChartCover() async {
        chartsCover = nil
        guard let row = try? await store.catalog("charts", ["source": "wy"]).rows("list").first,
              !Task.isCancelled else { return }
        let item = MediaItem(row, kind: "chart")
        if let result = try? await store.catalog("chart-covers", ["source": item.source]), !Task.isCancelled,
           let cover = result.rows("list").first(where: { $0.string("id") == item.catalogID }) {
            chartsCover = URL(string: cover.string("cover"))
        }
        guard topChartCover, !Task.isCancelled,
              let result = try? await store.catalog("chart-cover", ["source": item.source, "id": item.catalogID]),
              let address = result.rows("list").first?.string("img"), let url = URL(string: address),
              await ArtworkCache.shared.image(url) != nil, !Task.isCancelled, ChartArtworkSettings.topCoverEnabled else { return }
        chartsCover = url
    }
    private func loadLibraryCovers() async {
        localCovers = []; libraryCovers = []
        guard let nav = store.nav else { return }
        let cacheName = "nav-entry-covers-" + nav.identity + ".json"
        var saved: [String: [String]] = Disk.read(cacheName, fallback: [:])
        localCovers = (saved["playlists"] ?? []).compactMap { URL(string: nav.cover($0, size: 320)) }
        libraryCovers = (saved["albums"] ?? []).compactMap { URL(string: nav.cover($0, size: 320)) }
        async let lists = try? nav.entryCoverIDs(playlists: true)
        async let albums = try? nav.entryCoverIDs(playlists: false)
        let results = await (lists, albums)
        guard !Task.isCancelled, store.nav?.identity == nav.identity else { return }
        if let ids = results.0 { saved["playlists"] = ids; localCovers = ids.compactMap { URL(string: nav.cover($0, size: 320)) } }
        if let ids = results.1 { saved["albums"] = ids; libraryCovers = ids.compactMap { URL(string: nav.cover($0, size: 320)) } }
        Disk.save(saved, cacheName)
    }
}
struct SearchEntry: View {
    var title: String
    var body: some View { HStack(spacing: 6) { YLIcon(systemName: "magnifyingglass", size: 18).foregroundStyle(Palette.accent).frame(width: 29); Text(title).font(.system(size: 14)).foregroundStyle(Palette.muted); Spacer(); YLIcon(systemName: "chevron.right", size: 16).foregroundStyle(Palette.muted) }.padding(.horizontal, 12).frame(minHeight: 48).androidSurface(radius: 24) }
}
private struct RecentMusicSection: View {
    @EnvironmentObject private var player: Player

    var body: some View {
        Group {
            if let item = player.recentSong {
                SectionTitle(title: "继续听歌")
                SongRow(item: item) { player.resumeMusic() }
            }
        }
    }
}
struct SavedView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var player: Player
    var title: String
    var type: String
    private var items: [MediaItem] { type == "liked" ? store.liked : type == "followed" ? store.followed : store.bookshelf }
    var body: some View {
        AndroidList {
            if items.isEmpty { ErrorPanel(text: "还没有收藏内容") }
            if type == "liked" && !items.isEmpty { Button("播放全部", systemImage: "play.fill") { player.play(items) }.buttonStyle(AndroidButtonStyle(primary: true)) }
            ForEach(items) { item in
                if type == "liked" { SongRow(item: item, remove: { store.liked.removeAll { $0.id == item.id } }) { player.play(items, at: items.firstIndex(of: item) ?? 0) } }
                else if type == "followed" { NavigationLink { CatalogDetailView(item: item, chart: item.kind == "chart") } label: { MediaRow(item: item) }.contextMenu { Button("取消关注", role: .destructive) { store.toggleFollow(item) } } }
                else { NavigationLink { BookDetailView(book: item) } label: { MediaRow(item: item) }.contextMenu { Button("移出书架", role: .destructive) { store.toggleShelf(item) } } }
            }
        }.discoverySongVideos(for: type == "liked" ? items : [])
            .androidPage(title, category: type == "bookshelf" ? "有声书" : "音乐")
    }
}
