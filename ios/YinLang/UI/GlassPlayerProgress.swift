import SwiftUI
import UIKit
import Combine
import QuartzCore

// One native surface owns the rail, PCM trace and seek thumb. Its display
// clock never publishes a frame into SwiftUI or invalidates the player page.
struct GlassPlayerProgress: View {
    let player: Player
    let theme: PlayerTheme
    let accent: Color
    let playing: Bool
    let active: Bool
    var height: CGFloat = 44
    var accentName = "original"
    var dark = false
    var bleedAbove: CGFloat = 0
    var bleedBelow: CGFloat = 0
    var body: some View {
        GlassProgressSurface(player: player, theme: theme, accent: UIColor(accent),
                             accentName: accentName, playing: playing, active: active, dark: dark,
                             bleedAbove: bleedAbove, bleedBelow: bleedBelow)
            .frame(height: height)
    }
}

private struct GlassProgressSurface: UIViewRepresentable {
    let player: Player
    let theme: PlayerTheme
    let accent: UIColor
    let accentName: String
    let playing: Bool
    let active: Bool
    let dark: Bool
    let bleedAbove: CGFloat
    let bleedBelow: CGFloat
    func makeUIView(context: Context) -> GlassProgressControl { GlassProgressControl(player: player) }
    func updateUIView(_ view: GlassProgressControl, context: Context) {
        view.configure(theme: theme, accent: accent, accentName: accentName, playing: playing, active: active,
                       dark: dark, bleedAbove: bleedAbove, bleedBelow: bleedBelow)
    }
    static func dismantleUIView(_ view: GlassProgressControl, coordinator: ()) { view.detach() }
}

