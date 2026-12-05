import SwiftUI
import Combine
import UIKit

struct NativePlayerLyrics: UIViewRepresentable {
    let player: Player
    let compact: Bool
    let ink: UIColor
    let edgeColor: UIColor?
    let visibleHeight: CGFloat
    let active: Bool
    let landscape: Bool
    let emptyText: String
    let toggle: () -> Void
    @AppStorage(PlayerLyricPreferences.wordTimingKey) private var wordTiming = true
    @AppStorage(PlayerLyricPreferences.fontSizeKey) private var fontSize = PlayerLyricPreferences.defaultSize
    func makeUIView(context: Context) -> PlayerLyricsCanvas {
        let view = PlayerLyricsCanvas(frame: .zero); view.bind(player); return view
    }
    func updateUIView(_ view: PlayerLyricsCanvas, context: Context) {
        view.configure(compact: compact, ink: ink, edgeColor: edgeColor, fontSize: fontSize, wordTiming: wordTiming,
                       visibleHeight: visibleHeight, active: active,
                       landscape: landscape, emptyText: emptyText, toggle: toggle)
    }
    static func dismantleUIView(_ view: PlayerLyricsCanvas, coordinator: ()) { view.stop() }
}

// One retained UIScrollView in both orientations. Text frames are measured only
// for new lyrics, font mode or width; a timestamp updates at most two labels.
final class PlayerLyricsCanvas: UIView, UIScrollViewDelegate {
    private let viewport = UIView()
    private let scroll = UIScrollView()
    private var labels: [Int: PlayerLyricLabel] = [:]
    private var reusable: [PlayerLyricLabel] = []
    private var frames: [CGRect] = []
    private struct Measurement {
        let width: CGFloat
        let compact: Bool
        let fontSize: Double
        let heights: [CGFloat]
    }
    private var measurements: [Measurement] = []
    private let measuringLabel = UILabel()
    private let fallback = UILabel()
    private let sweep = LyricSweep()
    private var subscriptions = Set<AnyCancellable>()
    private weak var player: Player?
    private var lines: [LyricLine] = []
    private var plainText = ""
    private var emptyText = "暂无歌词"
    private var position = 0.0
    private var highlightTime = 0.0
    private var clockAnchor = CACurrentMediaTime()
    private var transportRunning = false
    private var seeking = false
    private var playbackRate = 1.0
    private var wordDisplayLink: CADisplayLink?
    private var sweepWarmup: DispatchWorkItem?
    private var warmingIndex: Int?
    private var hasWords = false
    private var wordTiming = true
    private var fontSize = PlayerLyricPreferences.defaultSize
    private var highlighted = -1
    private var compact = false
    private var ink = UIColor.white
    private var edgeColor: UIColor?
    private var textShadow: NSShadow?
    private var active = false
    private var landscape = false
    private var visibleHeight: CGFloat = 0
    private var measuredSize = CGSize.zero
    private var needsTextLayout = true
    private var motion: UIViewPropertyAnimator?
    private var resumeFollowing: DispatchWorkItem?
    private var manualUntil = 0.0
    private var toggle: (() -> Void)?

    @MainActor
    private final class WordDisplayTarget: NSObject {
        weak var canvas: PlayerLyricsCanvas?

