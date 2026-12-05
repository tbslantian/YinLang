import SwiftUI
import UIKit
import QuartzCore
import CoreImage

struct PlayerArtworkSurface: UIViewRepresentable {
    let url: URL?
    let book: Bool
    let vinyl: Bool
    let playing: Bool
    let active: Bool
    func makeUIView(context: Context) -> PlayerArtworkCanvas { PlayerArtworkCanvas(frame: .zero) }
    func updateUIView(_ view: PlayerArtworkCanvas, context: Context) {
        view.configure(url: url, book: book, vinyl: vinyl, playing: playing, active: active)
    }
    static func dismantleUIView(_ view: PlayerArtworkCanvas, coordinator: ()) { view.stop() }
}

// Cover and record layers share one decoded bitmap and stay mounted while the
// user changes style. No UIHostingController or SwiftUI ring tree is created.
final class PlayerArtworkCanvas: UIView {
    private let shadow = UIView()
    private let cover = UIImageView()
    private let disc = UIView()
    private let label = UIImageView()
    private let hole = CALayer()
    private let tonearm = UIView()
    private let armOutline = CAShapeLayer()
    private let armMetal = CAShapeLayer()
    private let armPivot = CAShapeLayer()
    private let cartridge = CAShapeLayer()
    private let stylus = CAShapeLayer()
    private let parkedAngle = -CGFloat.pi * 38 / 180
    private var armEngaged = false
    private var grooves: [CAShapeLayer] = []
    private var load: Task<Void, Never>?
    private var imageKey = ""
    private var book = false
    private var vinyl = false
    private var active = false
    private var wantsPlaying = false
    private var measuredSize = CGSize.zero
    private var rotating = false
    private var angle = 0.0
    private var startedAt = 0.0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear; isUserInteractionEnabled = false
        cover.contentMode = .scaleAspectFill; cover.clipsToBounds = true; cover.layer.cornerRadius = 19
        disc.backgroundColor = UIColor(white: 0.06, alpha: 1); disc.isUserInteractionEnabled = false
        shadow.backgroundColor = .black; shadow.layer.cornerRadius = 19
        shadow.layer.shadowColor = UIColor.black.cgColor; shadow.layer.shadowOpacity = 0.25
        shadow.layer.shadowRadius = 8; shadow.layer.shadowOffset = CGSize(width: 0, height: 5)
        addSubview(shadow); addSubview(cover); addSubview(disc)
        for index in 0..<22 {
            let ring = CAShapeLayer(); ring.fillColor = UIColor.clear.cgColor
            ring.strokeColor = UIColor.white.withAlphaComponent(index % 3 == 0 ? 0.12 : 0.05).cgColor
            ring.lineWidth = 1; disc.layer.addSublayer(ring); grooves.append(ring)
        }
        label.contentMode = .scaleAspectFill; label.clipsToBounds = true; disc.addSubview(label)
        hole.backgroundColor = UIColor.black.cgColor; disc.layer.addSublayer(hole)
        disc.alpha = 0

