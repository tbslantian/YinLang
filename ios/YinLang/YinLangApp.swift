import SwiftUI
import Combine

@MainActor
private final class AppServices: ObservableObject {
    let store = AppStore()
    let player = Player()
}

@main
struct YinLangApp: App {
    @StateObject private var services = AppServices()
    private var store: AppStore { services.store }
    private var player: Player { services.player }
    @AppStorage("appearance") private var appearance = "light"
    @AppStorage("personal-accent") private var accent = "original"
    @AppStorage("personal-theme") private var theme = "default"
    @Environment(\.scenePhase) private var scenePhase
    var body: some Scene {
        WindowGroup {
            RootView(store: store, player: player).environmentObject(store).environmentObject(player)
                .tint(Palette.accent).environment(\.androidAppearanceRevision, accent + theme)
                .modifier(ScheduledAppearance(mode: appearance))
                .onAppear { player.attach(store)
#if DEBUG
                    UITestFixtures.prepare(store, player)
#endif
                }
                .task { await player.loadMusicResume() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { Task { await store.refreshIfDue() } }
                    else if phase == .background { player.saveProgress() }
                }
                .onOpenURL { url in
                    Task {
                        let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                        do { try await store.install(Data(contentsOf: url), name: url.lastPathComponent, address: "", books: url.pathExtension.lowercased() == "zip") }
                        catch { store.message = error.localizedDescription }
                    }
                }
        }
    }
}

enum Destination: String, CaseIterable, Identifiable {
    case home, music, library, books, downloads, settings
    var id: String { rawValue }
    var title: String { switch self { case .home: return "音浪"; case .music: return "音乐"; case .library: return "音乐库"; case .books: return "有声书"; case .downloads: return "本机下载"; case .settings: return "总设置" } }
    var icon: String { switch self { case .home: return "house"; case .music: return "music.note"; case .library: return "opticaldisc"; case .books: return "book.closed"; case .downloads: return "arrow.down.circle"; case .settings: return "gearshape" } }
}

private struct ScheduledAppearance: ViewModifier {
    let mode: String
    @AppStorage("light-minute") private var light = 420
    @AppStorage("dark-minute") private var dark = 1140
    @Environment(\.scenePhase) private var scenePhase
    @State private var scheduledScheme: ColorScheme?
    func body(content: Content) -> some View {
        content.preferredColorScheme(mode == "scheduled" ? scheduledScheme ?? Appearance.scheme(mode, date: .now) : Appearance.scheme(mode, date: .now))
            .task(id: "\(mode):\(light):\(dark):\(scenePhase)") {
                guard mode == "scheduled" else { return }
                while !Task.isCancelled {
                    let now = Date()
                    let scheme = Appearance.scheme(mode, date: now)
                    if scheduledScheme != scheme { scheduledScheme = scheme }
                    guard scenePhase == .active else { return }
                    let calendar = Calendar.current
                    let changes = [light, dark].compactMap { minute in
                        calendar.nextDate(after: now, matching: DateComponents(hour: minute / 60, minute: minute % 60, second: 0),
                                          matchingPolicy: .nextTime)
                    }
                    let seconds = changes.min()?.timeIntervalSince(now) ?? 60
                    do { try await Task.sleep(for: .seconds(max(1, seconds))) } catch { return }
                }
            }
    }
}

@MainActor
private final class RootPresentation: ObservableObject {
    @Published private(set) var showPlayer: Bool
    @Published private(set) var showQueue: Bool
    @Published private(set) var message: String?
    private var subscriptions = Set<AnyCancellable>()

    init(store: AppStore, player: Player) {
        showPlayer = player.showPlayer; showQueue = player.showQueue && !player.showPlayer
        message = store.message
        player.$showPlayer.removeDuplicates().sink { [weak self] in self?.showPlayer = $0 }.store(in: &subscriptions)
        player.$showQueue.combineLatest(player.$showPlayer).map { queue, player in queue && !player }
            .removeDuplicates().sink { [weak self] in self?.showQueue = $0 }.store(in: &subscriptions)
        store.$message.removeDuplicates().sink { [weak self] in self?.message = $0 }.store(in: &subscriptions)
    }
}

