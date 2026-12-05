import SwiftUI

enum LibrarySnapshot {
    static func key(_ account: String, _ kind: String, _ id: String = "") -> String {
        "nav-snapshot-" + Disk.hash(jsonText([account, kind, id])) + ".json"
    }
}

struct LibraryView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var player: Player
    @State private var playlists: [MediaItem] = []
    @State private var error = ""
    @State private var create = false
    @State private var name = ""
    @State private var songCount: Int?
    @State private var countAccount = ""
    @State private var navigationWidth: CGFloat = 360
    @State private var playlistCategory = "own"
    @State private var loadedConnection: Int?
    @AppStorage("library-playlists-grid") private var playlistGrid = false
    private var shortcutHeight: CGFloat { max(72, min(104, navigationWidth * 0.085)) }
    private var navigationHeight: CGFloat { shortcutHeight * 3 + 16 }
    private var orderKey: String { "playlist-order:" + (store.nav?.identity ?? "") }
    private var summary: String {
        let alias = UserDefaults.standard.string(forKey: "nav-alias").flatMap { $0.isEmpty ? nil : $0 } ?? "Navidrome"
        guard countAccount == store.nav?.identity, let songCount else { return alias }
        return alias + " · \(songCount) 首歌曲"
    }
    var body: some View {
        AndroidForm {
            if store.nav == nil {
                NavigationLink { ConnectionView() } label: { ModuleCard(title: "连接音乐库", subtitle: "浏览服务器上的歌曲、专辑和歌单", icon: "server.rack", color: Color(rgb: 0x2d4e76)) }.buttonStyle(.plain)
                NavigationLink("添加服务器") { ConnectionView() }.buttonStyle(AndroidButtonStyle(primary: true))
            } else {
                Text(summary).font(.system(size: 13, weight: .bold)).foregroundStyle(Palette.muted).accessibilityIdentifier("library-song-count")
                NavigationLink { CatalogView(mode: "search", library: true) } label: { SearchEntry(title: "搜索资料库") }.buttonStyle(.plain)
                GeometryReader { proxy in
                    HStack(spacing: 10) {
                        NavigationLink { LibraryDiscoveryView() } label: { DiscoveryHero(showsArrow: false) }.frame(width: (proxy.size.width - 10) * 1.3 / 2.3, height: proxy.size.height).accessibilityIdentifier("library-discovery")
                        VStack(spacing: 8) {
                            smallLink("歌曲", icon: "music.note", kind: "songs")
                            smallLink("专辑", icon: "opticaldisc", kind: "albums")
                            HStack(spacing: 0) { NavigationLink { LibraryListView(kind: "favorites", title: "我喜欢的") } label: { LibraryShortcut(title: "我喜欢的", icon: "heart", height: shortcutHeight) }; Button { Task { if let nav = store.nav, let songs = try? await nav.get("getStarred2").object("starred2").rows("song"), !songs.isEmpty { player.play(songs.map { store.libraryItem($0) }) } } } label: { YLIcon(systemName: "play.fill", size: 16).foregroundStyle(Palette.accent).frame(width: 44, height: shortcutHeight) }.accessibilityLabel("播放服务器收藏") }.androidSurface(radius: 18).accessibilityIdentifier("library-favorites-shortcut")
                        }.frame(maxWidth: .infinity)
                    }.frame(width: proxy.size.width, height: proxy.size.height)
                        .onAppear { navigationWidth = proxy.size.width }.onChange(of: proxy.size.width) { _, width in navigationWidth = width }
                }.frame(height: navigationHeight).buttonStyle(.plain)
                playlistSection
            }
        }.androidPage("音乐库", category: "音乐") { NavigationLink { ConnectionView() } label: { Image("navidrome_logo").resizable().scaledToFit().frame(width: 34, height: 34).frame(width: 48, height: 48) }.accessibilityLabel("音乐库连接与音质设置") }
            .task(id: store.connectionRevision) {
                let revision = store.connectionRevision
                guard loadedConnection != revision else { return }
                loadedConnection = revision; playlists = []; songCount = nil; countAccount = ""
                await load(preferCache: true)
                if Task.isCancelled, loadedConnection == revision { loadedConnection = nil }
            }.refreshable { await load() }
            .alert("创建歌单", isPresented: $create) { TextField("歌单名称", text: $name); Button("创建") { Task { await createPlaylist() } }; Button("取消", role: .cancel) {} }
    }
    @ViewBuilder private var playlistSection: some View {
                HStack(spacing: 6) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            categoryTab("我的歌单", value: "own")
                            categoryTab("专辑歌单", value: "album")
                            categoryTab("共享歌单", value: "shared")
                            Button("创建歌单") { create = true }.buttonStyle(PlaylistTabStyle()).accessibilityIdentifier("library-create-playlist")
                        }
                    }
                    Button { playlistGrid.toggle() } label: {
                        YLIcon(systemName: playlistGrid ? "list.bullet" : "square.grid.2x2", size: 20).foregroundStyle(Palette.accent).frame(width: 44, height: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("切换网格列表").accessibilityValue(playlistGrid ? "卡片显示" : "列表显示").accessibilityIdentifier("library-playlist-style-toggle")
                }.padding(.top, 8)
                if !error.isEmpty { ErrorPanel(text: error) { Task { await load() } } }
                let visible = playlists.filter(matchesCategory)
                if visible.isEmpty && error.isEmpty { Text(playlistCategory == "shared" ? "暂无其他用户共享的歌单。" : playlistCategory == "album" ? "搜索专辑后点击加入专辑歌单，即可保存整张专辑。" : "此账户暂无歌单。").font(.system(size: 13)).foregroundStyle(Palette.muted) }
                if playlistCategory != "shared" && !visible.isEmpty { Text("长按歌单拖动排序；进入歌单可编辑或更改封面。").font(.system(size: 13)).foregroundStyle(Palette.muted) }
                LibraryPlaylistRows(items: Binding(get: { playlists.filter(matchesCategory) }, set: { rows in
                    var iterator = rows.makeIterator()
                    playlists = playlists.map { matchesCategory($0) ? (iterator.next() ?? $0) : $0 }
                }), reorderable: playlistCategory != "shared", grid: playlistGrid, width: navigationWidth) { UserDefaults.standard.set(playlists.filter(isOwn).map(\.key), forKey: orderKey) }
                    .id("\(playlistCategory):\(playlistGrid)")
    }
    private func categoryTab(_ title: String, value: String) -> some View {
        Button(title) { playlistCategory = value }.buttonStyle(PlaylistTabStyle(selected: playlistCategory == value)).accessibilityIdentifier("library-" + value + "-tab").accessibilityAddTraits(playlistCategory == value ? .isSelected : [])
    }
    private func matchesCategory(_ item: MediaItem) -> Bool {
        if playlistCategory == "shared" { return !isOwn(item) }
        return isOwn(item) && AlbumPlaylistTag.isAlbum(item) == (playlistCategory == "album")
    }
    private func smallLink(_ title: String, icon: String, kind: String) -> some View { NavigationLink { LibraryListView(kind: kind, title: title) } label: { LibraryShortcut(title: title, icon: icon, height: shortcutHeight) }.accessibilityIdentifier("library-" + kind + "-shortcut") }
    private func isOwn(_ item: MediaItem) -> Bool { store.nav?.ownsPlaylist(item.raw) == true }
    private func createPlaylist() async {
        guard let nav = store.nav else { return }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        do {
            let result = try await nav.get("createPlaylist", [.init(name: "name", value: title)]).object("playlist")
            guard !Task.isCancelled, store.nav?.identity == nav.identity else { return }
            error = ""
            if !result.string("id").isEmpty {
                let item = store.libraryItem(result, kind: "playlist")
                if !playlists.contains(where: { $0.id == item.id }) { playlists.append(item) }
                Disk.save(playlists, LibrarySnapshot.key(nav.identity, "playlists"))
                playlistCategory = "own"
            } else { store.message = "歌单已创建，下拉刷新可查看" }
            name = ""
        } catch { store.message = error.localizedDescription }
    }
    private func load(preferCache: Bool = false) async {
        guard let nav = store.nav else { playlists = []; songCount = nil; countAccount = ""; return }; error = ""
        if countAccount != nav.identity { songCount = nil; countAccount = nav.identity }
        let key = LibrarySnapshot.key(nav.identity, "playlists")
        let cached = Disk.read(key, fallback: Optional<[MediaItem]>.none)
        if let cached, playlists.isEmpty { applyPlaylists(cached, nav: nav) }
        let countKey = LibrarySnapshot.key(nav.identity, "count")
        songCount = songCount ?? Disk.read(countKey, fallback: Optional<Int>.none)
        if preferCache && cached != nil && songCount != nil { return }
        async let total = try? nav.songCount()
        do {
            let result = try await nav.get("getPlaylists").object("playlists").rows("playlist")
            guard !Task.isCancelled, store.nav?.identity == nav.identity else { return }
            let rows = result.map { store.libraryItem($0, kind: "playlist") }
            Disk.save(rows, key)
            applyPlaylists(rows, nav: nav)
        } catch {
            if !Task.isCancelled, store.nav?.identity == nav.identity {
                self.error = cached == nil ? error.localizedDescription : "无法刷新音乐库，正在显示上次缓存的歌单"
            }
        }
        let count = await total
        guard !Task.isCancelled, store.nav?.identity == nav.identity else { return }
        if let count { songCount = count; Disk.save(count, countKey) }
    }

    private func applyPlaylists(_ rows: [MediaItem], nav: Navidrome) {
        let order = UserDefaults.standard.stringArray(forKey: orderKey) ?? []
        let own = rows.filter { nav.ownsPlaylist($0.raw) }.enumerated().sorted {
            let left = order.firstIndex(of: $0.element.key) ?? Int.max
            let right = order.firstIndex(of: $1.element.key) ?? Int.max
            return left == right ? $0.offset < $1.offset : left < right
        }.map(\.element)
        playlists = own + rows.filter { !nav.ownsPlaylist($0.raw) }
    }
}

