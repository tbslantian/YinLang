import SwiftUI
import AVKit
import MediaPlayer
import QuartzCore
import Combine

struct MiniPlayer: View {
    let player: Player
    let expansion: MiniPlayerExpansion
    var body: some View {
        VStack(spacing: 0) {
            PlayerNotice(state: player.notices, aboveMiniPlayer: true).padding(.horizontal, 16)
            MiniPlayerContent(player: player, expansion: expansion)
                .accessibilityElement(children: .contain).accessibilityIdentifier("mini-player")
        }
        .fixedSize(horizontal: false, vertical: true)
        .transaction { $0.animation = nil }
    }
}

@MainActor
private final class MiniPlayerState: ObservableObject {
    @Published private(set) var current: MediaItem?
    @Published private(set) var playing: Bool
    @Published private(set) var lines: [LyricLine]
    private var subscriptions = Set<AnyCancellable>()

    init(_ player: Player) {
        current = player.current; playing = player.playing
        lines = player.lyrics
        player.$queueState.map(\.current).removeDuplicates()
            .sink { [weak self] in self?.current = $0 }.store(in: &subscriptions)
        player.$playing.removeDuplicates()
            .sink { [weak self] in self?.playing = $0 }.store(in: &subscriptions)
        player.$lyrics.removeDuplicates()
            .sink { [weak self] in self?.lines = $0 }.store(in: &subscriptions)
    }
}

struct MiniPlayerContent: View {
    let player: Player
    let expansion: MiniPlayerExpansion?
    let previewControl: Bool?
    @StateObject private var state: MiniPlayerState
    @AppStorage("mini-lyrics") private var lyricMode = "off"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var trackingDrag = false
    @State private var verticalDrag: Bool?
    init(player: Player, expansion: MiniPlayerExpansion? = nil, previewControl: Bool? = nil) {
        self.player = player
        self.expansion = expansion
        self.previewControl = previewControl
        _state = StateObject(wrappedValue: MiniPlayerState(player))
    }
    // Reserve the selected display mode even before lyrics arrive.
    private var contentHeight: CGFloat { lyricMode == "double" ? 64 : 48 }
    var body: some View {
        if let item = state.current {
            HStack(spacing: 6) {
                MiniPlayerCover(player: player, item: item, playing: state.playing, previewControl: previewControl)
                Button { player.showPlayer = true } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        MiniPlayerText(item: item, lines: state.lines, lyricMode: lyricMode, clock: player.progress)
                            .frame(maxWidth: .infinity, alignment: .leading).frame(height: contentHeight - 8).clipped()
                        MiniPlayerProgress(clock: player.progress).frame(height: 3).padding(.top, 1)
                    }.frame(maxWidth: .infinity, alignment: .leading).frame(height: contentHeight).contentShape(Rectangle())
                }.buttonStyle(.plain).frame(maxWidth: .infinity).accessibilityIdentifier("mini-open-player")
                HStack(spacing: 0) {
                    Button { player.previous() } label: { YLIcon(systemName: "backward.end.fill", size: 21).frame(width: 44, height: 48).contentShape(Rectangle()) }.accessibilityLabel("上一首").accessibilityIdentifier("mini-previous")
                    Button { player.next() } label: { YLIcon(systemName: "forward.end.fill", size: 21).frame(width: 44, height: 48).contentShape(Rectangle()) }.accessibilityLabel("下一首").accessibilityIdentifier("mini-next")
                    Button { player.showQueue = true } label: { YLIcon(systemName: "list.bullet", size: 21).frame(width: 44, height: 48).contentShape(Rectangle()) }.accessibilityLabel("播放队列").accessibilityIdentifier("mini-queue")
                }.buttonStyle(.plain).foregroundStyle(Palette.accent).fixedSize(horizontal: true, vertical: false)
            }.frame(maxWidth: .infinity).frame(height: contentHeight)
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(Palette.paper.opacity(0.95), in: RoundedRectangle(cornerRadius: 30))
                .overlay { RoundedRectangle(cornerRadius: 30).stroke(.white.opacity(0.25), lineWidth: 1) }
                .shadow(color: .black.opacity(0.1), radius: 6, y: 2)
                .transformAnchorPreference(key: MiniPlayerBounds.self, value: .bounds) { value, anchor in
                    if expansion != nil { value.bar = anchor }
                }
                .modifier(MiniPlayerDragVisibility(expansion: expansion))
                .simultaneousGesture(openingDrag, including: expansion == nil ? .none : .all)
                .onChange(of: trackingDrag) { _, tracking in
                    if !tracking, verticalDrag != nil {
                        // SwiftUI may reset GestureState before delivering onEnded.
                        Task { @MainActor in
                            guard !trackingDrag, verticalDrag != nil else { return }
                            verticalDrag = nil
                            expansion?.settle(open: false, player: player, animation: settleAnimation)
                        }
                    }
                }
                .onDisappear {
                    expansion?.settle(open: false, player: player, animation: nil)
                }
                .padding(.horizontal, expansion == nil ? 0 : 14)
                .padding(.bottom, expansion == nil ? 0 : 10)
                .padding(.top, expansion == nil ? 0 : 5)
                // Keep notice changes separate from the mini-player layout.
                .transaction { $0.animation = nil }
        }
    }

    private var settleAnimation: Animation? { reduceMotion ? nil : .easeOut(duration: 0.28) }

    private var openingDrag: some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .updating($trackingDrag) { _, tracking, _ in tracking = true }
            .onChanged { value in
                if verticalDrag == nil {
                    verticalDrag = -value.translation.height > abs(value.translation.width) * 1.25
                }
                if verticalDrag == true { expansion?.move(-value.translation.height) }
            }
            .onEnded { value in
                let isVertical = verticalDrag == true
                verticalDrag = nil
                guard isVertical, let expansion else { return }
                let distance = -value.translation.height
                let prediction = -value.predictedEndTranslation.height
                let threshold = max(32, (value.startLocation.y - 32) * 0.30)
                let enough = distance >= threshold || (distance >= 24 && prediction - distance >= 72)
                expansion.settle(open: enough && prediction >= distance - 64, player: player, animation: settleAnimation)
            }
    }
}

private struct MiniPlayerDragVisibility: ViewModifier {
    let expansion: MiniPlayerExpansion?
    func body(content: Content) -> some View {
        if let expansion { SourceBarVisibility(expansion: expansion, content: content) }
        else { content }
    }
}

private struct SourceBarVisibility<Content: View>: View {
    @ObservedObject var expansion: MiniPlayerExpansion
    let content: Content
    var body: some View {
        // Preserve hit testing on the original bar while its visible copy moves.
        content.opacity(expansion.active ? 0.001 : 1)
    }
}

