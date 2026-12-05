import AVKit
import Combine
import SwiftUI

private struct DiscoverySongVideosKey: EnvironmentKey {
    static let defaultValue: [String: OnlineDiscovery.Item] = [:]
}

private struct OpenDiscoveryVideoKey: EnvironmentKey {
    static let defaultValue: ((OnlineDiscovery.Item) -> Void)? = nil
}

extension EnvironmentValues {
    var discoverySongVideos: [String: OnlineDiscovery.Item] {
        get { self[DiscoverySongVideosKey.self] }
        set { self[DiscoverySongVideosKey.self] = newValue }
    }

    var openDiscoveryVideo: ((OnlineDiscovery.Item) -> Void)? {
        get { self[OpenDiscoveryVideoKey.self] }
        set { self[OpenDiscoveryVideoKey.self] = newValue }
    }
}

extension View {
    func discoverySongVideos(for songs: [MediaItem]) -> some View {
        modifier(DiscoverySongVideoMatches(songs: songs))
    }
}

private struct DiscoverySongVideoMatches: ViewModifier {
    @EnvironmentObject private var store: AppStore
    @AppStorage("discovery-server") private var discoveryServer = ""
    @State private var matches: [String: OnlineDiscovery.Item] = [:]
    @State private var selection: OnlineDiscovery.Item?
    let songs: [MediaItem]

    func body(content: Content) -> some View {
        content
            .environment(\.discoverySongVideos, matches)
            .environment(\.openDiscoveryVideo, { selection = $0 })
            .task(id: [discoveryServer] + songs.map(\.id)) { await matchSongs() }
            .sheet(item: $selection) { item in
                DiscoveryVideoView(title: item.title) { try await store.discovery.videoStreams(for: item) }
            }
    }

    private func matchSongs() async {
        let ids = Set(songs.map(\.id))
        matches = matches.filter { ids.contains($0.key) }
        for start in stride(from: 0, to: songs.count, by: 20) {
            guard !Task.isCancelled else { return }
            let batch = Array(songs[start..<min(start + 20, songs.count)])
            let result = await store.discovery.matches(for: batch)
            guard !Task.isCancelled else { return }
            for song in batch { matches[song.id] = result[song.id] }
        }
    }
}

struct DiscoveryVideoView: View {
    let title: String
    let loadVideo: () async throws -> [Int: URL]

    @EnvironmentObject private var audioPlayer: Player
    @Environment(\.scenePhase) private var scenePhase
    @State private var video: AVPlayer?
    @State private var item: AVPlayerItem?
    @State private var streams: [Int: URL] = [:]
    @State private var quality: Int?
    @State private var error: String?
    @State private var request = 0

    init(title: String, loadVideo: @escaping () async throws -> [Int: URL]) {
        self.title = title
        self.loadVideo = loadVideo
    }

    var body: some View {
        ScrollView {
            Color.black
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .overlay {
                    if let video, let item {
                        DiscoveryAVPlayerView(player: video)
                            .onReceive(item.publisher(for: \.status).receive(on: RunLoop.main)) { status in
                                guard self.item === item, status == .failed else { return }
                                error = "MV 播放失败"
                            }
                            .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: item)
                                .receive(on: RunLoop.main)) { _ in
                                guard self.item === item else { return }
                                error = "MV 播放失败"
                            }
                    }
                }
                .overlay(alignment: .topLeading) {
                    if streams.count > 1 { qualityMenu.padding(8) }
                }
                .overlay {
                    if let error {
                        VStack(spacing: 8) {
                            Text(error).font(.footnote)
                            Button("重试") { request += 1 }
                                .buttonStyle(.bordered)
                        }
                        .padding(12)
                        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 12))
                        .foregroundStyle(.white)
                    } else if video == nil {
                        ProgressView().tint(.white).accessibilityLabel("正在加载 MV")
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16)
        }
        .androidPage(title, category: "在线发现 / MV 精选")
        .task(id: request) { await load() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { video?.pause() }
        }
    }

    private var qualityMenu: some View {
        Menu {
            ForEach(streams.keys.sorted(by: >), id: \.self) { level in
                Button {
                    selectQuality(level)
                } label: {
                    if level == quality { Label(qualityTitle(level), systemImage: "checkmark") }
                    else { Text(qualityTitle(level)) }
                }
            }
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(.black.opacity(0.52), in: Circle())
        }
        .accessibilityLabel("MV 画质")
        .accessibilityValue(quality.map(qualityTitle) ?? "")
    }

    private func qualityTitle(_ level: Int) -> String { level > 0 ? "\(level)p" : "Auto" }

    @MainActor
    private func load() async {
        video?.pause()
        video = nil
        item = nil
        streams = [:]
        quality = nil
        error = nil
        do {
            let sources = try await loadVideo()
            try Task.checkCancellation()
            guard let level = sources.keys.max(), let url = sources[level] else {
                error = "此 MV 暂无可用的播放地址"
                return
            }
            let newItem = AVPlayerItem(url: url)
            let newVideo = AVPlayer(playerItem: newItem)
            newVideo.preventsDisplaySleepDuringVideoPlayback = true
            if audioPlayer.playing || audioPlayer.loading { audioPlayer.pause() }
            streams = sources
            item = newItem
            quality = level
            video = newVideo
            newVideo.play()
        } catch {
            if !Task.isCancelled { self.error = "MV 加载失败" }
        }
    }

    private func selectQuality(_ level: Int) {
        guard level != quality, let video, let url = streams[level] else { return }
        let time = video.currentTime()
        let shouldPlay = video.timeControlStatus != .paused || error != nil
        let newItem = AVPlayerItem(url: url)
        quality = level
        error = nil
        item = newItem
        video.replaceCurrentItem(with: newItem)
        if time.isNumeric, time > .zero { video.seek(to: time) }
        if shouldPlay { video.play() }
    }
}

private struct DiscoveryAVPlayerView: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.videoGravity = .resizeAspect
        controller.allowsPictureInPicturePlayback = false
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: ()) {
        controller.player?.pause()
        controller.player = nil
    }
}