        @objc func tick(_ link: CADisplayLink) {
            guard let canvas else { link.invalidate(); return }
            canvas.refreshHighlight()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear; viewport.backgroundColor = .clear; viewport.clipsToBounds = true
        addSubview(viewport); viewport.addSubview(scroll)
        scroll.backgroundColor = .clear; scroll.delegate = self
        scroll.showsVerticalScrollIndicator = false; scroll.contentInsetAdjustmentBehavior = .never
        scroll.alwaysBounceVertical = false
        scroll.isDirectionalLockEnabled = true
        measuringLabel.numberOfLines = 0
        fallback.numberOfLines = 0; fallback.textAlignment = .center; scroll.addSubview(fallback)
        scroll.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        accessibilityCustomActions = [UIAccessibilityCustomAction(name: "切换全屏歌词", target: self, selector: #selector(toggleAccessibility))]
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func bind(_ player: Player) {
        self.player = player; position = player.elapsed; seeking = player.progress.seeking
        player.$lyrics.removeDuplicates().sink { [weak self] in self?.setLines($0) }.store(in: &subscriptions)
        player.$lyricText.removeDuplicates().sink { [weak self] value in
            guard let self else { return }; plainText = value
            if lines.isEmpty { needsTextLayout = true; setNeedsLayout() }
        }.store(in: &subscriptions)
        player.progress.$elapsed.removeDuplicates().sink { [weak self] in self?.updatePosition($0) }.store(in: &subscriptions)
        player.$playing.combineLatest(player.$loading, player.$speed)
            .sink { [weak self] playing, loading, rate in
                self?.updateTransport(running: playing && !loading, rate: Double(rate))
            }.store(in: &subscriptions)
        player.progress.$seekState.dropFirst()
            .sink { [weak self] in self?.updateSeek($0) }.store(in: &subscriptions)
    }
    func configure(compact: Bool, ink: UIColor, edgeColor: UIColor? = nil, fontSize: Double, wordTiming: Bool,
                   visibleHeight: CGFloat, active: Bool,
                   landscape: Bool, emptyText: String, toggle: @escaping () -> Void) {
        let size = PlayerLyricPreferences.clampedSize(fontSize)
        let changedFont = self.compact != compact || self.fontSize != size
        let changedColor = !self.ink.isEqual(ink)
        let changedEdge = self.edgeColor != edgeColor
        let changedTiming = self.wordTiming != wordTiming
        let changedHeight = abs(self.visibleHeight - visibleHeight) > 0.5
        let becameActive = active && !self.active
        self.compact = compact; self.ink = ink; self.active = active
        if changedEdge {
            self.edgeColor = edgeColor
            textShadow = edgeColor.map { color in
                let shadow = NSShadow()
                shadow.shadowColor = color
                shadow.shadowBlurRadius = 1.5
                return shadow
            }
        }
        self.fontSize = size; self.wordTiming = wordTiming
        self.landscape = landscape; self.toggle = toggle
        if self.emptyText != emptyText { self.emptyText = emptyText; needsTextLayout = true }
        self.visibleHeight = max(0, visibleHeight)
        if changedFont { needsTextLayout = true }
        if changedFont || changedColor || changedTiming { cancelSweepWarmup() }
        if changedColor || changedEdge || changedTiming {
            for index in labels.keys { style(index, active: index == highlighted) }
        }
        if changedColor || changedEdge, lines.isEmpty, let text = fallback.attributedText, text.length > 0 {
            let recolored = NSMutableAttributedString(attributedString: text)
            let range = NSRange(location: 0, length: text.length)
            recolored.addAttributes(visibleTextAttributes, range: range)
            if textShadow == nil { recolored.removeAttribute(.shadow, range: range) }
            fallback.attributedText = recolored
        }
        if becameActive { resyncPlayhead() }
        if becameActive && !needsTextLayout {
            // The clock keeps advancing while artwork is shown. Restore the
            // correct two labels before revealing lyrics, without a stale frame
            // or waiting for the next half-second audio tick.
            highlightTime = displayPosition
            let next = currentIndex(at: highlightTime)
            if next != highlighted { style(highlighted, active: false); highlighted = next; style(next, active: true) }
        }
        if !active { stopMotion(); resumeFollowing?.cancel(); cancelSweepWork() }
        if active && (needsTextLayout || measuredSize != bounds.size) { setNeedsLayout() }
        else if active && (changedHeight || becameActive) {
            manualUntil = 0; moveToCurrent(animated: !becameActive)
        }
        if active && (becameActive || changedTiming || changedColor) { refreshHighlight() }
    }
    private func setLines(_ value: [LyricLine]) {
        guard lines != value else { return }
        stopMotion(); cancelSweepWork()
        lines = value; highlighted = -1; manualUntil = 0
        sweep.detach()
        hasWords = lines.contains { !$0.words.isEmpty }
        UIView.performWithoutAnimation {
            for label in labels.values { recycle(label) }
        }
        labels.removeAll(); measurements.removeAll(); frames.removeAll()
        needsTextLayout = true
        if active { setNeedsLayout() }
    }

    private func recycle(_ label: PlayerLyricLabel) {
        if sweep.isAttached(to: label) { sweep.detach() }
        label.layer.removeAllAnimations()
        label.removeFromSuperview()
        label.attributedText = nil
        reusable.append(label)
    }

    private func updateVisibleLabels() {
        guard active, !needsTextLayout, !frames.isEmpty else { return }
        // One screen above and below keeps scrolling and centering animations
        // filled while retaining only a small set of actual UILabels.
        let height = max(1, visibleHeight)
        let lower = scroll.contentOffset.y - height
        let upper = scroll.contentOffset.y + height * 2
        var low = 0, high = frames.count
        while low < high {
            let mid = (low + high) / 2
            if frames[mid].maxY < lower { low = mid + 1 } else { high = mid }
        }
        let start = low
        while low < frames.count && frames[low].minY < upper { low += 1 }
        let visible = start..<low
        // UIScrollView can call its delegate inside the centering animator.
        // Rebind and position recycled rows without inheriting that animation.
        UIView.performWithoutAnimation {
            for index in labels.keys.filter({ !visible.contains($0) }) {
                if let label = labels.removeValue(forKey: index) { recycle(label) }
            }
            for index in visible {
                if let label = labels[index] {
                    if label.frame != frames[index] { label.frame = frames[index] }
                    continue
                }
                let label = reusable.popLast() ?? PlayerLyricLabel()
                label.numberOfLines = 0; label.textAlignment = .center; label.isAccessibilityElement = true
                label.frame = frames[index]
                label.activate = { [weak self] in
                    guard let self else { return }
                    if landscape { toggle?() } else if lines.indices.contains(index) { player?.seek(lines[index].time) }
                }
                label.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "切换全屏歌词", actionHandler: { [weak self] _ in
                    self?.toggle?(); return true
                })]
                labels[index] = label
                scroll.addSubview(label)
                style(index, active: index == highlighted)
            }
        }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard active, bounds.width > 0, bounds.height > 0 else { return }
        let resized = measuredSize != bounds.size
        guard resized || needsTextLayout else { return }
        if resized && measuredSize.width != bounds.width { cancelSweepWarmup() }
        stopMotion(); measuredSize = bounds.size
        UIView.performWithoutAnimation {
            scroll.frame = CGRect(origin: .zero, size: bounds.size)
            viewport.frame = CGRect(x: 0, y: 0, width: bounds.width, height: min(bounds.height, visibleHeight))
            let inset: CGFloat = compact ? 8 : 24
            let width = max(1, bounds.width - inset * 2)
            var y = bounds.height / 2
            highlightTime = displayPosition
            highlighted = currentIndex(at: highlightTime)
            frames = lineHeights(width: width).map { height in
                let frame = CGRect(x: inset, y: y, width: width, height: height)
                y += height + (compact ? 16 : 24)
                return frame
            }
            for (index, label) in labels where frames.indices.contains(index) {
                label.frame = frames[index]
                style(index, active: index == highlighted)
            }
            fallback.isHidden = !lines.isEmpty
            let paragraph = NSMutableParagraphStyle(); paragraph.alignment = .center; paragraph.lineSpacing = compact ? 8 : 14
            var attributes = visibleTextAttributes
            attributes[.font] = UIFont.systemFont(ofSize: font(active: false).pointSize)
            attributes[.paragraphStyle] = paragraph
            fallback.attributedText = NSAttributedString(string: plainText.isEmpty ? emptyText : plainText, attributes: attributes)
            let fallbackHeight = fallback.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
            fallback.frame = CGRect(x: inset, y: compact ? 24 : 100, width: width, height: fallbackHeight)
            scroll.contentSize = CGSize(width: bounds.width, height: lines.isEmpty ? max(bounds.height, fallback.frame.maxY + 24) : y + bounds.height)
        }
        needsTextLayout = false
        moveToCurrent(animated: false)
        updateVisibleLabels()
        refreshHighlight()
    }
    private func lineHeights(width: CGFloat) -> [CGFloat] {
        if let index = measurements.firstIndex(where: { abs($0.width - width) <= 0.5 && $0.compact == compact && $0.fontSize == fontSize }) {
            let saved = measurements.remove(at: index)
            measurements.append(saved)
            return saved.heights
        }
        let size = CGSize(width: width, height: .greatestFiniteMagnitude)
        let normal = font(active: false), selected = font(active: true)
        let heights = lines.map { line in
            measuringLabel.text = line.text.isEmpty ? "♪" : line.text
            measuringLabel.font = normal
            let ordinary = measuringLabel.sizeThatFits(size).height
            measuringLabel.font = selected
            return ceil(max(ordinary, measuringLabel.sizeThatFits(size).height))
        }
        measurements.append(Measurement(width: width, compact: compact, fontSize: fontSize, heights: heights))
        if measurements.count > 3 { measurements.removeFirst() }
        return heights
    }
    private func font(active: Bool) -> UIFont {
        let factor = active ? (compact ? 0.76 : 1.0) : (compact ? 0.64 : 0.84)
        return UIFont.systemFont(ofSize: CGFloat(fontSize * factor), weight: active ? .bold : .medium)
    }
    private var visibleTextAttributes: [NSAttributedString.Key: Any] {
        var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: ink]
        attributes[.shadow] = textShadow
        return attributes
    }
    private func style(_ index: Int, active: Bool) {
        guard let label = labels[index], lines.indices.contains(index) else { return }
        let line = lines[index]
        UIView.performWithoutAnimation {
            label.alpha = active ? 1 : 0.35
            label.accessibilityTraits = active ? [.button, .selected] : .button
            let font = font(active: active)
            if active, wordTiming, !line.words.isEmpty,
               sweep.attach(to: label, index: index, line: line, nextLine: lineStart(at: index + 1), font: font, ink: ink) {
                label.attributedText = NSAttributedString(string: line.text, attributes: [.font: font, .foregroundColor: UIColor.clear])
                label.accessibilityLabel = line.text
                sweep.setProgress(at: highlightTime, reducedMotion: UIAccessibility.isReduceMotionEnabled)
                return
            }
            if sweep.isAttached(to: label) { sweep.detach() }
            label.accessibilityLabel = nil
            var attributes = visibleTextAttributes
            attributes[.font] = font
            label.attributedText = NSAttributedString(string: line.text.isEmpty ? "♪" : line.text, attributes: attributes)
        }
    }
    private func currentIndex(at time: Double) -> Int {
        var low = 0, high = lines.count
        while low < high {
            let middle = (low + high) / 2
            if lines[middle].time <= time { low = middle + 1 } else { high = middle }
        }
        return low - 1
    }
    private func updatePosition(_ value: Double) {
        guard value.isFinite, !seeking else { return }
        position = value; clockAnchor = CACurrentMediaTime()
        refreshHighlight()
    }