struct PlaylistTabStyle: ButtonStyle {
    var selected = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .semibold)).lineLimit(1).fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(selected ? Palette.onAccent : Palette.accent).padding(.horizontal, 10).frame(minHeight: 44)
            .background(selected ? Palette.accent : Palette.tint, in: Capsule()).opacity(configuration.isPressed ? 0.7 : 1)
    }
}

struct LibraryPlaylistRows: View {
    @Binding var items: [MediaItem]
    var reorderable: Bool
    var grid = false
    var width: CGFloat = 360
    var onlineColumns: Int? = nil
    var save: () -> Void
    @State private var frames: [String: CGRect] = [:]
    @State private var dragging: String?
    @State private var suppressOpenUntil = Date.distantPast
    @State private var opened: MediaItem?
    @State private var dragOrder: [MediaItem]?
    @State private var originalKeys: [String] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var orderedItems: [MediaItem] { dragOrder ?? items }
#if DEBUG
    @State private var reorderAudit = "idle"
#endif
    var body: some View {
        VStack(spacing: grid ? 8 : 16) {
            if grid {
                let columns = onlineColumns ?? CatalogLayout.columns(preferred: 0, width: width + 32, tablet: UIDevice.current.userInterfaceIdiom == .pad)
                PlaylistCardGrid(columns: columns) {
                    ForEach(orderedItems) { item in playlist(item) }
                }
            } else {
                ForEach(orderedItems) { item in playlist(item) }
            }
        }.coordinateSpace(name: "library-playlists")
            .onPreferenceChange(PlaylistRowFrames.self) { frames = $0 }
            .background {
                if reorderable && opened == nil { PlaylistReorderGesture(keys: orderedItems.map(\.id), frames: frames, grid: grid, begin: { key in
                    originalKeys = items.map(\.id)
                    dragOrder = items; dragging = key; suppressOpenUntil = .distantFuture
                }, move: { key, index in
                    guard var order = dragOrder, let from = order.firstIndex(where: { $0.id == key }),
                          from != index, order.indices.contains(index) else { return }
                    order.move(fromOffsets: IndexSet(integer: from), toOffset: index > from ? index + 1 : index)
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) { dragOrder = order }
                }, end: { dropped in
                    dragging = nil; suppressOpenUntil = Date().addingTimeInterval(0.5)
                    if dropped, let dragOrder, items.map(\.id) == originalKeys, dragOrder.map(\.id) != originalKeys {
                        let latest = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                        items = dragOrder.compactMap { latest[$0.id] }; save()
                    }
                    dragOrder = nil; originalKeys = []
                }, report: { value in
#if DEBUG
                    reorderAudit = value
#endif
                }) }
            }
            .navigationDestination(item: $opened) { item in
                if item.source == "custom-online" { OnlinePlaylistDetail(id: item.key) }
                else if onlineColumns != nil { CatalogDetailView(item: item, chart: item.kind == "chart") }
                else { LibraryListView(kind: "playlist", identifier: item.key, title: item.title) }
            }
#if DEBUG
            .overlay(alignment: .topLeading) {
                if UITestFixtures.active { Text(" ").font(.system(size: 1)).accessibilityLabel("拖动检查").accessibilityValue(reorderAudit).accessibilityIdentifier("library-reorder-audit").allowsHitTesting(false) }
            }
#endif
    }
    private func playlist(_ item: MediaItem) -> some View {
        Group {
            if grid { LibraryPlaylistCard(item: item, open: { if canOpen { opened = item } }) }
            else { LibraryPlaylistRow(item: item, open: { if canOpen { opened = item } }) }
        }.opacity(dragging == item.id ? 0.35 : 1)
            .background { GeometryReader { proxy in Color.clear.preference(key: PlaylistRowFrames.self, value: [item.id: proxy.frame(in: .named("library-playlists"))]) } }
            .accessibilityHint(onlineColumns != nil ? "长按拖动排序" : reorderable ? "长按拖动排序；打开歌单后可编辑或更改封面" : "打开共享歌单")
    }
    private var canOpen: Bool { dragging == nil && Date() >= suppressOpenUntil }
}