        // A sibling of the rotating disc keeps the pickup over the groove.
        tonearm.isUserInteractionEnabled = false
        tonearm.alpha = 0
        tonearm.layer.anchorPoint = CGPoint(x: 0.84, y: 0.08)
        tonearm.layer.setAffineTransform(CGAffineTransform(rotationAngle: parkedAngle))
        addSubview(tonearm)
        for shaft in [armOutline, armMetal] {
            shaft.fillColor = nil
            shaft.lineCap = .round
            shaft.lineJoin = .round
            tonearm.layer.addSublayer(shaft)
        }
        armOutline.strokeColor = UIColor(rgb: 0x17221f).cgColor
        armMetal.strokeColor = UIColor(rgb: 0xc6d0c9).cgColor
        armPivot.fillColor = UIColor(rgb: 0xa3b0a9).cgColor
        armPivot.strokeColor = UIColor(rgb: 0x17221f).cgColor
        cartridge.fillColor = UIColor(rgb: 0x26332e).cgColor
        cartridge.strokeColor = UIColor(rgb: 0xd0dad4).cgColor
        stylus.fillColor = UIColor(rgb: 0xf1f6f2).cgColor
        for part in [armPivot, cartridge, stylus] { tonearm.layer.addSublayer(part) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func configure(url: URL?, book: Bool, vinyl: Bool, playing: Bool, active: Bool) {
        let changedBook = self.book != book
        let changedStyle = self.vinyl != (vinyl && !book)
        let firstAppearance = !self.active && active
        self.book = book; self.vinyl = vinyl && !book; self.active = active; wantsPlaying = playing
        if changedBook || cover.backgroundColor == nil {
            cover.backgroundColor = UIColor(rgb: book ? 0xf1e2cc : 0x39474f)
            label.backgroundColor = cover.backgroundColor
        }
        let key = url.map(ArtworkCache.key) ?? (book ? "placeholder-book" : "placeholder-music")
        if key != imageKey {
            imageKey = key; load?.cancel()
            let placeholder = book ? UIImage(named: "android-hero_books") : nil
#if DEBUG
            if let url, url.scheme == "fixture" {
                setBitmap(UIImage(named: String(url.absoluteString.dropFirst("fixture:".count))))
            } else {
                setBitmap(url == nil ? placeholder : url.flatMap { ArtworkCache.shared.memoryImage($0) })
                loadBitmap(url, key: key, placeholder: placeholder)
            }
#else
            setBitmap(url == nil ? placeholder : url.flatMap { ArtworkCache.shared.memoryImage($0) })
            loadBitmap(url, key: key, placeholder: placeholder)
#endif
        }
        if changedBook { measuredSize = .zero; setNeedsLayout() }
        if changedStyle || firstAppearance {
            let changes = {
                self.cover.alpha = self.vinyl ? 0 : 1; self.shadow.alpha = self.vinyl ? 0 : 1
                self.disc.alpha = self.vinyl ? 1 : 0; self.tonearm.alpha = self.disc.alpha
            }
            if active && !firstAppearance && !UIAccessibility.isReduceMotionEnabled {
                UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: changes)
            } else {
                cover.layer.removeAnimation(forKey: "opacity")
                shadow.layer.removeAnimation(forKey: "opacity")
                disc.layer.removeAnimation(forKey: "opacity")
                tonearm.layer.removeAnimation(forKey: "opacity")
                UIView.performWithoutAnimation(changes)
            }
        }
        updateRotation()
        updateTonearm()
    }
    private func loadBitmap(_ url: URL?, key: String, placeholder: UIImage?) {
        guard let url else { return }
        load = Task { [weak self] in
            let cached = await ArtworkCache.shared.cachedImage(url)
            guard !Task.isCancelled, let self, imageKey == key else { return }
            // A new song never inherits the old song's cover. Disk hits appear
            // before revalidation; missing music covers keep a plain background.
            setBitmap(cached ?? placeholder)
            let bitmap = await ArtworkCache.shared.image(url)
            guard !Task.isCancelled, imageKey == key, let bitmap else { return }
            setBitmap(bitmap)
        }
    }
    private func setBitmap(_ bitmap: UIImage?) { cover.image = bitmap; label.image = bitmap }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard measuredSize != bounds.size else { return }; measuredSize = bounds.size
        let edge = min(bounds.width, bounds.height)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let coverEdge = edge * (book ? 0.77 : 1)
        cover.frame = CGRect(x: (bounds.width - coverEdge) / 2, y: (bounds.height - coverEdge) / 2, width: coverEdge, height: coverEdge)
        shadow.frame = cover.frame
        shadow.layer.shadowPath = UIBezierPath(roundedRect: shadow.bounds, cornerRadius: 19).cgPath
        disc.bounds = CGRect(x: 0, y: 0, width: edge, height: edge)
        disc.center = CGPoint(x: bounds.midX, y: bounds.midY); disc.layer.cornerRadius = edge / 2
        let labelEdge = edge * 0.68
        for (index, ring) in grooves.enumerated() {
            ring.frame = disc.bounds
            // Keep the grooves inside the visible vinyl rim at any stage size.
            let fraction = CGFloat(index) / CGFloat(max(1, grooves.count - 1))
            let inset = edge * (0.025 + 0.125 * fraction)
            ring.lineWidth = max(0.35, min(1, edge / 350))
            ring.path = edge > 0 ? UIBezierPath(ovalIn: disc.bounds.insetBy(dx: inset, dy: inset)).cgPath : nil
        }
        label.frame = CGRect(x: (edge - labelEdge) / 2, y: (edge - labelEdge) / 2, width: labelEdge, height: labelEdge)
        label.layer.cornerRadius = labelEdge / 2
        hole.frame = CGRect(x: (edge - 13) / 2, y: (edge - 13) / 2, width: 13, height: 13); hole.cornerRadius = 6.5
        layoutTonearm(edge: edge)
        CATransaction.commit()
    }
    private func layoutTonearm(edge: CGFloat) {
        let area = CGRect(x: 0, y: 0, width: edge, height: edge)
        let anchor = tonearm.layer.anchorPoint
        let pivot = CGPoint(x: edge * anchor.x, y: edge * anchor.y)
        let tip = CGPoint(x: edge * 0.82, y: edge * 0.275)
        tonearm.layer.bounds = area
        tonearm.layer.position = CGPoint(x: bounds.midX - edge / 2 + pivot.x, y: bounds.midY - edge / 2 + pivot.y)
        for part in [armOutline, armMetal, armPivot, cartridge, stylus] { part.frame = area }

        let shaft = UIBezierPath()
        shaft.move(to: pivot)
        shaft.addLine(to: CGPoint(x: edge * 0.869, y: edge * 0.205))
        shaft.addLine(to: tip)
        armOutline.path = shaft.cgPath; armOutline.lineWidth = edge * 0.023
        armMetal.path = shaft.cgPath; armMetal.lineWidth = edge * 0.014
        armPivot.path = UIBezierPath(ovalIn: CGRect(x: pivot.x - edge * 0.034, y: pivot.y - edge * 0.034,
                                                   width: edge * 0.068, height: edge * 0.068)).cgPath
        armPivot.lineWidth = edge * 0.008
        cartridge.path = UIBezierPath(roundedRect: CGRect(x: tip.x - edge * 0.018, y: tip.y - edge * 0.020,
                                                          width: edge * 0.037, height: edge * 0.038),
                                      cornerRadius: edge * 0.008).cgPath
        cartridge.lineWidth = edge * 0.004
        stylus.path = UIBezierPath(ovalIn: CGRect(x: tip.x - edge * 0.010, y: tip.y + edge * 0.005,
                                                 width: edge * 0.017, height: edge * 0.017)).cgPath
    }
    private func updateTonearm() {
        let visible = active && vinyl && window != nil
        let engaged = visible && wantsPlaying
        guard engaged != armEngaged else { return }
        let arm = tonearm.layer
        let current = arm.presentation()?.affineTransform() ?? arm.affineTransform()
        let target: CGFloat = engaged ? 0 : parkedAngle
        armEngaged = engaged
        CATransaction.begin(); CATransaction.setDisableActions(true)
        arm.removeAnimation(forKey: "tonearm")
        arm.setAffineTransform(CGAffineTransform(rotationAngle: target))
        CATransaction.commit()
        if visible && !UIAccessibility.isReduceMotionEnabled {
            let motion = CABasicAnimation(keyPath: "transform.rotation.z")
            motion.fromValue = atan2(current.b, current.a)
            motion.toValue = target
            motion.duration = 0.24
            motion.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            arm.add(motion, forKey: "tonearm")
        }
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateRotation()
        updateTonearm()
    }
    private func updateRotation() {
        let shouldRotate = active && vinyl && wantsPlaying && window != nil && !UIAccessibility.isReduceMotionEnabled
        guard shouldRotate != rotating || (rotating && disc.layer.animation(forKey: "vinyl-rotation") == nil) else { return }
        let now = CACurrentMediaTime()
        if rotating {
            if let visible = disc.layer.presentation() { angle = atan2(Double(visible.transform.m12), Double(visible.transform.m11)) }
            else { angle = (angle + (now - startedAt) * 2 * .pi / 24).truncatingRemainder(dividingBy: 2 * .pi) }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            disc.layer.setValue(angle, forKeyPath: "transform.rotation.z"); disc.layer.removeAnimation(forKey: "vinyl-rotation")
            CATransaction.commit(); rotating = false
        }
        guard shouldRotate else { return }
        let motion = CABasicAnimation(keyPath: "transform.rotation.z")
        motion.fromValue = angle; motion.toValue = angle + 2 * .pi; motion.duration = 24
        motion.timingFunction = CAMediaTimingFunction(name: .linear); motion.repeatCount = .infinity
        disc.layer.add(motion, forKey: "vinyl-rotation"); startedAt = now; rotating = true
    }
    func stop() { active = false; updateRotation(); updateTonearm(); load?.cancel() }
}