private struct MiniPlayerText: View {
    let item: MediaItem
    let lines: [LyricLine]
    let lyricMode: String
    @ObservedObject var clock: PlayerProgressClock
    private func activeIndex() -> Int? {
        guard lyricMode != "off" else { return nil }
        var low = 0, high = lines.count
        while low < high {
            let middle = (low + high) / 2
            if lines[middle].time <= clock.elapsed { low = middle + 1 }
            else { high = middle }
        }
        return low > 0 ? low - 1 : nil
    }
    var body: some View {
        let active = activeIndex()
        let subtitle = active.map { lines[$0].text } ?? item.subtitle
        let next = active.flatMap { lines.indices.contains($0 + 1) ? lines[$0 + 1].text : nil } ?? ""
        VStack(alignment: .leading, spacing: 4) {
            Text(item.title).font(.system(size: 15, weight: .bold)).foregroundStyle(Palette.ink).lineLimit(1)
            Text(subtitle).font(.system(size: 12)).foregroundStyle(active == nil ? Palette.muted : Palette.accent).lineLimit(1)
            if lyricMode == "double" {
                Text(next).font(.system(size: 11)).foregroundStyle(Palette.muted).lineLimit(1).frame(height: 14)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

private struct MiniPlayerProgress: View {
    @ObservedObject var clock: PlayerProgressClock
    var body: some View {
        let value = clock.duration > 0 ? min(1, max(0, clock.elapsed / clock.duration)) : 0
        GeometryReader { proxy in
            Capsule().fill(Palette.soft).overlay(alignment: .leading) {
                Capsule().fill(Palette.accent).frame(width: proxy.size.width * value)
            }
        }
    }
}

private struct MiniPlayerCover: View {
    let player: Player
    let item: MediaItem
    let playing: Bool
    let previewControl: Bool?
    @State private var coverControlVisible = true
    @State private var coverControlRevision = 0
    var body: some View {
        Button {
            player.toggle()
            coverControlVisible = true
            coverControlRevision += 1
        } label: {
            Artwork(item: item, size: 48).overlay {
                if previewControl ?? coverControlVisible {
                    Color.black.opacity(0.4)
                    YLIcon(systemName: playing ? "pause.fill" : "play.fill", size: 24).foregroundStyle(.white)
                }
            }.clipShape(RoundedRectangle(cornerRadius: 11)).contentShape(Rectangle())
                .animation(.easeOut(duration: 0.18), value: coverControlVisible)
        }.buttonStyle(.plain).accessibilityLabel(playing ? "暂停" : "播放").accessibilityIdentifier("mini-play-pause")
            .onLongPressGesture { player.showPlayer = true }
            .frame(width: 48, height: 48)
            .anchorPreference(key: MiniPlayerBounds.self, value: .bounds) {
                MiniPlayerBounds.Value(cover: previewControl == nil ? $0 : nil,
                                       coverControlVisible: previewControl == nil ? coverControlVisible : nil)
            }
            .task(id: coverControlRevision) {
                guard previewControl == nil else { return }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                withAnimation(.easeOut(duration: 0.18)) { coverControlVisible = false }
            }
    }
}

struct PlayerView: View {
    @EnvironmentObject private var player: Player
    let expansion: PlayerExpansionLayout
    let transition: MiniPlayerExpansion
    let interactive: Bool
    var body: some View {
        PlayerScreen(player: player, expansion: expansion, transition: transition, interactive: interactive)
    }
}

// Progress has its own publisher, so no identity-only equality gate is needed.
// Track changes must reach both the native artwork and SwiftUI metadata views.
private struct PlayerScreen: View {
    let engine: Player
    let expansion: PlayerExpansionLayout
    let transition: MiniPlayerExpansion
    let interactive: Bool
    @StateObject private var state: PlayerPresentationState
    @StateObject private var artworkSource = PlayerArtworkSource()
    @EnvironmentObject private var store: AppStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("player-dark") private var dark = true
    @AppStorage("player-dark-glow") private var glowDark = false
    @AppStorage("player-dark-night") private var nightDark = true
    @AppStorage("player-dark-space") private var spaceDark = false
    @AppStorage("player-dark-liquid") private var liquidDark = false
    @AppStorage("player-dark-obsidian") private var obsidianDark = true
    @AppStorage("player-vinyl") private var vinyl = false
    @AppStorage("player-vinyl-glow") private var glowVinyl = false
    @AppStorage("player-vinyl-night") private var nightVinyl = false
    @AppStorage("player-vinyl-space") private var spaceVinyl = false
    @AppStorage("player-vinyl-liquid") private var liquidVinyl = false
    @AppStorage("player-vinyl-obsidian") private var obsidianVinyl = false
    @AppStorage("player-theme") private var themeName = "classic"
    @AppStorage("personal-accent") private var personalAccent = "original"
    @AppStorage("player-keep-screen-on") private var keepScreenOn = false
    @AppStorage(PlayerTopBackPreferences.enabledKey) private var topBackEnabled = true
    @AppStorage(PlayerTopBackPreferences.transparencyKey) private var topBackTransparency = PlayerTopBackPreferences.defaultTransparency
    @State private var lyrics = false
    @State private var fullLyrics = false
    @State private var landscapeControlsHidden = false
    @State private var footerHeight: CGFloat = 0
    @State private var panel: Panel?
    @State private var closeAfterMenu = false
    @State private var backdropContrast: PlayerBackdropContrast?
    @GestureState private var trackingTopDrag = false
    @State private var verticalTopDrag: Bool?
    private enum Panel: Identifiable {
        case menu, sleep, cast, mode, queue, audio(PlaybackAudioDetails, trackID: String)
        var id: String {
            switch self {
            case .menu: return "menu"
            case .sleep: return "sleep"
            case .cast: return "cast"
            case .mode: return "mode"
            case .queue: return "queue"
            case .audio: return "audio"
            }
        }
    }
    init(player: Player, expansion: PlayerExpansionLayout, transition: MiniPlayerExpansion, interactive: Bool) {
        engine = player; self.expansion = expansion; self.transition = transition; self.interactive = interactive
        _state = StateObject(wrappedValue: PlayerPresentationState(player))
#if DEBUG
        _lyrics = State(initialValue: UITestFixtures.active && UITestFixtures.screen == "lyrics")
#endif
    }
    private var theme: PlayerTheme { state.current?.kind == "episode" ? .classic : PlayerTheme(rawValue: themeName) ?? .classic }
    private var themeBrightness: Binding<Bool> {
        switch theme {
        case .classic: return $dark
        case .glow: return $glowDark
        case .night: return $nightDark
        case .space: return $spaceDark
        case .liquid: return $liquidDark
        case .obsidian: return $obsidianDark
        }
    }
    private var themedDark: Bool { themeBrightness.wrappedValue }
    private var themedVinyl: Bool {
        get { switch theme { case .classic: return vinyl; case .glow: return glowVinyl; case .night: return nightVinyl; case .space: return spaceVinyl; case .liquid: return liquidVinyl; case .obsidian: return obsidianVinyl } }
        nonmutating set { switch theme { case .classic: vinyl = newValue; case .glow: glowVinyl = newValue; case .night: nightVinyl = newValue; case .space: spaceVinyl = newValue; case .liquid: liquidVinyl = newValue; case .obsidian: obsidianVinyl = newValue } }
    }
    private var controlInkIsLight: Bool {
        themedDark || (theme.hasWaveform && !(theme.isGlass && reduceTransparency) && backdropContrast?.controlsLight == true)
    }
    private var ink: Color { PlayerColors.ink(personalAccent, dark: controlInkIsLight) }
    private var muted: Color { PlayerColors.muted(personalAccent, dark: controlInkIsLight, glow: theme == .glow && !controlInkIsLight) }
    private var lyricInkIsLight: Bool {
        themedDark || (theme.hasWaveform && backdropContrast?.lyricsLight == true)
    }
    private var lyricInk: Color { PlayerColors.ink(personalAccent, dark: lyricInkIsLight) }
    private var controlEdge: Color {
        guard theme == .glow else { return .clear }
        return controlInkIsLight ? .black : .white
    }
    private var lyricEdge: UIColor? {
        guard theme == .glow else { return nil }
        return lyricInkIsLight ? .black : .white
    }
    private var accent: Color { theme == .obsidian && personalAccent == "original" ? Color(rgb: themedDark ? 0xff8079 : 0x8f3d3b) : PlayerColors.accent(personalAccent, dark: themedDark) }
    private var controlAccent: Color { controlInkIsLight && !themedDark ? PlayerColors.accent(personalAccent, dark: true) : accent }
    private var controlsAnimation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.22) }
    private var waveformVisible: Bool { scenePhase != .background && !reduceMotion }

    private func toggleBrightness() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { themeBrightness.wrappedValue.toggle() }
    }
    var body: some View {
        // Capture the value before entering deferred layout closures. Artwork,
        // labels and actions all render the same current-song snapshot.
        let current = state.current
        return GeometryReader { proxy in
            let compact = proxy.size.height < 560 || (theme.isGlass && proxy.size.height < 700)
            let wide = proxy.size.width > proxy.size.height
            let hidden = wide ? landscapeControlsHidden : fullLyrics
            let handleHeight: CGFloat = topBackEnabled ? (wide && compact ? 28 : 48) : 0
            let horizontal: CGFloat = wide ? (compact ? 16 : 26) : 20
            let bottom: CGFloat = wide ? (compact ? 4 : 12) : (compact ? 3 : 12)
            let height = max(0, proxy.size.height - handleHeight - bottom)
            let artWidth = max(0, wide ? (proxy.size.width - (compact ? 48 : 80)) * 0.43 : proxy.size.width - 40)
            let gap: CGFloat = wide ? (compact ? 16 : 28) : 0
            let lyricX = wide ? horizontal + artWidth + gap : horizontal
            let lyricWidth = max(0, wide ? proxy.size.width - lyricX - horizontal : proxy.size.width - horizontal * 2)
            let footerWidth = max(0, wide ? lyricWidth : proxy.size.width - 50)
            let footerCenter = wide ? lyricX + lyricWidth / 2 : proxy.size.width / 2
            let separatedHeader = wide && compact && theme.isGlass && theme != .obsidian
            let artHeight = max(0, wide ? height - (separatedHeader ? 64 : 0) : height - footerHeight)
            // A phone-sized fixed cap leaves most of an iPad stage empty.
            // Fit the square to both available axes, above the controls.
            let edge = max(0, min(artWidth, artHeight))
            let artFrame = CGRect(x: horizontal + (artWidth - edge) / 2, y: handleHeight + (artHeight - edge) / 2,
                                  width: edge, height: edge)
            let displayedArt = expansion.artwork(artFrame)
            let footerTop = proxy.size.height - footerHeight
            let footerShift = wide || expansion.progress >= 1 ? 0 : max(0, displayedArt.maxY + 12 - footerTop)
            let url = artworkSource.url(for: current, store: store)
            ZStack(alignment: .topLeading) {
                PlayerStage(engine: engine, current: current, theme: theme, vinyl: themedVinyl, playing: state.playing,
                            url: url, canvas: proxy.size, wide: wide, compact: compact, foreground: scenePhase == .active,
                            artFrame: artFrame, displayedArt: displayedArt, coverOpacity: expansion.coverOpacity,
                            gestureFrame: CGRect(x: horizontal, y: handleHeight, width: artWidth, height: artHeight),
                            lyricFrame: CGRect(x: lyricX, y: handleHeight, width: lyricWidth, height: height),
                            lyricHeight: hidden ? height : max(0, height - footerHeight),
                            ready: footerHeight > 0, showLyrics: lyrics, ink: lyricInk, lyricEdge: lyricEdge, dark: themedDark,
                            changeLyrics: { lyrics = $0; fullLyrics = false },
                            toggleControls: { if wide { landscapeControlsHidden.toggle() } else { fullLyrics.toggle() } },
                            toggleBrightness: toggleBrightness)
                footer(current: current, compact: compact, landscape: wide, waveformActive: !hidden && interactive)
                    .padding(.top, compact ? (wide ? 2 : 3) : 10)
                    .padding(.bottom, bottom)
                    .frame(width: footerWidth)
                    .fixedSize(horizontal: false, vertical: true)
                    .background { GeometryReader { controls in Color.clear.preference(key: PlayerFooterHeightKey.self, value: controls.size.height) } }
                    .position(x: footerCenter, y: proxy.size.height - footerHeight / 2)
                    .opacity(hidden || footerHeight <= 0 ? 0 : expansion.contentOpacity)
                    .offset(y: footerShift + (hidden ? 10 : 0))
                    .animation(controlsAnimation, value: hidden)
                    .allowsHitTesting(!hidden).accessibilityHidden(hidden)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(wide ? "player-landscape-controls" : "player-controls")
                if separatedHeader {
                    PlayerMetadataHeader(state: state, compact: true, tight: true, muted: muted) { panel = .menu }
                        .frame(width: artWidth, height: 54)
                        .position(x: horizontal + artWidth / 2, y: handleHeight + height - 29)
                        .opacity(hidden ? 0 : expansion.contentOpacity).allowsHitTesting(!hidden).accessibilityHidden(hidden)
                }
                if topBackEnabled {
                    topBackHandle(height: handleHeight)
                        .position(x: proxy.size.width / 2, y: handleHeight / 2)
                        .opacity(hidden ? 0 : expansion.contentOpacity)
                        .offset(y: hidden ? -8 : (transition.collapseDistance == nil ? 0 : expansion.panel.minY))
                        .animation(controlsAnimation, value: hidden).allowsHitTesting(!hidden).accessibilityHidden(hidden)
                }
            }.foregroundStyle(ink)
                .background(alignment: .topLeading) {
                    ZStack {
                        PlayerColors.background(personalAccent, dark: themedDark)
                        PlayerBackdrop(url: url, size: expansion.viewport, dark: themedDark, theme: theme,
                                       lyricsFocused: wide || lyrics || theme == .obsidian,
                                       landscape: wide, expandedLyrics: hidden,
                                       onContrast: { backdropContrast = $0 }).equatable()
                    }
                    .frame(width: expansion.viewport.width, height: expansion.viewport.height)
                    .offset(x: -expansion.safeInsets.leading, y: -expansion.safeInsets.top)
                    .opacity(min(1, Double(expansion.progress / 0.30)))
                    .allowsHitTesting(false).accessibilityHidden(true)
                }
                .edgeBackHandle(tint: ink) { engine.showPlayer = false }
                .onPreferenceChange(PlayerFooterHeightKey.self) { height in
                    if height > 0, abs(height - footerHeight) > 0.5 { footerHeight = height }
                }
                .statusBarHidden(wide && interactive)
                .onChange(of: wide) { _, _ in landscapeControlsHidden = false; fullLyrics = false }
                .onChange(of: themedVinyl) { _, _ in if !wide { lyrics = false; fullLyrics = false } }
                .onChange(of: themeName) { _, _ in lyrics = false; fullLyrics = false; landscapeControlsHidden = false }
        }
        .environment(\.colorScheme, themedDark ? .dark : .light)
        .onChange(of: keepScreenOn && interactive, initial: true) { _, value in UIApplication.shared.isIdleTimerDisabled = value }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .onChange(of: state.showQueue, initial: true) { _, visible in
            if visible, panel == nil { panel = .queue }
            else if !visible, panel?.id == "queue" { panel = nil }
        }
        .sheet(item: $panel, onDismiss: {
            engine.showQueue = false
            if closeAfterMenu {
                closeAfterMenu = false
                engine.showPlayer = false
            }
        }) { presented in
            Group {
                switch presented {
                case .menu: PlayerMenuView(closePlayer: topBackEnabled ? nil : closeViaMenu).environmentObject(store).environmentObject(engine)
                case .cast: CastView(player: engine).environmentObject(store).environmentObject(engine)
                case .queue: QueueView().environmentObject(store).environmentObject(engine)
                case .audio(let details, let trackID): AudioChainView(details: details, player: engine, trackID: trackID)
                case .mode:
                    PlayerChoice(title: "播放模式", rows: PlayMode.allCases.map(\.title), selected: state.mode.title) { value in
                        if let mode = PlayMode.allCases.first(where: { $0.title == value }) { engine.mode = mode }
                    }
                case .sleep:
                    PlayerChoice(title: "定时关闭", rows: ["15 分钟","30 分钟","45 分钟","60 分钟","90 分钟","播完当前内容暂停","关闭定时"], selected: "") { value in
                        if value == "播完当前内容暂停" { engine.sleepAfterCurrent = true; engine.sleepUntil = nil }
                        else { engine.setSleep(Int(value.components(separatedBy: " ").first ?? "")) }
                    }
                }
            }.preferredColorScheme(themedDark ? .dark : .light)
        }
    }

    private func topBackHandle(height: CGFloat) -> some View {
        let transparency = EdgeBackPreferences.clamped(topBackTransparency, to: EdgeBackPreferences.percentRange,
                                                       fallback: PlayerTopBackPreferences.defaultTransparency)
        let tint = theme == .obsidian ? ink : muted
        return Button {
            if transition.collapseDistance == nil { engine.showPlayer = false }
        } label: {
            Color.clear.frame(width: 64, height: height)
                .overlay {
                    Capsule().fill(tint.opacity(1 - transparency / 100)).frame(width: 42, height: 4)
                        .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("收起播放器")
            .simultaneousGesture(topBackDrag, including: interactive ? .all : .none)
            .onChange(of: trackingTopDrag) { _, tracking in
                if !tracking, verticalTopDrag != nil {
                    // GestureState also resets when the drag is interrupted.
                    Task { @MainActor in
                        guard !trackingTopDrag, verticalTopDrag != nil else { return }
                        verticalTopDrag = nil
                        transition.settleCollapse(dismiss: false, travel: expansion.travel, player: engine,
                                                  animation: collapseAnimation)
                    }
                }
            }
    }

    private var collapseAnimation: Animation? { reduceMotion ? nil : .easeOut(duration: 0.28) }

    private var topBackDrag: some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .updating($trackingTopDrag) { _, tracking, _ in tracking = true }
            .onChanged { value in
                if verticalTopDrag == nil {
                    verticalTopDrag = value.translation.height > abs(value.translation.width) * 1.25
                }
                if verticalTopDrag == true { transition.pullDown(value.translation.height) }
            }
            .onEnded { value in
                let isVertical = verticalTopDrag == true
                verticalTopDrag = nil
                guard isVertical else { return }
                let distance = value.translation.height
                let prediction = value.predictedEndTranslation.height
                let threshold = max(32, expansion.travel * 0.25)
                let enough = distance >= threshold || (distance >= 24 && prediction - distance >= 72)
                transition.settleCollapse(dismiss: enough && prediction >= distance - 64, travel: expansion.travel,
                                          player: engine, animation: collapseAnimation)
            }
    }

    private func closeViaMenu() {
        closeAfterMenu = true
        panel = nil
    }

    private func presentAudioDetails() {
        if let trackID = engine.current?.id, let details = engine.audioChain() { panel = .audio(details, trackID: trackID) }
    }
    @ViewBuilder private func footer(current: MediaItem?, compact: Bool, landscape: Bool, waveformActive: Bool) -> some View {
        if theme == .obsidian { lensFooter(current: current, compact: compact, landscape: landscape, waveformActive: waveformActive) }
        else if theme.isGlass { glassFooter(current: current, compact: compact, landscape: landscape, waveformActive: waveformActive) }
        else { standardFooter(current: current, compact: compact, landscape: landscape, waveformActive: waveformActive) }
    }
    private func standardFooter(current: MediaItem?, compact: Bool, landscape: Bool, waveformActive: Bool) -> some View {
        let tight = landscape && compact
        return VStack(spacing: compact ? 3 : 8) {
            PlayerNotice(state: engine.notices)
            PlayerMetadataHeader(state: state, compact: compact, tight: tight, muted: muted) { panel = .menu }
                .shadow(color: controlEdge, radius: 1.5)
            PlayerProgressSection(player: engine, color: controlAccent, tight: tight)
            transport(current: current, compact: compact, tight: tight, waveformActive: waveformActive)
            if !theme.hasWaveform && (!compact || state.airPlayActive) {
                SystemVolume().tint(accent).frame(height: 28).padding(.horizontal, 10).accessibilityIdentifier("player-volume")
            }
            playerTools(current: current, landscape: landscape)
        }.buttonStyle(.plain)
    }
    private func playerTools(current: MediaItem?, landscape: Bool) -> some View {
        HStack(spacing: 0) {
                if current?.kind == "episode" { tool("gobackward.15", "后退15秒") { engine.seek(engine.elapsed - 15) }; tool("goforward.30", "前进30秒") { engine.seek(engine.elapsed + 30) } }
                else {
                    if landscape || theme.hasWaveform { tool(themedVinyl ? "photo" : "opticaldisc", themedVinyl ? "显示封面" : "显示旋转唱片") { themedVinyl.toggle() } }
                    else { tool("quote.bubble", "显示歌词") { lyrics.toggle(); if !lyrics { fullLyrics = false } } }
                    tool(state.mode.icon, state.mode.title) { let modes = PlayMode.allCases; if let index = modes.firstIndex(of: engine.mode) { engine.mode = modes[(index + 1) % modes.count] } }.onLongPressGesture { panel = .mode }.accessibilityIdentifier("player-mode")
                }
                tool(themedDark ? "sun.max" : "moon", themedDark ? "切换浅色播放器" : "切换深色播放器", action: toggleBrightness)
                tool("timer", "定时关闭") { panel = .sleep }
                if state.casting {
                    tool("hifispeaker", "管理 DLNA 投送") { panel = .cast }.accessibilityIdentifier("player-cast")
                } else {
                    PlayerRoutePicker(player: engine, dark: themedDark, tintColor: UIColor(controlAccent))
                        .shadow(color: controlEdge, radius: 1.5)
                        .frame(maxWidth: .infinity).frame(height: 44)
                        .accessibilityLabel("AirPlay 投送").accessibilityIdentifier("player-cast")
                }
                tool("list.bullet", "播放队列") { engine.showQueue = true }
        }
    }
    private func lensFooter(current: MediaItem?, compact: Bool, landscape: Bool, waveformActive: Bool) -> some View {
        let tight = compact && landscape
        let waveHeight: CGFloat = tight ? 78 : compact ? 114 : 146
        let subtitleInk = ink.opacity(themedDark ? 0.67 : 0.70)
        return VStack(spacing: tight ? 3 : 8) {
            PlayerNotice(state: engine.notices)
            PlayerMetadataHeader(state: state, compact: compact, tight: tight,
                                 muted: subtitleInk) { panel = .menu }.zIndex(1)
            ZStack {
                GlassPlayerProgress(player: engine, theme: theme, accent: accent,
                                    playing: state.playing && !state.loading && !state.casting,
                                    active: waveformActive && waveformVisible,
                                    height: waveHeight, accentName: personalAccent, dark: themedDark)
                lensTransport(compact: compact, tight: tight)
            }.frame(height: waveHeight).clipped()
            LensGlassReadout(clock: engine.progress, player: engine, current: current,
                             loading: state.loading, failed: state.playbackFailed,
                             dark: themedDark, compact: compact, details: presentAudioDetails)
            playerTools(current: current, landscape: landscape)
        }.padding(tight ? 8 : 14)
            .background { LensGlassPanel(dark: themedDark, compact: compact) }
            .foregroundStyle(ink).buttonStyle(.plain)
    }
    private func lensTransport(compact: Bool, tight: Bool) -> some View {
        let large: CGFloat = tight ? 54 : compact ? 66 : 84
        let small: CGFloat = tight ? 44 : compact ? 48 : 58
        return HStack(spacing: tight ? 10 : 15) {
            Button { engine.previous() } label: {
                YLIcon(systemName: "backward.fill", size: small * 0.46)
                    .frame(width: small, height: small).contentShape(Circle())
            }.accessibilityLabel("上一首").accessibilityIdentifier("player-previous")
            Button { engine.toggle() } label: {
                Group {
                    if state.loading { ProgressView().tint(ink) }
                    else { YLIcon(systemName: state.playing ? "pause.fill" : "play.fill", size: large * 0.45) }
                }.frame(width: large, height: large).contentShape(Circle())
            }.accessibilityLabel(state.playing ? "暂停" : "播放")
            Button { engine.next() } label: {
                YLIcon(systemName: "forward.fill", size: small * 0.46)
                    .frame(width: small, height: small).contentShape(Circle())
            }.accessibilityLabel("下一首").accessibilityIdentifier("player-next")
        }.buttonStyle(LensGlassButtonStyle(dark: themedDark))
    }
    @ViewBuilder private func glassFooter(current: MediaItem?, compact: Bool, landscape: Bool, waveformActive: Bool) -> some View {
        if compact && landscape { compactGlassFooter(current: current, waveformActive: waveformActive) }
        else if theme == .liquid {
            VStack(spacing: compact ? 9 : 14) {
                glassInformation(current: current, compact: compact, waveformActive: waveformActive, specification: false)
                    .padding(compact ? 12 : 16).background { PlayerGlassSurface(dark: themedDark, radius: 26) }
                glassSpecification(current: current, compact: compact)
                    .padding(.bottom, compact ? 3 : 8)
                glassTransport(compact: compact)
                    .padding(.horizontal, compact ? 12 : 24).padding(.vertical, compact ? 9 : 14)
                    .frame(maxWidth: 560).background { PlayerGlassSurface(dark: themedDark, radius: 100, face: .floating) }
                    .frame(maxWidth: .infinity)
                playerTools(current: current, landscape: landscape)
            }.buttonStyle(.plain)
        } else {
            VStack(spacing: compact ? 10 : 16) {
                glassInformation(current: current, compact: compact, waveformActive: waveformActive, specification: true)
                glassTransport(compact: compact).zIndex(1)
                playerTools(current: current, landscape: landscape).zIndex(1)
            }.padding(compact ? 12 : 16).background { PlayerGlassSurface(dark: themedDark, radius: 28) }
                .buttonStyle(.plain)
        }
    }
    @ViewBuilder private func compactGlassFooter(current: MediaItem?, waveformActive: Bool) -> some View {
        if theme == .liquid {
            VStack(spacing: 5) {
                compactGlassProgress(current: current, waveformActive: waveformActive)
                    .padding(.horizontal, 10).padding(.vertical, 6).background { PlayerGlassSurface(dark: themedDark, radius: 20) }
                glassTransport(compact: true).padding(.horizontal, 8).padding(.vertical, 6)
                    .background { PlayerGlassSurface(dark: themedDark, radius: 80, face: .floating) }
                playerTools(current: current, landscape: true)
            }.buttonStyle(.plain)
        } else {
            VStack(spacing: 4) {
                compactGlassProgress(current: current, waveformActive: waveformActive)
                glassTransport(compact: true).zIndex(1)
                playerTools(current: current, landscape: true).zIndex(1)
            }.padding(8).background { PlayerGlassSurface(dark: themedDark, radius: 22) }.buttonStyle(.plain)
        }
    }
    private func compactGlassProgress(current: MediaItem?, waveformActive: Bool) -> some View {
        VStack(spacing: 0) {
            PlayerNotice(state: engine.notices).zIndex(2)
            GlassPlayerProgress(player: engine, theme: theme, accent: accent, playing: state.playing && !state.loading && !state.casting,
                                active: waveformActive && waveformVisible, height: 30, accentName: personalAccent,
                                dark: themedDark, bleedAbove: 5, bleedBelow: 23)
            ZStack {
                PlayerTimeReadout(clock: engine.progress, muted: muted)
                glassSpecification(current: current, compact: true).padding(.horizontal, 40)
            }.frame(height: 24).zIndex(1)
        }
    }
    private func glassInformation(current: MediaItem?, compact: Bool, waveformActive: Bool, specification: Bool) -> some View {
        VStack(spacing: compact ? 5 : 8) {
            PlayerNotice(state: engine.notices).zIndex(2)
            PlayerMetadataHeader(state: state, compact: compact, tight: compact,
                                 muted: muted) { panel = .menu }.zIndex(1)
            GlassPlayerProgress(player: engine, theme: theme, accent: accent, playing: state.playing && !state.loading && !state.casting,
                                active: waveformActive && waveformVisible, accentName: personalAccent,
                                dark: themedDark, bleedAbove: theme == .space ? 40 : compact ? 57 : 72,
                                bleedBelow: 28)
            PlayerTimeReadout(clock: engine.progress, muted: muted).zIndex(1)
            if specification {
                glassSpecification(current: current, compact: compact)
                    .padding(.bottom, compact ? 3 : 8).zIndex(1)
            }
        }
    }
    private func glassSpecification(current: MediaItem?, compact: Bool) -> some View {
        HStack {
            Spacer(minLength: 0)
            PlayerAudioReadout(player: engine, current: current, loading: state.loading, failed: state.playbackFailed) { label in
                Button { presentAudioDetails() } label: {
                    Text(label).font(.system(size: compact ? 10 : 12, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        .background { PlayerGlassSurface(dark: themedDark, radius: 20, face: .capsule) }
                }.buttonStyle(.plain).disabled(current == nil)
                    .accessibilityLabel(label).accessibilityHint("查看音频链路").accessibilityIdentifier("player-audio-info")
            }
            Spacer(minLength: 0)
        }.frame(height: compact ? 24 : 28)
    }
    private func glassTransport(compact: Bool) -> some View {
        let playing = state.playing, loading = state.loading
        let large: CGFloat = compact ? 48 : 68, small: CGFloat = compact ? 38 : 52
        return GeometryReader { proxy in
            ZStack {
                Button { engine.previous() } label: { YLIcon(systemName: "backward.end.fill", size: compact ? 19 : 25).frame(width: small, height: small) }
                    .buttonStyle(PlayerGlassButtonStyle(dark: themedDark)).offset(x: -proxy.size.width / 4)
                    .accessibilityLabel("上一首").accessibilityIdentifier("player-previous")
                Button { engine.toggle() } label: {
                    Group { if loading { ProgressView().tint(.white) } else { YLIcon(systemName: playing ? "pause.fill" : "play.fill", size: compact ? 28 : 38) } }.frame(width: large, height: large)
                }.buttonStyle(PlayerGlassButtonStyle(dark: themedDark)).accessibilityLabel(playing ? "暂停" : "播放")
                Button { engine.next() } label: { YLIcon(systemName: "forward.end.fill", size: compact ? 19 : 25).frame(width: small, height: small) }
                    .buttonStyle(PlayerGlassButtonStyle(dark: themedDark)).offset(x: proxy.size.width / 4)
                    .accessibilityLabel("下一首").accessibilityIdentifier("player-next")
            }.frame(width: proxy.size.width, height: proxy.size.height)
        }.frame(height: large + (compact ? 2 : 6))
    }
    private func transport(current: MediaItem?, compact: Bool, tight: Bool, waveformActive: Bool) -> some View {
        let playing = state.playing
        let loading = state.loading
        let themed = theme.hasWaveform
        let buttonHeight: CGFloat = themed ? (compact ? 49 : 60) : tight ? 44 : compact ? 57 : 70
        let glyphSize: CGFloat = themed ? (compact ? 29 : 38) : tight ? 30 : compact ? 36 : 44
        return VStack(spacing: 0) {
            PlayerTimeReadout(clock: engine.progress, muted: muted)
                .shadow(color: controlEdge, radius: 1.5)
                .padding(.bottom, compact ? 2 : 5)
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                PlayerAudioReadout(player: engine, current: current, loading: loading, failed: state.playbackFailed) { label in
                    Button { presentAudioDetails() } label: {
                        Text(label).font(.system(size: tight ? 11 : 12, weight: .semibold)).foregroundStyle(muted).lineLimit(tight ? 1 : 2).multilineTextAlignment(.center)
                            .shadow(color: controlEdge, radius: 1.5)
                            .frame(height: tight ? 16 : 32).contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(current == nil)
                        .accessibilityLabel(label).accessibilityHint("查看音频链路").accessibilityIdentifier("player-audio-info")
                }
                Spacer(minLength: 0)
            }.frame(minHeight: tight ? 16 : 20)
                .padding(.bottom, themed ? (compact ? 7 : 27) : (compact ? 3 : 8))
            GeometryReader { controls in
                // Offset fixed-size controls from the center. position() wraps
                // its child in a full-size frame; no wrapper should be tappable.
                ZStack {
                    trackButton("backward.end.fill", "上一首", "player-previous", size: tight ? 24 : compact ? 28 : 33) { engine.previous() }
                        .offset(x: -controls.size.width / 4)
                    Button { engine.toggle() } label: {
                        Group {
                            if loading { ProgressView().tint(ink) }
                            else { YLIcon(systemName: playing ? "pause.fill" : "play.fill", size: glyphSize) }
                        }.shadow(color: controlEdge, radius: 1.5)
                            .frame(width: buttonHeight, height: buttonHeight)
                    }.accessibilityLabel(playing ? "暂停" : "播放")
                    trackButton("forward.end.fill", "下一首", "player-next", size: tight ? 24 : compact ? 28 : 33) { engine.next() }
                        .offset(x: controls.size.width / 4)
                }.frame(width: controls.size.width, height: controls.size.height)
            }.frame(height: buttonHeight)
                .padding(.bottom, themed ? (compact ? 9 : 43) : 0)
        }.background {
            // Android's waveform belongs to the transport between the seek bar
            // and tools. Keep metadata, seek bar and tools above the same backdrop.
            PlayerWaveform(player: engine, theme: theme, playing: playing && !loading && !state.casting,
                           active: themed && waveformActive && waveformVisible,
                           accentName: personalAccent, lightInk: controlInkIsLight)
                .allowsHitTesting(false).clipped()
        }
    }
    private func trackButton(_ icon: String, _ label: String, _ identifier: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            YLIcon(systemName: icon, size: size).shadow(color: controlEdge, radius: 1.5).contentShape(Rectangle())
        }
            .buttonStyle(.plain).frame(width: size, height: size).clipped().contentShape(.interaction, Rectangle())
            .accessibilityLabel(label).accessibilityIdentifier(identifier)
    }
    private func tool(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            YLIcon(systemName: icon, size: 22).shadow(color: controlEdge, radius: 1.5)
                .frame(maxWidth: .infinity).frame(height: 44)
        }.accessibilityLabel(label)
    }
}

private struct PlayerAudioReadout<Content: View>: View {
    let player: Player
    let sourceBytes: Int64
    let loading: Bool
    let failed: Bool
    let content: (String) -> Content
    @State private var info: AudioStreamInfo

    init(player: Player, current: MediaItem?, loading: Bool, failed: Bool, @ViewBuilder content: @escaping (String) -> Content) {
        self.player = player
        self.loading = loading
        self.failed = failed
        self.content = content
        sourceBytes = current.map { $0.source == "library" || $0.source == "offline" ? PlaybackAudioDetails.bytes($0.raw) : 0 } ?? 0
        _info = State(initialValue: player.audioInfo)
    }

    var body: some View {
        let bytes = info.fileBytes > 0 ? info.fileBytes : sourceBytes
        let label = failed ? "播放失败" : loading ? "正在缓冲…" :
            PlaybackAudioDetails.joined(info.text, PlaybackAudioDetails.size(bytes))
        content(label).onReceive(player.audioDetailsState.$value.removeDuplicates()) {
            if info != $0 { info = $0 }
        }
    }
}

private struct LensGlassReadout: View {
    @ObservedObject var clock: PlayerProgressClock
    let player: Player
    let current: MediaItem?
    let loading: Bool
    let failed: Bool
    let dark: Bool
    let compact: Bool
    let details: () -> Void

    var body: some View {
        HStack(spacing: compact ? 5 : 10) {
            time(clock.scrubPosition ?? clock.elapsed)
            PlayerAudioReadout(player: player, current: current, loading: loading, failed: failed) { label in
                Button(action: details) {
                    Text(label).font(.system(size: compact ? 10 : 13, weight: .medium))
                        .lineLimit(1).minimumScaleFactor(0.68)
                        .padding(.horizontal, compact ? 6 : 12).padding(.vertical, 5)
                        .background { PlayerGlassSurface(dark: dark, radius: 20, face: .capsule) }
                }.disabled(current == nil).accessibilityLabel(label).accessibilityHint("查看音频链路")
                    .accessibilityIdentifier("player-audio-info")
            }.frame(maxWidth: .infinity)
            time(clock.duration)
        }
    }

    private func time(_ seconds: Double) -> some View {
        Text(clockText(seconds)).font(.system(size: compact ? 12 : 16, weight: .medium).monospacedDigit())
            .fixedSize().padding(.horizontal, compact ? 7 : 11).padding(.vertical, 5)
            .background { PlayerGlassSurface(dark: dark, radius: 20, face: .capsule) }
    }
}

// Subscribe at the text's own boundary instead of relying on a parent layout
// closure to notice mutations of a referenced state object. Only the metadata
// header refreshes; the volume, AirPlay and progress controls retain identity.
private struct PlayerMetadataHeader: View {
    @ObservedObject var state: PlayerPresentationState
    @EnvironmentObject private var store: AppStore
    let compact: Bool
    let tight: Bool
    let muted: Color
    let showMenu: () -> Void
    var body: some View {
        let current = state.current
        let title = current?.title ?? "音浪"
        let subtitle = current?.subtitle ?? ""
        let liked = current.map(store.isLiked) ?? false
        return HStack(spacing: 7) {
            VStack(alignment: .leading, spacing: tight ? 3 : 6) {
                Text(title).font(.system(size: tight ? 18 : 23, weight: .bold)).lineLimit(compact ? 1 : 2)
                    .accessibilityIdentifier("player-track-title")
                Text(subtitle).font(.system(size: tight ? 12 : 14)).foregroundStyle(muted).lineLimit(1)
                    .accessibilityIdentifier("player-track-artist")
            }.frame(maxWidth: .infinity, alignment: .leading)
            if let current, current.kind != "episode" {
                Button { store.toggleLike(current) } label: {
                    YLIcon(systemName: liked ? "star.fill" : "star", size: 20).frame(width: 44, height: 48)
                }.accessibilityLabel("收藏歌曲")
            }
            Button(action: showMenu) {
                YLIcon(systemName: "ellipsis", size: 20).frame(width: 44, height: 48)
            }.accessibilityLabel("播放器菜单")
        }.frame(height: tight ? 54 : 68)
    }
}

private struct PlayerFooterHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct PlayerVinyl: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var artworkSource = PlayerArtworkSource()
    let item: MediaItem
    let edge: CGFloat
    let playing: Bool
    var body: some View {
        PlayerArtworkSurface(url: artworkSource.url(for: item, store: store), book: item.kind == "episode", vinyl: true,
                             playing: playing, active: scenePhase == .active).frame(width: edge, height: edge)
    }
}

private struct PlayerStage: View {
    let engine: Player
    let current: MediaItem?
    let theme: PlayerTheme
    let vinyl: Bool
    let playing: Bool
    let url: URL?
    let canvas: CGSize
    let wide: Bool
    let compact: Bool
    let foreground: Bool
    let artFrame: CGRect
    let displayedArt: CGRect
    let coverOpacity: Double
    let gestureFrame: CGRect
    let lyricFrame: CGRect
    let lyricHeight: CGFloat
    let ready: Bool
    let showLyrics: Bool
    let ink: Color
    let lyricEdge: UIColor?
    let dark: Bool
    let changeLyrics: (Bool) -> Void
    let toggleControls: () -> Void
    let toggleBrightness: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var stageDrag: StageDrag?
    private struct StageDrag {
        let horizontal: Bool
        let x: CGFloat
    }
    private var controlsAnimation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.22) }

    var body: some View {
        let artVisible = current != nil && (wide || !showLyrics)
        let lyricVisible = wide || showLyrics
        let canSwipe = current != nil && current?.kind != "episode"
        let lyricWidth = lyricFrame.width
        let drag: CGFloat = wide || reduceMotion ? 0 : (stageDrag?.x ?? 0)
        let blend = Double(min(1, abs(drag) / max(1, lyricWidth * 0.75)))
        ZStack(alignment: .topLeading) {
            // Stable identities across full-screen, artwork/lyrics, record/
            // cover and orientation changes. Only actual size/content
            // changes require the native surfaces to measure again.
            PlayerArtworkSurface(url: url, book: current?.kind == "episode", vinyl: vinyl,
                                 playing: playing, active: (artVisible || drag != 0) && foreground)
                .frame(width: artFrame.width, height: artFrame.height)
                .overlay {
                    if theme.isGlass && !vinyl {
                        PlayerGlassSurface(dark: dark, radius: 22, face: .coverEdge)
                    }
                }
                .scaleEffect(x: displayedArt.width / max(1, artFrame.width),
                             y: displayedArt.height / max(1, artFrame.height))
                .position(x: displayedArt.midX, y: displayedArt.midY)
                .offset(x: wide || reduceMotion ? 0 : drag - (artVisible ? 0 : lyricWidth))
                .opacity(ready ? (artVisible ? 1 - blend * 0.38 : blend) * coverOpacity : 0)
                .animation(drag == 0 ? controlsAnimation : nil, value: drag == 0)
                .animation(controlsAnimation, value: artVisible)
                .allowsHitTesting(false).accessibilityHidden(!artVisible)
                .accessibilityLabel("播放器封面").accessibilityIdentifier(wide ? "player-landscape-artwork" : "player-artwork-stage")
            NativePlayerLyrics(player: engine, compact: compact, ink: UIColor(ink), edgeColor: lyricEdge,
                visibleHeight: lyricHeight, active: (lyricVisible || drag != 0) && ready && foreground,
                landscape: wide, emptyText: current?.kind == "episode" ? "有声书暂无歌词" : "暂无歌词") {
                    toggleControls()
                }
                .frame(width: lyricFrame.width, height: wide ? lyricHeight : lyricFrame.height)
                .position(x: lyricFrame.midX, y: wide ? lyricFrame.minY + lyricHeight / 2 : lyricFrame.midY)
                .offset(x: wide || reduceMotion ? 0 : drag + (lyricVisible ? 0 : lyricWidth))
                .opacity(ready ? (lyricVisible ? 1 - blend * 0.38 : blend) : 0)
                .animation(drag == 0 ? controlsAnimation : nil, value: drag == 0)
                .animation(controlsAnimation, value: lyricVisible)
                .allowsHitTesting(lyricVisible).accessibilityHidden(!lyricVisible)
                .simultaneousGesture(stageGesture(wide: wide, canSwipe: canSwipe, fromLyrics: true, width: lyricWidth))
                .accessibilityIdentifier(wide ? "player-landscape-lyrics" : "player-lyrics-stage")
            // A gesture surface is kept separate from the native artwork.
            // In portrait lyrics mode the native scroll view handles taps.
            Color.clear.frame(width: gestureFrame.width, height: gestureFrame.height)
                .contentShape(Rectangle())
                .position(x: gestureFrame.midX, y: gestureFrame.midY)
                .allowsHitTesting(artVisible)
                .onTapGesture { if !wide, theme.hasWaveform, canSwipe { changeLyrics(true) } }
                .gesture(stageGesture(wide: wide, canSwipe: canSwipe, fromLyrics: false, width: lyricWidth))
        }.frame(width: canvas.width, height: canvas.height).clipped()
    }

    private func stageGesture(wide: Bool, canSwipe: Bool, fromLyrics: Bool, width: CGFloat) -> some Gesture {
        let movesStage = !wide && (fromLyrics || theme.isGlass || !theme.hasWaveform)
        return DragGesture(minimumDistance: 16, coordinateSpace: .global)
            .updating($stageDrag) { touch, state, transaction in
                guard canSwipe, !fromLyrics || !wide else { return }
                let horizontal = state?.horizontal ?? (abs(touch.translation.width) > abs(touch.translation.height) * 1.3)
                guard horizontal else { state = StageDrag(horizontal: false, x: 0); return }
                transaction.animation = nil
                let x = fromLyrics ? max(0, touch.translation.width) : min(0, touch.translation.width)
                state = StageDrag(horizontal: true, x: movesStage ? min(width, max(-width, x)) : 0)
            }
            .onEnded { touch in
                guard canSwipe, stageDrag?.horizontal != false, !fromLyrics || !wide else { return }
                let x = touch.translation.width
                let predicted = touch.predictedEndTranslation.width
                guard abs(x) > abs(touch.translation.height) * 1.25, abs(x) > 22,
                      abs(x) >= 42 || abs(predicted) >= 84 else { return }
                if movesStage {
                    guard fromLyrics ? x > 0 : x < 0 else { return }
                    withAnimation(controlsAnimation) { changeLyrics(!fromLyrics) }
                } else if theme.hasWaveform {
                    toggleBrightness()
                }
            }
    }
}