// Flat layout keeps each card's identity when it moves across a row.
private struct PlaylistCardGrid: Layout {
    let columns: Int
    private let spacing: CGFloat = 8
    private let cardHeight: CGFloat = 154
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = (subviews.count + columns - 1) / columns
        return CGSize(width: proposal.replacingUnspecifiedDimensions().width,
                      height: max(0, CGFloat(rows) * (cardHeight + spacing) - spacing))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let width = max(0, (bounds.width - CGFloat(columns - 1) * spacing) / CGFloat(columns))
        for (index, view) in subviews.enumerated() {
            view.place(at: CGPoint(x: bounds.minX + CGFloat(index % columns) * (width + spacing),
                                   y: bounds.minY + CGFloat(index / columns) * (cardHeight + spacing)),
                       anchor: .topLeading, proposal: ProposedViewSize(width: width, height: cardHeight))
        }
    }
}

private struct LibraryPlaylistCard: View {
    @EnvironmentObject private var store: AppStore
    let item: MediaItem
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            ZStack(alignment: .bottomLeading) {
                FrostedArtwork(color: Color(rgb: 0x62466d), image: store.artwork(item), seed: item.id)
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.title).font(.system(size: 16, weight: .bold)).lineLimit(2)
                    Text(Platform(rawValue: item.source)?.title ?? (item.raw.string("songCount") + " 首歌曲")).font(.system(size: 12)).lineLimit(1)
                }.foregroundStyle(.white).shadow(color: .black.opacity(0.8), radius: 3, y: 1).padding(16)
            }.frame(maxWidth: .infinity).frame(height: 154).clipShape(RoundedRectangle(cornerRadius: 17))
                .overlay { RoundedRectangle(cornerRadius: 17).stroke(.white.opacity(0.3), lineWidth: 1).allowsHitTesting(false) }
                .contentShape(RoundedRectangle(cornerRadius: 17))
        }.buttonStyle(.plain).accessibilityIdentifier("library-playlist-open-" + item.key)
    }
}

private struct PlaylistRowFrames: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) { value.merge(nextValue()) { _, new in new } }
}

private struct LibraryPlaylistRow: View {
    let item: MediaItem
    var open: () -> Void
    private var label: some View {
        HStack(spacing: 12) {
            Artwork(item: item)
            VStack(alignment: .leading, spacing: 5) {
                Text(item.title).font(.system(size: 15, weight: .bold)).foregroundStyle(Palette.ink).lineLimit(1)
                Text(detail).font(.system(size: 13)).foregroundStyle(Palette.muted)
            }
            Spacer(minLength: 0)
        }.padding(11).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }
    private var detail: String {
        if let platform = Platform(rawValue: item.source) { return platform.title }
        let stamp = item.raw.string("changed", "created")
        let day = stamp.count >= 10 ? String(stamp.prefix(10)) : ""
        return "\(item.raw.string("songCount")) 首歌曲" + (day.isEmpty ? "" : " · 更新于 " + day)
    }
    var body: some View {
        Button(action: open) { label }
            .frame(maxWidth: .infinity, alignment: .leading).androidSurface().buttonStyle(.plain).accessibilityIdentifier("library-playlist-open-" + item.key)
    }
}

