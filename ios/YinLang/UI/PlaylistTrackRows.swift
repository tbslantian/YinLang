import SwiftUI

struct PlaylistTrackRows: View {
    @EnvironmentObject private var player: Player
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let items: [MediaItem]
    let canDrag: Bool
    let remove: (Int) -> Void
    let save: ([MediaItem], Int, Int) async -> Bool
    private struct Track: Identifiable {
        var id = UUID().uuidString
        let item: MediaItem
    }
    @State private var tracks: [Track] = []
    @State private var before: [Track] = []
    @State private var frames: [String: CGRect] = [:]
    @State private var dragging: String?
    @State private var suppressUntil = Date.distantPast
    @State private var busy = false
    @State private var visibleCount = 50
    var body: some View {
        VStack(spacing: 8) {
            Text(busy ? "正在保存歌曲顺序…" : "长按歌曲拖动排序，拖到页面边缘可滚动。").font(.system(size: 13)).foregroundStyle(Palette.muted)
            ForEach(Array(tracks.prefix(visibleCount).enumerated()), id: \.element.id) { position, track in
                SongRow(item: track.item, remove: { if !busy && dragging == nil && Date() >= suppressUntil { remove(position) } }) {
                    guard !busy, dragging == nil, Date() >= suppressUntil else { return }
                    player.play(tracks.map(\.item), at: position)
                }.opacity(dragging == track.id ? 0.35 : 1)
                    .background { GeometryReader { proxy in Color.clear.preference(key: TrackFrames.self, value: [track.id: proxy.frame(in: .named("playlist-tracks"))]) } }
                    .accessibilityHint("长按拖动调整服务器歌曲顺序")
            }
            if visibleCount < tracks.count { Button("加载更多（已显示 \(min(visibleCount, tracks.count))／\(tracks.count)）") { visibleCount += 50 }.buttonStyle(AndroidButtonStyle()).disabled(busy) }
        }.coordinateSpace(name: "playlist-tracks")
            .onAppear { sync(items) }
            .onChange(of: items) { _, value in if dragging == nil && !busy { sync(value) } }
            .onPreferenceChange(TrackFrames.self) { frames = $0 }
            .background {
                if (!busy && canDrag && tracks.count > 1) || dragging != nil {
                    PlaylistReorderGesture(keys: tracks.prefix(visibleCount).map(\.id), frames: frames, itemLabel: "歌曲", previewIdentifier: "library-track-drag-preview", begin: { key in
                        before = tracks; dragging = key; suppressUntil = .distantFuture
                    }, move: { key, target in
                        guard let source = tracks.firstIndex(where: { $0.id == key }), source != target, tracks.indices.contains(target) else { return }
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                            tracks.move(fromOffsets: IndexSet(integer: source), toOffset: target > source ? target + 1 : target)
                        }
                    }, end: { dropped in
                        let key = dragging; dragging = nil; suppressUntil = Date().addingTimeInterval(0.65)
                        let previous = before; before = []
                        guard dropped, canDrag, let key, let from = previous.firstIndex(where: { $0.id == key }),
                              let to = tracks.firstIndex(where: { $0.id == key }), from != to else { tracks = previous; sync(items); return }
                        busy = true
                        Task {
                            let success = await save(previous.map(\.item), from, to)
                            if !success { tracks = previous }
                            busy = false
                        }
                    }, report: { _ in })
                }
            }
    }
    private func sync(_ items: [MediaItem]) {
        if tracks.map(\.item) == items { return }
        let existing = Dictionary(grouping: tracks, by: { $0.item.id })
        var counts: [String: Int] = [:]
        tracks = items.map { item in
            let key = item.id
            let occurrence = counts[key, default: 0]
            counts[key] = occurrence + 1
            if let matches = existing[key], matches.indices.contains(occurrence) {
                return Track(id: matches[occurrence].id, item: item)
            }
            return Track(item: item)
        }
    }
}

private struct TrackFrames: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) { value.merge(nextValue()) { _, new in new } }
}