struct PlayerBackdropContrast: Equatable {
    let controlsLight: Bool
    let lyricsLight: Bool
}

struct PlayerBackdrop: View, Equatable {
    let url: URL?
    let size: CGSize
    let dark: Bool
    var theme: PlayerTheme = .classic
    var lyricsFocused = false
    var landscape = false
    var expandedLyrics = false
    var onContrast: ((PlayerBackdropContrast?) -> Void)? = nil
    @State private var images: PlayerBackdropImages?
    private var bucket: Int { Int((size.width / max(1, size.height) * 20).rounded()) }
    private var blurRadius: CGFloat { theme.isGlass ? 18 : theme.hasWaveform ? 2 : 75 * 160 / max(1, size.width) }
    private var lyricSize: CGSize {
        guard theme.hasWaveform, size.width > 0, size.height > 0 else { return .zero }
        let scale = 360 / max(size.width, size.height)
        return CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
    }
    private var request: String {
        let dimensions = lyricSize
        return (url.map(ArtworkCache.key) ?? "none") + ":\(bucket):\(theme.rawValue):\(Int((blurRadius * 2).rounded())):\(dimensions.width)x\(dimensions.height)"
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.url == rhs.url && lhs.size == rhs.size && lhs.dark == rhs.dark && lhs.theme == rhs.theme &&
        lhs.lyricsFocused == rhs.lyricsFocused &&
        lhs.landscape == rhs.landscape && lhs.expandedLyrics == rhs.expandedLyrics
    }
    var body: some View {
        let showLyricCover = theme.hasWaveform && lyricsFocused
        let displayed = showLyricCover ? images?.lyrics ?? images?.themed : images?.themed
        let bitmap = dark ? (displayed?.nightImage ?? displayed?.image) : displayed?.image
        let contrast = theme.hasWaveform ? displayed?.contrast(landscape: landscape, expanded: expandedLyrics) : nil
        Group {
            if let bitmap {
                Image(uiImage: bitmap).resizable().scaledToFill().frame(width: size.width, height: size.height).clipped()
                    .opacity(theme.hasWaveform ? 1 : dark ? 0.35 : 0.22)
            }
            else { Color.clear }
        }.onChange(of: contrast, initial: true) { _, value in onContrast?(value) }
        .task(id: request) {
            guard let url else { images = nil; return }
            let source: UIImage?
#if DEBUG
            if url.scheme == "fixture" { source = UIImage(named: String(url.absoluteString.dropFirst("fixture:".count))) }
            else { source = await ArtworkCache.shared.image(url) }
#else
            source = await ArtworkCache.shared.image(url)
#endif
            guard !Task.isCancelled else { return }
            guard let cgImage = source?.cgImage else { images = nil; return }
            let rendered = await PlayerBackdropRenderer.shared.render(cgImage, key: request, aspect: CGFloat(max(1, bucket)) / 20,
                                                                      radius: blurRadius, fullCover: theme.hasWaveform, lyricSize: lyricSize)
            guard !Task.isCancelled else { return }; images = rendered
        }
    }
}