struct LibraryDiscoveryView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var player: Player
    @State private var sections: [String: [MediaItem]] = [:]
    @State private var failures: [String: String] = [:]
    @State private var loading: Set<String> = []
    @State private var openedAlbum: MediaItem?
    @AppStorage("discover-kind") private var discover = "songs"
    private var kinds: [String] { discover == "albums" ? ["random", "frequent", "songs", "newest"] : ["songs", "frequent", "random", "newest"] }
    private func title(_ key: String) -> String { ["songs": "随心听", "frequent": "常听专辑", "random": "随机推荐", "newest": "最近添加"][key] ?? key }
    private func subtitle(_ key: String) -> String { ["songs": "为你随机挑选的歌曲", "frequent": "那些值得反复聆听的声音", "random": "从音乐库里，发现新的心情", "newest": "刚刚加入音乐库的专辑"][key] ?? "" }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text((UserDefaults.standard.string(forKey: "nav-alias") ?? "Navidrome") + " · 你的私人音乐库").font(.system(size: 13)).foregroundStyle(Palette.muted)
                NavigationLink { CatalogView(mode: "search", library: true) } label: { SearchEntry(title: "在音乐库中搜索") }.buttonStyle(.plain)
                ForEach(kinds, id: \.self) { key in
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 0) { Text(title(key)).font(.system(size: 20, weight: .bold)); Spacer();
                            NavigationLink("查看全部") { LibraryListView(kind: key == "songs" ? "discoverySongs" : "albums", identifier: key, title: title(key), snapshot: sections[key]) }.font(.system(size: 12, weight: .bold)).padding(.horizontal, 9).frame(minHeight: 44).disabled(sections[key]?.isEmpty != false)
                            if key == "songs" { Button { if let rows = sections[key] { player.play(rows) } } label: { YLIcon(systemName: "play.fill", size: 18).frame(width: 44, height: 44) }.disabled(sections[key]?.isEmpty != false).accessibilityLabel("播放随心听的全部歌曲") }
                            Button { Task { await load(key) } } label: { YLIcon(systemName: "arrow.clockwise", size: 19).frame(width: 44, height: 44) }.disabled(loading.contains(key)).accessibilityLabel("刷新" + title(key))
                        }
                        Text(subtitle(key)).font(.system(size: 12)).foregroundStyle(Palette.muted)
                        if loading.contains(key) && sections[key] == nil { ProgressView() }
                        if let error = failures[key] { ErrorPanel(text: error) { Task { await load(key) } } }
                        if key == "songs" {
                            if let rows = sections[key], !rows.isEmpty {
                                VStack(spacing: 0) { ForEach(Array(rows.prefix(4).enumerated()), id: \.offset) { index, item in DiscoverySongRow(item: item) { player.play(rows, at: index) }; if index < min(4, rows.count) - 1 { Rectangle().fill(Palette.soft).frame(height: 0.5).padding(.leading, 54) } } }
                            }
                        } else if key == "frequent" {
                            VStack(spacing: 0) { ForEach(Array((sections[key] ?? []).prefix(3).enumerated()), id: \.offset) { index, item in DiscoveryAlbumRow(item: item, rank: index + 1, open: { openedAlbum = item }); if index < min(3, sections[key]?.count ?? 0) - 1 { Rectangle().fill(Palette.soft).frame(height: 0.5).padding(.leading, 54) } } }
                        } else {
                            ScrollView(.horizontal, showsIndicators: false) { LazyHStack(alignment: .top, spacing: 14) {
                                ForEach(sections[key] ?? []) { item in DiscoveryAlbumCard(item: item, open: { openedAlbum = item }) }
                            } }
                            if sections[key]?.isEmpty == true { Text(key == "frequent" ? "还没有常听记录，多听几张专辑再回来看看。" : "音乐库里暂时没有内容。").font(.caption).foregroundStyle(Palette.muted) }
                        }
                    }
                }
            }.padding(16).frame(maxWidth: .infinity)
        }.background { AndroidBackground() }.androidPage("发现", category: "音乐库").buttonStyle(.plain)
            .navigationDestination(item: $openedAlbum) { item in LibraryListView(kind: "album", identifier: item.key, title: item.title) }
            .task { for key in kinds where sections[key] == nil { await load(key) } }.refreshable { for key in kinds { await load(key) } }
    }
    private func load(_ key: String) async {
        guard let nav = store.nav, !loading.contains(key) else { return }; loading.insert(key); failures[key] = nil; defer { loading.remove(key) }
        do {
            let rows: [JSONObject]
            if key == "songs" { rows = try await nav.get("getRandomSongs", [.init(name: "size", value: "12")]).object("randomSongs").rows("song") }
            else { rows = try await nav.get("getAlbumList2", [.init(name: "type", value: key == "songs" ? "random" : key), .init(name: "size", value: "12")]).object("albumList2").rows("album") }
            guard !Task.isCancelled, store.nav?.identity == nav.identity else { return }
            sections[key] = rows.map { store.libraryItem($0, kind: key == "songs" ? "song" : "album") }
        } catch { if !Task.isCancelled, store.nav?.identity == nav.identity { failures[key] = error.localizedDescription } }
    }
}

private struct DiscoverySongRow: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject private var player: Player
    var item: MediaItem
    var play: () -> Void
    @State private var actions = false
    private var highlighted: Bool { SongPlaybackHighlight.matches(item, player: player) }
    var body: some View {
        HStack(spacing: 0) {
            Button(action: play) {
                HStack(spacing: 10) {
                    Artwork(item: item)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.title).font(.system(size: 15, weight: .bold)).foregroundStyle(highlighted ? Palette.accent : Palette.ink).lineLimit(1)
                        HStack(spacing: 5) {
                            let format = item.raw.string("suffix").uppercased()
                            if !format.isEmpty { Text(format + (item.raw.string("bitRate").isEmpty ? "" : " " + item.raw.string("bitRate") + "K")).font(.system(size: 10, weight: .bold)).foregroundStyle(Palette.accent).padding(.horizontal, 6).padding(.vertical, 3).background(Palette.tint, in: RoundedRectangle(cornerRadius: 7)) }
                            Text(item.subtitle).font(.system(size: 12)).foregroundStyle(Palette.muted).lineLimit(1)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Text(clockText(item.duration)).font(.system(size: 11)).foregroundStyle(Palette.muted).frame(width: 34, alignment: .trailing)
                }.padding(.vertical, 8).frame(maxWidth: .infinity, minHeight: 68, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("播放 " + item.title).accessibilityIdentifier("discovery-song-play-" + item.key)
            Button { store.toggleLike(item) } label: { YLIcon(systemName: store.isLiked(item) ? "heart.fill" : "heart", size: 19).foregroundStyle(Palette.accent).frame(width: 44, height: 44) }.accessibilityLabel("服务器收藏")
            Button { actions = true } label: { YLIcon(systemName: "ellipsis", size: 19).foregroundStyle(Palette.accent).frame(width: 44, height: 44) }.accessibilityLabel("歌曲操作")
        }.frame(minHeight: 68).buttonStyle(.plain)
            .songPlaybackSurface(highlighted: highlighted, marker: false, normalSurface: false)
            .accessibilityAddTraits(highlighted ? .isSelected : [])
            .sheet(isPresented: $actions) { SongActionsView(item: item).environmentObject(store) }
    }
}
private struct DiscoveryAlbumRow: View {
    var item: MediaItem
    var rank: Int
    var open: () -> Void
    private var detail: String {
        var result = item.subtitle
        let count = item.raw.string("songCount"), plays = item.raw.string("playCount")
        if !count.isEmpty { result += " · " + count + " 首" }
        if !plays.isEmpty { result += " · 播放 " + plays + " 次" }
        return result
    }
    private var labels: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(rank)  " + item.title).font(.system(size: 15, weight: .bold)).foregroundStyle(Palette.ink).lineLimit(1)
            Text(detail).font(.system(size: 12)).foregroundStyle(Palette.muted).lineLimit(2)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    var body: some View {
        HStack(spacing: 0) {
            Button(action: open) { HStack(spacing: 11) { Artwork(item: item, size: 50); labels }.frame(maxWidth: .infinity, minHeight: 68, alignment: .leading).contentShape(Rectangle()) }
                .accessibilityLabel("打开专辑 " + item.title).accessibilityIdentifier("discovery-album-open-" + item.key)
            DiscoveryAlbumPlayButton(item: item)
        }.buttonStyle(.plain)
    }
}

private struct DiscoveryAlbumCard: View {
    let item: MediaItem
    var open: () -> Void
    var body: some View {
        ZStack(alignment: .topTrailing) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 8) {
                    Artwork(item: item, size: 145)
                    Text(item.title).font(.subheadline).lineLimit(1).foregroundStyle(Palette.ink)
                    Text(item.subtitle).font(.caption).lineLimit(1).foregroundStyle(Palette.muted)
                }.frame(width: 145, alignment: .leading).padding(.bottom, 5).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("打开专辑 " + item.title).accessibilityIdentifier("discovery-album-open-" + item.key)
            DiscoveryAlbumPlayButton(item: item).background(Palette.paper.opacity(0.95), in: Circle()).padding(6).offset(y: 89)
        }.frame(width: 145)
    }
}

