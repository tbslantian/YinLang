import AVFoundation

@MainActor
struct TrackHandoff {
    let preparationID: UUID
    let target: Int
    let url: URL
    let headers: [String: String]
    let source: String
    let asset: AVURLAsset
    let track: AVAssetTrack
    let sampleRate: Double?
    let item: AVPlayerItem
    let player: AVPlayer
    let waveformSource: UInt64
    init(preparationID: UUID, target: Int, url: URL, headers: [String: String], source: String,
         asset: AVURLAsset, track: AVAssetTrack, sampleRate: Double?, queue: AVQueuePlayer?) {
        self.preparationID = preparationID
        self.target = target
        self.url = url
        self.headers = headers
        self.source = source
        self.asset = asset
        self.track = track
        self.sampleRate = sampleRate
        let waveformSource = YLNewWaveformSource()
        self.waveformSource = waveformSource
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .spectral
        YLAttachAudioEffectsForSource(item, track, waveformSource)
        self.item = item
        player = queue ?? AVQueuePlayer(items: [item])
    }
}

@MainActor
final class TrackCrossfade {
    nonisolated static let settingKey = "music-crossfade"
    nonisolated static let gaplessKey = "music-gapless"
    static let preparationLead: Double = 12
    static let maximumDuration: Double = 3

    let handoff: TrackHandoff
    private var item: AVPlayerItem { handoff.item }
    private var player: AVPlayer { handoff.player }
    private var length: Double = 0
    private var incomingStart = 0.0
    private(set) var playbackRequested = false
    private var prerollRequested = false
    private var prerollReady = false
    private var mix = 0.0
    private var lastMixAt = 0.0

    init(_ handoff: TrackHandoff) {
        self.handoff = handoff
        player.allowsExternalPlayback = false
        player.usesExternalPlaybackWhileExternalScreenIsActive = false
        player.automaticallyWaitsToMinimizeStalling = true
        player.actionAtItemEnd = .pause
        player.defaultRate = 1
        player.volume = 0
    }

    static var enabled: Bool { UserDefaults.standard.bool(forKey: settingKey) }
    static var gaplessEnabled: Bool { UserDefaults.standard.bool(forKey: gaplessKey) }

    static func supports(_ item: MediaItem) -> Bool {
        item.kind == "song" && (item.source == "library" || item.source == "offline") && !DSDAudioFormat.matches(item)
    }

    func advance(outgoing: AVPlayer, duration: Double, remaining: Double) -> Bool {
        guard item.status != .failed, player.status != .failed else { return false }
        let nextDuration = item.duration.seconds
        guard item.status == .readyToPlay, nextDuration.isFinite, nextDuration > 0 else { return true }
        if !prerollRequested, player.status == .readyToPlay {
            prerollRequested = true
            player.preroll(atRate: 1) { [weak self] ready in
                Task { @MainActor in self?.prerollReady = ready }
            }
        }
        if !playbackRequested {
            let overlap = min(Self.maximumDuration, duration / 2, nextDuration / 2)
            guard prerollReady, remaining >= 0.25, remaining <= overlap else { return true }
            playbackRequested = true
            player.play()
        }
        let position = player.currentTime().seconds
        guard player.timeControlStatus == .playing, position.isFinite, position > 0 else {
            setMix(toward: 0, outgoing: outgoing)
            length = 0
            return true
        }
        if length == 0 {
            length = max(0.12, remaining)
            incomingStart = position
        }
        let target = max(0, min(1, (length - remaining) / length, (position - incomingStart) / length))
        setMix(toward: target, outgoing: outgoing)
        return true
    }

    private func setMix(toward target: Double, outgoing: AVPlayer) {
        let now = ProcessInfo.processInfo.systemUptime
        let step = min(0.18, max(0.01, (now - lastMixAt) / 0.16))
        lastMixAt = now
        let next = mix + max(-step, min(step, target - mix))
        guard next != mix else { return }
        mix = next
        outgoing.volume = Float(cos(mix * .pi / 2))
        player.volume = Float(sin(mix * .pi / 2))
    }

    var isFading: Bool { length > 0 || mix > 0 }
    var readyForHandoff: Bool { item.status == .readyToPlay && player.status == .readyToPlay && (prerollReady || playbackRequested) }

    func holdWhileOutgoingBuffers(_ outgoing: AVPlayer) {
        guard playbackRequested else { return }
        setMix(toward: 0, outgoing: outgoing)
        if mix == 0 {
            player.pause()
            playbackRequested = false
            length = 0
        }
    }

    func stop() {
        player.cancelPendingPrerolls()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
}
