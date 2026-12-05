import SwiftUI

private func radarCandidates(current: MediaItem?, favorites: [MediaItem]) -> [MediaItem] {
    var seen = Set<String>()
    return ([current].compactMap { $0 } + favorites).filter {
        $0.kind == "song" && !$0.title.isEmpty && seen.insert($0.title.lowercased() + "|" + $0.subtitle.lowercased()).inserted
    }
}

struct DiscoveryFeaturedView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var player: Player
    @AppStorage("discovery-server") private var discoveryServer = ""
    @State private var playlists: [OnlineDiscovery.Item] = []
    @State private var podcasts: [OnlineDiscovery.Item] = []
    @State private var loadingLists = true
    @State private var loadingPodcasts = true
    @State private var playlistError = ""
    @State private var podcastError = ""
    @State private var playlistRefresh = 0
    @State private var podcastRefresh = 0
    @State private var podcastRequest: String?

    let discovery: OnlineDiscovery
    let showRadar: (MediaItem?) -> Void
    let showPodcasts: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            DiscoveryRadarCarousel(discovery: discovery, showRadar: showRadar)
            HStack {
                SectionTitle(title: "精品歌单")
                Spacer()
                NavigationLink { CatalogView(mode: "lists") } label: { sectionLink("歌单广场") }
            }
            if !playlists.isEmpty { playlistShelf }
            else if loadingLists { loadingIndicator }
            else { ErrorPanel(text: playlistError.isEmpty ? "暂无精品歌单" : playlistError) { playlistRefresh += 1 } }
            HStack {
                SectionTitle(title: "播客专区")
                Spacer()
                Button(action: showPodcasts) { sectionLink("全部播客") }
            }
            if !podcasts.isEmpty { podcastShelf }
            else if loadingPodcasts { loadingIndicator }
            else { ErrorPanel(text: podcastError.isEmpty ? "暂无播客" : podcastError) { podcastRefresh += 1 } }
        }
        .task(id: "\(discoveryServer)|\(playlistRefresh)") { await loadPlaylists() }
        .task(id: "\(discoveryServer)|\(podcastRefresh)") { await loadPodcasts() }
    }

    private var loadingIndicator: some View {
        ProgressView().frame(maxWidth: .infinity).padding(.vertical, 18)
    }

    private func sectionLink(_ title: String) -> some View {
        HStack(spacing: 4) {
            Text(title).font(.subheadline)
            YLIcon(systemName: "chevron.right", size: 10)
        }
        .foregroundStyle(Palette.muted).frame(minHeight: 44)
    }

    private var playlistShelf: some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: 10) {
                ForEach(playlists.prefix(12)) { item in
                    NavigationLink { DiscoveryTrackList(discovery: discovery, item: item) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            DiscoveryImage(url: item.artwork, width: 132, height: 132, radius: 12)
                            Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                            Text(item.subtitle).font(.caption).foregroundStyle(Palette.muted).lineLimit(1)
                        }
                        .frame(width: 132, alignment: .leading)
                    }
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private var podcastShelf: some View {
        VStack(spacing: 8) {
            ForEach(podcasts.prefix(3)) { item in
                Button {
                    podcastRequest = item.id
                    Task {
                        defer { podcastRequest = nil }
                        do {
                            let songs = try await discovery.tracks(for: item)
                            guard !songs.isEmpty else { throw AppFailure.message("此播客暂时没有可播放的节目") }
                            player.play(songs)
                        } catch { store.message = error.localizedDescription }
                    }
                } label: {
                    DiscoveryItemRow(item: item, accessory: podcastRequest == item.id ? .loading : .none)
                }
                .disabled(podcastRequest != nil)
                .accessibilityHint("播放节目")
            }
        }
    }

    private func loadPlaylists() async {
        loadingLists = true
        playlistError = ""
        do {
            let items = try await discovery.sections(for: .playlists, refresh: playlistRefresh > 0)
            guard !Task.isCancelled else { return }
            playlists = items
            loadingLists = false
            await withTaskGroup(of: Void.self) { group in
                for url in Set(items.prefix(8).compactMap(\.artwork)) {
                    group.addTask { _ = await ArtworkCache.shared.image(url) }
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            if playlists.isEmpty { playlistError = error.localizedDescription }
            loadingLists = false
        }
    }

    private func loadPodcasts() async {
        loadingPodcasts = true
        podcastError = ""
        do {
            let items = try await discovery.sections(for: .podcasts, refresh: podcastRefresh > 0, featuredPodcasts: true)
            guard !Task.isCancelled else { return }
            podcasts = items
        } catch {
            guard !Task.isCancelled else { return }
            if podcasts.isEmpty { podcastError = error.localizedDescription }
        }
        loadingPodcasts = false
    }
}

private struct DiscoveryRadarCarousel: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var player: Player
    @State private var recommendations: [MediaItem] = []
    @State private var page = 0
    let discovery: OnlineDiscovery
    let showRadar: (MediaItem?) -> Void

    private var candidates: [MediaItem] { Array(radarCandidates(current: player.current, favorites: store.liked).prefix(5)) }

    var body: some View {
        let available = candidates
        let seeds = Array(radarCandidates(current: available.first, favorites: Array(available.dropFirst()) + recommendations).prefix(5))
        VStack(spacing: 7) {
            if seeds.count > 1 {
                TabView(selection: $page) {
                    ForEach(Array(seeds.enumerated()), id: \.element.id) { index, seed in
                        banner(seed, current: player.current?.id == seed.id, basedOn: available.contains(seed) ? nil : available.first)
                            .tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .frame(height: 204)
                .accessibilityIdentifier("home-radar-carousel")
                HStack(spacing: 0) {
                    ForEach(seeds.indices, id: \.self) { index in
                        Button { page = index } label: {
                            Capsule().fill(index == page ? Palette.accent : Palette.muted.opacity(0.25))
                                .frame(width: 10, height: 4).frame(width: 24, height: 24).contentShape(Rectangle())
                        }
                        .accessibilityLabel("推荐 \(index + 1)")
                        .accessibilityAddTraits(index == page ? .isSelected : [])
                    }
                }
            } else {
                banner(seeds.first, current: player.current?.id == seeds.first?.id)
            }
        }
        .frame(minHeight: 204)
        .onChange(of: seeds.map(\.id)) { old, new in if old.first != new.first || page >= new.count { page = 0 } }
        .task(id: available.map(\.id)) {
            recommendations = []
            guard available.count == 1 else { return }
            let items = try? await discovery.sections(for: .radar, seeds: available)
            guard !Task.isCancelled else { return }
            recommendations = items?.compactMap(\.track) ?? []
        }
    }

    private func banner(_ seed: MediaItem?, current: Bool, basedOn: MediaItem? = nil) -> some View {
        let subtitle = basedOn.map { "根据《\($0.title)》推荐" }
            ?? (seed == nil ? "播放或收藏一首歌，生成推荐" : current ? "根据正在播放的歌曲推荐" : "根据收藏的歌曲推荐")
        return Button { showRadar(seed) } label: {
            ZStack(alignment: .bottomLeading) {
                GeometryReader { proxy in
                    DiscoveryImage(url: seed.flatMap { store.artwork($0) }, width: proxy.size.width, height: proxy.size.height, radius: 0)
                }
                LinearGradient(colors: [.clear, .black.opacity(0.86)], startPoint: .center, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 6) {
                    Text("衍生雷达").font(.caption.weight(.semibold))
                        .padding(.horizontal, 10).padding(.vertical, 6).background(.black.opacity(0.55), in: Capsule())
                    Spacer()
                    HStack(alignment: .bottom, spacing: 12) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(seed.map { "从《\($0.title)》出发" } ?? "发现与你口味相近的歌曲")
                                .font(.title3.bold()).lineLimit(2)
                            Text(subtitle).font(.subheadline).lineLimit(2).foregroundStyle(.white.opacity(0.9))
                        }
                        Spacer(minLength: 0)
                        YLIcon(systemName: "arrow.right", size: 21)
                            .frame(width: 44, height: 44)
                            .foregroundStyle(Palette.onAccent).background(Palette.accent, in: Circle())
                    }
                }
                .foregroundStyle(.white)
                .padding(15)
            }
            .frame(height: 204)
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .contentShape(Rectangle())
        }
        .accessibilityHint("查看推荐歌曲")
    }
}

private struct DiscoveryImage: View {
    let url: URL?
    let width: CGFloat
    let height: CGFloat
    let radius: CGFloat
    var body: some View {
        RemoteImage(url: url) { image in
            image.resizable().scaledToFill().frame(width: width, height: height)
        } placeholder: {
            MusicArtworkPlaceholder().overlay {
                YLIcon(systemName: "opticaldisc", size: min(width, height) * 0.54).foregroundStyle(.white.opacity(0.25))
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: radius))
        .accessibilityHidden(true)
    }
}

private struct DiscoveryItemRow: View {
    enum Accessory: Equatable { case chevron, loading, none }
    let item: OnlineDiscovery.Item
    var accessory: Accessory = .chevron
    var body: some View {
        HStack(spacing: 11) {
            DiscoveryImage(url: item.artwork, width: 44, height: 44, radius: 9)
            VStack(alignment: .leading, spacing: 5) {
                Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                if !item.subtitle.isEmpty { Text(item.subtitle).font(.caption).foregroundStyle(Palette.muted).lineLimit(2) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if accessory == .loading { ProgressView() }
            else if accessory == .chevron { YLIcon(systemName: "chevron.right", size: 13).foregroundStyle(Palette.muted) }
        }
        .padding(10).androidSurface().contentShape(Rectangle())
    }
}

struct DiscoveryBrowseView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var player: Player
    @AppStorage("discovery-server") private var discoveryServer = ""
    @AppStorage("discovery-playlists-grid") private var playlistGrid = true
    @AppStorage("discovery-charts-grid") private var chartGrid = true
    @State private var items: [OnlineDiscovery.Item] = []
    @State private var source: String?
    @State private var sodaMode: OnlineDiscovery.SodaMode = .roam
    @State private var page = 1
    @State private var pageAttempt = 0
    @State private var more = false
    @State private var loading = true
    @State private var error = ""
    @State private var refresh = 0
    @State private var forceRefresh = false
    @State private var seeds: [MediaItem]?
    @State private var showSeeds = false
    @State private var video: OnlineDiscovery.Item?
    @State private var showLayout = false

    let discovery: OnlineDiscovery
    let category: OnlineDiscovery.Category
    let initialSeed: MediaItem?
    let select: (OnlineDiscovery.Category) -> Void

    init(discovery: OnlineDiscovery, category: OnlineDiscovery.Category, initialSeed: MediaItem?, select: @escaping (OnlineDiscovery.Category) -> Void) {
        self.discovery = discovery
        self.category = category
        self.initialSeed = initialSeed
        self.select = select
    }

    private var options: [MediaItem] { radarCandidates(current: player.current, favorites: store.liked) }
    private var usedSeeds: [MediaItem] {
        if category != .radar { return [] }
        return seeds ?? initialSeed.map { [$0] } ?? Array(options.prefix(5))
    }
    private var query: String {
        "\(discoveryServer)|\(source ?? "")|\(sodaMode)|\(usedSeeds.map(\.id).joined(separator: ","))|\(refresh)"
    }
    private var offersLayout: Bool { category == .playlists || category == .charts }
    private var grid: Bool { category == .playlists ? playlistGrid : chartGrid }
    private var songs: [MediaItem] { items.compactMap(\.track) }
    private var songFeed: Bool { category == .radar || category == .newSongs }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            toolbar
            if category == .radar { radarToolbar }
            if loading && items.isEmpty { ProgressView().frame(maxWidth: .infinity).padding(22) }
            else if items.isEmpty { ErrorPanel(text: error.isEmpty ? emptyMessage : error) { reload(force: true) } }
            else {
                results
                if !error.isEmpty { ErrorPanel(text: error) { requestPage() } }
                else if loading { ProgressView().frame(maxWidth: .infinity).padding(12) }
                else if more { Button("加载更多") { requestPage() }.buttonStyle(AndroidButtonStyle()) }
            }
        }
        .task(id: query) { await load(firstPage: true) }
        .task(id: "\(page)|\(pageAttempt)") { if page > 1 { await load(firstPage: false) } }
        .sheet(isPresented: $showSeeds) {
            DiscoverySeedPicker(candidates: options, selected: usedSeeds) {
                seeds = $0
            }
        }
        .sheet(item: $video) { item in
            DiscoveryVideoView(title: item.title) { try await discovery.videoStreams(for: item) }
        }
        .sheet(isPresented: $showLayout) {
            PlayerChoice(title: "\(category.title)显示方式", rows: ["列表", "卡片"], selected: grid ? "卡片" : "列表") { selection in
                if category == .playlists { playlistGrid = selection == "卡片" }
                else { chartGrid = selection == "卡片" }
            }
        }
    }

    private var toolbar: some View {
        let platforms = discovery.availableSources(for: category)
        return HStack(spacing: 6) {
            if platforms.count > 1 {
                Menu {
                    Picker("来源", selection: $source) {
                        Text("全部").tag(nil as String?)
                        ForEach(platforms, id: \.self) { Text(OnlineDiscovery.sourceTitle($0)).tag(Optional($0)) }
                    }
                } label: { selector("来源 · " + (source.map { OnlineDiscovery.sourceTitle($0) } ?? "全部")) }
            } else if let platform = platforms.first {
                Text("来源 · " + OnlineDiscovery.sourceTitle(platform)).font(.subheadline)
            }
            if category == .albums || category == .podcasts {
                Menu {
                    Button("新碟") { select(.albums) }
                    Button("播客") { select(.podcasts) }
                } label: { selector(category == .albums ? "新碟" : "播客") }
            }
            if category == .soda {
                Menu {
                    Picker("内容", selection: $sodaMode) {
                        ForEach(OnlineDiscovery.SodaMode.allCases) { mode in Text(mode.title).tag(mode) }
                    }
                } label: { selector(sodaMode.title) }
                NavigationLink { DiscoveryConnectionView() } label: {
                    YLIcon(systemName: "gearshape", size: 18).frame(width: 44, height: 44)
                }
                .accessibilityLabel("在线发现连接")
            }
            Spacer(minLength: 0)
            if offersLayout {
                Button { showLayout = true } label: {
                    YLIcon(systemName: "square.grid.2x2", size: 19).frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("显示方式")
            }
            Button { reload(force: true) } label: {
                YLIcon(systemName: "arrow.clockwise", size: 20).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("刷新发现内容")
        }
        .foregroundStyle(Palette.accent)
    }

    private func selector(_ title: String) -> some View {
        HStack(spacing: 4) { Text(title).font(.subheadline); YLIcon(systemName: "chevron.down", size: 10) }
            .frame(minHeight: 44)
    }

    private var radarToolbar: some View {
        Button { showSeeds = true } label: {
            selector(usedSeeds.isEmpty ? "选择推荐种子" : "推荐种子 · \(usedSeeds.count)/5")
        }
        .foregroundStyle(Palette.accent)
        .disabled(options.isEmpty && usedSeeds.isEmpty)
    }

    private var emptyMessage: String {
        category == .radar && usedSeeds.isEmpty ? "播放或收藏一首歌后即可生成推荐" : "此栏目暂无内容"
    }

    @ViewBuilder private var results: some View {
        if songFeed {
            if !songs.isEmpty { DiscoverySongList(songs: songs) }
            ForEach(items.filter { $0.externalURL != nil }) { item in
                if let url = item.externalURL { Link(destination: url) { DiscoveryItemRow(item: item) } }
            }
        } else if offersLayout && grid {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 143), spacing: 10)], spacing: 10) {
                ForEach(items) { item in
                    NavigationLink { DiscoveryTrackList(discovery: discovery, item: item) } label: { gridCard(item) }
                }
            }
        } else {
            LazyVStack(spacing: 8) {
                ForEach(items) { item in
                    if category == .mvs {
                        if let url = item.externalURL { Link(destination: url) { DiscoveryItemRow(item: item) } }
                        else { Button { video = item } label: { DiscoveryItemRow(item: item) } }
                    } else if let song = item.track, category == .soda {
                        SongRow(item: song) { player.play(songs, at: songs.firstIndex(of: song) ?? 0) }
                    } else {
                        NavigationLink { DiscoveryTrackList(discovery: discovery, item: item) } label: { DiscoveryItemRow(item: item) }
                    }
                }
            }
        }
    }

    private func gridCard(_ item: OnlineDiscovery.Item) -> some View {
        ZStack(alignment: .bottomLeading) {
            GeometryReader { proxy in
                DiscoveryImage(url: item.artwork, width: proxy.size.width, height: proxy.size.height, radius: 0)
            }
            LinearGradient(colors: [.clear, .black.opacity(0.87)], startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).font(.subheadline.bold()).lineLimit(2)
                Text(item.subtitle).font(.caption).lineLimit(1).opacity(0.91)
            }
            .foregroundStyle(.white)
            .padding(12)
        }
        .frame(height: 132)
        .clipShape(RoundedRectangle(cornerRadius: 15))
        .contentShape(Rectangle())
    }

    private func reload(force: Bool) {
        forceRefresh = force
        refresh += 1
    }

    private func requestPage() {
        if error.isEmpty { page += 1 }
        else { pageAttempt += 1 }
    }

    private func load(firstPage: Bool) async {
        let requestQuery = query
        let requested = firstPage ? 1 : page
        let fresh = forceRefresh && firstPage
        if firstPage { page = 1; more = false; items = []; forceRefresh = false }
        if category == .radar && seeds == nil && !usedSeeds.isEmpty { seeds = usedSeeds }
        loading = true
        error = ""
        do {
            let result = try await discovery.sections(for: category, source: source, seeds: usedSeeds, page: requested,
                                                      refresh: fresh, sodaMode: sodaMode)
            guard !Task.isCancelled, requestQuery == query, requested == page else { return }
            var existing = Set(items.map(\.id))
            let added = result.filter { existing.insert($0.id).inserted }
            items += added
            more = !added.isEmpty && ![.radar, .charts, .soda].contains(category)
        } catch {
            guard !Task.isCancelled, requestQuery == query, requested == page else { return }
            self.error = error.localizedDescription
        }
        loading = false
    }
}