private struct DiscoveryAlbumPlayButton: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var player: Player
    let item: MediaItem
    @State private var task: Task<Void, Never>?
    @State private var loading = false
    var body: some View {
        Button {
            guard !loading else { return }; loading = true
            task = Task { await playAlbum() }
        } label: {
            Group { if loading { ProgressView() } else { YLIcon(systemName: "play.fill", size: 18) } }
                .foregroundStyle(Palette.accent).frame(width: 44, height: 44).contentShape(Circle())
        }.buttonStyle(.plain).disabled(loading).accessibilityLabel("播放专辑 " + item.title).accessibilityIdentifier("discovery-album-play-" + item.key)
            .onDisappear { task?.cancel(); task = nil; loading = false }
    }
    private func playAlbum() async {
        defer { loading = false }
        guard let nav = store.nav, item.raw.string("_account") == nav.identity else { store.message = "音乐库账号已变更，请刷新发现页"; return }
        do {
            let result = try await nav.get("getAlbum", [.init(name: "id", value: item.key)])
            guard !Task.isCancelled, store.nav?.identity == nav.identity else { return }
            let songs = result.object("album").rows("song")
            guard !songs.isEmpty else { store.message = "此专辑暂无歌曲"; return }
            player.play(songs.map { store.libraryItem($0) })
        } catch { if !Task.isCancelled, store.nav?.identity == nav.identity { store.message = error.localizedDescription } }
    }
}

