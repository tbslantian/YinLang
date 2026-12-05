import SwiftUI
import UIKit
import QuartzCore

enum PlayerTheme: String, CaseIterable, Identifiable {
    case classic, glow, night, space, liquid, obsidian
    var id: String { rawValue }
    var title: String {
        switch self {
        case .classic: return "经典"
        case .glow: return "浮光"
        case .night: return "夜幕"
        case .space: return "空间毛玻璃沉浸风"
        case .liquid: return "分层悬浮液态玻璃"
        case .obsidian: return "透镜玻璃"
        }
    }
    var hasWaveform: Bool { self != .classic }
    var isGlass: Bool { self == .space || self == .liquid || self == .obsidian }
}

// Reads PCM frames on a native display link. Neither the screen shell nor its
// artwork/lyrics subscribe to the animation clock. Unsupported paths stay still.
struct PlayerWaveform: UIViewRepresentable {
    let player: Player
    let theme: PlayerTheme
    let playing: Bool
    let active: Bool
    let accentName: String
    let lightInk: Bool
    func makeUIView(context: Context) -> WaveformSurface { WaveformSurface(player: player) }
    func updateUIView(_ view: WaveformSurface, context: Context) {
        view.configure(theme: theme, playing: playing, active: active, accentName: accentName, lightInk: lightInk)
    }
    static func dismantleUIView(_ view: WaveformSurface, coordinator: ()) { view.stop() }
}

struct WaveformContinuity {
    private var generation: UUID?
    private var lastFrame: CFTimeInterval?

    mutating func changeTrack(_ token: UUID?) -> Bool {
        guard generation != token else { return false }
        generation = token
        lastFrame = nil
        return true
    }

    mutating func shouldUpdate(valid: Bool, flowing: Bool, at timestamp: CFTimeInterval) -> Bool {
        if valid {
            lastFrame = timestamp
            return true
        }
        if !flowing { lastFrame = nil }
        return lastFrame.map { timestamp - $0 > 0.14 } ?? true
    }

    mutating func clear() { lastFrame = nil }
}