struct DiscoveryTrackList: View {
    let discovery: OnlineDiscovery
    let item: OnlineDiscovery.Item
    @State private var rows: [MediaItem] = []
    @State private var loading = true
    @State private var error = ""
    @State private var page = 1
    @State private var more = false
    @State private var revision = 0

    @ViewBuilder var body: some View {
        if [.playlists, .charts].contains(item.kind), let platform = Platform(rawValue: item.source), platform != .all {
            let chart = item.kind == .charts
            let summary = MediaItem(["id": item.remoteID, "title": item.title, "artist": item.subtitle,
                                     "img": item.artwork?.absoluteString ?? ""], source: item.source, kind: chart ? "chart" : "playlist")
            CatalogDetailView(item: summary, chart: chart)
        } else {
            trackPage
        }
    }

    private var trackPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                DiscoveryItemRow(item: item, accessory: .none)
                if !rows.isEmpty { DiscoverySongList(songs: rows) }
                if loading { ProgressView().frame(maxWidth: .infinity).padding() }
                else if !error.isEmpty { ErrorPanel(text: error) { revision += 1 } }
                else if rows.isEmpty { ErrorPanel(text: "暂无可播放内容") { revision += 1 } }
                else if more { Button("加载更多") { page += 1 }.buttonStyle(AndroidButtonStyle()) }
            }
            .padding(.horizontal, 16).padding(.bottom, 20)
        }
        .androidPage(item.title, category: "在线发现")
        .buttonStyle(.plain)
        .task(id: "\(page)|\(revision)") {
            loading = true
            error = ""
            do {
                let tracks = try await discovery.tracks(for: item, page: page)
                guard !Task.isCancelled else { return }
                var known = Set(rows.map(\.id))
                let new = tracks.filter { known.insert($0.id).inserted }
                rows += new
                more = !new.isEmpty && [.charts, .playlists, .podcasts].contains(item.kind)
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            loading = false
        }
    }
}