struct LibraryListView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var player: Player
    @Environment(\.dismiss) private var dismiss
    var kind: String
    var identifier: String = ""
    var title: String
    var snapshot: [MediaItem]? = nil
    @State private var snapshotConsumed = false
    @State private var rows: [MediaItem] = []
    @State private var original: [MediaItem] = []
    @State private var editable = false
    @State private var loading = false
    @State private var error = ""
    @State private var query = ""
    @State private var offset = 0
    @State private var more = false
    @State private var sort = "original"
    @State private var descending = true
    @State private var chooseSort = false
    @State private var removeIndex: Int?
    @State private var playlistItem: MediaItem?
    @State private var editPlaylist = false
    @State private var changeCover = false
    @State private var playlistDeleted = false
    @State private var albumItem: MediaItem?
    @State private var loadedContext = ""
    @State private var loadGeneration = UUID()
    @State private var removing = false
    @State private var savingTrackOrder = false
    @State private var trackWriteRevision = UUID()
    var isSongs: Bool { ["songs", "discoverySongs", "favorites", "album", "playlist"].contains(kind) }
    var displayed: [MediaItem] {
        let filtered = query.isEmpty ? rows : rows.filter { ($0.title + $0.subtitle).localizedCaseInsensitiveContains(query) }
        return (LibraryTrackSort(rawValue: sort) ?? .original).apply(filtered, descending: kind == "playlist" ? descending : false)
    }
    private var sortKey: String { "library-track-order:" + (store.nav?.identity ?? "") + ":" + identifier }
    private var dateTitle: String { rows.contains(where: { LibraryTrackSort.playlistDate($0) != nil }) ? "加入歌单日期" : "加入资料库日期" }
    private var sortOptions: [LibraryTrackSort] { LibraryTrackSort.allCases.filter { $0 != .added || rows.contains(where: { LibraryTrackSort.date($0) != nil }) } }
    private var sortTitle: String { let selection = LibraryTrackSort(rawValue: sort) ?? .original; return selection == .added ? dateTitle : selection.title }
    private var canManagePlaylist: Bool { kind == "playlist" && editable && playlistItem?.raw.string("_account") == store.nav?.identity }
    private var showsTrackReorder: Bool { canManagePlaylist && sort == "original" && query.isEmpty }
    private var canReorderTracks: Bool { showsTrackReorder && !loading && !removing }
    var body: some View {
        AndroidList {
            if kind == "album", let albumItem, albumItem.raw.string("_account") == store.nav?.identity {
                AlbumPlaylistButton(item: albumItem).padding(.horizontal, 12).androidSurface(radius: 18)
            }
            if canManagePlaylist {
                HStack(spacing: 10) {
                    Button { editPlaylist = true } label: {
                        HStack(spacing: 6) { YLIcon(systemName: "pencil", size: 17); Text("编辑歌单") }
                    }.accessibilityIdentifier("library-playlist-edit")
                    Button { changeCover = true } label: {
                        HStack(spacing: 6) { YLIcon(systemName: "photo", size: 17); Text("更改封面") }
                    }.accessibilityIdentifier("library-playlist-cover")
                }.buttonStyle(AndroidButtonStyle()).disabled(savingTrackOrder)
            }
            AndroidSearch(text: $query, hint: "在列表中搜索").disabled(savingTrackOrder)
            HStack {
                if kind == "playlist" { Text(sortTitle + (sort == "original" ? "" : descending ? " ↓" : " ↑")).font(.system(size: 13, weight: .bold)).foregroundStyle(Palette.muted).accessibilityIdentifier("library-track-sort-label") }
                else if isSongs { AndroidChoice(title: "排序", selection: $sort, options: [("original", "原始顺序"),("name", "歌曲名称"),("artist", "艺术家")]) }
                Spacer()
                Button { Task { await load() } } label: { YLIcon(systemName: "arrow.clockwise", size: 19).frame(width: 44, height: 44).contentShape(Rectangle()) }.accessibilityLabel("刷新歌单")
                if kind == "playlist" { Button { chooseSort = true } label: { YLIcon(systemName: "arrow.up.arrow.down", size: 20).frame(width: 44, height: 44).contentShape(Rectangle()) }.accessibilityLabel("排列歌曲").accessibilityIdentifier("library-track-sort") }
            }.disabled(savingTrackOrder)

            if store.nav == nil { NavigationLink("连接音乐库") { ConnectionView() } }
            if isSongs && !rows.isEmpty { Button("播放全部（\(displayed.count)）", systemImage: "play.fill") { player.play(displayed) } }
            if showsTrackReorder {
                PlaylistTrackRows(items: original, canDrag: canReorderTracks, remove: { removeIndex = $0 }, save: { expected, from, to in await moveTrack(expected: expected, from: from, to: to) })
                    .id((store.nav?.identity ?? "") + ":" + identifier)
            } else {
            ForEach(Array(displayed.enumerated()), id: \.offset) { position, item in
                if isSongs {
                    SongRow(item: item, remove: kind == "playlist" && editable ? { if sort == "original" && query.isEmpty { removeIndex = position } else { store.message = "请先恢复原始顺序并清除搜索，再移出歌曲" } } : nil) { player.play(displayed, at: position) }
                        .swipeActions { if kind == "playlist" && editable { Button("移出歌单", role: .destructive) {
                            if sort == "original" && query.isEmpty { removeIndex = position }
                            else { store.message = "请先恢复原始顺序并清除搜索，再移出歌曲" }
                        } } }
                } else {
                    NavigationLink { LibraryListView(kind: kind == "artists" ? "artist" : kind == "playlists" ? "playlist" : "album", identifier: item.key, title: item.title) } label: { MediaRow(item: item) }
                }
            }
            }
            if loading { ProgressView().frame(maxWidth: .infinity) }
            if !error.isEmpty { ErrorPanel(text: error) { Task { await load() } } }
            if more && !loading { Button("加载更多") { Task { await load(next: true) } } }
            if !loading && rows.isEmpty && error.isEmpty && store.nav != nil { ErrorPanel(text: "音乐库里暂无内容") }
        }.androidPage(playlistItem?.title ?? title, category: "音乐库")
            .task(id: "\(store.connectionRevision):\(kind):\(identifier)") {
                let context = "\(store.connectionRevision):\(kind):\(identifier)"
                guard loadedContext != context else { return }
                loadedContext = context; loadGeneration = UUID(); loading = false
                trackWriteRevision = UUID(); savingTrackOrder = false
                rows = []; original = []; playlistItem = nil; albumItem = nil; editable = false; offset = 0; more = false
                if kind == "playlist" { sort = UserDefaults.standard.string(forKey: sortKey) ?? "original"; descending = UserDefaults.standard.object(forKey: sortKey + ":descending") as? Bool ?? true }
                await load(preferCache: true)
                if Task.isCancelled, loadedContext == context { loadedContext = "" }
            }.refreshable { await load() }
            .sheet(isPresented: $editPlaylist, onDismiss: {
                if playlistDeleted {
                    if let account = playlistItem?.raw.string("_account"), account == store.nav?.identity {
                        Disk.save(Optional<MediaItem>.none, LibrarySnapshot.key(account, "playlist", identifier))
                        let key = LibrarySnapshot.key(account, "playlists")
                        if let saved = Disk.read(key, fallback: Optional<[MediaItem]>.none) {
                            Disk.save(saved.filter { $0.key != identifier }, key)
                        }
                    }
                    dismiss()
                }
            }) {
                if let item = playlistItem {
                    NavigationStack { PlaylistEditor(item: item, onDeleted: { playlistDeleted = true }, onSaved: { updated in
                        playlistItem = updated
                        Disk.save(updated, LibrarySnapshot.key(updated.raw.string("_account"), "playlist", identifier))
                    }) }
                        .presentationDetents([.large]).presentationCornerRadius(30).presentationDragIndicator(.visible)
                }
            }
            .sheet(isPresented: $changeCover) {
                if let item = playlistItem {
                    NavigationStack { PlaylistCoverPage(item: item) }
                        .presentationDetents([.large]).presentationCornerRadius(30).presentationDragIndicator(.visible)
                }
            }
            .onChange(of: sort) { _, value in if kind == "playlist" { UserDefaults.standard.set(value, forKey: sortKey) } }
            .onChange(of: descending) { _, value in if kind == "playlist" { UserDefaults.standard.set(value, forKey: sortKey + ":descending") } }
            .sheet(isPresented: $chooseSort) {
                NavigationStack { AndroidForm {
                    ForEach(sortOptions, id: \.rawValue) { option in
                        Button { sort = option.rawValue; chooseSort = false } label: { HStack { Text(sort == option.rawValue ? "✓" : "").frame(width: 28); Text(option == .added ? dateTitle : option.title); Spacer() }.frame(minHeight: 44).contentShape(Rectangle()) }.buttonStyle(.plain).accessibilityIdentifier("library-track-sort-" + option.rawValue)
                    }
                    Button(descending ? "改为升序" : "改为降序") { descending.toggle(); chooseSort = false }.buttonStyle(AndroidButtonStyle())
                }.androidPage("排列歌曲", category: "") }.presentationDetents([.medium, .large])
            }
            .confirmationDialog("从歌单中移出这首歌？", isPresented: Binding(get: { removeIndex != nil }, set: { if !$0 { removeIndex = nil } }), titleVisibility: .visible) {
                Button("移出歌单", role: .destructive) { let position = removeIndex; removeIndex = nil; if let position { Task { await removeSong(at: position) } } }
            } message: { Text("歌曲文件会保留在音乐库中。") }
    }
    private func removeSong(at position: Int) async {
        guard !removing, !savingTrackOrder, let nav = store.nav, original.indices.contains(position) else { return }
        let expected = original
        removing = true; defer { removing = false }
        do {
            try await nav.remove(identifier, expected: expected, position: position)
            guard store.nav?.identity == nav.identity else { return }
            guard original.map(\.id) == expected.map(\.id) else { store.message = "已移出歌曲，下拉刷新可查看最新列表"; return }
            original.remove(at: position); rows = original
            if let item = playlistItem {
                var raw = item.raw
                raw["songCount"] = original.count; raw["entry"] = original.map(\.raw)
                raw["duration"] = original.reduce(0.0) { $0 + $1.duration }
                let updated = store.libraryItem(raw, kind: "playlist")
                playlistItem = updated
                Disk.save(updated, LibrarySnapshot.key(nav.identity, "playlist", identifier))
            }
        } catch { store.message = error.localizedDescription }
    }
    private func moveTrack(expected: [MediaItem], from: Int, to: Int) async -> Bool {
        guard !savingTrackOrder, canReorderTracks, let nav = store.nav, expected.map(\.id) == original.map(\.id) else { return false }
        let token = UUID(); trackWriteRevision = token; savingTrackOrder = true
        defer { if trackWriteRevision == token { savingTrackOrder = false } }
        do {
            try await nav.movePlaylistTrack(identifier, expected: expected, from: from, to: to, stillCurrent: { store.nav?.identity == nav.identity && trackWriteRevision == token })
            guard store.nav?.identity == nav.identity, trackWriteRevision == token else { return false }
            var reordered = expected; let item = reordered.remove(at: from); reordered.insert(item, at: to)
            rows = reordered; original = reordered
            if let playlistItem {
                let key = LibrarySnapshot.key(nav.identity, "playlist", identifier)
                let tracks = reordered
                let updated = await Task.detached(priority: .utility) {
                    var raw = playlistItem.raw
                    raw["entry"] = tracks.map(\.raw)
                    let updated = MediaItem(raw, source: "library", kind: "playlist")
                    Disk.save(updated, key)
                    return updated
                }.value
                guard store.nav?.identity == nav.identity, trackWriteRevision == token else { return false }
                self.playlistItem = updated
            }
            return true
        } catch {
            if store.nav?.identity == nav.identity, trackWriteRevision == token { store.message = error.localizedDescription }
            return false
        }
    }
    private func load(next: Bool = false, preferCache: Bool = false) async {
        guard !loading, !savingTrackOrder else { return }
        guard let nav = store.nav else { rows = []; original = []; playlistItem = nil; editable = false; more = false; return }
        let snapshotKey = LibrarySnapshot.key(nav.identity, kind, identifier)
        let cached = kind == "playlist" ? Disk.read(snapshotKey, fallback: Optional<MediaItem>.none) : nil
        if let cached, playlistItem == nil {
            playlistItem = cached
            editable = nav.canEdit(cached.raw)
            rows = cached.raw.rows("entry").map { store.libraryItem($0) }
            original = rows
        }
        if preferCache && cached != nil { return }
        let token = UUID(); loadGeneration = token
        loading = true; error = ""; defer { if loadGeneration == token { loading = false } }
        if !next, let snapshot, !snapshotConsumed {
            guard snapshot.allSatisfy({ $0.raw.string("_account") == nav.identity }) else { rows = []; original = []; more = false; error = "音乐库账号已变更，请返回发现页刷新"; return }
            rows = snapshot; original = snapshot; offset = snapshot.count
            snapshotConsumed = true
            more = kind == "albums" && identifier != "random" && snapshot.count == 12
            return
        }
        do {
            let requested = next ? offset : 0
            let result: [JSONObject]
            switch kind {
            case "discoverySongs": result = try await nav.get("getRandomSongs", [.init(name: "size", value: "12")]).object("randomSongs").rows("song")
            case "songs": result = try await nav.search("", offset: requested)
            case "favorites": result = try await nav.get("getStarred2").object("starred2").rows("song")
            case "albums": result = try await nav.get("getAlbumList2", [.init(name: "type", value: ["frequent", "random", "newest"].contains(identifier) ? identifier : "newest"), .init(name: "size", value: "50"), .init(name: "offset", value: "\(requested)")]).object("albumList2").rows("album")
            case "album":
                let album = try await nav.get("getAlbum", [.init(name: "id", value: identifier)]).object("album")
                guard loadGeneration == token, !Task.isCancelled, store.nav?.identity == nav.identity else { return }
                albumItem = store.libraryItem(album, kind: "album"); result = album.rows("song")
            case "artist": result = try await nav.get("getArtist", [.init(name: "id", value: identifier)]).object("artist").rows("album")
            case "artists": result = try await nav.get("getArtists").object("artists").rows("index").flatMap { $0.rows("artist") }
            case "playlists": result = try await nav.get("getPlaylists").object("playlists").rows("playlist")
            case "playlist":
                let playlist = try await nav.playlist(identifier)
                guard loadGeneration == token, !Task.isCancelled, store.nav?.identity == nav.identity else { return }
                let item = store.libraryItem(playlist, kind: "playlist")
                playlistItem = item; editable = nav.canEdit(playlist); result = playlist.rows("entry")
                Disk.save(item, snapshotKey)
            default: result = []
            }
            guard loadGeneration == token, !Task.isCancelled, store.nav?.identity == nav.identity else { return }
            let itemKind = isSongs ? "song" : kind == "playlists" ? "playlist" : kind == "artists" ? "artist" : "album"
            let items = result.map { store.libraryItem($0, kind: itemKind) }
            if next { rows += items } else { rows = items }; original = rows; offset = requested + result.count; more = ["songs", "albums"].contains(kind) && result.count == 50
        } catch { if loadGeneration == token, !Task.isCancelled, store.nav?.identity == nav.identity { self.error = cached == nil ? error.localizedDescription : "无法刷新歌单，正在显示已保存的歌曲列表" } }
    }
}