    private func updateTransport(running: Bool, rate: Double) {
        let rate = rate.isFinite && rate > 0 ? rate : 1
        guard transportRunning != running || playbackRate != rate else { return }
        transportRunning = running; playbackRate = rate
        guard !seeking else { return }
        resyncPlayhead()
        refreshHighlight()
    }

    private func updateSeek(_ state: PlayerProgressClock.SeekState) {
        switch state {
        case .pending:
            position = displayPosition
            seeking = true
            cancelSweepWork()
            refreshHighlight()
        case .confirmed(let time):
            seeking = false
            cancelSweepWork()
            position = time
            clockAnchor = CACurrentMediaTime()
            refreshHighlight(confirmedPosition: time)
        case .idle:
            guard seeking else { return }
            seeking = false
            resyncPlayhead()
            refreshHighlight()
        }
    }

    private func resyncPlayhead() {
        cancelSweepWork()
        if !seeking, let player {
            position = player.localPlaybackTime() ?? player.elapsed
        }
        clockAnchor = CACurrentMediaTime()
    }

    private func cancelSweepWork() {
        wordDisplayLink?.invalidate()
        wordDisplayLink = nil
        cancelSweepWarmup()
    }

    private var displayPosition: Double { readPlayhead(at: CACurrentMediaTime()).seconds }

