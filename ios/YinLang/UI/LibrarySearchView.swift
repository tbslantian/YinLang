import SwiftUI

private struct LibraryPlaylistSelection: Identifiable {
    let id = UUID()
    let items: [MediaItem]
}

struct LibrarySearchView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var player: Player
    @Binding var query: String
    var onOnline: () -> Void
    @State private var kind = "song"
    @State private var rows: [MediaItem] = []
    @State private var selected: Set<String> = []
    @State private var selecting = false
    @State private var loading = false
    @State private var more = false
    @State private var offset = 0
    @State private var generation = UUID()
    @State private var error = ""
    @State private var searched = false
    @State private var submittedQuery: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var playlistSelection: LibraryPlaylistSelection?

    var body: some View {
        AndroidList {
            AndroidChips(names: [("online", "在线音乐"), ("library", "音乐库")], selection: Binding(get: { "library" }, set: { if $0 == "online" { onOnline() } }))
            AndroidSearch(text: $query, hint: "搜索歌曲、歌手、专辑", guidance: .library) { requestSearch(immediate: true) }
            AndroidChips(names: [("song", "歌曲"), ("album", "专辑")], selection: $kind)
            selectionControls
            if !error.isEmpty { ErrorPanel(text: error) { requestSearch(immediate: true, force: true) } }
            if rows.isEmpty && !loading && error.isEmpty {
                Text(searched ? "未找到匹配的内容" : "输入关键词，搜索音乐库中的歌曲或专辑").font(.system(size: 14)).foregroundStyle(Palette.muted).padding(.vertical, 20)
            }
            ForEach(Array(rows.enumerated()), id: \.element.id) { position, item in
                if selecting {
                    Button { toggle(item) } label: {
                        HStack(spacing: 8) {
                            YLIcon(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle", size: 23).foregroundStyle(Palette.accent).frame(width: 32)
                            MediaRow(item: item)
                        }.contentShape(Rectangle())
                    }.accessibilityLabel(item.title + (selected.contains(item.id) ? "，已选择" : "，未选择")).accessibilityAddTraits(selected.contains(item.id) ? .isSelected : [])
                } else if kind == "song" {
                    SongRow(item: item) { player.play(rows, at: position) }
                } else {
                    HStack(spacing: 4) {
                        NavigationLink { LibraryListView(kind: "album", identifier: item.key, title: item.title) } label: { MediaRow(item: item) }
                        AlbumPlaylistButton(item: item, compact: true)
                    }
                }
            }
            if loading { ProgressView().frame(maxWidth: .infinity).padding() }
            if more && !loading { Button("加载更多") { Task { await search(next: true) } }.buttonStyle(AndroidButtonStyle()).frame(maxWidth: .infinity) }
        }.androidPage("搜索音乐", category: "音乐库") {
            Button { requestSearch(immediate: true, force: true) } label: { YLIcon(systemName: "arrow.clockwise").frame(width: 44, height: 44) }.accessibilityLabel("刷新搜索结果")
        }
        .task(id: store.connectionRevision) { requestSearch(immediate: true, force: true) }
        .onChange(of: query) { _, _ in requestSearch(immediate: false) }
        .onChange(of: kind) { _, _ in requestSearch(immediate: true, force: true) }
        .onDisappear { searchTask?.cancel(); generation = UUID(); loading = false }
        .refreshable {
            requestSearch(immediate: true, force: true)
            await searchTask?.value
        }
        .sheet(item: $playlistSelection) { selection in
            NavigationStack { AddToPlaylistView(items: selection.items) }.presentationDetents([.large]).presentationDragIndicator(.visible)
        }
    }
    private var selectionControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(selecting ? "已选 \(selected.count) \(kind == "album" ? "张专辑" : "首歌曲")" : "\(rows.count) \(kind == "album" ? "张专辑" : "首歌曲")").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.muted)
                Spacer()
                if selecting { Button(selected.count == rows.count && !rows.isEmpty ? "取消全选" : "全选已加载") { selected = selected.count == rows.count ? [] : Set(rows.map(\.id)) }.frame(minHeight: 44) }
                Button(selecting ? "完成" : "多选") { selecting.toggle(); selected = [] }.frame(minWidth: 44, minHeight: 44).disabled(rows.isEmpty && !selecting)
            }.foregroundStyle(Palette.accent)
            if selecting {
                Button { presentPlaylists() } label: {
                    Label(kind == "album" ? "将所选专辑的全部歌曲加入歌单" : "将所选歌曲加入歌单", systemImage: "text.badge.plus").frame(maxWidth: .infinity)
                }.buttonStyle(AndroidButtonStyle(primary: true)).disabled(selected.isEmpty)
            }
        }
    }
    private func presentPlaylists() {
        let items = rows.filter { selected.contains($0.id) }
        guard !items.isEmpty else { error = "请先选择要加入歌单的歌曲或专辑"; return }
        guard let nav = store.nav else { error = "请先连接音乐库"; return }
        guard items.allSatisfy({ $0.source == "library" && $0.raw.string("_account") == nav.identity }) else {
            error = "搜索结果所属音乐库已变更，请刷新后重新选择"; return
        }
        // Present the immutable selection as the sheet item. A separate Bool
        // can open the sheet with the previous render's still-empty array.
        playlistSelection = LibraryPlaylistSelection(items: items)
    }
    private func toggle(_ item: MediaItem) { if !selected.insert(item.id).inserted { selected.remove(item.id) } }
    private func requestSearch(immediate: Bool, force: Bool = false) {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !force, submittedQuery == term, !immediate || loading || searched { return }
        searchTask?.cancel()
        generation = UUID(); rows = []; selected = []; selecting = false
        offset = 0; more = false; loading = false; searched = false; error = ""
        submittedQuery = term
        guard !term.isEmpty else { return }

        searchTask = Task {
            if !immediate {
                do { try await Task.sleep(for: .milliseconds(240)) } catch { return }
            }
            guard !Task.isCancelled, submittedQuery == term else { return }
            await search()
        }
    }
    private func search(next: Bool = false) async {
        if loading || (next && !more) { return }
        guard let text = submittedQuery, !text.isEmpty,
              text == query.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        guard let server = store.nav else { error = "请先连接音乐库"; return }
        let token = generation, category = kind, requested = next ? offset : 0
        loading = true; error = ""
        defer { if token == generation { loading = false } }
        do {
            let result: [JSONObject]
            if category == "album" { result = try await server.searchAlbums(text, offset: requested) }
            else { result = try await server.search(text, offset: requested) }
            guard token == generation, !Task.isCancelled, store.nav?.identity == server.identity else { return }
            var known = Set(rows.map(\.id))
            let additions = result.map { store.libraryItem($0, kind: category) }.filter { known.insert($0.id).inserted }
            rows += additions; offset = requested + result.count; more = result.count == 50; searched = true
        } catch { if token == generation, !Task.isCancelled, store.nav?.identity == server.identity { self.error = error.localizedDescription } }
    }
}

struct AlbumPlaylistButton: View {
    @EnvironmentObject var store: AppStore
    let item: MediaItem
    var compact = false
    @State private var busy = false
    @State private var result = ""
    @State private var showResult = false
    var body: some View {
        Button {
            guard !busy else { return }; busy = true
            Task {
                defer { busy = false }
                do { result = try await store.saveAlbumPlaylist(item) }
                catch { result = error.localizedDescription }
                showResult = true
            }
        } label: {
            HStack(spacing: 6) {
                if busy { ProgressView() } else { YLIcon(systemName: "text.badge.plus", size: 20) }
                if !compact { Text("加入专辑歌单") }
            }.frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(Palette.accent).disabled(busy).accessibilityLabel("将整张专辑加入专辑歌单")
            .alert("专辑歌单", isPresented: $showResult) { Button("好", role: .cancel) {} } message: { Text(result) }
    }
}
