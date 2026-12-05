import UIKit

// Protect only the hand-off between audio items. Release as soon as audio
// actually starts; this is not a permanent background assertion.
@MainActor
final class PlaybackTransition {
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    private var generation: UUID?
    private var lease = UUID()
    func begin(_ token: UUID, expired: @escaping () -> Void) {
        if generation == token, identifier != .invalid { return }
        finish()
        generation = token; lease = UUID(); let currentLease = lease
        identifier = UIApplication.shared.beginBackgroundTask(withName: "Audio track handoff") { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == token, self.lease == currentLease else { return }
                self.finish(token); expired()
            }
        }
    }
    func finish(_ token: UUID? = nil) {
        if let token, generation != token { return }
        let value = identifier; identifier = .invalid; generation = nil
        if value != .invalid { UIApplication.shared.endBackgroundTask(value) }
    }
}

struct PlaybackRenderWatch {
    private var firstPosition: Double?
    private var lastPosition = 0.0
    private var lastFrames: UInt64 = 0
    private var lastChange = 0.0
    mutating func reset() { self = PlaybackRenderWatch() }
    mutating func shouldRecover(position: Double, frames: UInt64, renderedUntil: Double, now: Double) -> Bool {
        guard position.isFinite else { reset(); return false }
        if firstPosition == nil || position < lastPosition - 0.5 { firstPosition = position; lastChange = now }
        lastPosition = position
        if frames != lastFrames { lastFrames = frames; lastChange = now }
        // A tap may process ahead. Do not treat already-buffered audio or a
        // naturally quiet passage as an output failure.
        guard let firstPosition, position - firstPosition > 5,
              now - lastChange > 4, renderedUntil < position - 1 else { return false }
        reset(); return true
    }
}
