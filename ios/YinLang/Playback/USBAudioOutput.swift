import AVFoundation
import CoreMedia

/// Requests a playback sample rate. iOS still chooses the actual session format.
struct USBAudioOutput {
    static let followRateKey = "music-usb-follow-track-rate"
    static let dopKey = "music-usb-dop"
    static let dsdPCMRateKey = "music-dsd-pcm-rate"
    static let followsTrackRateByDefault = true
    static var followsTrackRate: Bool {
        UserDefaults.standard.object(forKey: followRateKey) as? Bool ?? followsTrackRateByDefault
    }
    static var allowsDoP: Bool { UserDefaults.standard.bool(forKey: dopKey) }
    static let dsdPCMRates = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    static var dsdPCMRate: Int {
        let stored = UserDefaults.standard.integer(forKey: dsdPCMRateKey)
        return dsdPCMRates.contains(stored) ? stored : 88_200
    }

    private struct Request {
        let generation: UUID
        let portID: String
        let rate: Double
        let accepted: Bool
    }

    private struct Preference {
        let rate: Double
        let previousRouteRate: Double
        let portID: String
    }

    private var request: Request?
    private var previousPreference: Preference?

    static func isNK1Ultra(_ port: AVAudioSessionPortDescription) -> Bool {
        port.portName.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare("NICEHCK NK1 Ultra") == .orderedSame
    }

    static func port(in session: AVAudioSession) -> AVAudioSessionPortDescription? {
        let outputs = session.currentRoute.outputs
        guard outputs.count == 1, let port = outputs.first else { return nil }
        if port.portType == .usbAudio { return port }
        // This USB-only accessory may be reported as a wired output. Accept
        // its model name for PCM, while DoP still requires a USB audio port.
        return isNK1Ultra(port) && [.headphones, .lineOut].contains(port.portType) ? port : nil
    }

    static func dopPort(in session: AVAudioSession) -> AVAudioSessionPortDescription? {
        guard let port = Self.port(in: session), port.portType == .usbAudio, !isNK1Ultra(port) else { return nil }
        return port
    }

    static func pcmPort(in session: AVAudioSession) -> AVAudioSessionPortDescription? {
        let outputs = session.currentRoute.outputs
        guard outputs.count == 1, let port = outputs.first else { return nil }
        switch port.portType {
        case .builtInSpeaker, .builtInReceiver, .headphones, .lineOut, .usbAudio, .bluetoothA2DP, .bluetoothLE:
            return port
        default:
            return nil
        }
    }

    static func sourceRate(of track: AVAssetTrack) async -> Double? {
        guard let formats = try? await track.load(.formatDescriptions), !formats.isEmpty else { return nil }
        let rates = formats.compactMap { description in
            CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee.mSampleRate
        }
        guard rates.count == formats.count, let rate = rates.first, rate.isFinite,
              (8_000...768_000).contains(rate), rates.allSatisfy({ $0 == rate }) else { return nil }
        return rate
    }

    mutating func configure(rate: Double?, generation: UUID, session: AVAudioSession,
                            force: Bool = false, beforeReactivation: Bool = false) {
        let port = force ? Self.port(in: session) : Self.pcmPort(in: session)
        guard Self.followsTrackRate || force, let port, let rate else {
            restore(session)
            return
        }
        if !(force && beforeReactivation), let request, request.generation == generation,
           request.portID == port.uid, request.rate == rate { return }

        let preferred = session.preferredSampleRate
        let activeRate = session.sampleRate
        let alreadyMatched = Self.matches(activeRate, rate)
        var accepted = true
        if !alreadyMatched || ((force || previousPreference != nil) && !Self.matches(preferred, rate)) {
            // This is used with a paused output. The caller activates the
            // session after making the request and then starts playback.
            if beforeReactivation && !alreadyMatched { try? session.setActive(false) }
            do {
                try session.setPreferredSampleRate(rate)
                if previousPreference == nil {
                    previousPreference = Preference(rate: preferred, previousRouteRate: activeRate, portID: port.uid)
                }
            } catch {
                accepted = false
                restore(session)
            }
        }
        request = Request(generation: generation, portID: port.uid, rate: rate, accepted: accepted)
    }

    mutating func routeChanged(_ session: AVAudioSession) {
        guard let port = Self.pcmPort(in: session) else {
            restore(session)
            return
        }
        if request?.portID != port.uid { request = nil }
    }

    mutating func continuePCMRequest(rate: Double?, generation: UUID, session: AVAudioSession) {
        guard let rate, let request, request.portID == Self.pcmPort(in: session)?.uid, request.rate == rate else { return }
        self.request = Request(generation: generation, portID: request.portID, rate: request.rate, accepted: request.accepted)
    }

    func hasPCMRequest(for generation: UUID, session: AVAudioSession) -> Bool {
        guard let request else { return false }
        return request.generation == generation && request.portID == Self.pcmPort(in: session)?.uid
    }

    mutating func fallBackToSystemRate(for generation: UUID, session: AVAudioSession) -> Bool {
        guard let request, request.generation == generation, request.accepted,
              previousPreference != nil else { return false }
        restore(session)
        self.request = Request(generation: generation, portID: request.portID, rate: request.rate, accepted: false)
        return true
    }

    mutating func invalidateRequest() { request = nil }

    mutating func restore(_ session: AVAudioSession) {
        invalidateRequest()
        guard let previousPreference else { return }
        do {
            try session.setPreferredSampleRate(previousPreference.rate)
            self.previousPreference = nil
        } catch {
            guard previousPreference.rate == 0 else { return }
            // Clearing the preference may be rejected. Try the previous rate
            // on the same route, or the rate of the newly selected route.
            let samePort = Self.pcmPort(in: session)?.uid == previousPreference.portID
            let rate = samePort ? previousPreference.previousRouteRate : session.sampleRate
            if rate.isFinite, rate > 0, (try? session.setPreferredSampleRate(rate)) != nil {
                self.previousPreference = nil
            }
        }
    }

    func summary(for generation: UUID, session: AVAudioSession, force: Bool = false) -> String? {
        let port = force ? Self.port(in: session) : Self.pcmPort(in: session)
        guard let port else { return nil }
        guard Self.followsTrackRate || force else { return "系统采样率" }
        guard let request, request.generation == generation, request.portID == port.uid else {
            return nil
        }
        let target = PlaybackAudioDetails.frequency(request.rate)
        let actual = PlaybackAudioDetails.frequency(session.sampleRate)
        if Self.matches(session.sampleRate, request.rate) { return "会话采样率已匹配 \(target)" }
        let actualLabel = actual.isEmpty ? "系统采样率待获取" : "会话 \(actual)"
        let targetLabel = request.accepted ? "已请求 \(target)，系统采用其他采样率" : "系统未接受 \(target)"
        return PlaybackAudioDetails.joined(targetLabel, actualLabel)
    }

    private static func matches(_ actual: Double, _ requested: Double) -> Bool {
        actual.isFinite && abs(actual - requested) < 1
    }
}