private struct DiscoverySongList: View {
    @EnvironmentObject private var player: Player
    let songs: [MediaItem]
    var body: some View {
        Button("播放全部") { player.play(songs) }.buttonStyle(AndroidButtonStyle(primary: true))
        LazyVStack(spacing: 8) {
            ForEach(Array(songs.enumerated()), id: \.offset) { index, song in
                SongRow(item: song) { player.play(songs, at: index) }
            }
        }
        .discoverySongVideos(for: songs)
    }
}

private struct DiscoverySeedPicker: View {
    @Environment(\.dismiss) private var dismiss
    let candidates: [MediaItem]
    @State private var selected: [MediaItem]
    let confirm: ([MediaItem]) -> Void

    init(candidates: [MediaItem], selected: [MediaItem], confirm: @escaping ([MediaItem]) -> Void) {
        self.candidates = radarCandidates(current: nil, favorites: selected + candidates)
        self._selected = State(initialValue: selected)
        self.confirm = confirm
    }

    var body: some View {
        NavigationStack {
            AndroidForm {
                Text("最多选择 5 首歌曲").font(.subheadline).foregroundStyle(Palette.muted)
                ForEach(candidates) { song in
                    let active = selected.contains { $0.id == song.id }
                    Button {
                        if active { selected.removeAll { $0.id == song.id } }
                        else { selected.append(song) }
                    } label: {
                        AndroidRow(title: song.title, subtitle: song.subtitle, icon: active ? "checkmark.circle.fill" : "circle")
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .disabled(!active && selected.count >= 5)
                }
                Button("应用推荐种子") { confirm(selected); dismiss() }
                    .buttonStyle(AndroidButtonStyle(primary: true)).disabled(selected.isEmpty)
            }
            .androidPage("推荐种子", category: "衍生雷达")
        }
    }
}
