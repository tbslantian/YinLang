import Combine
import SwiftUI
import QuartzCore

@MainActor
final class PlayerProgressClock: ObservableObject {
    enum SeekState: Equatable {
        case idle
        case pending
        case confirmed(Double)

        var isSeeking: Bool { self == .pending }
    }

    @Published var elapsed = 0.0 {
        didSet { if oldValue != elapsed { elapsedAnchor = CACurrentMediaTime() } }
    }
    private(set) var elapsedAnchor = CACurrentMediaTime()
    @Published var duration = 0.0
    @Published private(set) var bufferedRange = 0.0...0.0
    @Published private(set) var scrubPosition: Double?
    @Published private(set) var seekState = SeekState.idle
    var seeking: Bool { seekState.isSeeking }
    func setBufferedRange(_ range: ClosedRange<Double>) {
        if bufferedRange != range { bufferedRange = range }
    }
    func setScrubPosition(_ value: Double?) {
        if scrubPosition != value { scrubPosition = value }
    }
    func beginSeek() {
        if !seeking { seekState = .pending }
    }
    func confirmSeek(at position: Double) {
        if elapsed != position { elapsed = position }
        seekState = .confirmed(position)
    }
    func cancelSeek() {
        if seekState != .idle { seekState = .idle }
    }
}

// The screen shell never subscribes to elapsed/buffered/lyrics. Keep the audio
// engine's public model intact for queues, remote commands and other screens.
@MainActor
final class PlayerPresentationState: ObservableObject {
    @Published private(set) var current: MediaItem?
    @Published private(set) var playing: Bool
    @Published private(set) var loading: Bool
    @Published private(set) var playbackFailed: Bool
    @Published private(set) var mode: PlayMode
    @Published private(set) var airPlayActive: Bool
    @Published private(set) var casting: Bool
    @Published private(set) var showQueue: Bool
    private var subscriptions = Set<AnyCancellable>()

    init(_ player: Player) {
        current = player.current; playing = player.playing; loading = player.loading
        mode = player.mode; airPlayActive = player.airPlayActive
        playbackFailed = player.playbackFailed
        casting = player.casting; showQueue = player.showQueue
        player.$queueState.map(\.current).removeDuplicates()
            .sink { [weak self] in self?.current = $0 }.store(in: &subscriptions)
        player.$playing.removeDuplicates().sink { [weak self] in self?.playing = $0 }.store(in: &subscriptions)
        player.$loading.removeDuplicates().sink { [weak self] in self?.loading = $0 }.store(in: &subscriptions)
        player.$playbackFailed.removeDuplicates().sink { [weak self] in self?.playbackFailed = $0 }.store(in: &subscriptions)
        player.$mode.removeDuplicates().sink { [weak self] in self?.mode = $0 }.store(in: &subscriptions)
        player.$airPlayActive.removeDuplicates().sink { [weak self] in self?.airPlayActive = $0 }.store(in: &subscriptions)
        player.$casting.removeDuplicates().sink { [weak self] in self?.casting = $0 }.store(in: &subscriptions)
        player.$showQueue.removeDuplicates().sink { [weak self] in self?.showQueue = $0 }.store(in: &subscriptions)
    }
}

// Resolving a Navidrome cover also reads account credentials. Cache that result
// so a layout toggle never calls Keychain or generates a new auth salt.
@MainActor
final class PlayerArtworkSource: ObservableObject {
    private var item: MediaItem?
    private var connection = -1
    private var address: URL?
    func url(for item: MediaItem?, store: AppStore) -> URL? {
        if self.item != item || connection != store.connectionRevision {
            self.item = item; connection = store.connectionRevision
            address = item.flatMap(store.artwork)
        }
        return address
    }
}

@MainActor
private final class PlayerProgressState: ObservableObject {
    struct Value: Equatable { var elapsed: Double; var duration: Double; var buffered: ClosedRange<Double> }
    @Published private(set) var value: Value
    private var subscription: AnyCancellable?
    init(_ player: Player) {
        value = Value(elapsed: player.elapsed, duration: player.duration, buffered: player.progress.bufferedRange)
        subscription = player.progress.$elapsed.combineLatest(player.progress.$duration, player.progress.$bufferedRange)
            .map { Value(elapsed: $0.0, duration: $0.1, buffered: $0.2) }.removeDuplicates()
            .sink { [weak self] in self?.value = $0 }
    }
}