private final class GlassProgressControl: UIControl {
    private weak var player: Player?
    private var trace = [Float](repeating: 0, count: 97)
    private var samples = [Float](repeating: 0, count: 97)
    private var lensLevels = [Float](repeating: 0, count: 41)
    private var continuity = WaveformContinuity()
    private var elapsed = 0.0
    private var visualPosition = 0.0
    private var duration = 0.0
    private var buffered = 0.0...0.0
    private var theme = PlayerTheme.space
    private var accent = UIColor.white
    private var glow = UIColor.white
    private var sparkColor = UIColor.white
    private var dark = false
    private var bleedAbove: CGFloat = 0
    private var bleedBelow: CGFloat = 0
    private let canvas = GlassProgressCanvas()
    private var sparks = ProgressSparks()
    private var sparkHalo: CGGradient?
    private var sparkEnergy: CGFloat = 0
    private var progressGradient: CGGradient?
    private var railGlow: UIImage?
    private var railGlowWidth: CGFloat = 0
    private var thumbGlow: UIImage?
    private var draggedThumbGlow: UIImage?
    private static let traceEnvelope = (0..<97).map { sin(.pi * CGFloat($0) / 96) }
    private var playing = false
    private var seeking = false
    private var active = false
    private var preview: Double?
    private var link: CADisplayLink?
    private var subscriptions = Set<AnyCancellable>()
    private final class Ticker: NSObject {
        weak var view: GlassProgressControl?
        @objc func drawFrame(_ display: CADisplayLink) { view?.drawFrame(at: display.timestamp) }
    }
    init(player: Player) {
        self.player = player
        super.init(frame: .zero)
        backgroundColor = .clear; isOpaque = false; clipsToBounds = false
        canvas.backgroundColor = .clear; canvas.isOpaque = false; canvas.isUserInteractionEnabled = false
        canvas.control = self; addSubview(canvas)
        isAccessibilityElement = true; accessibilityTraits = [.adjustable]
        accessibilityLabel = "播放进度"; accessibilityIdentifier = "player-progress"
        elapsed = player.elapsed; duration = player.duration; buffered = player.progress.bufferedRange
        visualPosition = elapsed
        player.progress.$elapsed.sink { [weak self] value in
            guard let self else { return }
            elapsed = value.isFinite ? max(0, value) : 0
            updateAccessibility()
            if link == nil || seeking { visualPosition = elapsed; setNeedsDisplay() }
        }.store(in: &subscriptions)
        player.progress.$duration.sink { [weak self] value in
            guard let self else { return }
            duration = value.isFinite ? max(0, value) : 0
            if duration == 0 { preview = nil }
            updateAccessibility(); setNeedsDisplay(); updateLink()
        }.store(in: &subscriptions)
        player.progress.$bufferedRange.sink { [weak self] range in
            guard let self else { return }
            buffered = range
            if link == nil { setNeedsDisplay() }
        }.store(in: &subscriptions)
        player.progress.$seekState.map(\.isSeeking).removeDuplicates().sink { [weak self] value in
            guard let self else { return }
            seeking = value
            if seeking {
                resetTrace()
                visualPosition = elapsed
            }
            setNeedsDisplay()
        }.store(in: &subscriptions)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func configure(theme: PlayerTheme, accent: UIColor, accentName: String, playing: Bool, active: Bool,
                   dark: Bool, bleedAbove: CGFloat, bleedBelow: CGFloat) {
        let glow: UIColor
        let start: UIColor
        if theme == .obsidian {
            if accentName == "original" {
                start = UIColor(rgb: dark ? 0xf0444b : 0xd8a046)
                glow = UIColor(rgb: dark ? 0xffa485 : 0xffe6a9)
            } else {
                start = accent
                glow = Self.lighterAccent(accent)
            }
        } else {
            glow = accentName == "original" ? UIColor(rgb: 0xff6584) : accent
            start = accentName == "original" && !dark ? UIColor(rgb: 0x891d42) : accent
        }
        let spark = theme == .space && accentName == "original" ? UIColor(rgb: 0xff987d) : glow
        let styleChanged = self.theme != theme || self.dark != dark || !self.accent.isEqual(start) ||
                           !self.glow.isEqual(glow) || !sparkColor.isEqual(spark)
        let layoutChanged = self.bleedAbove != bleedAbove || self.bleedBelow != bleedBelow
        guard styleChanged || layoutChanged || self.playing != playing || self.active != active || progressGradient == nil else { return }
        if styleChanged {
            railGlow = nil
            thumbGlow = nil
            draggedThumbGlow = nil
        }
        if progressGradient == nil || !self.accent.isEqual(start) || !self.glow.isEqual(glow) {
            progressGradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [start.cgColor, glow.cgColor] as CFArray, locations: [0, 1])
        }
        if sparkHalo == nil || !sparkColor.isEqual(spark) {
            sparkHalo = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                   colors: [spark.withAlphaComponent(0.96).cgColor, spark.withAlphaComponent(0.59).cgColor,
                                            spark.withAlphaComponent(0).cgColor] as CFArray, locations: [0, 0.46, 1])
        }
        if layoutChanged {
            self.bleedAbove = bleedAbove; self.bleedBelow = bleedBelow
            setNeedsLayout()
        }
        if self.theme != theme { resetTrace() }
        self.theme = theme; self.accent = start; self.glow = glow; sparkColor = spark; self.dark = dark
        self.playing = playing; self.active = active
        if !playing || !active { visualPosition = elapsed }
        if !active { resetTrace() }
        setNeedsDisplay(); updateLink()
    }
    private static func lighterAccent(_ color: UIColor) -> UIColor {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 1
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return color }
        let lift: CGFloat = 0.35
        if min(red, min(green, blue)) > 0.93 { return color.withAlphaComponent(alpha * 0.68) }
        return UIColor(red: red + (1 - red) * lift, green: green + (1 - green) * lift,
                       blue: blue + (1 - blue) * lift, alpha: alpha)
    }
    override func didMoveToWindow() { super.didMoveToWindow(); updateLink() }
    override func layoutSubviews() {
        super.layoutSubviews()
        canvas.frame = CGRect(x: 0, y: -bleedAbove, width: bounds.width, height: bounds.height + bleedAbove + bleedBelow)
        setNeedsDisplay()
    }
    override func setNeedsDisplay() {
        super.setNeedsDisplay()
        canvas.setNeedsDisplay()
    }
    private func updateLink() {
        guard window != nil, active, duration > 0, !UIAccessibility.isReduceMotionEnabled else {
            stop(); resetTrace(); setNeedsDisplay(); return
        }
        guard link == nil, playing || (theme == .space && preview != nil) || sparks.alive || hasSignal else { return }
        let ticker = Ticker(); ticker.view = self
        let display = CADisplayLink(target: ticker, selector: #selector(Ticker.drawFrame(_:)))
        display.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
        display.add(to: .main, forMode: .common); link = display
    }
    func stop() { link?.invalidate(); link = nil }
    func detach() {
        stop()
        preview = nil
        player?.progress.setScrubPosition(nil)
    }
    private func resetTrace() {
        for index in trace.indices { trace[index] = 0 }
        for index in lensLevels.indices { lensLevels[index] = 0 }
        continuity.clear()
        sparks.reset(); sparkEnergy = 0
    }
    private var hasSignal: Bool {
        theme == .obsidian ? lensLevels.contains(where: { $0 > 0.005 }) : trace.contains(where: { abs($0) > 0.005 })
    }
    private func drawFrame(at timestamp: CFTimeInterval) {
        if continuity.changeTrack(player?.waveformGeneration) { resetTrace() }
        visualPosition = seeking ? elapsed : (player?.visualPlaybackPosition(at: timestamp) ?? elapsed)
        let flowing = playing && active && !seeking && preview == nil
        if theme == .obsidian {
            var pulse: Float = 0
            let valid = flowing && samples.withUnsafeMutableBufferPointer {
                YLReadWaveform(visualPosition, $0.baseAddress, &pulse)
            }
            if continuity.shouldUpdate(valid: valid, flowing: flowing, at: timestamp) {
                for index in lensLevels.indices {
                    let target = valid && samples[index].isFinite ? min(1, max(0, samples[index])) : 0
                    let factor: Float = target > lensLevels[index] ? 0.68 : 0.18
                    lensLevels[index] += (target - lensLevels[index]) * factor
                }
            }
            setNeedsDisplay()
            if !playing && !hasSignal { stop() }
            return
        }
        let valid = flowing && samples.withUnsafeMutableBufferPointer { YLReadOscilloscope(visualPosition, $0.baseAddress) }
        let updateSignal = continuity.shouldUpdate(valid: valid, flowing: flowing, at: timestamp)
        if updateSignal {
            for index in trace.indices {
                let target: Float = valid && samples[index].isFinite ? samples[index] : 0
                trace[index] += (target - trace[index]) * (valid ? 0.58 : 0.23)
            }
        }
        if theme == .space {
            let beat = valid ? CGFloat(samples.reduce(Float(0)) { max($0, abs($1)) }) : 0
            let target = preview == nil ? min(1, beat) : 1
            if updateSignal { sparkEnergy += (target - sparkEnergy) * (target > sparkEnergy ? 0.55 : 0.19) }
            sparks.advance(origin: CGPoint(x: thumbX, y: rail.midY), enabled: playing || preview != nil,
                           dragging: preview != nil, energy: sparkEnergy)
        }
        setNeedsDisplay()
        if !playing && preview == nil && !sparks.alive && !hasSignal { stop() }
    }
    private var rail: CGRect {
        let inset = min(theme == .obsidian ? 6 : 9, bounds.width / 2)
        return CGRect(x: inset, y: bounds.midY - 2.25, width: max(0, bounds.width - inset * 2), height: 4.5)
    }
    private var thumbX: CGFloat {
        let fraction = duration > 0 ? CGFloat(min(1, max(0, (preview ?? visualPosition) / duration))) : 0
        return rail.minX + rail.width * fraction
    }
    fileprivate func drawProgress(_ context: CGContext) {
        guard rail.width > 0 else { return }
        context.translateBy(x: 0, y: bleedAbove)
        if theme == .obsidian { drawLensProgress(in: context); return }
        let track = rail, center = track.midY, thumbX = self.thumbX
        let animated = active && !UIAccessibility.isReduceMotionEnabled

        // The wide, soft halo includes the unplayed rail, as in the reference.
        drawRailGlow(track)
        context.saveGState()
        UIBezierPath(roundedRect: track, cornerRadius: track.height / 2).addClip()
        context.setFillColor(UIColor.white.withAlphaComponent(dark ? 0.22 : 0.48).cgColor)
        context.fill(track)
        if duration > 0, buffered.upperBound > buffered.lowerBound {
            let start = track.width * CGFloat(min(1, buffered.lowerBound / duration))
            let end = track.width * CGFloat(min(1, buffered.upperBound / duration))
            context.setFillColor((dark ? glow : accent).withAlphaComponent(dark ? 0.62 : 0.42).cgColor)
            context.fill(CGRect(x: track.minX + start, y: track.minY, width: end - start, height: track.height))
        }
        let playedWidth = thumbX - track.minX
        if playedWidth > 0, let progressGradient {
            let completed = UIBezierPath(roundedRect: CGRect(x: track.minX, y: track.minY, width: playedWidth, height: track.height), cornerRadius: track.height / 2)
            context.saveGState(); completed.addClip()
            context.drawLinearGradient(progressGradient, start: CGPoint(x: track.minX, y: center), end: CGPoint(x: max(track.minX + 1, thumbX), y: center), options: [])
            context.restoreGState()
        }
        context.restoreGState()

        // PCM sits above the rail. Midpoint curves smooth the real samples
        // into one continuous ribbon; no fabricated waveform is used.
        if animated, trace.contains(where: { abs($0) > 0.005 }) {
            let wave = UIBezierPath()
            let compactTrace = theme == .space
            let left = compactTrace ? track.minX : max(2, track.minX - 4)
            let right = compactTrace ? track.maxX : min(bounds.width - 2, track.maxX + 4)
            let up = compactTrace ? min(8, bounds.height * 0.24) : max(8, (center + bleedAbove - 7) * 0.90)
            let down = compactTrace ? up : max(8, (bounds.height - center + bleedBelow - 7) * 0.90)
            var previous = CGPoint(x: left, y: center)
            wave.move(to: previous)
            for index in trace.indices {
                let position = CGFloat(index) / CGFloat(trace.count - 1)
                let sample = CGFloat(trace[index]), magnitude = min(1, sqrt(abs(sample)))
                let envelope = Self.traceEnvelope[index]
                let offset = (sample < 0 ? -magnitude * down : magnitude * up) * envelope
                let point = CGPoint(x: left + (right - left) * position, y: center - offset)
                wave.addQuadCurve(to: CGPoint(x: (previous.x + point.x) / 2, y: (previous.y + point.y) / 2), controlPoint: previous)
                previous = point
            }
            wave.addLine(to: CGPoint(x: right, y: center))
            wave.lineCapStyle = .round; wave.lineJoinStyle = .round
            context.saveGState()
            context.setShadow(offset: .zero, blur: 5, color: glow.withAlphaComponent(0.48).cgColor)
            wave.lineWidth = compactTrace ? 3.2 : 4.4
            glow.withAlphaComponent(compactTrace ? 0.44 : 0.31).setStroke(); wave.stroke()
            context.restoreGState()
            wave.lineWidth = 0.9; UIColor.white.withAlphaComponent(dark ? 0.66 : 0.75).setStroke(); wave.stroke()
        }

        if animated && theme == .space { sparks.draw(in: context, color: sparkColor) }
        if duration > 0, let sparkHalo {
            let halo: CGFloat = theme == .space ? 25 : 15
            let phase = CGFloat(sin(CACurrentMediaTime() / 0.22))
            let scale: CGFloat = theme != .space || !animated ? 1 : playing || preview != nil ? 1 + 0.08 * phase + 0.32 * sparkEnergy : 0.72
            let point = CGPoint(x: thumbX, y: center)
            context.drawRadialGradient(sparkHalo, startCenter: point, startRadius: 0, endCenter: point, endRadius: halo * scale, options: [])
        }
        drawThumb(at: CGPoint(x: thumbX, y: center), dragged: preview != nil)
    }

    private func drawRailGlow(_ track: CGRect) {
        let padding: CGFloat = 22
        if railGlow == nil || railGlowWidth != track.width {
            railGlowWidth = track.width
            let size = CGSize(width: track.width + 2 * padding, height: track.height + 2 * padding)
            railGlow = UIGraphicsImageRenderer(size: size).image { renderer in
                renderer.cgContext.setShadow(offset: .zero, blur: 13, color: glow.withAlphaComponent(dark ? 0.64 : 0.48).cgColor)
                glow.withAlphaComponent(dark ? 0.18 : 0.13).setFill()
                let rail = CGRect(origin: CGPoint(x: padding, y: padding), size: track.size)
                UIBezierPath(roundedRect: rail.insetBy(dx: 0, dy: -1), cornerRadius: 4).fill()
            }
        }
        railGlow?.draw(at: CGPoint(x: track.minX - padding, y: track.minY - padding))
    }

    private func drawThumb(at center: CGPoint, dragged: Bool) {
        var image = dragged ? draggedThumbGlow : thumbGlow
        if image == nil {
            let size = CGSize(width: 60, height: 60)
            let radius: CGFloat = dragged ? 8 : 6.5
            image = UIGraphicsImageRenderer(size: size).image { renderer in
                let rect = CGRect(x: 30 - radius, y: 30 - radius, width: 2 * radius, height: 2 * radius)
                let rim = UIBezierPath(ovalIn: rect)
                renderer.cgContext.saveGState()
                renderer.cgContext.setShadow(offset: .zero, blur: dragged ? 13 : 10, color: glow.withAlphaComponent(0.95).cgColor)
                UIColor.white.setFill()
                rim.fill()
                renderer.cgContext.restoreGState()
                glow.withAlphaComponent(0.22).setStroke()
                rim.lineWidth = 0.6
                rim.stroke()
            }
            if dragged { draggedThumbGlow = image }
            else { thumbGlow = image }
        }
        image?.draw(at: CGPoint(x: center.x - 30, y: center.y - 30))
    }
    private func drawLensProgress(in context: CGContext) {
        let track = rail
        let count = min(lensLevels.count, max(3, Int(track.width / 8) + 1))
        let spacing = track.width / CGFloat(count - 1)
        let barWidth = min(9, spacing * 0.76)
        let maxHeight = max(barWidth, bounds.height - 4)
        let quietest = CGFloat(lensLevels.min() ?? 0)
        let levelSpan = max(0.16, CGFloat(lensLevels.max() ?? 0) - quietest)
        let path = CGMutablePath()
        for index in 0..<count {
            let fraction = CGFloat(index) / CGFloat(count - 1)
            let envelope = sin(.pi * fraction)
            let sampleIndex = Int((fraction * CGFloat(lensLevels.count - 1)).rounded())
            let sample = CGFloat(lensLevels[sampleIndex])
            // Preserve local peaks even when the track's overall level is high.
            let relative = (sample - quietest) / levelSpan
            let magnitude = sqrt(sample) * 0.64 + relative * relative * 0.36
            let height = max(barWidth, maxHeight * envelope * (0.06 + 0.94 * magnitude))
            let rect = CGRect(x: track.minX + track.width * fraction - barWidth / 2,
                              y: track.midY - height / 2, width: barWidth, height: height)
            path.addRoundedRect(in: rect, cornerWidth: barWidth / 2, cornerHeight: barWidth / 2)
        }
        context.saveGState()
        context.addPath(path)
        context.clip()
        context.setFillColor(UIColor(rgb: 0xfff7f1).withAlphaComponent(dark ? 0.81 : 0.92).cgColor)
        context.fill(bounds)
        if duration > 0, buffered.upperBound > buffered.lowerBound {
            let start = track.minX + track.width * CGFloat(min(1, buffered.lowerBound / duration))
            let end = track.minX + track.width * CGFloat(min(1, buffered.upperBound / duration))
            context.setFillColor(glow.withAlphaComponent(dark ? 0.54 : 0.59).cgColor)
            context.fill(CGRect(x: start, y: 0, width: end - start, height: bounds.height))
        }
        let boundary = thumbX
        if boundary > track.minX, let progressGradient {
            let end = boundary >= track.maxX ? bounds.maxX : boundary
            context.clip(to: CGRect(x: bounds.minX, y: 0, width: end - bounds.minX, height: bounds.height))
            context.drawLinearGradient(progressGradient, start: CGPoint(x: track.minX, y: 0), end: CGPoint(x: boundary, y: 0),
                                       options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        context.restoreGState()
    }
    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard duration > 0, rail.width > 0 else { return false }
        updatePreview(touch); return true
    }
    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        updatePreview(touch); return true
    }
    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        if let touch { updatePreview(touch) }
        let target = preview; preview = nil
        if let target { player?.seek(target) }
        player?.progress.setScrubPosition(nil)
        updateAccessibility(); setNeedsDisplay(); updateLink()
    }
    override func cancelTracking(with event: UIEvent?) {
        preview = nil; player?.progress.setScrubPosition(nil)
        updateAccessibility(); setNeedsDisplay(); updateLink()
    }
    private func updatePreview(_ touch: UITouch) {
        guard duration > 0, rail.width > 0 else { return }
        preview = Double(min(1, max(0, (touch.location(in: self).x - rail.minX) / rail.width))) * duration
        player?.progress.setScrubPosition(preview)
        updateAccessibility(); setNeedsDisplay(); updateLink()
    }
    private func updateAccessibility() {
        accessibilityValue = clockText(preview ?? elapsed) + " / " + clockText(duration)
    }
    override func accessibilityIncrement() { adjustProgress(by: 5) }
    override func accessibilityDecrement() { adjustProgress(by: -5) }
    private func adjustProgress(by seconds: Double) {
        guard duration > 0 else { return }
        player?.seek(min(duration, max(0, elapsed + seconds)))
    }
}