private struct PlayerBackdropImage {
    let image: UIImage
    var nightImage: UIImage? = nil
    var lightSamples: [Bool] = []
    static let grid = 24

    func contrast(landscape: Bool, expanded: Bool) -> PlayerBackdropContrast? {
        guard !lightSamples.isEmpty else { return nil }
        let controlsLight = prefersLightInk(x: (landscape ? 0.53 : 0.08)...0.92, y: 0.71...0.96)
        let lyricsBottom = expanded ? 0.85 : landscape ? 0.53 : 0.70
        let lyricsLight = prefersLightInk(x: (landscape ? 0.52 : 0.10)...0.90, y: 0.15...lyricsBottom)
        return PlayerBackdropContrast(controlsLight: controlsLight, lyricsLight: lyricsLight)
    }

    private func prefersLightInk(x: ClosedRange<Double>, y: ClosedRange<Double>) -> Bool {
        let grid = Self.grid
        var bright = 0
        for row in 0..<5 {
            let dy = (Double(row) + 0.5) / 5
            let py = Int(Double(grid) * (y.lowerBound + (y.upperBound - y.lowerBound) * dy))
            for column in 0..<5 {
                let dx = (Double(column) + 0.5) / 5
                let px = Int(Double(grid) * (x.lowerBound + (x.upperBound - x.lowerBound) * dx))
                if lightSamples[py * grid + px] { bright += 1 }
            }
        }
        return bright < 13
    }
}

private final class PlayerBackdropImages: @unchecked Sendable {
    let themed: PlayerBackdropImage
    let lyrics: PlayerBackdropImage?

    init(themed: PlayerBackdropImage, lyrics: PlayerBackdropImage?) {
        self.themed = themed
        self.lyrics = lyrics
    }
}

