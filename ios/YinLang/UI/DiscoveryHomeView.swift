import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ScaledMetric(relativeTo: .body) private var navigationSize: CGFloat = 16
    @ScaledMetric(relativeTo: .body) private var actionSize: CGFloat = 17
    @State private var category: OnlineDiscovery.Category = .featured
    @State private var radarSeed: MediaItem?

    private let tabs: [OnlineDiscovery.Category] = [
        .featured, .radar, .newSongs, .playlists, .scenes, .albums, .mvs, .charts, .soda
    ]

    var body: some View {
        let discovery = store.discovery
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                tabBar
                shortcuts
                if category == .featured {
                    DiscoveryFeaturedView(discovery: discovery, showRadar: { seed in
                        radarSeed = seed
                        category = .radar
                    }, showPodcasts: { category = .podcasts })
                } else {
                    DiscoveryBrowseView(discovery: discovery, category: category, initialSeed: radarSeed) { category = $0 }
                        .id(category)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 22)
        }
        .safeAreaInset(edge: .top, spacing: 0) { header }
        .background { AndroidBackground() }
        .foregroundStyle(Palette.ink)
        .toolbar(.hidden, for: .navigationBar)
        .buttonStyle(.plain)
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                heading
                Spacer(minLength: 0)
                headerActions
            }
            VStack(alignment: .leading, spacing: 4) {
                heading
                ScrollView(.horizontal) { headerActions }.scrollIndicators(.hidden)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background { AndroidBackground() }
    }

    private var heading: some View {
        Text("发现")
            .font(.largeTitle.bold())
            .fixedSize()
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("page-title-发现")
    }

    private var headerActions: some View {
        HStack(spacing: 6) {
            headerLink("搜索", icon: "magnifyingglass") { CatalogView(mode: "search") }
            headerLink("音乐库", icon: "opticaldisc") { LibraryView() }
            headerLink("有声书", icon: "book.closed") { BooksView() }
            headerLink("设置", icon: "gearshape") { SettingsView() }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func headerLink<Destination: View>(_ title: String, icon: String, @ViewBuilder destination: () -> Destination) -> some View {
        NavigationLink(destination: destination) {
            HStack(spacing: 3) {
                YLIcon(systemName: icon, size: actionSize - 2)
                Text(title).font(.system(size: actionSize, weight: .medium))
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("home-action-" + title)
    }

    private var tabBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(tabs) { tab in
                        let selected = category == tab || (tab == .albums && category == .podcasts)
                        Button { select(tab) } label: {
                            Text(tab.title)
                                .font(.system(size: navigationSize, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? Palette.accent : Palette.muted)
                                .padding(.horizontal, 11)
                                .frame(minHeight: 46)
                                .overlay(alignment: .bottom) {
                                    if selected { Capsule().fill(Palette.accent).frame(width: 18, height: 3) }
                                }
                                .contentShape(Rectangle())
                        }
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("home-tab-" + tab.rawValue)
                        .id(tab)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .accessibilityIdentifier("home-discovery-tabs")
            .onChange(of: category) { _, tab in
                if tab != .artists { proxy.scrollTo(tab == .podcasts ? .albums : tab, anchor: .center) }
            }
        }
    }

    private var shortcuts: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return ScrollView(.horizontal) {
            HStack(spacing: 0) {
                shortcutButton("精选推荐", tab: .featured)
                shortcutLink("排行榜") { CatalogView(mode: "charts") }
                shortcutLink("歌单广场") { CatalogView(mode: "lists") }
                shortcutButton("歌手广场", tab: .artists)
                shortcutButton("播客", tab: .podcasts)
                shortcutLink("我的歌单") { OnlinePlaylistsView() }
                shortcutLink("收藏的音乐") { SavedView(title: "收藏的音乐", type: "liked") }
                shortcutLink("本机歌曲") { LocalMusicView() }
                shortcutLink("NAS 歌单") { LibraryListView(kind: "playlists", title: "NAS 歌单") }
            }
            .padding(3)
        }
        .scrollIndicators(.hidden)
        .background {
            shape.fill(.ultraThinMaterial)
                .overlay { shape.fill(Palette.paper.opacity(reduceTransparency ? 1 : 0.42)) }
                .overlay { shape.strokeBorder(.white.opacity(scheme == .dark ? 0.2 : 0.65), lineWidth: 1) }
        }
        .clipShape(shape)
        .accessibilityIdentifier("home-shortcuts")
    }

    private func shortcutButton(_ title: String, tab: OnlineDiscovery.Category) -> some View {
        Button { select(tab) } label: { shortcutLabel(title, selected: category == tab) }
            .accessibilityAddTraits(category == tab ? .isSelected : [])
            .accessibilityIdentifier("home-shortcut-" + title)
    }

    private func shortcutLink<Destination: View>(_ title: String, @ViewBuilder destination: () -> Destination) -> some View {
        NavigationLink(destination: destination) { shortcutLabel(title) }
            .accessibilityIdentifier("home-shortcut-" + title)
    }

    private func shortcutLabel(_ title: String, selected: Bool = false) -> some View {
        Text(title)
            .font(.system(size: navigationSize, weight: selected ? .semibold : .medium))
            .foregroundStyle(selected ? Palette.ink : Palette.muted)
            .padding(.horizontal, 11)
            .frame(minHeight: 44)
            .background(selected ? Palette.paper.opacity(0.9) : .clear, in: RoundedRectangle(cornerRadius: 19))
            .contentShape(Rectangle())
    }

    private func select(_ tab: OnlineDiscovery.Category) {
        if tab == .radar && category != .radar { radarSeed = nil }
        category = tab
    }
}