struct BufferedProgress: View {
    var value: Double
    var duration: Double
    var buffered: ClosedRange<Double>
    var color: Color
    var change: (Double) -> Void
    var thumbColor: Color? = nil
    var luminous = false
    var previewChanged: (Double?) -> Void = { _ in }
    @GestureState private var preview: Double?
    var body: some View {
        GeometryReader { proxy in
            let span = max(1, duration)
            let progress = min(1, max(0, (preview ?? value) / span))
            let bufferStart = min(1, buffered.lowerBound / span)
            let bufferEnd = min(1, buffered.upperBound / span)
            ZStack(alignment: .leading) {
                Capsule().fill(color.opacity(0.15)).frame(height: 7)
                Capsule().fill(color.opacity(0.28)).frame(width: proxy.size.width * (bufferEnd - bufferStart), height: 7)
                    .offset(x: proxy.size.width * bufferStart)
                Capsule().fill(color).frame(width: proxy.size.width * progress, height: 7)
                    .shadow(color: luminous ? color.opacity(0.4) : .clear, radius: luminous ? 4 : 0)
                Circle().fill(thumbColor ?? color).frame(width: 14, height: 14)
                    .shadow(color: luminous ? color.opacity(0.75) : .clear, radius: luminous ? 7 : 0)
                    .offset(x: max(0, (proxy.size.width - 14) * progress))
            }.frame(height: proxy.size.height).contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .updating($preview) { touch, position, _ in
                        guard duration > 0 else { return }
                        position = min(1, max(0, touch.location.x / max(1, proxy.size.width))) * duration
                    }
                    .onEnded { touch in
                        guard duration > 0 else { return }
                        change(min(1, max(0, touch.location.x / max(1, proxy.size.width))) * duration)
                    })
        }.onChange(of: preview) { _, position in previewChanged(position) }
            .onDisappear { previewChanged(nil) }
            .accessibilityElement().accessibilityLabel("播放进度")
            .accessibilityValue(clockText(preview ?? value) + " / " + clockText(duration))
            .accessibilityAdjustableAction { direction in change(max(0, min(duration, value + (direction == .increment ? 5 : -5)))) }
    }
}
struct PlayerChoice: View {
    @Environment(\.dismiss) private var dismiss
    var title: String
    var rows: [String]
    var selected: String
    var choose: (String) -> Void
    var body: some View { NavigationStack { AndroidList { ForEach(rows, id: \.self) { value in Button { choose(value); dismiss() } label: { HStack(spacing: 0) { Text(value == selected ? "✓" : "").font(.system(size: 23, weight: .bold)).foregroundStyle(Palette.accent).frame(width: 40); Text(value).font(.system(size: 18)).foregroundStyle(Palette.ink); Spacer() }.padding(.horizontal, 10).padding(.vertical, 18).contentShape(Rectangle()) } } }.androidPage(title, category: "") }.presentationDetents([.medium, .large]).presentationCornerRadius(30).presentationDragIndicator(.visible) }
}

