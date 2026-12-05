import SwiftUI
import UniformTypeIdentifiers

private struct MusicFolderPicker: ViewModifier {
    @EnvironmentObject private var store: AppStore
    @Binding var presented: Bool
    let select: (MusicFolder) -> Void

    func body(content: Content) -> some View {
        content.fileImporter(isPresented: $presented, allowedContentTypes: [.folder]) { result in
            do { select(try MusicFolder.remember(result.get())) }
            catch { store.message = error.localizedDescription }
        }
    }
}

struct LocalMusicView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var player: Player
    @State private var picker = false
    @State private var scanned: [MediaItem] = []
    @State private var scannedFolderID: String?
    @State private var displayed = 50
    @State private var loading = false
    @State private var error = ""
    @State private var revision = 0
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var confirmBatch = false
    @State private var deleting = false
    @State private var moving: DownloadedItem?

    var body: some View {
        let folder = store.localMusicFolder
        let activeScan = scannedFolderID == folder?.id ? scannedFolderID : nil
        let songs = (activeScan == nil ? [] : scanned) + store.downloadedSongs.filter {
            activeScan == nil || $0.raw.string("_musicFolder") != activeScan
        }
        let chosen = songs.filter { selected.contains($0.id) }
        AndroidList {
            HStack(spacing: 8) {
                Button(folder == nil ? "选择扫描文件夹" : "更换文件夹") {
                    moving = nil
                    picker = true
                }.buttonStyle(AndroidButtonStyle(primary: true))
                if folder != nil { Button("重新扫描") { revision += 1 }.buttonStyle(AndroidButtonStyle()) }
            }
            .disabled(deleting)
            if let folder { Text(folder.name).font(.caption).foregroundStyle(Palette.muted) }
            DownloadActivityRows(episodes: false)
            if loading { ProgressView("正在扫描…") }
            if !error.isEmpty { ErrorPanel(text: error) }
            if songs.isEmpty, !loading, error.isEmpty {
                ErrorPanel(text: folder == nil ? "下载歌曲或选择文件夹后，可在这里离线播放。" : "没有找到可播放的音频文件。")
            }
            if !songs.isEmpty {
                if selecting {
                    HStack(spacing: 8) {
                        Text("已选 \(chosen.count) 首").font(.caption).foregroundStyle(Palette.muted)
                        Spacer(minLength: 0)
                        Button("全选") { selected = Set(songs.map(\.id)) }.buttonStyle(AndroidButtonStyle())
                        Button("取消") { clearSelection() }.buttonStyle(AndroidButtonStyle())
                    }
                    Button("删除所选歌曲", role: .destructive) { confirmBatch = true }
                        .buttonStyle(AndroidButtonStyle()).disabled(chosen.isEmpty || deleting)
                } else {
                    HStack(spacing: 8) {
                        Button("播放全部 · \(songs.count) 首", systemImage: "play.fill") { player.play(songs) }.buttonStyle(AndroidButtonStyle(primary: true))
                        Button("多选") { selecting = true }.buttonStyle(AndroidButtonStyle())
                    }
                }
                ForEach(Array(songs.prefix(displayed).enumerated()), id: \.element.id) { index, item in
                    if selecting {
                        Button { toggleSelection(item.id) } label: {
                            HStack(spacing: 8) {
                                YLIcon(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(Palette.accent).frame(width: 44)
                                MediaRow(item: item, chevron: false)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                            .accessibilityAddTraits(selected.contains(item.id) ? .isSelected : [])
                    } else {
                        SongRow(item: item, deleteLocalFile: { delete([item]) }) { player.play(songs, at: index) }
                            .contextMenu {
                                if let entry = defaultDownload(for: item) {
                                    Button("移动到文件夹", systemImage: "folder") { moving = entry; picker = true }
                                        .disabled(store.movingDownloads.contains(entry.id) || store.downloading.contains(entry.id))
                                }
                            }
                    }
                }
                if displayed < songs.count {
                    Button("加载更多") { displayed += 50 }.buttonStyle(AndroidButtonStyle())
                }
            }
        }.disabled(deleting)
        .androidPage("本机歌曲", category: "个人音乐库")
        .modifier(MusicFolderPicker(presented: $picker) { folder in
            if let entry = moving {
                moving = nil
                Task {
                    do { try await store.moveDownload(entry, to: folder); store.message = "已移动歌曲" }
                    catch { store.message = error.localizedDescription }
                }
            } else {
                clearSelection()
                displayed = 50
                store.scanMusicFolder = folder
                store.localMusicFolderChanged()
            }
        })
        .alert("删除所选歌曲？", isPresented: $confirmBatch, presenting: chosen) { items in
            Button("删除 \(items.count) 首", role: .destructive) { delete(items) }
            Button("取消", role: .cancel) {}
        } message: { items in
            Text("将删除这 \(items.count) 首歌曲的本机音频文件。")
        }
        .refreshable { revision += 1 }
        .task(id: "\(folder?.id ?? ""):\(store.localMusicRevision):\(revision)") {
            guard let folder else { scanned = []; scannedFolderID = nil; error = ""; loading = false; return }
            loading = true; error = ""
            do {
                let result = try await store.localFolderSongs(folder, refresh: true)
                guard !Task.isCancelled, store.localMusicFolder == folder else { return }
                scanned = result
                scannedFolderID = folder.id
            } catch {
                guard !Task.isCancelled else { return }
                scanned = []; scannedFolderID = nil
                self.error = "无法扫描文件夹，请检查访问权限或重新授权。"
            }
            loading = false
        }
    }

    private func defaultDownload(for song: MediaItem) -> DownloadedItem? {
        let raw = song.raw
        guard raw.string("_musicFolder") == LocalMusicFolder.documentsID else { return nil }
        return store.downloads.first { $0.folderID == nil && $0.filename == raw.string("filename") }
    }

    private func toggleSelection(_ id: String) {
        guard !deleting else { return }
        if !selected.insert(id).inserted { selected.remove(id) }
    }

    private func clearSelection() {
        selecting = false
        selected.removeAll()
    }

    private func delete(_ items: [MediaItem]) {
        guard !deleting, !items.isEmpty else { return }
        deleting = true
        Task {
            var removed = Set<String>()
            var failures: [String] = []
            for item in items {
                do {
                    try await store.deleteLocalSong(item)
                    removed.insert(item.id)
                } catch {
                    failures.append(item.title + "：" + error.localizedDescription)
                }
            }
            scanned.removeAll { removed.contains($0.id) }
            selected.subtract(removed)
            if selected.isEmpty { clearSelection() }
            if !removed.isEmpty { store.localMusicFolderChanged() }
            deleting = false
            store.message = failures.isEmpty ? "已删除 \(removed.count) 首歌曲" :
                "已删除 \(removed.count) 首，\(failures.count) 首删除失败\n" + (failures.first ?? "")
        }
    }
}

struct DownloadSettingsView: View {
    @EnvironmentObject private var store: AppStore
    @State private var picker = false
    var body: some View {
        AndroidForm {
            Button { picker = true } label: {
                AndroidRow(title: "歌曲下载目录", subtitle: store.downloadMusicFolder?.name ?? "默认目录 · 本机歌曲", icon: "folder")
            }.buttonStyle(.plain)
            if store.downloadMusicFolder != nil {
                Button("恢复默认目录") { store.downloadMusicFolder = nil }.buttonStyle(AndroidButtonStyle())
            }
            Text("下载的歌曲可在「个人音乐库 → 本机歌曲」查看。长按默认目录中的歌曲可移动到指定文件夹。")
                .font(.system(size: 13)).foregroundStyle(Palette.muted)
        }
        .androidPage("下载管理", category: "总设置")
        .modifier(MusicFolderPicker(presented: $picker) { folder in
            store.downloadMusicFolder = folder
            store.localMusicFolderChanged()
        })
    }
}

struct DownloadsView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var player: Player
    @State private var missing: Set<String> = []
    @State private var deleting: DownloadedItem?
    private var downloads: [DownloadedItem] {
        store.downloads.filter { $0.item.kind == "episode" && $0.folderID == nil }
    }

    var body: some View {
        AndroidList {
            Button("刷新") { refresh() }.buttonStyle(AndroidButtonStyle())
            if downloads.isEmpty && !store.downloadActivity.contains(where: { $0.kind == "episode" }) {
                ErrorPanel(text: "在有声书详情下载章节后，可在这里离线收听。")
            }
            DownloadActivityRows(episodes: true)
            ForEach(downloads) { entry in
                HStack(spacing: 4) {
                    let available = !missing.contains(entry.id)
                    Button { player.play([entry.item]) } label: {
                        HStack(spacing: 12) {
                            Artwork(item: entry.item)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.item.title).font(.subheadline.weight(.semibold)).foregroundStyle(Palette.ink).lineLimit(2)
                                Text(available ? "已保存 · 点击播放" : "文件无法访问").font(.caption).foregroundStyle(Palette.muted)
                            }
                            Spacer(minLength: 0)
                        }.padding(10).contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(!available)
                    Menu {
                        Button(role: .destructive) { deleting = entry } label: {
                            Label(available ? "删除已下载章节" : "删除下载记录", systemImage: "trash")
                        }
                    } label: { downloadMenu }.disabled(store.movingDownloads.contains(entry.id) || store.downloading.contains(entry.id))
                }.androidSurface()
            }
        }
        .androidPage("本机下载", category: "有声书")
        .onAppear(perform: refresh)
        .onChange(of: downloads.map(\.filename)) { _, _ in refresh() }
        .refreshable { refresh() }
        .alert("删除已下载章节？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { entry in
            Button("删除", role: .destructive) { store.deleteDownload(entry.id); deleting = nil }
            Button("取消", role: .cancel) { deleting = nil }
        } message: { entry in
            Text("「" + entry.item.title + "」将从本机下载中移除。")
        }
    }

    private func refresh() {
        missing = Set(downloads.filter { !FileManager.default.fileExists(atPath: Disk.documents.appendingPathComponent($0.filename).path) }.map(\.id))
    }
}

private var downloadMenu: some View {
    YLIcon(systemName: "ellipsis").foregroundStyle(Palette.ink).frame(width: 44, height: 48).accessibilityLabel("下载操作")
}

private struct DownloadActivityRows: View {
    @EnvironmentObject private var store: AppStore
    let episodes: Bool

    var body: some View {
        ForEach(store.downloadActivity.filter { ($0.kind == "episode") == episodes }) { item in
            HStack(spacing: 4) {
                AndroidRow(title: item.title, subtitle: store.downloadFailures[item.id] ?? "下载中", icon: "arrow.down.circle")
                if store.downloading.contains(item.id) { ProgressView().padding(8) }
                else {
                    Menu {
                        Button("删除下载记录", role: .destructive) { store.removeDownloadFailure(item.id) }
                    } label: { downloadMenu }
                }
            }
        }
    }
}