final class WaveformSurface: UIView {
    private weak var player: Player?
    private static let traceEnvelope: [CGFloat] = (0..<97).map { index in
        sin(.pi * CGFloat(index) / 96)
    }
    private static let nightIdleThreshold: Float = 0.005
    private var theme = PlayerTheme.classic
    private var playing = false
    private var active = false
    private var levels = [Float](repeating: 0, count: 41)
    private var samples = [Float](repeating: 0, count: 41)
    private var scope = [Float](repeating: 0, count: 97)
    private var trace = [Float](repeating: 0, count: 97)
    private var accentName = "original"
    private var lightInk = false
    private var gradient: CGGradient?
    private static let nightCore = makeGradient([
        UIColor(red: 186 / 255, green: 207 / 255, blue: 1, alpha: 139 / 255),
        UIColor(red: 228 / 255, green: 234 / 255, blue: 1, alpha: 244 / 255),
        UIColor(red: 247 / 255, green: 244 / 255, blue: 1, alpha: 1),
        UIColor(red: 228 / 255, green: 222 / 255, blue: 1, alpha: 244 / 255),
        UIColor(red: 186 / 255, green: 207 / 255, blue: 1, alpha: 139 / 255)
    ])
    private var pulse: Float = 0
    private var continuity = WaveformContinuity()
    private var link: CADisplayLink?
    private final class Ticker: NSObject {
        weak var owner: WaveformSurface?
        @objc func tick(_ display: CADisplayLink) { owner?.tick(at: display.timestamp) }
    }
    init(player: Player) {
        self.player = player
        super.init(frame: .zero)
        backgroundColor = .clear; layer.backgroundColor = UIColor.clear.cgColor
        isOpaque = false; isUserInteractionEnabled = false; accessibilityElementsHidden = true
        clipsToBounds = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func configure(theme: PlayerTheme, playing: Bool, active: Bool, accentName: String, lightInk: Bool) {
        let changed = self.theme != theme || self.active != active
        if self.theme != theme || self.accentName != accentName || (theme == .glow && self.lightInk != lightInk) {
            gradient = theme.hasWaveform ? Self.makeGradient(accentName, night: theme == .night, lightInk: lightInk) : nil
            setNeedsDisplay()
        }
        self.theme = theme; self.playing = playing; self.active = active
        self.accentName = accentName
        self.lightInk = lightInk
        if changed { resetTrace(); setNeedsDisplay() }
        updateLink()
    }
    override func didMoveToWindow() { super.didMoveToWindow(); updateLink() }
    override func layoutSubviews() { super.layoutSubviews(); setNeedsDisplay() }
    private func updateLink() {
        guard window != nil, active, theme.hasWaveform, !UIAccessibility.isReduceMotionEnabled else { stop(); setNeedsDisplay(); return }
        guard link == nil, playing || isSettling else { return }
        let ticker = Ticker(); ticker.owner = self
        let timer = CADisplayLink(target: ticker, selector: #selector(Ticker.tick(_:)))
        timer.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
        timer.add(to: .main, forMode: .common); link = timer
    }
    func stop() { link?.invalidate(); link = nil }
    private var isSettling: Bool {
        if theme == .night { return trace.contains { abs($0) > Self.nightIdleThreshold } }
        return pulse > 0.012 || levels.contains { $0 > 0.012 }
    }
    private func resetTrace() {
        for index in levels.indices { levels[index] = 0 }
        for index in trace.indices { trace[index] = 0 }
        pulse = 0
        continuity.clear()
    }
    private func tick(at timestamp: CFTimeInterval) {
        if continuity.changeTrack(player?.waveformGeneration) { resetTrace() }
        let flowing = playing && player?.progress.seeking == false && player?.progress.scrubPosition == nil
        let seconds = player?.visualPlaybackPosition(at: timestamp) ?? 0
        if theme == .night {
            let valid = flowing && scope.withUnsafeMutableBufferPointer { YLReadOscilloscope(seconds, $0.baseAddress) }
            guard continuity.shouldUpdate(valid: valid, flowing: flowing, at: timestamp) else { return }
            let mix: Float = valid ? 0.63 : 0.25
            for index in trace.indices {
                let sample: Float = valid ? scope[index] : 0
                trace[index] += (sample - trace[index]) * mix
            }
        } else {
            var beat: Float = 0
            let valid = flowing && samples.withUnsafeMutableBufferPointer { YLReadWaveform(seconds, $0.baseAddress, &beat) }
            guard continuity.shouldUpdate(valid: valid, flowing: flowing, at: timestamp) else { return }
            for index in levels.indices {
                let target: Float = valid ? samples[index] : 0
                levels[index] += (target - levels[index]) * (target > levels[index] ? 0.55 : 0.20)
            }
            pulse += ((valid ? beat : 0) - pulse) * (beat > pulse ? 0.85 : 0.30)
        }
        if !playing && !isSettling {
            if theme == .night {
                for index in trace.indices { trace[index] = 0 }
            }
            stop()
        }
        setNeedsDisplay()
    }
    override func draw(_ rect: CGRect) {
        // Clear old bars when pausing/hiding, and keep this layer transparent.
        guard let context = UIGraphicsGetCurrentContext() else { return }
        context.clear(rect)
        guard theme.hasWaveform, active, !UIAccessibility.isReduceMotionEnabled else { return }
        let width = bounds.width - 20, height = bounds.height
        guard width > 0, height > 0 else { return }
        context.saveGState()
        defer { context.restoreGState() }
        // Draw continuously behind the plain controls, without circular masks.
        if theme == .night { drawElectric(in: context, width: width, height: height); return }
        let path = CGMutablePath(), reflection = CGMutablePath()
        if theme == .glow {
            let spacing = width / 41, bar = min(3, spacing * 0.54), baseline = height * 0.83
            for index in levels.indices {
                let edge = 1 - 0.47 * abs(2 * CGFloat(index) / 40 - 1)
                let reach = CGFloat(Self.glowLevel(levels[index], beat: pulse))
                let peak = max(1.5, reach * height * 0.81 * edge), x = 10 + (CGFloat(index) + 0.5) * spacing
                path.addRoundedRect(in: CGRect(x: x - bar / 2, y: baseline - peak, width: bar, height: peak + 1),
                                    cornerWidth: bar / 2, cornerHeight: bar / 2)
                let lower = min(height - baseline - 5, peak * 0.27)
                if peak > 3, lower > 0 {
                    reflection.addRoundedRect(in: CGRect(x: x - bar / 2, y: baseline + 5, width: bar, height: lower),
                                              cornerWidth: bar / 2, cornerHeight: bar / 2)
                }
            }
        }
        guard let gradient else { return }
        if !path.isEmpty {
            context.saveGState(); context.addPath(path); context.clip()
            context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: bounds.width, y: 0), options: [])
            context.restoreGState()
        }
        // At rest the reflection is empty. Never draw its gradient without a
        // shape to clip it to, which can tint the entire native view rectangle.
        if !reflection.isEmpty {
            context.saveGState(); context.addPath(reflection); context.clip(); context.setAlpha(62 / 255.0)
            context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: bounds.width, y: 0), options: [])
            context.restoreGState()
        }
    }
    private static func makeGradient(_ accent: String, night: Bool, lightInk: Bool) -> CGGradient? {
        makeGradient(PlayerColors.waveColors(accent, night: night, lightInk: lightInk))
    }
    private static func makeGradient(_ colors: [UIColor]) -> CGGradient? {
        return CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                          colors: colors.map(\.cgColor) as CFArray,
                          locations: [0, 0.18, 0.51, 0.84, 1])
    }

    static func glowLevel(_ peak: Float, beat: Float) -> Float {
        let drive = peak * 1.16 + beat * 0.12
        return 1.1 * drive / (1 + 0.55 * drive)
    }

    private func drawElectric(in context: CGContext, width: CGFloat, height: CGFloat) {
        guard let gradient, let core = Self.nightCore else { return }
        let path = CGMutablePath()
        let center = height * 0.60
        let amplitude = height * 0.47
        var previous = CGPoint(x: 10, y: center)
        path.move(to: previous)
        // Match Android's PlayerTrace: taper the ends to the center line and
        // join neighboring samples at their midpoints with quadratic curves.
        for index in 1..<trace.count {
            let fraction = CGFloat(index) / CGFloat(trace.count - 1)
            let sample = CGFloat(trace[index]), magnitude = min(1, sqrt(abs(sample)))
            let signed = sample < 0 ? -magnitude : magnitude
            let point = CGPoint(x: 10 + fraction * width, y: center - signed * amplitude * Self.traceEnvelope[index])
            let midpoint = CGPoint(x: (previous.x + point.x) / 2, y: (previous.y + point.y) / 2)
            path.addQuadCurve(to: midpoint, control: previous)
            previous = point
        }
        path.addLine(to: CGPoint(x: 10 + width, y: center))
        drawElectricStroke(path, gradient: gradient, width: 7, alpha: 71 / 255, in: context)
        drawElectricStroke(path, gradient: gradient, width: 3.2, alpha: 116 / 255, in: context)
        drawElectricStroke(path, gradient: core, width: 1.35, alpha: 1, in: context)
    }

    private func drawElectricStroke(_ path: CGPath, gradient: CGGradient, width: CGFloat, alpha: CGFloat, in context: CGContext) {
        context.saveGState()
        context.beginPath()
        context.addPath(path)
        context.setLineWidth(width)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.replacePathWithStrokedPath()
        context.clip()
        context.setAlpha(alpha)
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: bounds.width, y: 0), options: [])
        context.restoreGState()
    }
}