    private func readPlayhead(at now: CFTimeInterval, confirmedPosition: Double? = nil) -> (seconds: Double, advancing: Bool) {
        guard !seeking else { return (position, false) }
        if let local = player?.localLyricPlayhead(confirmedPosition: confirmedPosition) {
            return (local.seconds, transportRunning && local.rate > 0)
        }
        guard wordTiming, hasWords, transportRunning else { return (position, false) }
        let window = player?.casting == true ? 2.15 : 0.58
        let latest = position + window * playbackRate
        let seconds = confirmedPosition ?? min(latest, position + max(0, now - clockAnchor) * playbackRate)
        return (seconds, seconds < latest)
    }

    private func refreshHighlight(confirmedPosition: Double? = nil) {
        guard active, !needsTextLayout else { cancelSweepWork(); return }
        let now = CACurrentMediaTime()
        let sample = readPlayhead(at: now, confirmedPosition: confirmedPosition)
        highlightTime = sample.seconds
        let next = currentIndex(at: sample.seconds)
        let changed = next != highlighted
        if changed {
            style(highlighted, active: false); highlighted = next; style(next, active: true)
        }
        if !scroll.isDragging, !scroll.isDecelerating {
            if confirmedPosition != nil { manualUntil = 0; moveToCurrent(animated: false) }
            else if changed, now >= manualUntil { moveToCurrent(animated: !seeking) }
        }
        sweep.setProgress(at: sample.seconds, reducedMotion: UIAccessibility.isReduceMotionEnabled)
        guard wordTiming, hasWords, sample.advancing, window != nil, visibleHeight > 0 else {
            cancelSweepWork()
            return
        }
        warmNextSweep(index: next + 1, time: sample.seconds)
        guard wordDisplayLink == nil else { return }
        let target = WordDisplayTarget()
        target.canvas = self
        let link = CADisplayLink(target: target, selector: #selector(WordDisplayTarget.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
        link.add(to: .main, forMode: .common)
        wordDisplayLink = link
    }

    private func warmNextSweep(index: Int, time: Double) {
        guard warmingIndex != index else { return }
        cancelSweepWarmup()
        guard frames.indices.contains(index), lines.indices.contains(index), !lines[index].words.isEmpty,
              lineStart(at: index) - time > 0.2 else { return }
        warmingIndex = index
        let work = DispatchWorkItem { [weak self] in
            guard let self, active, !needsTextLayout, !scroll.isDragging, !scroll.isDecelerating,
                  highlighted + 1 == index, frames.indices.contains(index), lines.indices.contains(index) else { return }
            sweep.prepareNext(index: index, line: lines[index], nextLine: lineStart(at: index + 1),
                              size: frames[index].size, scale: max(1, traitCollection.displayScale),
                              font: font(active: true), ink: ink)
        }
        sweepWarmup = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.07, execute: work)
    }