struct PlayerProgressSection: View {
    let player: Player
    let color: Color
    let tight: Bool
    @StateObject private var state: PlayerProgressState
    init(player: Player, color: Color, tight: Bool) {
        self.player = player; self.color = color; self.tight = tight
        _state = StateObject(wrappedValue: PlayerProgressState(player))
    }
    var body: some View {
        BufferedProgress(value: state.value.elapsed, duration: state.value.duration, buffered: state.value.buffered,
                         color: color, change: player.seek, previewChanged: player.progress.setScrubPosition)
            .frame(height: tight ? 20 : 26)
    }
}

struct PlayerTimeReadout: View {
    @ObservedObject var clock: PlayerProgressClock
    let muted: Color
    var body: some View {
        HStack { Text(clockText(clock.scrubPosition ?? clock.elapsed)); Spacer(); Text(clockText(clock.duration)) }
            .font(.system(size: 12).monospacedDigit()).foregroundStyle(muted)
    }
}

@MainActor
final class PlayerNoticeState: ObservableObject {
    @Published private(set) var notice: ResolutionNotice?
    private var pendingResults: [ResolutionNotice] = []
    private var dismissal: Task<Void, Never>?

    func show(_ notice: ResolutionNotice) {
        if self.notice?.isSuccess == true, notice.isSuccess {
            pendingResults.append(notice)
            return
        }
        pendingResults.removeAll()
        display(notice)
    }

    func clear() {
        dismissal?.cancel()
        dismissal = nil
        pendingResults.removeAll()
        notice = nil
    }

    private func display(_ notice: ResolutionNotice) {
        dismissal?.cancel()
        self.notice = notice
        dismissal = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let self, !Task.isCancelled, self.notice?.id == notice.id else { return }
            if pendingResults.isEmpty { clear() }
            else { display(pendingResults.removeFirst()) }
        }
    }
}

@MainActor
final class PlayerAudioInfoState: ObservableObject {
    @Published var value = AudioStreamInfo()
}

struct PlayerNotice: View {
    @ObservedObject var state: PlayerNoticeState
    var aboveMiniPlayer = false

    var body: some View {
        if let notice = state.notice {
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.title).font(.system(size: 13, weight: .bold)).lineLimit(1)
                if !notice.detail.isEmpty {
                    Text(notice.detail).font(.system(size: aboveMiniPlayer ? 13 : 11)).lineLimit(1)
                }
            }
            .foregroundStyle(aboveMiniPlayer ? Palette.accent : Palette.ink)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, aboveMiniPlayer ? 15 : 8)
            .padding(.vertical, aboveMiniPlayer ? 9 : 4)
            .background(aboveMiniPlayer ? Palette.tint : Palette.paper,
                        in: RoundedRectangle(cornerRadius: aboveMiniPlayer ? 16 : 8))
            .padding(.bottom, aboveMiniPlayer ? 0 : 6)
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(1)
            .accessibilityElement(children: .combine).accessibilityIdentifier("resolution-notice")
            .allowsHitTesting(false)
            .transaction { $0.animation = nil }
        }
    }
}

struct MusicResume: Codable {
    let songs: [MediaItem]
    let index: Int
    let mode: PlayMode
    var song: MediaItem? {
        guard songs.indices.contains(index), songs[index].kind == "song" else { return nil }
        return songs[index]
    }
}

// Preserve enqueue order when pausing, skipping and changing quality rapidly.
// Encoding, directory lookup and atomic file writes all run off the main queue.
final class PlaybackHistoryWriter {
    private let queue = DispatchQueue(label: "app.yinlang.playback-history", qos: .utility)
    private static let musicFile = "recent-music.json"

    func loadMusic() async -> MusicResume? {
        await withCheckedContinuation { continuation in
            queue.async {
                let saved = Disk.read(Self.musicFile, fallback: nil as MusicResume?)
                if let saved, saved.song != nil {
                    continuation.resume(returning: saved)
                } else {
                    let legacy: [MediaItem] = Disk.read(Self.musicFile, fallback: [])
                    let restored = MusicResume(songs: Array(legacy.prefix(1)), index: 0, mode: .sequence)
                    continuation.resume(returning: restored.song == nil ? nil : restored)
                }
            }
        }
    }

    func save(id: String, position: Double, music: MusicResume? = nil) {
        queue.async {
            UserDefaults.standard.set(position, forKey: "progress:" + id)
            if let music { Disk.save(music, Self.musicFile) }
        }
    }
    func saveBook(_ item: MediaItem) { queue.async { Disk.save(Optional(item), "last-book.json") } }
}
