import Foundation
import AVFoundation
import MediaPlayer
import SwiftUI

@MainActor
final class Player: ObservableObject {
    struct QueueEntry: Identifiable {
        let id = UUID()
        let item: MediaItem
    }
    struct QueueState {
        var entries: [QueueEntry] = []
        var index = 0
        var current: MediaItem? { entries.indices.contains(index) ? entries[index].item : nil }
    }
    @Published private(set) var queueState = QueueState()
    var queue: [MediaItem] {
        get { queueState.entries.map(\.item) }
        set { replaceQueue(newValue, at: index) }
    }
    var index: Int {
        get { queueState.index }
        set { if newValue != index { queueState.index = newValue } }
    }
    @Published var playing = false
    @Published var loading = false
    // Visual current-song highlighting follows Android's failed-playback rule.
    @Published private(set) var playbackFailed = false
    // Timing changes have their own publisher. Lists and the screen shell
    // observe playback state without being invalidated by the half-second clock.
    let progress = PlayerProgressClock()
    var elapsed: Double { get { progress.elapsed } set { progress.elapsed = newValue } }
    var duration: Double { get { progress.duration } set { progress.duration = newValue } }
    var buffered: Double {
        get { progress.bufferedRange.upperBound }
        set { progress.setBufferedRange(0...(newValue.isFinite ? max(0, newValue) : 0)) }
    }
    @Published var lyrics: [LyricLine] = []
    @Published var lyricText = ""
    var status = "选择一首喜欢的音乐"
    let audioDetailsState = PlayerAudioInfoState()
    var audioInfo: AudioStreamInfo {
        get { audioDetailsState.value }
        set {
            if audioDetailsState.value != newValue { audioDetailsState.value = newValue }
        }
    }
    let notices = PlayerNoticeState()
    var resolutionNotice: ResolutionNotice? { notices.notice }
    @Published var mode: PlayMode = .sequence {
        didSet {
            guard mode != oldValue else { return }
            cancelPreparation()
            saveMusicQueue()
        }
    }
    @Published var speed: Float = 1 {
        didSet {
            if speed != oldValue { stopTrackCrossfade() }
            audio.defaultRate = speed
            if !casting {
                if let dsd { dsd.rate(speed) }
                else if playing && audio.timeControlStatus == .playing { audio.rate = speed }
            }
            saveBookRate()
            if !loading && speed != oldValue { updateNowPlaying() }
        }
    }
    @Published var sleepUntil: Date?
    @Published var sleepAfterCurrent = false {
        didSet { if sleepAfterCurrent { stopTrackCrossfade() } }
    }
    @Published var showPlayer = false
    @Published var showQueue = false
    @Published var casting = false
    @Published private(set) var audioOutputName = "本机"
    @Published private(set) var airPlayActive = false
    let dlna = DLNA()
    private var audio: AVPlayer = AVQueuePlayer()
    private var activeItem: AVPlayerItem?
    private var localMusicAccess: MusicFolderAccess?
    private var transportObservation: NSKeyValueObservation?
    private var queueItemObservation: NSKeyValueObservation?
    private var mediaResetObserver: NSObjectProtocol?
    private let transition = PlaybackTransition()
    private var wantsPlayback = false
    private var interrupted = false
    private var recoveryPosition: (id: String, seconds: Double)?
    private var renderWatch = PlaybackRenderWatch()
    private var recoveredOutput = false
    private var dsd: DSDTransport?
    private var dsdAttempt = UUID()
    private var dsdState = DSDAudioBackend.State()
    private var dopPort: String?
    private var dopMessage = ""
    private var dsdPCMTarget = 0
    private var dsdPCMFallbackFrom: Int?
    private var dsdPCMDriverFallback: String?
    private var dsdPCMNeedsReactivation = false
    private var analysisURL: URL?
    private var usbOutput = USBAudioOutput()
    private var pcmTrackRate: Double?
    private var audioContext = PlaybackAudioContext()
    private var hasCompleteCache = false
    private var clock: Timer?
    private var endObserver: NSObjectProtocol?
    private var failureObserver: NSObjectProtocol?
    private var interruption: NSObjectProtocol?
    private var routeChange: NSObjectProtocol?
    private var itemObservation: NSKeyValueObservation?
    private var load: Task<Void, Never>?
    private var lyricsTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var externalMetadata = ExternalPlaybackMetadata()
    private var externalPlaybackBeforeTelevision: (allowed: Bool, whileMirroring: Bool, policy: AVAudioSession.RouteSharingPolicy)?
    private var audioInfoTask: Task<Void, Never>?
    private var cacheTask: Task<Void, Never>?
    private var pendingAudioInfo: (() -> Void)?
    private var pendingCache: (() -> Void)?
    private var pendingCachedLyrics = false
    private var pendingLyrics = false
    private var startupPosition: Double?
    private typealias ResolvedAudio = (URL, [String: String], String)
    private struct NextPreparation {
        let id: UUID
        let index: Int
        let itemID: String
        let context: String
        let task: Task<ResolvedAudio, Error>
        var cachedURL: URL?
    }
    private var nextPreparation: NextPreparation?
    private var crossfade: TrackCrossfade?
    private var queuedTrack: TrackHandoff?
    private var crossfadeWork: Task<Void, Never>?
    private var crossfadeAttempt: UUID?
    private var preparationCacheTask: Task<Void, Never>?
    private var lastPreparationAttempt = ""
    private var resolutionSucceeded = false
    private var bookResumeTask: Task<Void, Never>?
    private var generation = UUID()
    private var store: AppStore?
    private var lastSavedSecond = -1
    private let historyWriter = PlaybackHistoryWriter()
    private var musicResume: MusicResume?
    @Published private(set) var recentSong: MediaItem?
    private var rememberedProgress: [String: Double] = [:]
    private var wasPlayingBeforeInterruption = false
    private var remotePolling = false
    private var lastRemotePoll = Date.distantPast
    var current: MediaItem? { queueState.current }
    private var pendingSeek: (id: UUID, target: Double, deadline: TimeInterval, awaitsCompletion: Bool)?
    private var preparationQueueID = UUID()
    private var nowPlayingGeneration: UUID?
    private var nowPlayingBase: [String: Any] = [:]
    private var nowPlayingAnchor: (time: TimeInterval, elapsed: Double, duration: Double, rate: Float)?
    init() {
        // Route music through AVAudioSession, leaving Apple TV's audio Now
        // Playing screen to display our artwork. AVPlayer's remote video
        // presentation has no picture to render for these audio-only items.
        configureAudioPlayer()
        refreshAudioOutput()
        clock = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in Task { @MainActor in
            guard let self else { return }
#if DEBUG
            if UITestFixtures.active { return }
#endif
            self.update(self.dsd == nil ? self.audio.currentTime() : CMTime(seconds: self.dsdState.position, preferredTimescale: 600))
        } }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] notification in
            Task { @MainActor in
                guard let self, let item = notification.object as? AVPlayerItem, item === self.activeItem else { return }
                if let queued = self.queuedTrack {
                    if self.promoteQueuedTrack() { return }
                    // The KVO callback usually arrives first. Only recover if the
                    // advance did not install the queued item.
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard item === self.activeItem, self.wantsPlayback else { return }
                    if self.queuedTrack?.item === queued.item, self.promoteQueuedTrack() { return }
                    self.stopTrackCrossfade()
                }
                if self.promoteTrackCrossfade() { return }
                if self.sleepAfterCurrent { self.pause(); self.sleepAfterCurrent = false } else { self.next(manual: false) }
            }
        }
        interruption = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] notification in
            let info = notification.userInfo
            Task { @MainActor in
                guard let self, let raw = info?[AVAudioSessionInterruptionTypeKey] as? UInt, let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                if type == .began {
                    self.wasPlayingBeforeInterruption = self.wantsPlayback; self.interrupted = true
                    self.stopTrackCrossfade()
                    self.usbOutput.invalidateRequest()
                    if let dop = self.dsd as? DSDDoPOutput { dop.suspend() }
                    else { self.dsd?.pause() }
                    self.audio.pause(); self.playing = false
                    self.transition.finish(); self.saveProgress(); self.updateNowPlaying()
                } else {
                    let allowed = (info?[AVAudioSessionInterruptionOptionKey] as? UInt).map { AVAudioSession.InterruptionOptions(rawValue: $0).contains(.shouldResume) } ?? false
                    let resume = self.wasPlayingBeforeInterruption && self.wantsPlayback && allowed
                    self.interrupted = false; self.wasPlayingBeforeInterruption = false
                    if resume { self.resume() } else { self.wantsPlayback = false; self.playing = false; self.updateNowPlaying() }
                }
            }
        }
        routeChange = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] notification in
            let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let previous = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
            Task { @MainActor in self?.audioRouteChanged(reason: reason, previous: previous) }
        }
        mediaResetObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.mediaServicesReset() }
        }
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in Task { @MainActor in self?.resume() }; return .success }
        center.pauseCommand.addTarget { [weak self] _ in Task { @MainActor in self?.pause() }; return .success }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in Task { @MainActor in self?.toggle() }; return .success }
        center.nextTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.next() }; return .success }
        center.previousTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.previous(restartCurrent: false) }; return .success }
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        // Control Center and the Lock Screen share these transport commands.
        // Prefer track navigation over the audiobook-style interval buttons.
        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false
        center.seekForwardCommand.isEnabled = false
        center.seekBackwardCommand.isEnabled = false
        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.seek(event.positionTime) }; return .success
        }
    }
    func attach(_ store: AppStore) { self.store = store }
    private func configureAudioPlayer() {
        audio.allowsExternalPlayback = false
        audio.usesExternalPlaybackWhileExternalScreenIsActive = false
        audio.automaticallyWaitsToMinimizeStalling = true
        audio.actionAtItemEnd = .pause
        audio.defaultRate = speed
        observeAudioTransport()
    }
    private func observeAudioTransport() {
        let observed = audio
        transportObservation = observed.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.audio === observed else { return }
                self.syncAVTransport()
            }
        }
        queueItemObservation = observed.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.audio === observed else { return }
                _ = self.promoteQueuedTrack()
            }
        }
    }
    private func beginTransition(_ token: UUID) {
        transition.begin(token) { [weak self] in
            guard let self, self.generation == token, self.wantsPlayback, !self.interrupted else { return }
            if self.audio.timeControlStatus == .playing || (self.dsd != nil && !self.loading) { return }
            self.load?.cancel(); self.audio.pause(); self.dsd?.pause()
            self.wantsPlayback = false; self.playing = false; self.loading = false; self.playbackFailed = true
            self.status = "后台切歌未能完成，请点击播放重试"
            self.updateNowPlaying()
        }
    }
    private func requestAVPlayback() {
        guard wantsPlayback, !interrupted, let item = activeItem, item === audio.currentItem else { return }
        guard item.status == .readyToPlay else { loading = true; updateNowPlaying(); return }
        do {
            try activateAudioSession(configurePCM: audio.timeControlStatus == .paused)
            audio.defaultRate = speed; audio.play()
            playbackFailed = false; playing = true
            syncAVTransport()
        } catch {
            wantsPlayback = false; playing = false; loading = false; playbackFailed = true
            transition.finish(generation); status = error.localizedDescription; store?.message = status; updateNowPlaying()
        }
    }
    private func syncAVTransport() {
        guard dsd == nil, dlna.current == nil, let item = activeItem, item === audio.currentItem else { return }
        if !wantsPlayback || interrupted { updateNowPlaying(); return }
        let waiting = item.status != .readyToPlay || audio.timeControlStatus != .playing
        if waiting { startupPosition = nil }
        if loading != waiting { loading = waiting }
        if !waiting { transition.finish(generation) }
        updateNowPlaying()
    }
    private func mediaServicesReset() {
        guard dlna.current == nil else { return }
        if let current { recoveryPosition = (current.id, elapsed) }
        generation = UUID(); load?.cancel(); lyricsTask?.cancel(); audioInfoTask?.cancel(); cacheTask?.cancel(); cancelPreparation()
        clearStartupWork()
        transition.finish(); itemObservation = nil; activeItem = nil
        dsd?.stop(); dsd = nil; dopPort = nil; dopMessage = ""; dsdPCMTarget = 0; analysisURL = nil
        audio.pause(); audio = AVQueuePlayer(); configureAudioPlayer(); localMusicAccess = nil
        buffered = 0
        usbOutput = USBAudioOutput(); pcmTrackRate = nil
        YLResetWaveform(); renderWatch.reset()
        wantsPlayback = false; interrupted = false; wasPlayingBeforeInterruption = false
        playing = false; loading = false
        if current != nil { playbackFailed = true; status = "系统音频服务已重置，点击播放继续" }
        updateNowPlaying()
    }
    private func checkAudioRender() {
        guard wantsPlayback, playing, !loading, !interrupted, dsd == nil, dlna.current == nil,
              crossfade == nil,
              let item = activeItem, item === audio.currentItem, audio.timeControlStatus == .playing,
              item.audioMix != nil, !recoveredOutput else { renderWatch.reset(); return }
        let render = YLReadRenderState()
        guard renderWatch.shouldRecover(position: elapsed, frames: render.frames, renderedUntil: render.renderedUntil,
                                        now: ProcessInfo.processInfo.systemUptime) else { return }
        // Recover only a stalled tap, once per item. No silence detector, URL
        // re-resolution, volume change, cache deletion, or next-track skip.
        recoveredOutput = true; let token = generation; let position = elapsed
        beginTransition(token); audio.pause(); item.audioMix = nil; loading = true
        YLResetWaveform()
        AudioEffects.shared.path("当前音轨音频处理未继续输出，已恢复系统原声播放")
        audio.seek(to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == token, self.activeItem === item else { return }
                if self.wantsPlayback && !self.interrupted { self.requestAVPlayback() }
                else { self.transition.finish(token) }
            }
        }
    }
    func play(_ items: [MediaItem], at index: Int = 0) {
        guard items.indices.contains(index) else { return }
        bookResumeTask?.cancel(); saveProgress(); replaceQueue(items, at: index); start()
    }
    private func replaceQueue(_ items: [MediaItem], at index: Int) {
        preparationQueueID = UUID()
        queueState = QueueState(entries: items.map { QueueEntry(item: $0) }, index: index)
    }
    func playQueueEntry(_ id: UUID) {
        guard let position = queueState.entries.firstIndex(where: { $0.id == id }) else { return }
        bookResumeTask?.cancel(); saveProgress(); index = position; start()
    }
    func removeQueueEntry(_ id: UUID) {
        guard let position = queueState.entries.firstIndex(where: { $0.id == id }) else { return }
        remove(position)
    }
    func loadMusicResume() async {
        guard musicResume == nil else { return }
        let saved = await historyWriter.loadMusic()
        guard musicResume == nil, !Task.isCancelled, let saved else { return }
        musicResume = saved
        recentSong = saved.song
    }
    func resumeMusic() {
        guard let store, let saved = musicResume, let song = saved.song else { return }
        let account = store.nav?.identity
        if song.source == "library", song.raw.string("_account") != account {
            store.message = "音乐库账号已变更，请从当前音乐库选择歌曲"
            return
        }
        if current?.id == song.id {
            if playbackFailed { start(resumeAt: elapsed > 0 ? elapsed : nil) }
            else if !playing { resume() }
            showPlayer = true
            return
        }
        let available = saved.songs.enumerated().filter {
            $0.element.kind == "song" && ($0.element.source != "library" || $0.element.raw.string("_account") == account)
        }
        guard let restoredIndex = available.firstIndex(where: { $0.offset == saved.index }) else { return }
        let position = rememberedProgress[song.id] ?? UserDefaults.standard.double(forKey: "progress:" + song.id)
        bookResumeTask?.cancel()
        saveProgress()
        mode = saved.mode
        replaceQueue(available.map(\.element), at: restoredIndex)
        start(resumeAt: position.isFinite && position > 0 ? position : nil)
        showPlayer = true
    }
    func resumeBook(_ saved: MediaItem) {
        guard let store else { return }
        if current?.id == saved.id, queue.count > 1 { resume(); showPlayer = true; return }
        bookResumeTask?.cancel()
        let token = generation
        bookResumeTask = Task {
            do {
                let book = try BookPlayback.book(for: saved, shelf: store.bookshelf)
                let detail = try await store.bookCall(book.source, pluginID: book.raw.string("_plugin"), action: "bookDetail", args: [book.key, true, true]) as? JSONObject ?? [:]
                try Task.checkCancellation(); guard generation == token else { return }
                let episodes = BookPlayback.episodes(detail, book: book)
                let position = try BookPlayback.resumeIndex(saved, episodes: episodes)
                // Complete this task before play() cancels pending resume work.
                bookResumeTask = nil
                play(episodes, at: position); showPlayer = true
            } catch {
                if !Task.isCancelled && generation == token { store.message = error.localizedDescription }
            }
        }
    }
    private func start(useLocal: Bool = true, resumeAt: Double? = nil, prepared: Task<ResolvedAudio, Error>? = nil, allowCacheWrites: Bool = true, handoff: TrackHandoff? = nil) {
        guard let current, let store else { return }
        stopTrackCrossfade()
        generation = UUID(); let token = generation
        clearStartupWork()
        let promoted = handoff != nil
        let retryResolved = prepared != nil || promoted
        clearPendingSeek(); progress.setScrubPosition(nil)
        wantsPlayback = true; recoveredOutput = false; renderWatch.reset(); recoveryPosition = nil
        beginTransition(token)
        load?.cancel(); lyricsTask?.cancel(); artworkTask?.cancel(); artworkTask = nil; audioInfoTask?.cancel(); cacheTask?.cancel(); cancelPreparation(); itemObservation = nil
        notices.clear(); resolutionSucceeded = prepared != nil || handoff != nil; audioInfo = AudioStreamInfo()
        pcmTrackRate = nil
        audioContext = PlaybackAudioContext(); hasCompleteCache = false
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver); self.failureObserver = nil }
        dsd?.stop(); dsd = nil; dsdState = DSDAudioBackend.State()
        if dopPort != nil || dsdPCMTarget > 0 { usbOutput.restore(AVAudioSession.sharedInstance()) }
        dopPort = nil; dopMessage = ""; dsdPCMTarget = 0; analysisURL = nil
        // Keep the old item attached until its replacement is ready to install.
        // A nil item creates an unnecessary empty audio graph during lock-screen handoff.
        activeItem = nil
        if let handoff {
            YLSelectWaveformSource(handoff.waveformSource)
            if audio !== handoff.player {
                let outgoing = audio
                audio = handoff.player; audio.volume = 1
                observeAudioTransport()
                outgoing.pause()
                outgoing.replaceCurrentItem(with: nil)
            }
            activeItem = handoff.item
            if audio.timeControlStatus == .paused { audio.play() }
        } else {
            audio.pause()
            YLResetWaveform()
        }
        AudioEffects.shared.bind(current, path: "正在连接音频处理…", updateDSP: handoff == nil)
        playbackFailed = false
        loading = handoff == nil || audio.timeControlStatus != .playing; playing = handoff != nil
        let handoffPosition = handoff?.player.currentTime().seconds ?? resumeAt ?? 0
        let handoffDuration = handoff?.item.duration.seconds ?? 0
        elapsed = handoffPosition.isFinite ? max(0, handoffPosition) : 0
        duration = handoffDuration.isFinite ? max(0, handoffDuration) : 0
        lastSavedSecond = -1
        saveMusicQueue()
        buffered = 0; lyrics = []; lyricText = ""
        if let handoff { status = handoff.source }
        else if current.source == "offline" { status = "正在打开本机歌曲…" }
        else { status = current.source == "library" ? "正在载入音乐库音频…" : prepared == nil ? "正在解析音频…" : "正在载入已准备的音频…" }
        externalMetadata = ExternalPlaybackMetadata()
        if current.kind == "song" { applyLyrics(store.embeddedLyrics(for: current), generation: token) }
        if prepared == nil && handoff == nil { publishResolution(ResolutionNotice(phase: .resolving, detail: current.title)) }
        if useLocal {
            if current.kind == "episode" { speed = UserDefaults.standard.float(forKey: "speed:" + current.raw.string("_book")); if speed < 0.25 { speed = 1 } }
            else if speed != 1 { speed = 1 }
        }
        // Start artwork alongside URL resolution, so system AirPlay already
        // has it when the user selects a receiver, even with the player closed.
        prepareArtwork(for: current, token: token)
        updateNowPlaying()
        load = Task {
            do {
                let progress: (ResolutionNotice) -> Void = { [weak self] notice in
                    guard let self, self.generation == token, !Task.isCancelled else { return }
                    self.publishResolution(notice)
                }
                let resolved: ResolvedAudio
                let receivedSize: (Int64?) -> Void = { [weak self] bytes in
                    guard let self, self.generation == token, !Task.isCancelled, let bytes, bytes > 0 else { return }
                    self.audioContext.receivedBytes = bytes
                }
                let local: ScopedMusicFile?
                if handoff == nil { local = try await store.externalMusicFile(current, useDownloads: useLocal) }
                else { local = nil }
                try Task.checkCancellation(); guard generation == token else { return }
                if let handoff { resolved = (handoff.url, handoff.headers, handoff.source) }
                else if let local { resolved = (local.url, [:], current.source == "offline" ? "本机文件" : "本机下载") }
                else if let prepared {
                    do { resolved = try await withTaskCancellationHandler(operation: { try await prepared.value }, onCancel: { prepared.cancel() }) }
                    catch {
                        try Task.checkCancellation(); resolutionSucceeded = false
                        publishResolution(ResolutionNotice(phase: .resolving, detail: current.title))
                        resolved = try await store.resolve(current, useLocal: useLocal, resolvedSize: receivedSize, progress: progress)
                    }
                } else { resolved = try await store.resolve(current, useLocal: useLocal, resolvedSize: receivedSize, progress: progress) }
                let (url, headers, source) = resolved
                try Task.checkCancellation(); guard generation == token else { return }
                localMusicAccess = local?.access
                analysisURL = url.isFileURL && current.kind == "song" ? url : nil
                audioContext = PlaybackAudioContext(url: url, source: source, receivedBytes: audioContext.receivedBytes)
                if let receiver = dlna.current {
                    AudioEffects.shared.path("DLNA 由接收设备播放，本机音效旁路")
                    try await dlna.cast(current, resolved: url, headers: headers, to: receiver)
                    guard generation == token, !Task.isCancelled else { return }
                    status = "DLNA · " + receiver.name; loading = false; playing = wantsPlayback && !interrupted; duration = current.duration
                    if let resumeAt { seek(resumeAt) }
                    if !playing { _ = try? await dlna.soap(receiver, action: "Pause") }
                    transition.finish(token)
                    if !resolutionSucceeded { publishResolution(ResolutionNotice(phase: .success, detail: status)) }
                    return
                }
                if DSDAudioFormat.matches(current) || DSDAudioFormat.container(url) != nil {
                    try activateAudioSession(configurePCM: true)
                    var dopFormat: DSFDoPReader.Format?
                    if USBAudioOutput.allowsDoP {
                        if let reason = dopRouteUnavailable(AVAudioSession.sharedInstance()) {
                            dopMessage = reason
                        } else if url.isFileURL {
                            let access = local?.access
                            let result = await Task.detached(priority: .userInitiated) {
                                withExtendedLifetime(access) { Result { try DSFDoPReader(url: url).format } }
                            }.value
                            try Task.checkCancellation()
                            guard generation == token else { return }
                            switch result {
                            case .success(let format): dopFormat = format
                            case .failure(let error): dopMessage = error.localizedDescription
                            }
                        } else { dopMessage = "在线 DSF 需要完整缓存或下载后才能使用 DoP" }
                    }
                    openDSD(current, url: url, headers: headers, source: source, position: resumeAt ?? 0,
                            token: token, retryLocal: useLocal, retryPrepared: prepared != nil, dopFormat: dopFormat)
                } else {
                    let savedInfo = url.isFileURL && current.kind == "song" ? await MediaCache.shared.audioInfo(for: url) : nil
                    try Task.checkCancellation(); guard generation == token else { return }
                    if let savedInfo { audioInfo = savedInfo }
                    else if url.isFileURL { audioInfo = .localFile(url, bytes: audioContext.receivedBytes) }
                    if handoff == nil { try activateAudioSession() }
                    let asset = handoff?.asset ?? AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
                    let item = handoff?.item ?? AVPlayerItem(asset: asset)
                    item.externalMetadata = externalMetadata.items(for: current)
                    if handoff == nil {
                        item.audioTimePitchAlgorithm = .spectral
                        AudioEffects.shared.apply()
                    }
                    let tracks: [AVAssetTrack]
                    if let handoff { tracks = [handoff.track] }
                    else { tracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? [] }
                    if let track = tracks.first {
                        try Task.checkCancellation(); guard generation == token else { return }
                        if let handoff {
                            pcmTrackRate = handoff.sampleRate
                            usbOutput.continuePCMRequest(rate: pcmTrackRate, generation: token, session: AVAudioSession.sharedInstance())
                        } else if current.kind == "song", tracks.count == 1, !audioContext.hls {
                            // Use the delivered asset, which may differ from the library's original file.
                            let rate = await USBAudioOutput.sourceRate(of: track)
                            try Task.checkCancellation(); guard generation == token else { return }
                            pcmTrackRate = rate
                        }
                        let attached = handoff == nil ? YLAttachAudioEffects(item, track) : item.audioMix != nil
                        AudioEffects.shared.path(attached ? "本机 PCM 处理 · 图形 EQ／PEQ／ReplayGain" : "当前音频路径不支持本机音效，原声输出")
                        if savedInfo == nil {
                            pendingAudioInfo = { [weak self] in
                                self?.readAudioDetails(track, asset: asset, url: url, headers: headers, current: current, token: token)
                            }
                        }
                    } else { AudioEffects.shared.path("当前音频路径未提供 PCM 音轨，原声输出") }
                    try Task.checkCancellation(); guard generation == token else { return }
                    itemObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
                        Task { @MainActor in
                            guard let self, self.generation == token, self.audio.currentItem === item else { return }
                            if item.status == .failed { self.handleFailure(item, url: url, token: token, retryLocal: useLocal, retryPrepared: retryResolved) }
                            else if item.status == .readyToPlay {
                                if self.wantsPlayback && !self.interrupted {
                                    if promoted { self.syncAVTransport() }
                                    else { self.requestAVPlayback() }
                                }
                                else { self.loading = false; self.transition.finish(token) }
                                if !self.resolutionSucceeded { self.publishResolution(ResolutionNotice(phase: .success, detail: source)) }
                            }
                        }
                    }
                    failureObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                        Task { @MainActor in self?.handleFailure(item, url: url, token: token, retryLocal: useLocal, retryPrepared: retryResolved) }
                    }
                    if handoff == nil, wantsPlayback, !interrupted {
                        try activateAudioSession(configurePCM: true)
                    }
                    activeItem = item
                    if handoff == nil { audio.replaceCurrentItem(with: item) }
                    status = source
                    if current.kind == "episode" {
                        let previous = rememberedProgress[current.id] ?? UserDefaults.standard.double(forKey: "progress:" + current.id)
                        if let resumeAt { seek(resumeAt) } else if previous > 0 { seek(previous) }
                        store.nowBook = current; historyWriter.saveBook(current)
                    } else if let resumeAt { seek(resumeAt) }
                    if handoff != nil {
                        if item.status == .failed { handleFailure(item, url: url, token: token, retryLocal: useLocal, retryPrepared: true); return }
                        syncAVTransport()
                    }
                    else if wantsPlayback && !interrupted { resume() }
                    else { loading = false; playing = false; transition.finish(token) }
                    updateNowPlaying()
                }
                if !url.isFileURL && allowCacheWrites {
                    pendingCache = { [weak self] in
                        guard let self, self.generation == token else { return }
                        self.cacheTask = Task(priority: .utility) { [weak self] in
                            guard let cached = await store.cacheResolved(current, url: url, headers: headers, source: source,
                                beforeTransfer: { [weak self] in
                                    guard let self else { throw CancellationError() }
                                    try await self.waitForCacheTransfer(generation: token)
                                }), !Task.isCancelled else { return }
                            let bytes = await MediaCache.shared.byteCount(of: cached)
                            guard !Task.isCancelled, let self, self.generation == token, !self.playbackFailed else { return }
                            self.status = source + " · 已可离线播放"
                            // The playback clock picks up the completed range on its next update.
                            self.hasCompleteCache = true
                            if bytes > 0 {
                                self.audioContext.receivedBytes = bytes
                                self.audioInfo.fileBytes = bytes
                            }
                            self.announceCached(current)
                        }
                    }
                }
                pendingLyrics = current.kind == "song"
                pendingCachedLyrics = current.kind == "song" && current.source == "library"
            } catch {
                guard generation == token, !Task.isCancelled else { return }; dsd?.stop(); dsd = nil; playbackFailed = true; playing = false; loading = false; status = error.localizedDescription; store.message = status
                wantsPlayback = false; transition.finish(token); updateNowPlaying()
                publishResolution(ResolutionNotice(phase: .failure, detail: status))
            }
        }
    }
    func reloadLyrics(libraryOnly: Bool = false, clear: Bool = false) {
        guard let current, current.kind == "song", !libraryOnly || current.source == "library",
              let store, activeItem != nil || dsd != nil else { return }
        lyricsTask?.cancel()
        pendingLyrics = false
        pendingCachedLyrics = false
        let token = generation
        if clear { applyLyrics(PlaybackLyrics(text: ""), generation: token) }
        lyricsTask = Task(priority: .utility) { [weak self] in
            let document = await store.lyricDocument(current, preferWordTiming: PlayerLyricPreferences.prefersWordTiming) { [weak self] fallback in
                self?.applyLyrics(fallback, generation: token)
            }
            self?.applyLyrics(document, generation: token)
        }
    }
    private func restoreCachedLyrics() {
        pendingCachedLyrics = false
        guard let current, let store else { return }
        let token = generation
        let preferWords = PlayerLyricPreferences.prefersWordTiming
        let online = PlayerLyricPreferences.usesOnlineLibraryLyrics
        lyricsTask = Task(priority: .utility) { [weak self] in
            guard let result = await store.cachedLibraryLyrics(current, preferWordTiming: preferWords),
                  let self, self.generation == token, !Task.isCancelled,
                  preferWords == PlayerLyricPreferences.prefersWordTiming,
                  online == PlayerLyricPreferences.usesOnlineLibraryLyrics else { return }
            if result.complete { self.pendingLyrics = false }
            self.applyLyrics(result.document, generation: token)
        }
    }
    private func clearStartupWork() {
        pendingAudioInfo = nil; pendingCache = nil; pendingCachedLyrics = false; pendingLyrics = false; startupPosition = nil
    }
    private func runStartupWork() {
        guard pendingAudioInfo != nil || pendingCache != nil || pendingCachedLyrics || pendingLyrics else { return }
        guard playing, !loading, !playbackFailed, !progress.seeking, !casting,
              dsd != nil || audio.timeControlStatus == .playing else { startupPosition = nil; return }
        if startupPosition == nil { startupPosition = elapsed }
        let advanced = elapsed - (startupPosition ?? elapsed)
        let ending = duration > 0 && duration - elapsed < 0.75
        if pendingCachedLyrics && (advanced >= 0.45 || ending) {
            restoreCachedLyrics()
        } else if pendingLyrics && (advanced >= 1.75 || ending) {
            reloadLyrics()
        } else if let cache = pendingCache, advanced >= 2.25 {
            pendingCache = nil
            cache()
        } else if advanced >= 3.25 || ending {
            requestAudioDetails()
        }
    }

    func requestAudioDetails() {
        guard !loading, let details = pendingAudioInfo else { return }
        pendingAudioInfo = nil
        details()
    }

    private func readAudioDetails(_ track: AVAssetTrack, asset: AVURLAsset, url: URL,
                                  headers: [String: String], current: MediaItem, token: UUID) {
        guard generation == token else { return }
        let context = audioContext
        audioInfoTask = Task(priority: .utility) { [weak self] in
            let fingerprint = url.isFileURL ? await MediaCache.shared.audioFingerprint(for: url) : nil
            var info = await AudioStreamInfo.read(track, asset: asset, url: url, headers: headers, knownBytes: context.receivedBytes)
            if current.source == "library", context.originalRequest {
                if info.bitsPerSecond <= 0, let rate = Double(current.raw.string("bitRate")), rate > 0 { info.bitsPerSecond = rate * 1000 }
            }
            guard let self, self.generation == token, !Task.isCancelled else { return }
            if info.fileBytes <= 0 { info.fileBytes = self.audioContext.receivedBytes }
            if info.fileBytes > 0 { self.audioContext.receivedBytes = info.fileBytes }
            if self.audioInfo != info { self.audioInfo = info }
            if let fingerprint { await MediaCache.shared.rememberAudioInfo(info, for: url, expected: fingerprint) }
        }
    }
    private func waitForCacheTransfer(generation token: UUID) async throws {
        while generation == token, !playbackFailed, !casting {
            try Task.checkCancellation()
            if !loading && !progress.seeking && (dsd != nil || audio.timeControlStatus != .waitingToPlayAtSpecifiedRate) { return }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        throw CancellationError()
    }
    private var usesLocalAVPlayer: Bool {
        guard let activeItem else { return false }
        return activeItem === audio.currentItem && dsd == nil && dlna.current == nil
    }

    func localPlaybackTime() -> Double? {
        guard usesLocalAVPlayer else { return nil }
        let position = audio.currentTime().seconds
        return position.isFinite ? max(0, position) : nil
    }

    func localLyricPlayhead(confirmedPosition: Double? = nil) -> (seconds: Double, rate: Double)? {
        guard usesLocalAVPlayer else { return nil }
        let seconds = confirmedPosition ?? audio.currentTime().seconds
        guard seconds.isFinite else { return nil }
        let rate = audio.timeControlStatus == .playing ? Double(audio.rate) : 0
        return (max(0, seconds), rate.isFinite && rate > 0 ? rate : 0)
    }

    var waveformGeneration: UUID { generation }

    func visualPlaybackPosition(at frameTime: CFTimeInterval) -> Double {
        if progress.seeking || progress.scrubPosition != nil { return elapsed }
        if let exact = localPlaybackTime() { return exact }
        guard playing, !loading, !casting else { return elapsed }
        let delta = min(0.6, max(0, frameTime - progress.elapsedAnchor)) * Double(speed)
        let position = max(0, elapsed + delta)
        return duration > 0 ? min(duration, position) : position
    }
    private func applyLyrics(_ document: PlaybackLyrics, generation token: UUID) {
        guard !Task.isCancelled, generation == token, lyricText != document.text || lyrics != document.lines else { return }
        if lyricText != document.text { lyricText = document.text }
        if lyrics != document.lines { lyrics = document.lines }
        externalMetadata.setLyrics(document.text, lines: document.lines)
        updateExternalMetadata()
    }
    func publishResolution(_ notice: ResolutionNotice, for item: MediaItem? = nil) {
        // Navidrome streams directly from its server. Keep cache-completion
        // notices, but never label its load, success or failure as source parsing.
        let source = (item ?? current)?.source
        guard source != "offline", source != "library" || notice.phase == .cached else { return }
        if notice.phase == .success, !notice.isPreparse { resolutionSucceeded = true }
        notices.show(notice)
    }
    private func announceCached(_ item: MediaItem, nextTrack: Bool = false) {
        guard !playbackFailed else { return }
        let detail = nextTrack ? "下一首 · " + item.title : item.kind == "episode" ? item.title : ""
        publishResolution(ResolutionNotice(phase: .cached, detail: detail), for: item)
    }
    private func cancelPreparation() {
        stopTrackCrossfade()
        nextPreparation?.task.cancel(); nextPreparation = nil
        preparationCacheTask?.cancel(); preparationCacheTask = nil; lastPreparationAttempt = ""
    }
    func trackTransitionSettingsChanged() {
        stopTrackCrossfade()
        crossfadeAttempt = nil
        if nextPreparation == nil { lastPreparationAttempt = "" }
        prepareNextIfNeeded()
    }
    private var preparationContext: String {
        guard let store else { return "" }
        let settings = NextTrackSettings()
        return jsonText([generation.uuidString, preparationQueueID.uuidString, store.resolutionConfiguration,
                         mode.rawValue, String(settings.preparse), String(settings.precache)])
    }
    // Called by the playback clock; exposed internally so regression tests can
    // drive the 70% boundary without waiting through a whole song.
    func prepareNextIfNeeded() {
        let settings = NextTrackSettings()
        let entries = queueState.entries
        let transitioning = canPrepareTransition
        guard settings.enabled || transitioning else { if nextPreparation != nil { cancelPreparation() }; return }
        guard playing, !loading, !casting, current?.kind == "song", let store else { return }
        let shouldPrepare = settings.shouldStart(elapsed: elapsed, duration: duration)
        let shouldWarmTransition = transitioning && duration > 0 && (0...TrackCrossfade.preparationLead).contains(duration - elapsed)
        guard nextPreparation != nil || shouldPrepare || shouldWarmTransition else { return }
        let context = preparationContext
        if let nextPreparation, nextPreparation.context != context { cancelPreparation() }
        if let nextPreparation {
            if shouldWarmTransition { prepareTrackTransition(nextPreparation) }
            return
        }
        guard shouldPrepare || shouldWarmTransition, lastPreparationAttempt != context,
              let next = mode.nextIndex(current: index, count: entries.count, manual: false), next != index, entries.indices.contains(next) else { return }
        let item = entries[next].item, token = generation, id = UUID()
        guard item.kind == "song", !store.hasExternalMusicFile(item) else { return }
        guard shouldPrepare || TrackCrossfade.supports(item) else { return }
        lastPreparationAttempt = context
        let task = Task<ResolvedAudio, Error> { [weak self] in
            let result = try await store.resolve(item)
            try Task.checkCancellation()
            // A manual/automatic next may already be awaiting this same task.
            // It still owns the verified result even after the old page closes.
            guard let self, self.generation == token, self.nextPreparation?.id == id else { return result }
            if shouldPrepare {
                self.publishResolution(ResolutionNotice(phase: .success, detail: "下一首 · " + item.title,
                                                        isPreparse: true), for: item)
            }
            if shouldPrepare && settings.precache && !result.0.isFileURL {
                self.preparationCacheTask = Task { [weak self] in
                    guard let cached = await store.cacheResolved(item, url: result.0, headers: result.1, source: result.2), !Task.isCancelled,
                          let self, self.generation == token, self.nextPreparation?.id == id else { return }
                    self.nextPreparation?.cachedURL = cached
                    self.announceCached(item, nextTrack: true)
                }
            }
            return result
        }
        let preparation = NextPreparation(id: id, index: next, itemID: item.id, context: context, task: task)
        nextPreparation = preparation
        if shouldWarmTransition { prepareTrackTransition(preparation) }
    }
    private func takePreparation(at index: Int) -> Task<ResolvedAudio, Error>? {
        guard let prepared = nextPreparation, prepared.context == preparationContext,
              prepared.index == index, queueState.entries.indices.contains(index),
              prepared.itemID == queueState.entries[index].item.id else { return nil }
        nextPreparation = nil
        // Let an in-flight cache write finish; the new current-track cache task
        // joins the same MediaCache operation instead of downloading twice.
        preparationCacheTask = nil
        return Task {
            if let url = prepared.cachedURL { return (url, [:], "离线缓存") }
            return try await withTaskCancellationHandler(operation: { try await prepared.task.value }, onCancel: { prepared.task.cancel() })
        }
    }
    private var canPrepareTransition: Bool {
        guard TrackCrossfade.enabled || TrackCrossfade.gaplessEnabled, wantsPlayback, !interrupted, !casting, !airPlayActive,
              dlna.current == nil, dsd == nil, !sleepAfterCurrent, speed == 1, mode != .single,
              pendingSeek == nil, progress.scrubPosition == nil, externalPlaybackBeforeTelevision == nil,
              let current, TrackCrossfade.supports(current), !audioContext.hls else { return false }
        let effects = AudioEffects.shared.config
        // ReplayGain is bound to the current item in the shared DSP settings.
        // Keep each track's own gain when ReplayGain is in use.
        guard !effects.enabled || effects.replayGain == "off" else { return false }
        return true
    }
    func pcmRatePreferenceChanged() {
        stopTrackCrossfade()
        crossfadeAttempt = nil
    }

    private func prepareTrackTransition(_ preparation: NextPreparation) {
        let target = preparation.index
        guard crossfadeAttempt != preparation.id, crossfadeWork == nil, crossfade == nil, queuedTrack == nil,
              queueState.entries.indices.contains(target), TrackCrossfade.supports(queueState.entries[target].item) else { return }
        crossfadeAttempt = preparation.id
        crossfadeWork = Task { [weak self] in
            defer {
                if !Task.isCancelled, let self, self.crossfadeAttempt == preparation.id { self.crossfadeWork = nil }
            }
            guard let resolved = try? await preparation.task.value, !Task.isCancelled else { return }
            let (url, headers, source) = preparation.cachedURL.map { ($0, [String: String](), "离线缓存") } ?? resolved
            guard url.pathExtension.lowercased() != "m3u8", DSDAudioFormat.container(url) == nil else { return }
            let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
            guard let tracks = try? await asset.loadTracks(withMediaType: .audio), tracks.count == 1, let track = tracks.first else { return }
            let sampleRate = await USBAudioOutput.sourceRate(of: track)
            guard !Task.isCancelled, self?.nextPreparation?.id == preparation.id, self?.canPrepareTransition == true else { return }
            let session = AVAudioSession.sharedInstance()
            if USBAudioOutput.followsTrackRate, USBAudioOutput.pcmPort(in: session) != nil {
                // Two overlapping tracks share one session. Switch rates between items instead.
                guard let self, let sampleRate, self.pcmTrackRate == sampleRate,
                      self.usbOutput.hasPCMRequest(for: self.generation, session: session) else { return }
            }
            let fade = TrackCrossfade.enabled
            let queue = fade ? nil : (self?.audio as? AVQueuePlayer)
            let handoff = TrackHandoff(preparationID: preparation.id, target: target, url: url, headers: headers,
                                       source: source, asset: asset, track: track, sampleRate: sampleRate, queue: queue)
            if !fade {
                guard let self, let queue, let active = self.activeItem, active === queue.currentItem,
                      queue.canInsert(handoff.item, after: active) else { return }
                self.queuedTrack = handoff
                queue.insert(handoff.item, after: active)
                queue.actionAtItemEnd = .advance
                return
            }
            let incoming = TrackCrossfade(handoff)
            self?.crossfade = incoming
            var outgoingWaitSince: TimeInterval?
            while !Task.isCancelled {
                guard let self else { incoming.stop(); return }
                guard TrackCrossfade.enabled, self.canPrepareTransition, self.nextPreparation?.id == preparation.id, self.crossfade === incoming else {
                    self.stopTrackCrossfade()
                    return
                }
                let remaining = self.duration - self.audio.currentTime().seconds
                if remaining <= 0 { return } // The current item's end notification owns the handoff.
                if self.audio.timeControlStatus != .playing {
                    let now = ProcessInfo.processInfo.systemUptime
                    if outgoingWaitSince == nil { outgoingWaitSince = now }
                    if remaining > 0.12, let since = outgoingWaitSince, now - since >= 0.25 {
                        incoming.holdWhileOutgoingBuffers(self.audio)
                    }
                    try? await Task.sleep(nanoseconds: 40_000_000)
                    continue
                }
                outgoingWaitSince = nil
                guard remaining.isFinite, remaining <= TrackCrossfade.preparationLead + 1,
                      incoming.advance(outgoing: self.audio, duration: self.duration, remaining: remaining) else {
                    self.stopTrackCrossfade()
                    return
                }
                let interval: UInt64 = incoming.playbackRequested ? 20_000_000 : 80_000_000
                try? await Task.sleep(nanoseconds: interval)
            }
        }
    }
    private func stopTrackCrossfade() {
        crossfadeWork?.cancel(); crossfadeWork = nil
        if let queuedTrack, let queue = audio as? AVQueuePlayer {
            self.queuedTrack = nil
            queue.actionAtItemEnd = .pause
            if queue.currentItem !== queuedTrack.item, queue.items().contains(where: { $0 === queuedTrack.item }) {
                queue.remove(queuedTrack.item)
            }
        }
        if let crossfade {
            crossfade.stop()
            self.crossfade = nil
            audio.volume = 1
            renderWatch.reset()
        }
    }
    private func promoteTrackCrossfade() -> Bool {
        guard let crossfade, TrackCrossfade.enabled, canPrepareTransition, crossfade.readyForHandoff,
              canPromote(crossfade.handoff) else { return false }
        self.crossfade = nil
        finishTrackHandoff(crossfade.handoff)
        return true
    }
    private func promoteQueuedTrack() -> Bool {
        guard let queuedTrack, audio.currentItem === queuedTrack.item, wantsPlayback, canPromote(queuedTrack) else { return false }
        self.queuedTrack = nil
        audio.actionAtItemEnd = .pause
        finishTrackHandoff(queuedTrack)
        return true
    }
    private func canPromote(_ handoff: TrackHandoff) -> Bool {
        guard let preparation = nextPreparation, handoff.preparationID == preparation.id,
              preparation.context == preparationContext, queueState.entries.indices.contains(handoff.target) else { return false }
        return queueState.entries[handoff.target].item.id == preparation.itemID
    }
    private func finishTrackHandoff(_ handoff: TrackHandoff) {
        crossfadeWork?.cancel(); crossfadeWork = nil
        saveProgress()
        index = handoff.target
        start(handoff: handoff)
    }

    private func dopRouteUnavailable(_ session: AVAudioSession) -> String? {
        if session.currentRoute.outputs.contains(where: USBAudioOutput.isNK1Ultra) {
            return "NK1 Ultra 的 DoP 支持未确认，使用 DSD 转 PCM"
        }
        if speed != 1 { return "DoP 需要 1× 播放" }
        if externalPlaybackBeforeTelevision != nil { return "屏幕镜像期间使用 DSD 转 PCM" }
        if USBAudioOutput.dopPort(in: session) == nil { return "iOS 当前未提供单一 USB 音频路由" }
        return nil
    }

    private func openDSD(_ current: MediaItem, url: URL, headers: [String: String], source: String,
                         position: Double, token: UUID, retryLocal: Bool, retryPrepared: Bool,
                         dopFormat: DSFDoPReader.Format? = nil, fallbackFromPCMRate: Int? = nil,
                         legacyPCMReason: String? = nil) {
        let session = AVAudioSession.sharedInstance()
        if let dopFormat {
            if !USBAudioOutput.allowsDoP { dopMessage = "" }
            else if let reason = dopRouteUnavailable(session) { dopMessage = reason }
            else if let port = USBAudioOutput.dopPort(in: session) {
                usbOutput.configure(rate: dopFormat.rate, generation: token, session: session, force: true)
                if abs(session.sampleRate - dopFormat.rate) >= 1 { try? session.setActive(true) }
                if USBAudioOutput.dopPort(in: session)?.uid == port.uid,
                   abs(session.sampleRate - dopFormat.rate) < 1, session.outputNumberOfChannels == 2 {
                    dopPort = port.uid
                } else {
                    let target = PlaybackAudioDetails.frequency(dopFormat.rate)
                    let actual = PlaybackAudioDetails.frequency(session.sampleRate)
                    dopMessage = "DoP 需要 \(target) 立体声，当前会话 \(actual)／\(session.outputNumberOfChannels) 声道"
                    usbOutput.restore(session)
                }
            }
        }
        dsdState = DSDAudioBackend.State(position: max(0, position), duration: current.duration)
        let isDoP = dopPort != nil
        let pcmRate = fallbackFromPCMRate == nil ? USBAudioOutput.dsdPCMRate : 192_000
        dsdPCMTarget = isDoP ? 0 : pcmRate
        dsdPCMFallbackFrom = fallbackFromPCMRate
        dsdPCMDriverFallback = legacyPCMReason
        let prepareUSBPCM = !isDoP && requestDSDPCMRate(session)
        let usePCMQueue = prepareUSBPCM && url.isFileURL && speed == 1 && legacyPCMReason == nil
        dsdPCMNeedsReactivation = prepareUSBPCM
        let operation = isDoP ? "USB DoP · AudioQueue" : usePCMQueue ? "DSD 转 PCM · AudioQueue" : "DSD 本机解码"
        duration = current.duration; elapsed = max(0, position); status = source + " · " + operation
        audioInfo = AudioStreamInfo(format: "DSD")
        let attempt = UUID()
        dsdAttempt = attempt
        let events: @Sendable (DSDAudioBackend.Event) -> Void = { [weak self] event in
            Task { @MainActor in
                guard let self, self.generation == token, self.dsdAttempt == attempt, self.dsd != nil else { return }
                switch event {
                case .ready:
                    self.loading = false
                    self.transition.finish(token)
                    if !self.wantsPlayback || self.interrupted {
                        if self.interrupted, let dop = self.dsd as? DSDDoPOutput { dop.suspend() }
                        else { self.dsd?.pause() }
                        self.playing = false
                    }
                    else if prepareUSBPCM {
                        self.resume()
                        if self.playbackFailed { return }
                    }
                    if !self.resolutionSucceeded { self.publishResolution(ResolutionNotice(phase: .success, detail: operation)) }
                    self.updateNowPlaying()
                case .state(let state):
                    self.dsdState = state; self.updateDSDInformation()
                case .ended:
                    if self.sleepAfterCurrent { self.pause(); self.sleepAfterCurrent = false }
                    else { self.next(manual: false) }
                case .failure(let message, let audioOutput):
                    let position = self.elapsed
                    self.dsd?.stop(); self.dsd = nil
                    if isDoP {
                        self.fallbackFromDoP(current, url: url, headers: headers, source: source, position: position,
                                             token: token, retryLocal: retryLocal, retryPrepared: retryPrepared, reason: message)
                    } else if usePCMQueue {
                        self.loading = true
                        self.beginTransition(token)
                        self.openDSD(current, url: url, headers: headers, source: source, position: position,
                                     token: token, retryLocal: retryLocal, retryPrepared: retryPrepared,
                                     legacyPCMReason: message)
                    } else if audioOutput && pcmRate > 192_000 {
                        self.loading = true
                        self.beginTransition(token)
                        self.openDSD(current, url: url, headers: headers, source: source, position: position,
                                     token: token, retryLocal: retryLocal, retryPrepared: retryPrepared,
                                     fallbackFromPCMRate: pcmRate, legacyPCMReason: legacyPCMReason)
                    } else if url.isFileURL && retryLocal && current.source != "offline" {
                        // Keep the original cache entry intact. Retry only the
                        // server's original file, never a server-side transcode.
                        self.start(useLocal: false, resumeAt: position, allowCacheWrites: false)
                    } else if retryPrepared { self.start(useLocal: false, resumeAt: position) }
                    else {
                        self.playbackFailed = true; self.loading = false; self.playing = false
                        self.buffered = 0
                        self.wantsPlayback = false; self.transition.finish(token)
                        self.status = message; self.store?.message = message; self.updateNowPlaying()
                    }
                }
            }
        }
        let autoplay = wantsPlayback && !interrupted
        playing = autoplay
        if let dopFormat, let dopPort {
            AudioEffects.shared.path("DoP · 音效与数字增益旁路")
            let backend = DSDDoPOutput(url: url, format: dopFormat, portID: dopPort, access: localMusicAccess, event: events)
            dsd = backend
            backend.open(position: position, autoplay: autoplay)
        } else if usePCMQueue {
            AudioEffects.shared.path("DSD 转 PCM · AudioQueue · 音效旁路")
            let backend = DSDPCMOutput(url: url, pcmRate: pcmRate, access: localMusicAccess, event: events)
            dsd = backend
            // The ready event applies the USB preference with the queue paused.
            backend.open(position: position, autoplay: false)
        } else {
            AudioEffects.shared.path("DSD 本机解码为 PCM，当前音效旁路")
            let backend = DSDAudioBackend(event: events)
            dsd = backend
            backend.open(url, headers: headers, position: max(0, position), rate: speed,
                         pcmRate: dsdPCMTarget, usbOutput: prepareUSBPCM, autoplay: autoplay)
        }
        updateNowPlaying()
    }

    private func fallbackFromDoP(_ current: MediaItem, url: URL, headers: [String: String], source: String,
                                 position: Double, token: UUID, retryLocal: Bool, retryPrepared: Bool, reason: String) {
        let session = AVAudioSession.sharedInstance()
        if USBAudioOutput.dopPort(in: session)?.uid != dopPort { wantsPlayback = false }
        dopPort = nil
        usbOutput.restore(session)
        dopMessage = reason + " · 已切换为 DSD 转 PCM"
        loading = true
        openDSD(current, url: url, headers: headers, source: source, position: position,
                token: token, retryLocal: retryLocal, retryPrepared: retryPrepared)
    }

    func analyzeLocalTrack(id: String) async throws -> TrackPCMAnalysis.Result {
        guard current?.id == id, let analysisURL else { throw AppFailure.message("音轨分析当前支持本机或完整缓存的音乐") }
        let result = try await TrackPCMAnalysis.measure(url: analysisURL, access: localMusicAccess)
        guard current?.id == id, self.analysisURL == analysisURL else { throw CancellationError() }
        return result
    }
    private func updateDSDInformation() {
        let sourceRate = dsdState.sourceSampleRate
        let multiple = sourceRate / 44_100
        let level = [64, 128, 256, 512, 1024].first { abs(multiple - Double($0)) < 0.1 }
        let info = AudioStreamInfo(format: level.map { "DSD\($0)" } ?? "DSD", bitsPerSecond: sourceRate * dsdState.sourceChannels,
                                   sampleRate: sourceRate, outputSampleRate: dsdState.pcmSampleRate,
                                   fileBytes: audioContext.receivedBytes, channels: Int(dsdState.sourceChannels), doP: dopPort != nil)
        if audioInfo != info { audioInfo = info }
    }
    private func handleFailure(_ item: AVPlayerItem, url: URL, token: UUID, retryLocal: Bool, retryPrepared: Bool) {
        guard generation == token, audio.currentItem === item else { return }
        stopTrackCrossfade()
        if url.isFileURL && retryLocal && current?.source != "offline" {
            let position = elapsed
            // Detach first: status KVO and end-failure notifications can both fire.
            itemObservation = nil; audio.pause(); audio.replaceCurrentItem(with: nil)
            loading = true; playing = false; status = "本地音频失效，正在重新获取…"
            load?.cancel()
            // Re-resolve once without reading, removing or rewriting local files.
            load = nil
            start(useLocal: false, resumeAt: position, allowCacheWrites: false)
        } else if retryPrepared {
            let position = elapsed
            itemObservation = nil; audio.pause(); audio.replaceCurrentItem(with: nil)
            start(useLocal: false, resumeAt: position)
        } else {
            playbackFailed = true; loading = false; playing = false; status = item.error?.localizedDescription ?? "音频格式无法播放"; store?.message = status
            wantsPlayback = false; transition.finish(token); updateNowPlaying()
            publishResolution(ResolutionNotice(phase: .failure, detail: status))
        }
    }
    func toggle() { playing ? pause() : resume() }
    func reloadQuality() { start(useLocal: false, resumeAt: elapsed) }

    @discardableResult
    private func requestDSDPCMRate(_ session: AVAudioSession, beforeReactivation: Bool = false) -> Bool {
        let useUSB = dsdPCMTarget > 0 && externalPlaybackBeforeTelevision == nil && USBAudioOutput.port(in: session) != nil
        usbOutput.configure(rate: useUSB ? Double(dsdPCMTarget) : nil, generation: generation,
                            session: session, force: true, beforeReactivation: beforeReactivation)
        return useUSB
    }

    private func activateAudioSession(configurePCM: Bool = false, resumeDSDPCM: Bool = false) throws {
        let session = AVAudioSession.sharedInstance()
        do {
            // Long-form playback already supports AirPlay. Explicit allowAirPlay is
            // a playAndRecord option and fails with OSStatus -50 on physical devices.
            // Screen Mirroring owns the picture and audio route while the TV
            // view is visible. Do not reselect the shared audio-only output.
            let policy: AVAudioSession.RouteSharingPolicy = externalPlaybackBeforeTelevision == nil ? .longFormAudio : .default
            if session.category != .playback || session.mode != .default || session.routeSharingPolicy != policy
                || (resumeDSDPCM && session.categoryOptions.contains(.mixWithOthers)) {
                try session.setCategory(.playback, mode: .default, policy: policy)
            }
            if resumeDSDPCM { requestDSDPCMRate(session, beforeReactivation: true) }
            if configurePCM, dsd == nil {
                let rate = externalPlaybackBeforeTelevision == nil ? pcmTrackRate : nil
                usbOutput.configure(rate: rate, generation: generation, session: session, beforeReactivation: true)
            }
            do {
                try session.setActive(true)
            } catch {
                guard configurePCM, dsd == nil,
                      usbOutput.fallBackToSystemRate(for: generation, session: session) else { throw error }
                try session.setActive(true)
            }
            if dsd != nil && dopPort == nil && !resumeDSDPCM {
                requestDSDPCMRate(session)
            }
            refreshAudioOutput()
        } catch {
            let failure = error as NSError
            throw AppFailure.message("初始化音频会话失败：\(failure.localizedDescription) [\(failure.domain)/\(failure.code)]")
        }
    }
    func prepareAirPlayRoutePicker() {
        guard let current, dlna.current == nil else { return }
        // The system picker can open while the local PCM tap is rendering.
        // Leave the audio session and player route alone until a route changes.
        if externalMetadata.artwork == nil { prepareArtwork(for: current, token: generation) }
    }
    func refreshAirPlayRoute() {
        refreshAudioOutput(); updateExternalMetadata(); updateNowPlaying()
    }
    func beginTelevisionPresentation() {
        guard externalPlaybackBeforeTelevision == nil else { return }
        stopTrackCrossfade()
        externalPlaybackBeforeTelevision = (audio.allowsExternalPlayback, audio.usesExternalPlaybackWhileExternalScreenIsActive, AVAudioSession.sharedInstance().routeSharingPolicy)
        // Render our own picture through system screen mirroring. AVPlayer's
        // external video presentation can otherwise cover it with an audio-only
        // receiver screen. The AVAudioSession still routes audio to AirPlay.
        audio.usesExternalPlaybackWhileExternalScreenIsActive = false
        audio.allowsExternalPlayback = false
        do { try activateAudioSession() }
        catch { store?.message = error.localizedDescription }
    }
    func endTelevisionPresentation() {
        guard let previous = externalPlaybackBeforeTelevision else { return }
        externalPlaybackBeforeTelevision = nil
        audio.usesExternalPlaybackWhileExternalScreenIsActive = previous.whileMirroring
        audio.allowsExternalPlayback = previous.allowed
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, policy: previous.policy)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch { store?.message = error.localizedDescription }
        refreshAirPlayRoute()
    }
    private func refreshAudioOutput() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let name = outputs.map(\.portName).joined(separator: "、")
        let wireless = outputs.contains { $0.portType == .airPlay }
        if audioOutputName != (name.isEmpty ? "本机" : name) { audioOutputName = name.isEmpty ? "本机" : name }
        if airPlayActive != wireless { airPlayActive = wireless }
    }
    func audioChain(info suppliedInfo: AudioStreamInfo? = nil) -> PlaybackAudioDetails? {
        guard let current else { return nil }
        typealias Details = PlaybackAudioDetails
        func pcmFormatName(_ format: String) -> String {
            switch format {
            case "float", "floatp": return "32 位浮点 PCM"
            case "double", "doublep": return "64 位浮点 PCM"
            case "s16", "s16p": return "16 位整数 PCM"
            case "s24", "s24p": return "24 位整数 PCM"
            case "s32", "s32p": return "32 位整数 PCM"
            case "dop24": return "24 位 DoP 载波"
            case "": return "PCM 格式未取得"
            default: return "PCM · " + format
            }
        }
        let raw = current.raw, info = suppliedInfo ?? audioInfo
        let isDSD = dsd != nil || DSDAudioFormat.matches(current) || info.format.hasPrefix("DSD")
        let original = audioContext.originalRequest || current.source == "offline"
        let suppliedFormat = raw.string("suffix", "extension", "format").uppercased()
        let sourceFormat = suppliedFormat.isEmpty && original ? info.format : suppliedFormat
        let suppliedRate = Details.positive(raw.string("samplingRate", "sampleRate"))
        let sourceRate = suppliedRate > 0 ? suppliedRate : original ? info.sampleRate : 0
        let suppliedDepth = Int(raw.string("bitDepth")) ?? 0
        let sourceDepth = suppliedDepth > 0 ? suppliedDepth : info.format.hasPrefix("DSD") ? 1 : original ? info.bitDepth : 0
        let suppliedBytes = Details.bytes(raw)
        let sourceBytes = suppliedBytes > 0 ? suppliedBytes : original ? info.fileBytes : 0
        let source = Details.joined(sourceFormat, Details.frequency(sourceRate), sourceDepth > 0 ? "\(sourceDepth) 位" : "", Details.size(sourceBytes))
        var delivery = ""
        if audioContext.local { delivery = Details.joined(current.source == "library" ? "Navidrome" : current.source == "offline" ? "本机文件" : Platform(rawValue: current.source)?.title ?? "", audioContext.source) }
        else if current.source == "library" {
            delivery = audioContext.source.isEmpty ? "Navidrome · 等待音频地址" : audioContext.originalRequest ? "Navidrome · 请求原文件" : "Navidrome · 请求服务器转码"
        } else { delivery = audioContext.source.isEmpty ? Platform(rawValue: current.source)?.title ?? "等待音频地址" : audioContext.source }
        let received = Details.joined(delivery, audioContext.hls ? "HLS 流式" : "", info.format.isEmpty ? "" : info.sourceText,
                                      Details.size(max(info.fileBytes, audioContext.receivedBytes)))
        let pcm = YLReadPCMFormat()
        let usesTap = usesLocalAVPlayer && dopPort == nil && !recoveredOutput &&
            activeItem?.audioMix != nil && pcm.sampleRate > 0 && pcm.channels > 0
        let appPCM = usesTap ? Details.joined(Details.frequency(pcm.sampleRate), "32 位浮点", "\(pcm.channels) 声道") : ""
        var decoded = "未取得"
        if dlna.current != nil { decoded = "由 DLNA 接收设备解码，本机未取得 PCM" }
        else if dopPort != nil {
            decoded = "原始 DSD 位流 · DoP 封装"
        } else if dsd != nil {
            let decoder = dsd is DSDPCMOutput ? "FFmpeg" : "libmpv"
            decoded = Details.joined(decoder, "DSD 解码 PCM", pcmFormatName(dsdState.decodedPCMFormat),
                                     Details.frequency(dsdState.decodedPCMSampleRate),
                                     dsdState.sourceChannels > 0 ? "\(Int(dsdState.sourceChannels)) 声道" : "")
        } else if isDSD {
            decoded = "DSD 解码 PCM 未取得"
        } else if usesTap {
            // This is the actual float32 PCM delivered to our AVPlayer tap,
            // independent of the compressed source or the device's DAC format.
            decoded = Details.joined("AVFoundation", "解码 PCM", "32 位浮点",
                                     Details.frequency(pcm.sampleRate), "\(pcm.channels) 声道")
        } else if !info.format.isEmpty {
            decoded = "AVFoundation · 解码 PCM 未取得"
        }
        var processing = ""
        if dlna.current != nil { processing = "投送播放 · 本机音效旁路" }
        else if recoveredOutput { processing = "本曲音频处理输出已恢复为系统原声播放" }
        else if dopPort != nil { processing = "DoP · 旁路 EQ、重采样和数字增益" }
        else if dsd != nil { processing = "DSD 转 PCM · 原声输出" }
        else if isDSD { processing = "等待 DSD 输出" }
        else if !usesTap { processing = "当前路径未取得可处理的 PCM · 本机音效未报告" }
        else {
            let effects = AudioEffects.shared, config = effects.config
            if !config.enabled { processing = "原声播放（保留音效设置）" }
            else {
                var parts: [String] = []
                let bands = config.bands.filter { $0.enabled && ($0.gain != 0 || $0.type == .lowPass || $0.type == .highPass) }
                let equalized = config.parametric ? !bands.isEmpty : config.gains.contains { $0 != 0 }
                if equalized {
                    let preset = config.parametric ? "" : AudioEffects.presets.first { $0.1 == config.gains }?.0 ?? ""
                    parts.append(Details.joined(config.parametric ? "参数均衡器" : "图形均衡器", "全局", preset))
                }
                let gain = effects.replayDB
                if config.preamp + gain != 0 { parts.append(String(format: "实际前级 %+.1f dB", config.preamp + gain)) }
                if config.replayGain != "off" {
                    parts.append(effects.replayGainValue.map { String(format: "ReplayGain %+.1f dB", $0) }
                        ?? "ReplayGain 无对应标签")
                }
                if config.room != "关闭", config.wet > 0 || config.dry != 1 { parts.append("混响 · " + config.room) }
                if config.pitch != 0 { parts.append(String(format: "音调 %.2f×", pow(2, Double(config.pitch) / 12))) }
                if config.surround > 0 { parts.append("立体声环绕") }
                if config.peakProtection && (equalized || config.preamp + gain != 0) {
                    parts.append("峰值保护 −1 dBFS")
                    let reduction = YLReadGainReduction()
                    if reduction >= 0.1 { parts.append(String(format: "当前衰减 %.1f dB", reduction)) }
                }
                processing = parts.isEmpty ? "原声播放" : parts.joined(separator: " · ")
            }
        }
        if dlna.current == nil, dopPort == nil, speed != 1 {
            processing = Details.joined(processing, String(format: "倍速 %g×", speed))
        }
        if usesTap { processing = Details.frequency(pcm.sampleRate) + " · 32 位浮点 PCM 缓冲\n" + processing }
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute.outputs
        let usesPCMQueue = dsd is DSDPCMOutput
        let wireless = route.contains { $0.portType == .airPlay }
        let usbPort = USBAudioOutput.port(in: session)
        let sessionRate = Details.frequency(session.sampleRate)
        let outputChannels = session.outputNumberOfChannels
        let sessionFormat = Details.joined(sessionRate, outputChannels > 0 ? "\(outputChannels) 声道" : "")
        let device = route.map { port in
            switch port.portType {
            case .builtInSpeaker: return "本机扬声器"
            case .builtInReceiver: return "听筒"
            case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: return Details.joined("蓝牙", port.portName)
            case .headphones: return Details.joined("有线耳机", port.portName)
            case .usbAudio: return Details.joined("USB 音频", port.portName)
            case .airPlay: return Details.joined("AirPlay", port.portName)
            default: return port.portName
            }
        }.joined(separator: "、")
        let outputDriver: String
        var outputNotes: [String] = []
        var deviceNotes: [String] = []
        if let receiver = dlna.current {
            outputDriver = "DLNA"
            outputNotes.append("转发当前音频")
            deviceNotes = [Details.joined("DLNA", receiver.name), "接收设备最终格式未取得"]
        } else {
            if dopPort != nil { outputDriver = "USB DoP · AudioQueue" }
            else if dsd != nil { outputDriver = usesPCMQueue ? "FFmpeg · AudioQueue" : "libmpv · AudioUnit" }
            else { outputDriver = isDSD ? "DSD 输出未建立" : "AVPlayer" }
            if dsd != nil, dsdState.pcmSampleRate > 0 {
                outputNotes.append(Details.joined("驱动输入", Details.frequency(dsdState.pcmSampleRate),
                    pcmFormatName(dsdState.pcmFormat), dsdState.pcmChannels > 0 ? "\(Int(dsdState.pcmChannels)) 声道" : ""))
            } else if usesTap {
                outputNotes.append(Details.joined("应用 PCM", appPCM))
            }
            if dopPort != nil, dsdState.dopIdle { outputNotes.append("暂停保留载波") }
            if let dsdPCMDriverFallback { outputNotes.append(dsdPCMDriverFallback + " · 已切换到 AudioUnit") }
            if !wireless, !route.isEmpty, session.sampleRate > 0, session.ioBufferDuration > 0 {
                let frames = session.sampleRate * session.ioBufferDuration
                outputNotes.append(String(format: "系统 I/O 缓冲 · %.1f ms · %.0f 帧", session.ioBufferDuration * 1000, frames))
            }
            deviceNotes = [device.isEmpty ? "当前路由未取得" : device]
            if usesTap { deviceNotes.append(Details.joined("应用端 PCM", appPCM)) }
            if !route.isEmpty, !sessionFormat.isEmpty { deviceNotes.append("系统会话 · " + sessionFormat) }
            if dopPort != nil { deviceNotes.append("DAC 锁定状态未取得") }
            else if !route.isEmpty { deviceNotes.append("设备端最终格式未取得 · 位深未报告") }
            else { deviceNotes.append("设备端最终格式未取得") }
            if dopPort == nil, dsd == nil || dsdPCMTarget > 0,
               let followRate = usbOutput.summary(for: generation, session: session, force: dsdPCMTarget > 0) {
                deviceNotes.append(followRate)
            }
        }
        var rows: [Details.Row] = [.init(title: "音轨", value: [source, received].filter { !$0.isEmpty }.joined(separator: "\n")),
                                  .init(title: "解码器", value: decoded)]
        if dlna.current == nil, dopPort == nil, USBAudioOutput.allowsDoP {
            let reason: String
            if !isDSD { reason = "当前为 PCM 音轨，DoP 用于封装 DSD" }
            else if !dopMessage.isEmpty { reason = dopMessage }
            else { reason = loading ? "正在准备输出" : "请重新打开本曲以应用 DoP 设置" }
            rows.append(.init(title: "DoP 状态", value: reason))
        }
        if dlna.current != nil {
            rows.append(.init(title: "重采样", value: "由接收设备处理，本机未取得"))
        } else if dopPort != nil {
            rows.append(.init(title: "重采样", value: "DoP 保留原始 DSD 位流"))
        } else if dsd != nil {
            let from = Details.frequency(dsdState.decodedPCMSampleRate)
            let to = Details.frequency(dsdState.pcmSampleRate)
            let conversion = from.isEmpty || to.isEmpty || from == to ? "" : "\(from) → \(to)"
            let resampler = usesPCMQueue ? "SwR · Float64 · 截止 97%" : "libmpv"
            let fallback = dsdPCMFallbackFrom.map { "AudioUnit 未能打开 " + Details.frequency(Double($0)) + "，已降档" } ?? ""
            rows.append(.init(title: "重采样", value: Details.joined(resampler + " · DSD 转 PCM", fallback,
                dsdPCMTarget > 0 ? "目标 " + Details.frequency(Double(dsdPCMTarget)) : "", conversion)))
        } else if usesTap {
            let processingRate = Details.frequency(pcm.sampleRate)
            let deliveredRate = pcmTrackRate ?? info.sampleRate
            let appRate: String
            if deliveredRate <= 0 { appRate = "应用处理 PCM · " + processingRate }
            else if abs(deliveredRate - pcm.sampleRate) < 0.5 { appRate = "应用内保持音频流采样率 · " + processingRate }
            else { appRate = "音频流 → 解码 PCM · " + Details.frequency(deliveredRate) + " → " + processingRate }
            let systemRate: String
            if route.isEmpty || sessionRate.isEmpty { systemRate = "系统会话采样率未取得" }
            else if abs(pcm.sampleRate - session.sampleRate) < 0.5 { systemRate = "系统会话采样率一致 · " + sessionRate }
            else { systemRate = "应用 PCM → 系统会话 · " + processingRate + " → " + sessionRate }
            rows.append(.init(title: "重采样", value: [appRate, systemRate].joined(separator: "\n")))
        } else {
            rows.append(.init(title: "重采样", value: "当前路径的重采样状态未报告"))
        }
        rows.append(.init(title: "信号处理", value: processing))
        if dlna.current == nil {
            rows.append(.init(title: "音量控制", value: Details.joined("iOS 系统音量",
                "\(Int((session.outputVolume * 100).rounded()))%",
                usbPort == nil ? "" : "DAC 硬件控制由当前路由决定")))
        }
        let transitionStatus: String?
        if current.kind != "song" { transitionStatus = nil }
        else if crossfade?.isFading == true { transitionStatus = "交叉淡入淡出 · 进行中" }
        else if TrackCrossfade.enabled || TrackCrossfade.gaplessEnabled {
            let enabled = Details.joined(TrackCrossfade.gaplessEnabled ? "无缝播放" : "",
                                         TrackCrossfade.enabled ? "交叉淡入淡出" : "")
            transitionStatus = Details.joined(enabled, canPrepareTransition ? "已开启" : "已开启 · 当前未应用")
        } else { transitionStatus = "歌曲切换 · 已关闭" }
        rows.append(.init(title: "输出", value: ([outputDriver] + outputNotes).joined(separator: "\n")))
        rows.append(.init(title: "输出设备", value: deviceNotes.joined(separator: "\n")))
        if playbackFailed { rows.append(.init(title: "播放失败", value: status)) }
        else if loading { rows.append(.init(title: "播放状态", value: "正在缓冲…")) }
        return Details(title: current.title, rows: rows, transitionStatus: transitionStatus,
                       canAdjustEffects: current.kind == "song" && !isDSD)
    }
    private func audioRouteChanged(reason: UInt?, previous: AVAudioSessionRouteDescription?) {
        refreshAudioOutput()
        if !canPrepareTransition { stopTrackCrossfade() }
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs
        let returnedToPhone = outputs.contains { $0.portType == .builtInSpeaker || $0.portType == .builtInReceiver }
        let personalPorts: [AVAudioSession.Port] = [.headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .usbAudio]
        let lostPersonalRoute = previous?.outputs.contains {
            personalPorts.contains($0.portType) || ($0.portType == .airPlay && externalPlaybackBeforeTelevision == nil)
        } == true
        // Replacing one external route with AirPlay is not unplugging headphones.
        if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
           dlna.current == nil, returnedToPhone, lostPersonalRoute,
           UserDefaults.standard.object(forKey: "player-pause-on-unplug") as? Bool ?? true { pause() }
        (dsd as? DSDDoPOutput)?.routeChanged()
        usbOutput.routeChanged(session)
        if dsd != nil && dopPort == nil { requestDSDPCMRate(session) }
        else if usesLocalAVPlayer, wantsPlayback, !interrupted, externalPlaybackBeforeTelevision == nil,
                let previous, previous.outputs.map(\.uid) != outputs.map(\.uid) {
            usbOutput.configure(rate: pcmTrackRate, generation: generation, session: session)
        }
        refreshAirPlayRoute()
    }
    private func updateExternalMetadata() {
        guard let current, dlna.current == nil, let activeItem, audio.currentItem === activeItem else { return }
        activeItem.externalMetadata = externalMetadata.items(for: current)
    }
    private func prepareArtwork(for item: MediaItem, token: UUID) {
        guard artworkTask == nil, let url = store?.artwork(item) else { return }
        if let image = ArtworkCache.shared.memoryImage(url) { externalMetadata.setArtwork(image, jpeg: nil) }
        artworkTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == token { self.artworkTask = nil } }
            guard let image = await ArtworkCache.shared.image(url), !Task.isCancelled, self.generation == token else { return }
            let jpeg = await Task.detached(priority: .utility) { image.jpegData(compressionQuality: 0.85) }.value
            guard !Task.isCancelled, self.generation == token else { return }
            self.externalMetadata.setArtwork(image, jpeg: jpeg)
            self.updateExternalMetadata(); self.updateNowPlaying()
        }
    }
    func resume() {
        guard current != nil else { return }
        wantsPlayback = true; interrupted = false; wasPlayingBeforeInterruption = false
        if let receiver = dlna.current { playbackFailed = false; playing = true; Task { _ = try? await dlna.soap(receiver, action: "Play", values: [("Speed", "1")]) }; return }
        beginTransition(generation)
        if let dsd {
            do {
                // AudioUnit has finished configuring the shared session at
                // this point. Reapply the USB rate before unpausing PCM.
                let reapplyUSBRate = dopPort == nil && dsdPCMNeedsReactivation && !loading
                try activateAudioSession(resumeDSDPCM: reapplyUSBRate)
                if reapplyUSBRate { dsdPCMNeedsReactivation = false }
                dsd.rate(speed); dsd.resume(); playbackFailed = false; playing = true
                if !loading { transition.finish(generation) }
                updateNowPlaying()
            }
            catch { wantsPlayback = false; transition.finish(); playbackFailed = true; playing = false; loading = false; status = error.localizedDescription; store?.message = status; updateNowPlaying() }
            return
        }
        guard let item = activeItem, item === audio.currentItem else {
            if loading { playing = true; return }
            if let current { let position = recoveryPosition.flatMap { $0.id == current.id ? $0.seconds : nil }; start(resumeAt: position) }
            return
        }
        if item.status == .failed { start(); return }
        playing = true
        requestAVPlayback()
    }
    func pause() { wantsPlayback = false; wasPlayingBeforeInterruption = false; startupPosition = nil; stopTrackCrossfade(); transition.finish(); renderWatch.reset(); dsd?.pause(); audio.pause(); if let receiver = dlna.current { Task { _ = try? await dlna.soap(receiver, action: "Pause") } }; playing = false; saveProgress(); updateNowPlaying() }
    func seek(_ seconds: Double) {
        guard seconds.isFinite else { return }
        startupPosition = nil
        stopTrackCrossfade()
        let target = max(0, duration > 0 ? min(duration, seconds) : seconds)
        let id = UUID()
        renderWatch.reset()
        let receiver = dlna.current
        pendingSeek = (id, target, ProcessInfo.processInfo.systemUptime + (receiver == nil ? 3 : 6),
                       receiver == nil && dsd == nil)
        progress.beginSeek()
        elapsed = target
        updateBufferedRange()
        if let receiver {
            let value = Int(target)
            Task {
                _ = try? await dlna.soap(receiver, action: "Seek", values: [
                    ("Unit", "REL_TIME"), ("Target", String(format: "%02d:%02d:%02d", value / 3600, value / 60 % 60, value % 60))
                ])
            }
        } else if let dsd {
            dsd.seek(target)
        } else {
            audio.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                       toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                Task { @MainActor in
                    guard finished, let self, self.pendingSeek?.id == id else { return }
                    self.acceptPlaybackPosition(self.audio.currentTime().seconds, seekFinished: true)
                    self.updateBufferedRange()
                }
            }
        }
        updateNowPlaying()
    }
    private func clearPendingSeek() {
        pendingSeek = nil
        progress.cancelSeek()
    }
    private func acceptPlaybackPosition(_ seconds: Double, seekFinished: Bool = false) {
        guard seconds.isFinite else { return }
        let position = max(0, seconds)
        if let pendingSeek {
            let tolerance = dlna.current == nil ? 0.35 : 2.0
            let reached = !pendingSeek.awaitsCompletion && abs(seconds - pendingSeek.target) <= tolerance
            guard seekFinished || reached || ProcessInfo.processInfo.systemUptime >= pendingSeek.deadline else { return }
            self.pendingSeek = nil
            progress.confirmSeek(at: position)
            updateNowPlaying()
            return
        }
        if elapsed != position { elapsed = position }
    }
    func cast(to device: DLNADevice) async {
        guard let current, let store else { return }
        do {
            let token = generation
            let local = try await store.externalMusicFile(current, useDownloads: true)
            let resolved: ResolvedAudio
            if let local { resolved = (local.url, [:], "本机文件") }
            else { resolved = try await store.resolve(current) }
            let (url, headers, source) = resolved
            try Task.checkCancellation(); guard generation == token else { return }
            try await dlna.cast(current, resolved: url, headers: headers, to: device)
            guard generation == token else { return }
            localMusicAccess = local?.access
            stopTrackCrossfade()
            audioInfoTask?.cancel(); cacheTask?.cancel()
            clearStartupWork()
            audioContext = PlaybackAudioContext(url: url, source: source, receivedBytes: 0)
            audioInfo = AudioStreamInfo(fileBytes: audioContext.receivedBytes)
            dsd?.stop(); dsd = nil; dopPort = nil; dopMessage = ""; dsdPCMTarget = 0
            audio.pause(); casting = true; playing = true; status = "DLNA · " + device.name
            usbOutput.restore(AVAudioSession.sharedInstance())
            activeItem = nil; buffered = 0; transition.finish()
            YLResetWaveform(); AudioEffects.shared.path("DLNA 由接收设备播放，本机音效旁路")
            updateNowPlaying()
        }
        catch { store.message = error.localizedDescription }
    }
    func stopCasting() async { let position = elapsed; await dlna.stop(); casting = false; start(resumeAt: position) }
    func next(manual: Bool = true) {
        let reserved = nextPreparation.flatMap { $0.context == preparationContext ? $0.index : nil }
        guard let next = reserved ?? mode.nextIndex(current: index, count: queueState.entries.count, manual: manual) else { pause(); return }
        let prepared = takePreparation(at: next)
        saveProgress(); index = next; start(prepared: prepared)
    }
    func previous(restartCurrent: Bool = true) {
        if restartCurrent && elapsed > 3 { seek(0); return }
        let count = queueState.entries.count
        guard count > 0 else { return }
        saveProgress(); index = (index - 1 + count) % count; start()
    }
    func insertNext(_ item: MediaItem) {
        if queueState.entries.isEmpty { play([item]); return }
        preparationQueueID = UUID()
        cancelPreparation()
        queueState.entries.insert(QueueEntry(item: item), at: min(index + 1, queueState.entries.count))
        saveMusicQueue()
        updateNowPlaying()
    }
    func remove(_ position: Int) {
        guard queueState.entries.indices.contains(position) else { return }
        let removesCurrent = position == index
        if removesCurrent { pause() }
        var remaining = queueState
        remaining.entries.remove(at: position)
        remaining.index = remaining.entries.isEmpty ? 0 : min(index - (position < index ? 1 : 0), remaining.entries.count - 1)
        preparationQueueID = UUID()
        cancelPreparation()
        queueState = remaining
        if !removesCurrent { saveMusicQueue(); updateNowPlaying(); return }
        if !remaining.entries.isEmpty { start(); return }
        clearPendingSeek(); progress.setScrubPosition(nil)
        load?.cancel(); lyricsTask?.cancel(); artworkTask?.cancel(); audioInfoTask?.cancel(); cacheTask?.cancel(); cancelPreparation(); bookResumeTask?.cancel(); generation = UUID(); itemObservation = nil
        clearStartupWork()
        audioInfo = AudioStreamInfo(); notices.clear(); resolutionSucceeded = false
        activeItem = nil; wantsPlayback = false; transition.finish(); renderWatch.reset()
        audioContext = PlaybackAudioContext()
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver); self.failureObserver = nil }
        dsd?.stop(); dsd = nil; dsdState = DSDAudioBackend.State()
        dopPort = nil; dopMessage = ""; dsdPCMTarget = 0; analysisURL = nil
        audio.replaceCurrentItem(with: nil); index = 0; playbackFailed = false; loading = false; elapsed = 0; duration = 0; buffered = 0; lyrics = []; lyricText = ""; status = "选择一首喜欢的音乐"
        localMusicAccess = nil
        pcmTrackRate = nil; usbOutput.restore(AVAudioSession.sharedInstance())
        YLResetWaveform(); AudioEffects.shared.bind(nil, path: "音效将在音乐播放时应用")
        externalMetadata = ExternalPlaybackMetadata()
        updateNowPlaying()
    }
    func setSleep(_ minutes: Int?) { sleepUntil = minutes.map { Date().addingTimeInterval(Double($0 * 60)) }; sleepAfterCurrent = false }
    private func update(_ time: CMTime) {
        if let receiver = dlna.current {
            if let deadline = sleepUntil, Date() >= deadline { pause(); sleepUntil = nil }
            if !remotePolling && Date().timeIntervalSince(lastRemotePoll) >= 2 {
                remotePolling = true; lastRemotePoll = Date()
                let token = generation
                Task { defer { remotePolling = false }
                    if let xml = try? await dlna.soap(receiver, action: "GetPositionInfo"), generation == token, casting {
                        acceptPlaybackPosition(DLNA.seconds(DLNA.xmlValue(xml, tag: "RelTime")))
                        duration = DLNA.seconds(DLNA.xmlValue(xml, tag: "TrackDuration")); saveProgress(); updateNowPlaying(force: false)
                    }
                    if playing, let xml = try? await dlna.soap(receiver, action: "GetTransportInfo"), generation == token, casting,
                       DLNA.xmlValue(xml, tag: "CurrentTransportState") == "STOPPED", duration > 0, elapsed >= duration - 2 {
                        if sleepAfterCurrent { playing = false; sleepAfterCurrent = false } else { next(manual: false) }
                    }
                }
            }; return
        }
        if promoteQueuedTrack() { return }
        if activeItem == nil && dsd == nil { return }
        if dsd == nil && activeItem !== audio.currentItem { return }
        acceptPlaybackPosition(time.seconds)
        if dsd != nil {
            if dsdState.duration > 0, duration != dsdState.duration { duration = dsdState.duration }
            updateDSDInformation()
        } else if let value = audio.currentItem?.duration.seconds, value.isFinite, duration != max(0, value) { duration = max(0, value) }
        updateBufferedRange()
        runStartupWork()
        if queuedTrack != nil && !canPrepareTransition { stopTrackCrossfade() }
        if let deadline = sleepUntil, Date() >= deadline { pause(); sleepUntil = nil }
        if Int(elapsed) % 5 == 0 && lastSavedSecond != Int(elapsed) { saveProgress(); lastSavedSecond = Int(elapsed) }
        checkAudioRender(); prepareNextIfNeeded(); updateNowPlaying(force: false)
    }
    private func updateBufferedRange() {
        guard dlna.current == nil, !playbackFailed, elapsed.isFinite, duration.isFinite, duration > 0 else {
            progress.setBufferedRange(0...0)
            return
        }
        let readyLocal = audioContext.local && (activeItem?.status == .readyToPlay || (dsd != nil && !loading))
        if hasCompleteCache || readyLocal {
            progress.setBufferedRange(0...duration)
            return
        }
        let position = min(duration, max(0, elapsed))
        if dsd != nil {
            let end = dsdState.buffered
            let start = dsdState.position
            let coversPosition = start.isFinite && end.isFinite && start <= position + 0.15 && end >= position
            progress.setBufferedRange(coversPosition ? position...min(duration, end) : 0...0)
            return
        }
        guard let item = activeItem, item === audio.currentItem else {
            progress.setBufferedRange(0...0)
            return
        }
        // After a seek, AVPlayer can still report separate ranges near the old
        // position. Only join adjacent ranges covering the current playhead.
        let ranges: [ClosedRange<Double>] = item.loadedTimeRanges.compactMap { value in
            let range = value.timeRangeValue
            let start = max(0, range.start.seconds), end = min(duration, range.end.seconds)
            guard range.start.seconds.isFinite, range.end.seconds.isFinite, start < end else { return nil }
            return start...end
        }.sorted { $0.lowerBound < $1.lowerBound }
        var available: ClosedRange<Double>?
        for range in ranges {
            if let current = available {
                guard range.lowerBound <= current.upperBound + 0.05 else { break }
                available = current.lowerBound...max(current.upperBound, range.upperBound)
            } else if range.lowerBound <= position + 0.15, range.upperBound >= position {
                available = range
            }
        }
        progress.setBufferedRange(available ?? 0...0)
    }
    private func saveBookRate() { if let current, current.kind == "episode" { UserDefaults.standard.set(speed, forKey: "speed:" + current.raw.string("_book")) } }
    private func saveMusicQueue() {
        guard let current, current.kind == "song" else { return }
        let saved = MusicResume(songs: queue, index: index, mode: mode)
        musicResume = saved
        if recentSong != current { recentSong = current }
        saveProgress(music: saved)
    }
    func saveProgress() { saveProgress(music: nil) }
    private func saveProgress(music: MusicResume?) {
        guard let current, elapsed.isFinite else { return }
        let id = current.id
        rememberedProgress[id] = elapsed
        historyWriter.save(id: id, position: elapsed, music: music)
    }
    private func updateNowPlaying(force: Bool = true) {
        guard let current else {
            if nowPlayingGeneration != nil { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil }
            nowPlayingGeneration = nil; nowPlayingBase = [:]; nowPlayingAnchor = nil
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let actualRate: Float
        if pendingSeek != nil { actualRate = 0 }
        else if dsd != nil || dlna.current != nil { actualRate = playing && !loading ? speed : 0 }
        else { actualRate = audio.timeControlStatus == .playing && activeItem != nil && wantsPlayback && !interrupted ? audio.rate : 0 }
        if !force, nowPlayingGeneration == generation, let anchor = nowPlayingAnchor,
           anchor.duration == duration, anchor.rate == actualRate {
            let expected = anchor.elapsed + (now - anchor.time) * Double(anchor.rate)
            if now - anchor.time < 8 || abs(expected - elapsed) < 0.75 { return }
        }
        if nowPlayingGeneration != generation {
            nowPlayingGeneration = generation
            nowPlayingBase = [
                MPMediaItemPropertyTitle: current.title,
                MPMediaItemPropertyArtist: current.subtitle,
                MPMediaItemPropertyAlbumTitle: current.kind == "episode" ? current.subtitle : current.raw.string("albumName", "album"),
                MPNowPlayingInfoPropertyExternalContentIdentifier: current.id,
                MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
                MPMediaItemPropertyPlaybackDuration: current.duration
            ]
        }
        var info = nowPlayingBase
        if let artwork = externalMetadata.artwork { info[MPMediaItemPropertyArtwork] = artwork }
        info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = index
        info[MPNowPlayingInfoPropertyPlaybackQueueCount] = queueState.entries.count
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = speed
        info[MPNowPlayingInfoPropertyPlaybackRate] = actualRate
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        nowPlayingAnchor = (now, elapsed, duration, actualRate)
    }
}