    private func cancelSweepWarmup() {
        guard warmingIndex != nil else { return }
        sweepWarmup?.cancel()
        sweepWarmup = nil
        warmingIndex = nil
        sweep.discardPrepared()
    }

    private func lineStart(at index: Int) -> Double {
        lines.indices.contains(index) ? lines[index].time : .infinity
    }

    private func moveToCurrent(animated: Bool) {
        guard active, measuredSize == bounds.size, !needsTextLayout else { return }
        let height = min(bounds.height, visibleHeight)
        let index = highlighted >= 0 ? highlighted : (frames.isEmpty ? -1 : 0)
        let currentY = frames.indices.contains(index) ? frames[index].midY : height / 2
        let target = CGPoint(x: 0, y: max(0, min(scroll.contentSize.height - bounds.height, currentY - height / 2)))
        stopMotion()
        let changes = {
            self.viewport.frame = CGRect(x: 0, y: 0, width: self.bounds.width, height: height)
            self.scroll.contentOffset = target
        }
        let shouldAnimate = animated && !UIAccessibility.isReduceMotionEnabled && abs(scroll.contentOffset.y - target.y) < max(1, height)
        if !shouldAnimate { UIView.performWithoutAnimation(changes); updateVisibleLabels(); return }
        let animator = UIViewPropertyAnimator(duration: 0.22, curve: .easeInOut, animations: changes)
        animator.addCompletion { [weak self, weak animator] _ in
            guard let self, let animator, self.motion === animator else { return }; self.motion = nil
        }
        motion = animator; animator.startAnimation(); updateVisibleLabels()
    }
    private func stopMotion() {
        guard let motion else { return }
        let offset = scroll.layer.presentation()?.bounds.origin ?? scroll.contentOffset
        let frame = viewport.layer.presentation()?.frame ?? viewport.frame
        if motion.state == .active { motion.stopAnimation(true) }; self.motion = nil
        UIView.performWithoutAnimation { scroll.contentOffset = offset; viewport.frame = frame }
    }
    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
        guard active else { return }
        let point = recognizer.location(in: scroll)
        if !landscape, let index = labels.first(where: { $0.value.frame.contains(point) })?.key, lines.indices.contains(index) {
            player?.seek(lines[index].time)
        } else { manualUntil = 0; toggle?() }
    }
    @objc private func toggleAccessibility() -> Bool { toggle?(); return true }
    func scrollViewDidScroll(_ scrollView: UIScrollView) { updateVisibleLabels() }
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { stopMotion(); resumeFollowing?.cancel(); manualUntil = .greatestFiniteMagnitude }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) { if !decelerate { scheduleFollowing() } }
    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { scheduleFollowing() }
    private func scheduleFollowing() {
        manualUntil = CACurrentMediaTime() + 4.5; resumeFollowing?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.moveToCurrent(animated: true) }
        resumeFollowing = work; DispatchQueue.main.asyncAfter(deadline: .now() + 4.5, execute: work)
    }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard active, point.y <= visibleHeight else { return nil }
        return super.hitTest(point, with: event)
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        resyncPlayhead()
        if window != nil { refreshHighlight() }
    }
    func stop() { stopMotion(); resumeFollowing?.cancel(); cancelSweepWork(); sweep.detach(); subscriptions.removeAll() }
}