private final class GlassProgressCanvas: UIView {
    weak var control: GlassProgressControl?
    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        control?.drawProgress(context)
    }
}

private struct ProgressSparks {
    private static let core = UIColor(rgb: 0xfff3e9).cgColor
    private struct Particle {
        var x: CGFloat = 0, y: CGFloat = 0, dx: CGFloat = 0, dy: CGFloat = 0
        var life: CGFloat = 0, duration: CGFloat = 0, width: CGFloat = 0
    }
    private var particles = [Particle](repeating: Particle(), count: 144)
    private var next = 0
    private var last: CFTimeInterval = 0
    private var budget: CGFloat = 0
    private(set) var alive = false

    mutating func reset() {
        if alive { for index in particles.indices { particles[index].life = 0 } }
        alive = false; last = 0; budget = 0
    }
    mutating func advance(origin: CGPoint, enabled: Bool, dragging: Bool, energy: CGFloat) {
        let now = CACurrentMediaTime()
        if now - last > 0.2 { reset() }
        let step = last == 0 ? 0.032 : CGFloat(min(0.065, now - last))
        last = now
        alive = false
        for index in particles.indices where particles[index].life > 0 {
            var particle = particles[index]
            particle.life -= step
            if particle.life <= 0 { particles[index].life = 0; continue }
            particle.x += particle.dx * step
            particle.y += particle.dy * step
            particle.dx *= 1 - 1.25 * step
            particle.dy = particle.dy * (1 - 1.25 * step) + 15 * step
            particles[index] = particle
            alive = true
        }
        guard enabled else { budget = 0; return }
        budget += step * ((dragging ? 278 : 182) + 76 * energy)
        while budget >= 1 {
            let angle = CGFloat.random(in: 0...(2 * .pi))
            let speed = CGFloat.random(in: 36...199) * (1 + 0.20 * energy)
            let dx = cos(angle) * speed, dy = sin(angle) * speed
            let travel = CGFloat.random(in: 0.01...0.043)
            let life = CGFloat.random(in: 0.19...0.47)
            particles[next] = Particle(x: origin.x + dx * travel, y: origin.y + dy * travel,
                                       dx: dx, dy: dy, life: life, duration: life, width: .random(in: 0.62...1.29))
            next = (next + 1) % particles.count; budget -= 1; alive = true
        }
    }
    func draw(in context: CGContext, color: UIColor) {
        context.saveGState()
        context.setLineCap(.round)
        let coloredGlow = color.cgColor
        for particle in particles where particle.life > 0 {
            let alpha = sqrt(particle.life / particle.duration)
            let head = CGPoint(x: particle.x, y: particle.y)
            let tail = CGPoint(x: head.x - particle.dx * 0.023, y: head.y - particle.dy * 0.023)
            context.setAlpha(0.63 * alpha)
            context.setStrokeColor(coloredGlow)
            context.setLineWidth(particle.width + 0.9)
            context.move(to: tail); context.addLine(to: head); context.strokePath()
            context.setAlpha(0.98 * alpha)
            context.setStrokeColor(Self.core)
            context.setLineWidth(particle.width)
            context.move(to: CGPoint(x: (tail.x + head.x) / 2, y: (tail.y + head.y) / 2))
            context.addLine(to: head); context.strokePath()
        }
        context.restoreGState()
    }
}
