import SwiftUI

struct OnlinePlaylistsView: View {
    @EnvironmentObject private var store: AppStore
    @AppStorage("online-followed-layout") private var followedLayout = 1
    @AppStorage("online-custom-layout") private var customLayout = 1
    @State private var custom = false
    @State private var choosingLayout = false
    @State private var openingLink = false
    @State private var linkedPlaylist: MediaItem?
    @State private var creation = false
    @State private var name = ""

    private var rows: Binding<[MediaItem]> {
        if !custom { return $store.followed }
        return Binding(get: {
            store.onlinePlaylists.map { list in
                let cover = list.songs.lazy.map(\.cover).first(where: { !$0.isEmpty }) ?? ""
                return MediaItem(["id": list.id, "name": list.title, "cover": cover, "songCount": list.songs.count],
                                 source: "custom-online", kind: "playlist")
            }
        }, set: { ordered in
            let byID = Dictionary(uniqueKeysWithValues: store.onlinePlaylists.map { ($0.id, $0) })
            store.onlinePlaylists = ordered.compactMap { byID[$0.key] }
        })
    }

    var body: some View {
        GeometryReader { viewport in
            let maximum = CatalogLayout.maximumColumns(width: viewport.size.width, tablet: UIDevice.current.userInterfaceIdiom == .pad)
            let columns = min(maximum, max(1, custom ? customLayout : followedLayout))
            AndroidForm {
                HStack(spacing: 6) {
                    Button("关注的歌单") { custom = false }.buttonStyle(PlaylistTabStyle(selected: !custom))
                    Button("自定义在线歌单") { custom = true }.buttonStyle(PlaylistTabStyle(selected: custom))
                }
                HStack {
                    Button(custom ? "创建歌单" : "按链接打开") {
                        if custom { name = ""; creation = true }
                        else { openingLink = true }
                    }.buttonStyle(AndroidButtonStyle())
                    Spacer()
                    Button { choosingLayout = true } label: {
                        YLIcon(systemName: columns == 1 ? "square.grid.2x2" : "list.bullet").frame(width: 44, height: 44)
                    }.buttonStyle(AndroidButtonStyle()).accessibilityLabel("切换歌单显示")
                }
                if rows.wrappedValue.isEmpty {
                    ErrorPanel(text: custom ? "创建歌单，或从在线歌曲的三点菜单添加歌曲。" : "打开在线歌单，点击「关注歌单」。")
                } else {
                    if rows.wrappedValue.count > 1 { Text("长按拖动排序，拖到页面边缘可滚动。").font(.caption).foregroundStyle(Palette.muted) }
                    LibraryPlaylistRows(items: rows, reorderable: true, grid: columns > 1, onlineColumns: columns) {}
                        .id("\(custom):\(columns)")
                }
            }
            .sheet(isPresented: $choosingLayout) {
                let options = (1...maximum).map { $0 == 1 ? "列表" : "\($0) 列卡片" }
                PlayerChoice(title: "歌单显示", rows: options, selected: options[columns - 1]) { value in
                    guard let index = options.firstIndex(of: value) else { return }
                    if custom { customLayout = index + 1 } else { followedLayout = index + 1 }
                }
            }
        }
        .androidPage("我的歌单", category: "音乐")
        .navigationDestination(item: $linkedPlaylist) { CatalogDetailView(item: $0, chart: false) }
        .sheet(isPresented: $openingLink) { OnlinePlaylistLinkSheet { linkedPlaylist = $0 } }
        .alert("创建自定义在线歌单", isPresented: $creation) {
            TextField("歌单名称", text: $name)
            Button("创建") { store.createOnlinePlaylist(name) }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("取消", role: .cancel) {}
        }
    }
}

private struct OnlinePlaylistLinkSheet: View {
    @Environment(\.dismiss) private var dismiss
    let open: (MediaItem) -> Void
    @State private var link = ""
    @State private var platform = "all"
    @State private var error = ""
    var body: some View {
        NavigationStack {
            AndroidForm {
                AndroidChoice(title: "音乐平台", selection: $platform, options: Platform.allCases.map { ($0.rawValue, $0 == .all ? "自动识别" : $0.title) })
                AndroidField(title: "歌单 ID 或分享链接", text: $link)
                if !error.isEmpty { ErrorPanel(text: error) }
                Button("打开") {
                    do { let item = try PlaylistLink.item(link, platform: platform); dismiss(); open(item) }
                    catch { self.error = error.localizedDescription }
                }.buttonStyle(AndroidButtonStyle(primary: true)).disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.androidPage("按链接打开")
        }.presentationDetents([.medium, .large])
    }
}

struct OnlinePlaylistDetail: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var player: Player
    let id: String
    var body: some View {
        let list = store.onlinePlaylists.first { $0.id == id }
        let songs = list?.songs ?? []
        AndroidList {
            if songs.isEmpty { ErrorPanel(text: "在在线歌曲的三点菜单中选择「加入自定义在线歌单」。") }
            else {
                Button("播放全部", systemImage: "play.fill") { player.play(songs) }.buttonStyle(AndroidButtonStyle(primary: true))
                ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                    SongRow(item: song, remove: { store.removeFromOnlinePlaylist(song, id: id) }) { player.play(songs, at: index) }
                }
            }
        }.discoverySongVideos(for: songs)
            .androidPage(list?.title ?? "歌单", category: "自定义在线歌单")
    }
}

struct OnlinePlaylistPicker: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let item: MediaItem
    @State private var create = false
    @State private var name = ""
    var body: some View {
        AndroidList {
            Button { create = true } label: { AndroidRow(title: "创建自定义在线歌单", icon: "plus") }.buttonStyle(.plain)
            ForEach(store.onlinePlaylists) { list in
                Button { store.addToOnlinePlaylist(item, id: list.id); dismiss() } label: {
                    AndroidRow(title: list.title, subtitle: "\(list.songs.count) 首歌曲", icon: "music.note.list")
                }.buttonStyle(.plain)
            }
        }.androidPage("加入自定义在线歌单")
            .alert("创建自定义在线歌单", isPresented: $create) {
                TextField("歌单名称", text: $name)
                Button("创建并加入") { store.createOnlinePlaylist(name, firstSong: item); dismiss() }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("取消", role: .cancel) {}
            }
    }
}