private final class PlayerLyricLabel: UILabel {
    var activate: (() -> Void)?
    override func accessibilityActivate() -> Bool { activate?(); return true }
}

/// The dim and bright layers share the active line's rasterized text. Playback
/// moves just the mask over the current word (or its wrapped fragment).
@MainActor
private final class LyricSweep {
    private struct Fragment {
        let rect: CGRect
        let rightToLeft: Bool
    }

    private struct Cue {
        let fragment: Fragment
        let wordStart: Double
        let start: Double
        let end: Double

        var feather: CGFloat { min(7, fragment.rect.width * 0.65) }

        func edgePosition(at time: Double) -> CGFloat {
            let progress = CGFloat(min(1, max(0, (time - start) / (end - start))))
            let width = fragment.rect.width + feather
            return fragment.rightToLeft ? fragment.rect.width - width * progress : width * (progress - 1)
        }
    }

    private struct Prepared {
        let index: Int
        let size: CGSize
        let scale: CGFloat
        let textFrame: CGRect
        let cues: [Cue]
        let bitmap: CGImage
    }

    private let text = CALayer()
    private let bright = CALayer()
    private let mask = CALayer()
    private let completed = CAShapeLayer()
    private let wordClip = CALayer()
    private let gradient = CAGradientLayer()
    private weak var label: UILabel?
    private var font: UIFont?
    private var ink: UIColor?
    private var layoutSize = CGSize.zero
    private var cues: [Cue] = []
    private var shown = -1
    private var activeCue: Int?
    private var prepared: Prepared?