struct PlaylistEditor: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) var dismiss
    let item: MediaItem
    var onDeleted: () -> Void = {}
    var onSaved: (MediaItem) -> Void = { _ in }
    @State private var name = ""
    @State private var comment = ""
    @State private var albumID: String?
    @State private var shared = false
    @State private var editable = false
    @State private var confirm = false
    @State private var busy = false
    var body: some View {
        AndroidForm {
            TextField("名称", text: $name).disabled(!editable || busy)
            TextField("简介", text: $comment, axis: .vertical).disabled(!editable || busy)
            Toggle("公开歌单", isOn: $shared).disabled(!editable || busy)
            Button("保存") { Task { await save() } }.buttonStyle(AndroidButtonStyle(primary: true)).disabled(!editable || busy || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("删除歌单", role: .destructive) { confirm = true }.disabled(!editable || busy)
            if busy { ProgressView() }
        }.androidPage("编辑歌单").task {
            guard let nav = store.nav, item.raw.string("_account") == nav.identity else { return }; do { let playlist = try await nav.playlist(item.key); guard !Task.isCancelled, store.nav?.identity == nav.identity else { return }; name = playlist.string("name"); comment = AlbumPlaylistTag.description(playlist.string("comment")); albumID = AlbumPlaylistTag.albumID(playlist.string("comment")) ?? AlbumPlaylistTag.localIDs(nav.identity)[item.key]; shared = playlist["public"] as? Bool ?? false; editable = nav.canEdit(playlist) } catch { store.message = error.localizedDescription }
        }.confirmationDialog("删除此歌单？歌曲文件会保留。", isPresented: $confirm, titleVisibility: .visible) { Button("删除歌单", role: .destructive) { Task { await delete() } } }
            .interactiveDismissDisabled(busy)
    }
    private func writableServer() async throws -> Navidrome {
        guard let nav = store.nav, item.raw.string("_account") == nav.identity else { throw AppFailure.message("音乐库账号已变更，请重新打开歌单") }
        let current = try await nav.playlist(item.key)
        guard nav.canEdit(current), store.nav?.identity == nav.identity else { throw AppFailure.message("当前账号没有修改此歌单的权限") }
        return nav
    }
    private func save() async {
        guard !busy, editable, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        busy = true; defer { busy = false }
        do {
            let nav = try await writableServer()
            _ = try await nav.post("updatePlaylist", [.init(name: "playlistId", value: item.key), .init(name: "name", value: name), .init(name: "comment", value: AlbumPlaylistTag.comment(comment, albumID: albumID)), .init(name: "public", value: String(shared))])
            if store.nav?.identity == nav.identity {
                var raw = item.raw
                raw["name"] = name; raw["title"] = name; raw["comment"] = AlbumPlaylistTag.comment(comment, albumID: albumID); raw["public"] = shared
                onSaved(store.libraryItem(raw, kind: "playlist")); store.libraryPlaylistsChanged()
            }
            dismiss()
        } catch { store.message = error.localizedDescription }
    }
    private func delete() async {
        guard !busy, editable else { return }; busy = true; defer { busy = false }
        do {
            let nav = try await writableServer()
            _ = try await nav.get("deletePlaylist", [.init(name: "id", value: item.key)])
            if store.nav?.identity == nav.identity { store.libraryPlaylistsChanged(); onDeleted() }
            dismiss()
        } catch { store.message = error.localizedDescription }
    }
}