struct AirPlayPicker: View {
    @EnvironmentObject private var player: Player
    var dark: Bool
    var tintColor: UIColor? = nil
    var body: some View { PlayerRoutePicker(player: player, dark: dark, tintColor: tintColor) }
}

struct PlayerRoutePicker: UIViewRepresentable {
    let player: Player
    var dark: Bool
    var tintColor: UIColor? = nil
    func makeCoordinator() -> Coordinator { Coordinator(player: player) }
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.prioritizesVideoDevices = false
        view.activeTintColor = .systemMint
        view.delegate = context.coordinator
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        context.coordinator.player = player
        let color = tintColor ?? (dark ? UIColor.white : UIColor.darkGray)
        if uiView.tintColor != color { uiView.tintColor = color }
    }
    @MainActor
    final class Coordinator: NSObject, AVRoutePickerViewDelegate {
        var player: Player
        init(player: Player) { self.player = player }
        func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) { player.prepareAirPlayRoutePicker() }
        func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) { player.refreshAirPlayRoute() }
    }
}

struct SystemVolume: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView { let view = MPVolumeView(frame: .zero); view.showsRouteButton = false; return view }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}

struct QueueView: View {
    @EnvironmentObject private var player: Player
    var body: some View { QueueContent(player: player) }
}

@MainActor
private final class QueuePresentation: ObservableObject {
    @Published private(set) var queue: Player.QueueState
    private var subscription: AnyCancellable?
    init(_ player: Player) {
        queue = player.queueState
        subscription = player.$queueState.sink { [weak self] in self?.queue = $0 }
    }
}

