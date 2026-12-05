import SwiftUI
import Combine

struct SongCommentsView: View {
    private let player: Player
    @Environment(\.dismiss) private var dismiss
    @State private var current: MediaItem?

    init(player: Player) {
        self.player = player
        _current = State(initialValue: player.current)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("歌曲评论").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { dismiss() } label: {
                    YLIcon(systemName: "xmark", size: 19).frame(width: 44, height: 44)
                }.accessibilityLabel("关闭歌曲评论")
            }
            if let current, current.kind == "song" {
                SongCommentFeeds(item: current, playbackDuration: player.duration).id(current.id)
            }
        }
        .frame(maxWidth: 660, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 16).padding(.top, 15)
        .frame(maxWidth: .infinity)
        .background { AndroidBackground() }
        .foregroundStyle(Palette.ink).buttonStyle(.plain)
        .presentationDetents([.fraction(0.86), .large])
        .presentationCornerRadius(30).presentationDragIndicator(.visible)
        .onReceive(player.$queueState.map(\.current).removeDuplicates(by: { $0?.id == $1?.id })) { item in
            guard let item, item.kind == "song" else { dismiss(); return }
            if current?.id != item.id { current = item }
        }
    }
}

private struct SongCommentFeeds: View {
    let item: MediaItem
    let playbackDuration: Double
    @EnvironmentObject private var store: AppStore
    @State private var order = Order.hot
    @State private var feeds: [Order: Feed] = [:]
    @State private var scrollPositions: [Order: Int] = [:]
    @State private var loading: Order? = .hot
    @State private var runtime: ScriptRuntime?

    private enum Order: String, CaseIterable {
        case hot, latest = "new"
        var title: String { self == .hot ? "热门评论" : "最新评论" }
    }

    private struct Feed {
        var comments: [SongComment] = []
        var source = ""
        var total = 0
        var page = 0
        var hasMore = false
        var failed = false

        var status: String {
            if failed { return "暂时无法加载评论" }
            if page == 0 { return "正在加载评论…" }
            if source.isEmpty { return "未找到这首歌的在线评论来源" }
            let platform = Platform(rawValue: source)?.title ?? source
            if comments.isEmpty { return platform + " · 暂无评论" }
            return total > 0 ? "\(platform) · \(total) 条评论" : platform
        }
    }

    private var feed: Feed { feeds[order] ?? Feed() }

    var body: some View {
        let selected = order
        return VStack(alignment: .leading, spacing: 10) {
            Text(item.title).font(.headline).lineLimit(1)
            if !item.subtitle.isEmpty {
                Text(item.subtitle).font(.subheadline).foregroundStyle(Palette.muted).lineLimit(1)
            }
            HStack(spacing: 8) {
                ForEach(Order.allCases, id: \.self) { tab in
                    Button {
                        order = tab
                        startFirstPageIfNeeded()
                    } label: {
                        Text(tab.title).font(.subheadline.bold())
                            .foregroundStyle(order == tab ? Palette.onAccent : Palette.accent)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .background(order == tab ? Palette.accent : Palette.tint, in: RoundedRectangle(cornerRadius: 14))
                    }.accessibilityAddTraits(order == tab ? .isSelected : [])
                }
            }
            HStack(spacing: 8) {
                if loading == order { ProgressView().controlSize(.small) }
                Text(feed.status).font(.caption).foregroundStyle(Palette.muted)
            }.frame(minHeight: 20)
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(feed.comments.indices, id: \.self) { index in
                        commentCard(feed.comments[index])
                    }
                }.scrollTargetLayout()
            }
            .id(selected)
            .scrollPosition(id: Binding(get: { scrollPositions[selected] }, set: { scrollPositions[selected] = $0 }))
            if feed.hasMore || feed.failed {
                Button {
                    loading = order
                } label: {
                    Text(loading == order ? "正在加载…" : feed.failed ? "重试" : "加载更多")
                        .font(.subheadline.bold()).foregroundStyle(Palette.accent)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Palette.tint, in: RoundedRectangle(cornerRadius: 14))
                }.disabled(loading != nil)
            }
        }
        .padding(.bottom, 12)
        .task(id: loading) { if let loading { await load(loading) } }
        .onDisappear {
            runtime?.close()
            runtime = nil
        }
    }

    private func startFirstPageIfNeeded() {
        if loading == nil, feed.page == 0, !feed.failed { loading = order }
    }

    private func load(_ requestedOrder: Order) async {
        var next = feeds[requestedOrder] ?? Feed()
        next.failed = false
        feeds[requestedOrder] = next
        var args = store.songCommentTrack(item, playbackDuration: playbackDuration)
        args["type"] = requestedOrder.rawValue
        args["page"] = next.page + 1
        do {
            let session: ScriptRuntime
            if let runtime {
                session = runtime
            } else {
                session = ScriptRuntime(scope: "catalog-comments")
                runtime = session
                try await store.startSongComments(in: session)
            }
            let value = try await session.call("SoundShelfCatalog('comments', \(jsonText(args)))", timeout: 22)
            try Task.checkCancellation()
            guard let result = value as? JSONObject, let rows = result["comments"] as? [JSONObject] else {
                throw AppFailure.message("平台未返回有效的评论")
            }
            next.comments.append(contentsOf: rows.map(SongComment.init))
            next.source = result.string("source")
            next.total = Int(result.string("total")) ?? 0
            next.hasMore = result["more"] as? Bool ?? false
            next.page += 1
        } catch {
            guard !Task.isCancelled else { return }
            runtime?.close()
            runtime = nil
            next.failed = true
        }
        feeds[requestedOrder] = next
        loading = nil
        startFirstPageIfNeeded()
    }

    private func commentCard(_ comment: SongComment) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            commentText(comment)
            if !comment.replies.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(comment.replies.indices, id: \.self) { index in
                        commentText(comment.replies[index])
                    }
                }.padding(9).background(Palette.tint, in: RoundedRectangle(cornerRadius: 12))
            }
        }.padding(12).androidSurface()
    }

    private func commentText(_ comment: SongComment) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(comment.author).font(.subheadline.bold()).lineLimit(1)
                Spacer(minLength: 4)
                if let likes = comment.likes {
                    Text("\(likes) 赞").font(.caption.bold()).foregroundStyle(Palette.accent)
                }
            }
            if !comment.text.isEmpty {
                Text(comment.text).font(.subheadline).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !comment.detail.isEmpty {
                Text(comment.detail).font(.caption).foregroundStyle(Palette.muted)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SongComment {
    let author: String
    let text: String
    let detail: String
    let likes: Int?
    let replies: [SongComment]

    init(_ row: JSONObject) {
        let name = row.string("userName").trimmingCharacters(in: .whitespacesAndNewlines)
        author = name.isEmpty ? "匿名用户" : name
        text = row.string("text")
        detail = [row.string("time"), row.string("location")].filter { !$0.isEmpty }.joined(separator: " · ")
        likes = Int(row.string("likes"))
        replies = row.rows("reply").map(SongComment.init)
    }
}