struct AddToPlaylistView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) var dismiss
    let items: [MediaItem]
    @State private var rows: [MediaItem] = []
    @State private var create = false
    @State private var name = ""
    @State private var ids: [String] = []
    @State private var busy = false
    @State private var ready = false
    @State private var error = ""
    private var account: String { items.first?.raw.string("_account") ?? "" }
    private var selectionSummary: String {
        ready ? "共 \(ids.count) 首歌曲，保持搜索结果及专辑曲目顺序" : "已选择 \(items.count) 项，等待读取歌曲清单"
    }
    init(item: MediaItem) { self.items = [item] }
    init(items: [MediaItem]) { self.items = items }
    var body: some View {
        AndroidList {
            Text(busy ? "正在读取或保存，请稍候…" : selectionSummary).font(.system(size: 13)).foregroundStyle(Palette.muted)
            if !error.isEmpty { ErrorPanel(text: error) { Task { await load() } } }
            Button { create = true } label: { AndroidRow(title: "新建歌单并加入", icon: "plus") }.disabled(busy || !ready)
            ForEach(rows) { row in Button { Task { await add(row) } } label: { MediaRow(item: row) }.disabled(busy || !ready) }
            if busy { ProgressView().frame(maxWidth: .infinity) }
            if ready && rows.isEmpty { Text("没有可编辑的歌单，可以新建歌单后加入。").font(.system(size: 13)).foregroundStyle(Palette.muted) }
        }
            .androidPage("加入歌单", category: "音乐库") { Button("取消") { dismiss() }.disabled(busy) }
            .task(id: store.connectionRevision) { await load() }
            .interactiveDismissDisabled(busy).navigationBarBackButtonHidden(busy)
            .alert("新建歌单", isPresented: $create) {
                TextField("名称", text: $name)
                Button("创建并加入") { Task { await add(nil) } }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("取消", role: .cancel) {}
            }
    }
    private func load() async {
        guard !busy else { return }; busy = true; ready = false; rows = []; ids = []; error = ""
        defer { busy = false }
        do {
            guard !items.isEmpty else { throw AppFailure.message("没有收到选中的歌曲或专辑，请返回搜索结果重新选择") }
            let nav = try store.playlistServer(account: account)
            let playlists = try await nav.get("getPlaylists").object("playlists").rows("playlist")
            let songs = try await store.playlistSongIDs(items, account: account)
            _ = try store.playlistServer(account: account)
            rows = playlists.filter { nav.canEdit($0) }.map { store.libraryItem($0, kind: "playlist") }
            ids = songs; ready = true
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
    private func add(_ row: MediaItem?) async {
        guard ready, !busy else { return }; busy = true; error = ""; defer { busy = false }
        do {
            let count = try await store.saveLibrarySongs(ids, account: account, playlist: row, name: name)
            if store.nav?.identity == account { store.message = count == 0 ? "所选歌曲已全部在歌单中" : "已加入歌单（\(count) 首）" }
            dismiss()
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
}

struct SongDetailsView: View {
    @EnvironmentObject var store: AppStore
    var item: MediaItem
    @State private var raw: JSONObject = [:]
    var body: some View {
        AndroidList {
            AndroidSection("基础信息") { field("歌曲", "title"); field("艺术家", "artist"); field("专辑", "album"); field("时长（秒）", "duration"); field("音轨", "track"); field("碟号", "discNumber") }
            AndroidSection("扩展信息") { field("格式", "suffix"); field("码率（kbps）", "bitRate"); field("采样率（Hz）", "samplingRate"); field("位深", "bitDepth"); field("声道", "channelCount"); field("播放次数", "playCount"); field("最后播放", "played"); field("文件路径", "path"); field("文件大小", "size") }
            AndroidSection("回放增益") { ForEach(["trackGain", "albumGain", "trackPeak", "albumPeak"], id: \.self) { key in LabeledContent(key, value: raw.object("replayGain").string(key).isEmpty ? "无数据" : raw.object("replayGain").string(key)) } }
            NavigationLink { SongLyricsView(item: item) } label: { AndroidRow(title: "查看歌词", icon: "quote.bubble") }
            AndroidSection("关联") {
                if !raw.string("albumId").isEmpty { NavigationLink("专辑 · " + raw.string("album")) { LibraryListView(kind: "album", identifier: raw.string("albumId"), title: raw.string("album")) } }
                ForEach(Array(raw.rows("artists").enumerated()), id: \.offset) { _, artist in NavigationLink("艺术家 · " + artist.string("name")) { LibraryListView(kind: "artist", identifier: artist.string("id"), title: artist.string("name")) } }
                if raw.rows("artists").isEmpty && !raw.string("artistId").isEmpty { NavigationLink("艺术家 · " + raw.string("artist")) { LibraryListView(kind: "artist", identifier: raw.string("artistId"), title: raw.string("artist")) } }
            }
        }.androidPage("歌曲详情").task { raw = item.raw; if let nav = store.nav, let song = try? await nav.get("getSong", [.init(name: "id", value: item.key)]).object("song"), song.string("id") == item.key { raw.merge(song) { _, new in new } } }
    }
    private func field(_ title: String, _ key: String) -> some View { LabeledContent(title, value: raw.string(key).isEmpty ? "无数据" : raw.string(key)).textSelection(.enabled) }
}

struct SongLyricsView: View {
    @EnvironmentObject var store: AppStore
    var item: MediaItem
    @State private var text = "正在读取歌词…"
    var body: some View { AndroidForm { Text(text).font(.system(size: 18)).lineSpacing(14).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 20) }.androidPage("歌词", category: item.title).task { let result = await store.lyrics(item); text = result.isEmpty ? "暂无歌词" : result } }
}