// The reusable CIContext and cached, small bitmap live off the main actor. No
// full-screen blur filter participates in player layout or transition frames.
private actor PlayerBackdropRenderer {
    static let shared = PlayerBackdropRenderer()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private let cache = NSCache<NSString, PlayerBackdropImages>()
    init() { cache.totalCostLimit = 4 * 1_048_576 }
    func render(_ image: CGImage, key: String, aspect: CGFloat, radius: CGFloat, fullCover: Bool,
                lyricSize: CGSize) -> PlayerBackdropImages? {
        if let cached = cache.object(forKey: key as NSString) { return cached }
        // Match Android AlbumBackdrop's 144px longest-edge theme sample. The
        // soft full-screen image is rendered once, independently of controls.
        let ratio = max(0.2, aspect)
        let width: CGFloat = fullCover ? (144 * min(1, ratio)).rounded() : 160
        let height: CGFloat = fullCover ? (144 / max(1, ratio)).rounded() : max(48, min(360, (160 / ratio).rounded()))
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        let source = CIImage(cgImage: image)
        let result = blurredCover(source, in: rect, zoom: fullCover ? 1.04 : 1, radius: radius)
        guard let themed = makeImage(result, in: rect, fullCover: fullCover) else { return nil }
        // Use a finer sample and the minimum aspect-fill scale for lyrics.
        // The larger sample also keeps detail on wide screens.
        var lyrics: PlayerBackdropImage?
        if lyricSize != .zero {
            let lyricRect = CGRect(origin: .zero, size: lyricSize)
            let lyricCover = blurredCover(source, in: lyricRect, zoom: 1, radius: 2.5)
            lyrics = makeImage(lyricCover, in: lyricRect, fullCover: true)
        }
        let images = PlayerBackdropImages(themed: themed, lyrics: lyrics)
        let lyricPixels = lyrics == nil ? 0 : lyricSize.width * lyricSize.height
        cache.setObject(images, forKey: key as NSString, cost: Int((width * height + lyricPixels) * (fullCover ? 8 : 4)))
        return images
    }

    private func makeImage(_ source: CIImage, in rect: CGRect, fullCover: Bool) -> PlayerBackdropImage? {
        guard let original = context.createCGImage(source, from: rect, format: .RGBA8, colorSpace: sRGB) else { return nil }
        let dayImage = UIImage(cgImage: original)
        guard fullCover else { return PlayerBackdropImage(image: dayImage) }
        // Both tones share the same blur and crop. Switching appearance just
        // selects a bitmap and keeps the current cover request intact.
        let night = applyNightTone(original, rect: rect)
        return PlayerBackdropImage(image: dayImage, nightImage: UIImage(cgImage: night),
                                   lightSamples: sampleBrightness(original))
    }

    private func applyNightTone(_ image: CGImage, rect: CGRect) -> CGImage {
        guard let bitmap = rgbaBitmap(width: image.width, height: image.height),
              let pixels = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { return image }
        bitmap.setBlendMode(.copy)
        bitmap.draw(image, in: rect)
        for row in 0..<image.height {
            for column in 0..<image.width {
                let pixel = pixels + row * bitmap.bytesPerRow + column * 4
                let alpha = Float(pixel[3])
                guard alpha > 0 else { continue }
                let weighted: Float = 54 * Float(pixel[0]) + 183 * Float(pixel[1]) + 19 * Float(pixel[2])
                let gain: Float = 0.82 / (1 + 0.82 * weighted / (256 * alpha))
                for channel in 0..<3 { pixel[channel] = UInt8((Float(pixel[channel]) * gain).rounded()) }
            }
        }
        return bitmap.makeImage() ?? image
    }

    private func sampleBrightness(_ image: CGImage) -> [Bool] {
        let grid = PlayerBackdropImage.grid
        guard let bitmap = rgbaBitmap(width: grid, height: grid),
              let pixels = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { return [] }
        bitmap.setBlendMode(.copy)
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(grid), height: CGFloat(grid)))
        return (0..<(grid * grid)).map { index in
            let pixel = pixels + (index / grid) * bitmap.bytesPerRow + (index % grid) * 4
            let fallback = Double(255 - pixel[3]) * 0.92
            func linear(_ channel: Int) -> Double {
                let value = (Double(pixel[channel]) + fallback) / 255
                return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(0) + 0.7152 * linear(1) + 0.0722 * linear(2) >= 0.23
        }
    }

    private func rgbaBitmap(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
    }

    private func blurredCover(_ source: CIImage, in rect: CGRect, zoom: CGFloat, radius: CGFloat) -> CIImage {
        let scale = max(rect.width / source.extent.width, rect.height / source.extent.height) * zoom
        let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let centered = scaled.transformed(by: CGAffineTransform(translationX: (rect.width - scaled.extent.width) / 2,
                                                                y: (rect.height - scaled.extent.height) / 2))
        return centered.cropped(to: rect).clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius]).cropped(to: rect)
    }
}