    init() {
        text.opacity = 0.40
        bright.mask = mask
        completed.fillColor = UIColor.white.cgColor
        mask.addSublayer(completed)
        wordClip.masksToBounds = true
        mask.addSublayer(wordClip)
        wordClip.addSublayer(gradient)
        gradient.anchorPoint = .zero
        gradient.colors = [UIColor.white.cgColor, UIColor.white.cgColor, UIColor.clear.cgColor]
    }

    func isAttached(to label: UILabel) -> Bool { self.label === label }

    func prepareNext(index: Int, line: LyricLine, nextLine: Double, size: CGSize, scale: CGFloat, font: UIFont, ink: UIColor) {
        prepared = makeLayout(index: index, line: line, nextLine: nextLine, size: size, scale: scale, font: font, ink: ink)
    }

    func discardPrepared() { prepared = nil }

    func attach(to label: UILabel, index: Int, line: LyricLine, nextLine: Double, font: UIFont, ink: UIColor) -> Bool {
        if isAttached(to: label), layoutSize == label.bounds.size,
           self.font == font, self.ink?.isEqual(ink) == true { return true }
        detach()
        let size = label.bounds.size
        let scale = max(1, label.traitCollection.displayScale)
        let layout: Prepared?
        if let prepared, prepared.index == index, prepared.size == size, prepared.scale == scale {
            layout = prepared
            self.prepared = nil
        } else {
            layout = makeLayout(index: index, line: line, nextLine: nextLine, size: size, scale: scale, font: font, ink: ink)
        }
        guard let layout else { return false }
        let bounds = CGRect(origin: .zero, size: layout.textFrame.size)
        cues = layout.cues
        text.contents = layout.bitmap
        bright.contents = layout.bitmap
        text.frame = layout.textFrame
        bright.frame = layout.textFrame
        mask.frame = bounds
        completed.frame = bounds
        label.layer.addSublayer(text)
        label.layer.addSublayer(bright)
        self.label = label
        layoutSize = size
        self.font = font
        self.ink = ink
        return true
    }

    private func makeLayout(index: Int, line: LyricLine, nextLine: Double, size: CGSize,
                            scale: CGFloat, font: UIFont, ink: UIColor) -> Prepared? {
        guard size.width > 0, size.height > 0, size.width * size.height * scale * scale <= 3_000_000 else { return nil }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping
        let storage = NSTextStorage(string: line.text, attributes: [
            .font: font, .foregroundColor: ink, .paragraphStyle: paragraph
        ])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: size.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        let glyphs = layout.glyphRange(for: container)
        let used = layout.usedRect(for: container)
        // Match the UILabel's vertical centering when a shorter active line
        // shares a frame sized to fit both active and inactive typography.
        let origin = CGPoint(x: 0, y: (size.height - used.height) / 2 - used.minY)
        let bounds = CGRect(origin: .zero, size: size)
        let textFrame = used.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -3, dy: -2).integral.intersection(bounds)
        guard !textFrame.isEmpty else { return nil }
        let drawOrigin = CGPoint(x: origin.x - textFrame.minX, y: origin.y - textFrame.minY)
        let imageBounds = CGRect(origin: .zero, size: textFrame.size)