private struct QueueContent: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var state: QueuePresentation
    @State private var openRow: UUID?
    let player: Player

    init(player: Player) {
        self.player = player
        _state = StateObject(wrappedValue: QueuePresentation(player))
    }

    var body: some View {
        NavigationStack {
            AndroidList {
                ForEach(Array(state.queue.entries.enumerated()), id: \.element.id) { position, entry in
                    QueueSwipeRow(item: entry.item, position: position, isCurrent: position == state.queue.index,
                                  isOpen: openRow == entry.id,
                                  setOpen: { value in
                                      if value { openRow = entry.id }
                                      else if openRow == entry.id { openRow = nil }
                                  }, closeOther: {
                                      if openRow != entry.id { openRow = nil }
                                  }, play: { player.playQueueEntry(entry.id) }, remove: {
                                      if openRow == entry.id { openRow = nil }
                                      withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { player.removeQueueEntry(entry.id) }
                                  })
                }
            }.androidPage("播放队列（\(state.queue.entries.count)）") {
                Button("完成") { dismiss() }.font(.system(size: 14, weight: .bold))
            }
        }.presentationDetents([.medium, .large]).presentationCornerRadius(30).presentationDragIndicator(.visible)
    }
}

private struct QueueSwipeRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let item: MediaItem
    let position: Int
    let isCurrent: Bool
    let isOpen: Bool
    let setOpen: (Bool) -> Void
    let closeOther: () -> Void
    let play: () -> Void
    let remove: () -> Void

    private struct Swipe {
        let horizontal: Bool
        let origin: CGFloat
        var offset: CGFloat
    }
    @GestureState private var swipe: Swipe?
    @State private var suppressPlayUntil = Date.distantPast
    private let actionWidth: CGFloat = 88

    private var offset: CGFloat { swipe?.offset ?? (isOpen ? -actionWidth : 0) }

    var body: some View {
        HStack(spacing: 8) {
            SongRow(item: item, rank: position + 1, queuePosition: position, remove: remove) {
                guard swipe?.horizontal != true, Date() >= suppressPlayUntil else { return }
                if isOpen { withAnimation(snapAnimation) { setOpen(false) } }
                else { play() }
            }
            if isCurrent { Image(systemName: "waveform").foregroundStyle(Palette.accent).padding(.trailing, 8).accessibilityLabel("正在播放").accessibilityIdentifier("queue-current-" + item.id) }
        }.songPlaybackSurface(highlighted: isCurrent, marker: false).offset(x: offset)
            .background(alignment: .trailing) {
                Button(action: remove) {
                    VStack(spacing: 5) { YLIcon(systemName: "trash", size: 20); Text("移除").font(.system(size: 13, weight: .semibold)) }
                        .foregroundStyle(.white).frame(width: actionWidth).frame(maxHeight: .infinity).background(Color.red).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("从队列移除 " + item.title).accessibilityIdentifier("queue-remove-\(position)")
                    .opacity(offset < 0 ? 1 : 0).allowsHitTesting(isOpen && swipe == nil).accessibilityHidden(!isOpen)
            }
            .clipShape(RoundedRectangle(cornerRadius: 16)).contentShape(Rectangle())
            .simultaneousGesture(DragGesture(minimumDistance: 14)
                .updating($swipe) { value, state, transaction in
                    transaction.animation = nil
                    let origin = isOpen ? -actionWidth : 0
                    let lock = state ?? Swipe(horizontal: abs(value.translation.width) > abs(value.translation.height) * 1.3,
                                              origin: origin, offset: origin)
                    state = Swipe(horizontal: lock.horizontal, origin: lock.origin,
                                  offset: lock.horizontal ? min(0, max(-actionWidth, lock.origin + value.translation.width)) : lock.origin)
                }
                .onEnded { value in
                    guard swipe?.horizontal == true ||
                          (swipe == nil && abs(value.translation.width) > abs(value.translation.height) * 1.3) else { return }
                    suppressPlayUntil = Date().addingTimeInterval(0.35)
                    let origin = swipe?.origin ?? (isOpen ? -actionWidth : 0)
                    let release = origin + value.translation.width
                    let predicted = origin + value.predictedEndTranslation.width
                    withAnimation(snapAnimation) { setOpen(release < -actionWidth * 0.5 || predicted < -actionWidth * 0.75) }
                })
            .onChange(of: swipe?.horizontal) { _, horizontal in
                if horizontal == true { closeOther(); suppressPlayUntil = Date().addingTimeInterval(0.35) }
            }
            .accessibilityElement(children: .contain).accessibilityIdentifier("queue-row-\(position)")
            .accessibilityAction(named: Text("从队列移除"), remove)
    }
    private var snapAnimation: Animation? { reduceMotion ? nil : .easeOut(duration: 0.18) }
}