struct MiniPlayerBounds: PreferenceKey {
    struct Value {
        var bar: Anchor<CGRect>?
        var cover: Anchor<CGRect>?
        var coverControlVisible: Bool?
    }
    static var defaultValue: Value { Value() }
    static func reduce(value: inout Value, nextValue: () -> Value) {
        let next = nextValue()
        value.bar = next.bar ?? value.bar
        value.cover = next.cover ?? value.cover
        value.coverControlVisible = next.coverControlVisible ?? value.coverControlVisible
    }
}

@MainActor
final class MiniPlayerExpansion: ObservableObject {
    @Published private(set) var distance: CGFloat?
    @Published private(set) var collapseDistance: CGFloat?
    private(set) var settling = false
    var active: Bool { distance != nil || collapseDistance != nil }

    func move(_ distance: CGFloat) {
        guard !settling, collapseDistance == nil else { return }
        self.distance = max(0, distance)
    }

    func settle(open: Bool, player: Player, animation: Animation?) {
        guard distance != nil, !settling else { return }
        settling = true
        withAnimation(animation, completionCriteria: .logicallyComplete) {
            if open { player.showPlayer = true }
            distance = 0
        } completion: {
            self.distance = nil
            self.settling = false
        }
    }

    func pullDown(_ distance: CGFloat) {
        guard !settling, self.distance == nil else { return }
        collapseDistance = max(0, distance)
    }

    func settleCollapse(dismiss: Bool, travel: CGFloat, player: Player, animation: Animation?) {
        guard collapseDistance != nil, !settling else { return }
        settling = true
        withAnimation(animation, completionCriteria: .logicallyComplete) {
            collapseDistance = dismiss ? travel : 0
        } completion: {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if dismiss { player.showPlayer = false }
                self.collapseDistance = nil
                self.settling = false
            }
        }
    }
}

struct PlayerExpansionLayout {
    let bar: CGRect
    let cover: CGRect
    let viewport: CGSize
    let safeInsets: EdgeInsets
    let progress: CGFloat

    var travel: CGFloat { max(1, bar.minY) }
    private var spread: CGFloat { 1 - (1 - progress) * (1 - progress) }
    var panel: CGRect {
        let x = bar.minX * (1 - spread)
        let y = bar.minY * (1 - progress)
        let right = viewport.width - (viewport.width - bar.maxX) * (1 - spread)
        let bottom = viewport.height - (viewport.height - bar.maxY) * (1 - spread)
        return CGRect(x: x, y: y, width: right - x, height: bottom - y)
    }
    var corner: CGFloat { 30 * (1 - spread) }
    var barOpacity: Double { Double(max(0, 1 - progress / 0.22)) }
    var contentOpacity: Double { Double(min(1, max(0, (progress - 0.12) / 0.36))) }
    var coverOpacity: Double { 1 - barOpacity }

    func artwork(_ target: CGRect) -> CGRect {
        guard progress < 1, !cover.isEmpty else { return target }
        let t = min(1, progress / 0.86)
        let x = panel.minX + cover.minX - bar.minX - safeInsets.leading
        let y = panel.minY + cover.minY - bar.minY - safeInsets.top
        return CGRect(x: x + (target.minX - x) * t,
                      y: max(panel.minY - safeInsets.top, y + (target.minY - y) * t),
                      width: cover.width + (target.width - cover.width) * t,
                      height: cover.height + (target.height - cover.height) * t)
    }
}

private struct PlayerExpansionClip: Shape {
    var frame: CGRect
    var corner: CGFloat
    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<AnimatablePair<CGFloat, CGFloat>, CGFloat>> {
        get { .init(.init(frame.minX, frame.minY), .init(.init(frame.width, frame.height), corner)) }
        set {
            frame = CGRect(x: newValue.first.first, y: newValue.first.second,
                           width: newValue.second.first.first, height: newValue.second.first.second)
            corner = newValue.second.second
        }
    }
    func path(in rect: CGRect) -> Path {
        Path(roundedRect: frame, cornerRadius: max(0, corner))
    }
}