        var timed: [Cue] = []
        var wordIndex = 0
        while wordIndex < line.words.count {
            let offset = line.words[wordIndex].offset
            let start = line.time + offset
            var end = wordIndex + 1
            while end < line.words.count, line.words[end].offset == offset { end += 1 }
            let nextWord = end < line.words.count ? line.time + line.words[end].offset : .infinity
            let words = line.words[wordIndex..<end]
            let explicitEnd = words.compactMap(\.endOffset).max().map { line.time + $0 }
            let fallbackEnd = nextWord.isFinite ? nextWord : start + 0.22
            let finish = max(start, min(explicitEnd ?? fallbackEnd, min(nextWord, nextLine)))
            let fragments = words.flatMap { word -> [Fragment] in
                guard word.range.location < storage.length, NSMaxRange(word.range) <= storage.length else { return [] }
                let range = layout.glyphRange(forCharacterRange: word.range, actualCharacterRange: nil)
                guard range.length > 0 else { return [] }
                var level: UInt8 = 0
                _ = layout.getGlyphs(in: NSRange(location: range.location, length: 1), glyphs: nil,
                                     properties: nil, characterIndexes: nil, bidiLevels: &level)
                let rightToLeft = !level.isMultiple(of: 2)
                var boxes: [Fragment] = []
                layout.enumerateEnclosingRects(forGlyphRange: range, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { rect, _ in
                    let box = rect.offsetBy(dx: drawOrigin.x, dy: drawOrigin.y).intersection(imageBounds)
                    if box.width > 0, box.height > 0 { boxes.append(Fragment(rect: box, rightToLeft: rightToLeft)) }
                }
                return boxes
            }
            let width = fragments.reduce(CGFloat.zero) { $0 + $1.rect.width }
            var passed: CGFloat = 0
            for fragment in fragments {
                let from = start + (finish - start) * Double(passed / width)
                passed += fragment.rect.width
                let to = start + (finish - start) * Double(passed / width)
                timed.append(Cue(fragment: fragment, wordStart: start, start: from, end: to))
            }
            wordIndex = end
        }
        guard !timed.isEmpty else { return nil }

        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.preferredRange = .standard
        let image = UIGraphicsImageRenderer(size: textFrame.size, format: format).image { _ in
            layout.drawGlyphs(forGlyphRange: glyphs, at: drawOrigin)
        }
        guard let bitmap = image.cgImage else { return nil }
        return Prepared(index: index, size: size, scale: scale, textFrame: textFrame, cues: timed, bitmap: bitmap)
    }

    func setProgress(at time: Double, reducedMotion: Bool) {
        guard !cues.isEmpty else { return }
        // This lookup also handles a backwards jump within the same line.
        var low = 0
        var high = cues.count
        while low < high {
            let mid = (low + high) / 2
            let start = reducedMotion ? cues[mid].wordStart : cues[mid].start
            if start <= time { low = mid + 1 } else { high = mid }
        }
        let current = low - 1
        let sweeping = current >= 0 && !reducedMotion && time < cues[current].end
        let count = sweeping ? current : low
        let nextCue: Int? = sweeping ? current : nil
        let edge = nextCue.map { cues[$0].edgePosition(at: time) }
        let edgeChanged = edge.map { $0 != gradient.position.x } ?? false
        guard shown != count || nextCue != activeCue || edgeChanged else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if shown != count {
            let path = CGMutablePath()
            for cue in cues.prefix(count) { path.addRect(cue.fragment.rect) }
            completed.path = path
            shown = count
        }
        if activeCue != nextCue {
            activeCue = nextCue
            wordClip.isHidden = !sweeping
            if let nextCue {
                let cue = cues[nextCue]
                let rect = cue.fragment.rect
                let stripWidth = rect.width + cue.feather
                wordClip.frame = rect
                gradient.bounds = CGRect(x: 0, y: 0, width: stripWidth, height: rect.height)
                let rtl = cue.fragment.rightToLeft
                gradient.startPoint = CGPoint(x: rtl ? 1 : 0, y: 0.5)
                gradient.endPoint = CGPoint(x: rtl ? 0 : 1, y: 0.5)
                gradient.locations = [0, NSNumber(value: Double(rect.width / stripWidth)), 1]
            }
        }
        if let edge { gradient.position = CGPoint(x: edge, y: 0) }
    }

    func detach() {
        text.removeFromSuperlayer()
        bright.removeFromSuperlayer()
        text.contents = nil
        bright.contents = nil
        completed.path = nil
        wordClip.isHidden = true
        activeCue = nil
        cues.removeAll()
        shown = -1
        label = nil
        layoutSize = .zero
        font = nil
        ink = nil
    }
}