struct RootView: View {
    let store: AppStore
    let player: Player
    @StateObject private var presentation: RootPresentation
    @StateObject private var expansion = MiniPlayerExpansion()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    init(store: AppStore, player: Player) {
        self.store = store; self.player = player
        _presentation = StateObject(wrappedValue: RootPresentation(store: store, player: player))
    }
    var body: some View {
        GeometryReader { viewport in
            RootNavigation(player: player, expansion: expansion).equatable()
                .accessibilityHidden(presentation.showPlayer)
                .allowsHitTesting(!presentation.showPlayer)
                .overlayPreferenceValue(MiniPlayerBounds.self) { anchors in
                    if presentation.showPlayer || expansion.active {
                        GeometryReader { geometry in
                            playerLayer(anchors, geometry: geometry, insets: viewport.safeAreaInsets)
                        }.transition(.opacity)
                    }
                }
        }
            .transaction(value: presentation.showPlayer) {
                if !reduceMotion, !expansion.active, !$0.disablesAnimations { $0.animation = .easeOut(duration: 0.22) }
            }
            .onChange(of: presentation.showQueue) { _, visible in
                if visible { expansion.settle(open: false, player: player, animation: nil) }
            }
            .sheet(isPresented: Binding(get: { presentation.showQueue }, set: { player.showQueue = $0 })) {
                QueueView().environmentObject(store).environmentObject(player)
            }
            .alert("音浪", isPresented: Binding(get: { presentation.message != nil }, set: { if !$0 { store.message = nil } })) {
                Button("好") { store.message = nil }
            } message: { Text(presentation.message ?? "") }
    }

    private func playerLayer(_ anchors: MiniPlayerBounds.Value, geometry: GeometryProxy, insets: EdgeInsets) -> some View {
        let viewport = CGSize(width: geometry.size.width + insets.leading + insets.trailing,
                              height: geometry.size.height + insets.top + insets.bottom)
        let miniBar = anchors.bar.map { geometry[$0].offsetBy(dx: insets.leading, dy: insets.top) }
        let bar = miniBar ?? CGRect(x: insets.leading + 14, y: max(0, viewport.height - insets.bottom - 70),
                                   width: max(0, geometry.size.width - 28), height: 60)
        let cover = anchors.cover.map { geometry[$0].offsetBy(dx: insets.leading, dy: insets.top) } ?? .zero
        let travel = max(1, bar.minY)
        let progress = presentation.showPlayer ? 1 - min(1, (expansion.collapseDistance ?? 0) / travel)
                                               : min(1, (expansion.distance ?? 0) / travel)
        let motion = PlayerExpansionLayout(bar: bar, cover: cover, viewport: viewport, safeInsets: insets, progress: progress)
        let interactive = presentation.showPlayer && expansion.distance == nil
        return ZStack(alignment: .topLeading) {
            Color.black.opacity(0.24 * Double(progress)).allowsHitTesting(false)
            PlayerView(expansion: motion, transition: expansion, interactive: interactive)
                .environmentObject(store).environmentObject(player)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .padding(insets)
                .clipShape(PlayerExpansionClip(frame: motion.panel, corner: motion.corner))
                .allowsHitTesting(interactive).accessibilityHidden(!interactive)
            if expansion.active, let bar = miniBar, !bar.isEmpty {
                MiniPlayerContent(player: player, previewControl: anchors.coverControlVisible ?? false)
                    .frame(width: bar.width, height: bar.height)
                    .offset(x: motion.panel.minX, y: motion.panel.minY)
                    .opacity(motion.barOpacity)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .frame(width: viewport.width, height: viewport.height)
        .position(x: viewport.width / 2 - insets.leading, y: viewport.height / 2 - insets.top)
    }
}

private struct RootNavigation: View, Equatable {
    let player: Player
    let expansion: MiniPlayerExpansion
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.player === rhs.player }
    var body: some View {
        VStack(spacing: 0) {
            NavigationStack {
#if DEBUG
            if UITestFixtures.active { UITestScreen() } else { HomeView() }
#else
            HomeView()
#endif
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            // Reserve real layout space outside the navigation stack, including
            // pushed pages and changes to loading / one- or two-line lyrics.
            MiniPlayer(player: player, expansion: expansion)
        }.background { AndroidBackground() }
    }
}
