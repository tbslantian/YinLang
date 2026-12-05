import SwiftUI

struct PlayerMenuView: View {
    var closePlayer: (() -> Void)? = nil
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var player: Player
    @Environment(\.dismiss) private var dismiss
    @AppStorage("player-vinyl") private var vinyl = false
    @AppStorage("player-vinyl-glow") private var glowVinyl = false
    @AppStorage("player-vinyl-night") private var nightVinyl = false
    @AppStorage("player-vinyl-space") private var spaceVinyl = false
    @AppStorage("player-vinyl-liquid") private var liquidVinyl = false
    @AppStorage("player-vinyl-obsidian") private var obsidianVinyl = false
    @AppStorage("player-theme") private var themeName = "classic"
    @AppStorage("quality") private var quality = "320k"
    @State private var destination: Destination?
    @State private var musicDownloadItem: MediaItem?
    @State private var downloadDestination = MusicDownloadDestination.local
    @State private var pendingDownload: MediaItem?
    private enum Destination: String, Identifiable {
        case mode, speed, queue, sleep, cast, style, theme, quality, lyrics, effects, settings, comments
        var id: String { rawValue }
    }
    private var current: MediaItem? { player.current }
    private var book: Bool { current?.kind == "episode" }
    private var theme: PlayerTheme { PlayerTheme(rawValue: themeName) ?? .classic }
    private var themedVinyl: Bool {
        get { switch theme { case .classic: return vinyl; case .glow: return glowVinyl; case .night: return nightVinyl; case .space: return spaceVinyl; case .liquid: return liquidVinyl; case .obsidian: return obsidianVinyl } }
        nonmutating set { switch theme { case .classic: vinyl = newValue; case .glow: glowVinyl = newValue; case .night: nightVinyl = newValue; case .space: spaceVinyl = newValue; case .liquid: liquidVinyl = newValue; case .obsidian: obsidianVinyl = newValue } }
    }
    private var online: Bool { current?.source != "library" && current?.source != "offline" && !book }
    private var qualityTitle: String {
        if let current, DSDAudioFormat.matches(current) { return "DSD 原文件 · 本机解码" }
        if current?.source == "library", let bitrate = store.nav?.playbackSettings().bitrate { return bitrate == "0" ? "原始音质" : bitrate + " kbps" }
        return online ? QualityPicker.options.first { $0.0 == quality }?.1 ?? quality : "原始音质"
    }
    private var savedBook: MediaItem? { current.flatMap { try? BookPlayback.book(for: $0, shelf: store.bookshelf) } }
    private var saved: Bool {
        if book { return savedBook.map { item in store.bookshelf.contains { $0.id == item.id } } ?? false }
        return current.map(store.isLiked) ?? false
    }
    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                header
                ScrollView {
                    VStack(spacing: 5) {
                        actions.padding(.bottom, 7)
                        if let closePlayer {
                            Button(action: closePlayer) { row("chevron.down", "收起播放器", chevron: false) }
                        }
                        if current?.kind == "song" {
                            Button { destination = .comments } label: { row("bubble.left.and.bubble.right", "歌曲评论") }
                                .accessibilityIdentifier("player-menu-comments")
                        }
                        if let item = current, item.source == "library", !book {
                            NavigationLink { SongDetailsView(item: item) } label: { row("info.circle", "查看", "歌曲详情、专辑与艺术家") }
                        }
                        if let item = current, item.source != "offline" {
                            Button {
                                if book { pendingDownload = item }
                                else { downloadDestination = .local; musicDownloadItem = item }
                            } label: {
                                row("arrow.down.circle", book ? "下载当前章节" : "下载到本机", store.downloading.contains(item.id) ? "下载中" : store.hasDownload(item) ? "已下载" : "")
                            }.disabled(store.downloading.contains(item.id) || store.movingDownloads.contains(item.id) || (book && store.hasDownload(item))).accessibilityIdentifier("player-menu-download")
                            if !book, item.source != "library" {
                                if UserDefaults.standard.bool(forKey: "server-enabled"), !(UserDefaults.standard.string(forKey: "server-url") ?? "").isEmpty {
                                    Button { downloadDestination = .server; musicDownloadItem = item } label: { row("server.rack", "推送到服务端下载") }.accessibilityIdentifier("player-menu-push")
                                } else { NavigationLink { SettingsView() } label: { row("server.rack", "推送到服务端下载", "未配置") }.accessibilityIdentifier("player-menu-push") }
                            }
                        }
                        Button { destination = .cast } label: { row("airplayaudio", "投送", player.dlna.current?.name ?? "") }.accessibilityIdentifier("player-menu-cast")
                        if !book {
                            Button { destination = .theme } label: { row("paintpalette", "播放器主题", theme.title) }.accessibilityIdentifier("player-menu-theme")
                            Button { destination = .style } label: { row("opticaldisc", "播放器样式", themedVinyl ? "旋转黑胶" : "方形封面") }.accessibilityIdentifier("player-menu-style")
                            Button { destination = .quality } label: { row("music.note", "音质", qualityTitle, chevron: PlayerQualityChoice.canSelect(current)) }.disabled(!PlayerQualityChoice.canSelect(current)).accessibilityIdentifier("player-menu-quality")
                            Button { destination = .lyrics } label: { row("text.quote", "歌词设置") }.accessibilityIdentifier("player-menu-lyrics")
                            Button { destination = .effects } label: { row("slider.horizontal.3", "音效", AudioEffects.shared.config.enabled ? "已开启" : "原声") }.accessibilityIdentifier("player-menu-effects")
                        }
                        Button { destination = .settings } label: { row("gearshape", "播放设置") }.accessibilityIdentifier("player-menu-settings")
                        HStack(spacing: 7) {
                            YLIcon(systemName: "speaker.wave.3", size: 20).foregroundStyle(Palette.accent).frame(width: 31)
                            Text("调节音量").font(.system(size: 15, weight: .bold))
                            SystemVolume().frame(minWidth: 60, minHeight: 40)
                        }.padding(.horizontal, 9).padding(.vertical, 7).androidSurface()
                    }.padding(.bottom, 12)
                }
            }.padding(.horizontal, 16).padding(.top, 18)
                .background { AndroidBackground() }.foregroundStyle(Palette.ink).buttonStyle(.plain)
                .toolbar(.hidden, for: .navigationBar)
        }.presentationDetents([.fraction(0.78), .large]).presentationCornerRadius(30).presentationDragIndicator(.visible)
            .sheet(item: $destination) { target in sheet(target).environmentObject(store).environmentObject(player) }
            .sheet(item: $musicDownloadItem) { item in MusicDownloadQualityView(item: item, destination: downloadDestination).environmentObject(store) }
            .alert("下载到本机", isPresented: Binding(
                get: { pendingDownload != nil },
                set: { if !$0 { pendingDownload = nil } }
            ), presenting: pendingDownload) { item in
                Button("取消", role: .cancel) {}
                Button("确认下载") {
                    guard !store.downloading.contains(item.id), item.kind != "episode" || !store.hasDownload(item) else { return }
                    Task { await store.download(item) }
                    dismiss()
                }
            } message: { item in
                Text("将「\(item.title)」保存到本机下载，之后可离线播放。")
            }
    }
    private var header: some View {
        HStack(spacing: 12) {
            if let current { Artwork(item: current, size: 47) }
            VStack(alignment: .leading, spacing: 6) {
                Text(current?.title ?? "音浪").font(.system(size: 17, weight: .bold)).lineLimit(1)
                Text(current?.subtitle ?? "").font(.system(size: 13)).foregroundStyle(Palette.muted).lineLimit(1)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Button { dismiss() } label: { YLIcon(systemName: "xmark", size: 22).frame(width: 44, height: 44) }.accessibilityLabel("关闭播放器菜单")
        }
    }
    private var actions: some View {
        HStack(spacing: 7) {
            if current?.source != "offline", !book || savedBook != nil {
                tile(saved ? "star.fill" : "star", saved ? "取消收藏" : "加入收藏") {
                    if book, let savedBook { store.toggleShelf(savedBook) } else if let current { store.toggleLike(current) }
                    dismiss()
                }
            }
            if !book { tile(player.mode.icon, "播放模式") { destination = .mode } }
            tile("slider.horizontal.3", "播放速度") { destination = .speed }
            tile("list.bullet", "播放队列") { destination = .queue }
            tile("timer", "定时关闭") { destination = .sleep }
        }
    }
    private func tile(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                YLIcon(systemName: icon, size: 22).foregroundStyle(Palette.accent).frame(height: 28)
                Text(title).font(.system(size: 12, weight: .bold)).lineLimit(2).multilineTextAlignment(.center)
            }.padding(.horizontal, 2).padding(.top, 10).padding(.bottom, 9).frame(maxWidth: .infinity, minHeight: 71).androidSurface()
        }.accessibilityLabel(title).accessibilityIdentifier("player-menu-action-" + title)
    }
    private func row(_ icon: String, _ title: String, _ value: String = "", chevron: Bool = true) -> some View {
        HStack(spacing: 8) {
            YLIcon(systemName: icon, size: 20).foregroundStyle(Palette.accent).frame(width: 31, height: 32)
            Text(title).font(.system(size: 15, weight: .bold))
            Spacer(minLength: 4)
            if !value.isEmpty { Text(value).font(.system(size: 13)).foregroundStyle(Palette.muted).lineLimit(2) }
            if chevron { YLIcon(systemName: "chevron.right", size: 15).foregroundStyle(Palette.muted).frame(width: 18) }
        }.padding(.leading, 9).padding(.trailing, 8).padding(.vertical, 6).frame(minHeight: 50).androidSurface().contentShape(Rectangle())
    }
    @ViewBuilder private func sheet(_ target: Destination) -> some View {
        switch target {
        case .mode: PlayerChoice(title: "播放模式", rows: PlayMode.allCases.map(\.title), selected: player.mode.title) { value in if let mode = PlayMode.allCases.first(where: { $0.title == value }) { player.mode = mode } }
        case .speed: PlayerChoice(title: "播放速度", rows: [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3].map { String(format: "%g×", $0) }, selected: String(format: "%g×", player.speed)) { player.speed = Float($0.dropLast()) ?? 1 }
        case .queue: QueueView()
        case .sleep: PlayerChoice(title: "定时关闭", rows: ["15 分钟", "30 分钟", "45 分钟", "60 分钟", "90 分钟", "播完当前内容暂停", "关闭定时"], selected: "") { value in
            if value == "播完当前内容暂停" { player.sleepAfterCurrent = true; player.sleepUntil = nil }
            else { player.setSleep(Int(value.components(separatedBy: " ").first ?? "")) }
        }
        case .cast: CastView(player: player)
        case .theme: PlayerChoice(title: "播放器主题", rows: PlayerTheme.allCases.map(\.title), selected: theme.title) { value in if let selected = PlayerTheme.allCases.first(where: { $0.title == value }) { themeName = selected.rawValue } }
        case .style: PlayerChoice(title: "播放器样式", rows: ["旋转黑胶", "方形封面"], selected: themedVinyl ? "旋转黑胶" : "方形封面") { themedVinyl = $0 == "旋转黑胶" }
        case .quality: if let current { PlayerQualityChoice(item: current) }
        case .lyrics: NavigationStack { AndroidForm { PlayerLyricSettings() }.androidPage("歌词设置") }
        case .comments: SongCommentsView(player: player)
        case .effects:
            if let current, DSDAudioFormat.matches(current) {
                NavigationStack { AndroidForm {
                    Text("DSD 由本机解码为 PCM 播放。本版 DSD 使用原声输出，尚未接入普通音乐的音效处理；不会更改你保存的音效设置。").foregroundStyle(Palette.muted)
                }.androidPage("DSD 音效") }
            } else { EffectsView() }
        case .settings: NavigationStack { PlaybackPreferencesView(music: current?.kind != "episode") }
        }
    }
}

struct PlayerQualityChoice: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var player: Player
    @AppStorage("quality") private var quality = "320k"
    let item: MediaItem
    static func canSelect(_ item: MediaItem?) -> Bool {
        guard let item, item.kind == "song" else { return false }
        return item.source == "library" || (item.source != "all" && Platform(rawValue: item.source) != nil)
    }
    var body: some View {
        if item.source == "library" {
            let key = Navidrome.playbackBitratePreferenceKey
            let cellular = key == "nav-bitrate-mobile"
            let dsd = DSDAudioFormat.matches(item)
            let options = dsd ? [("0", "DSD 原文件 · 本机解码，不转码")] : [("0", "原始音质（不转码）"), ("128", "128 kbps"), ("192", "192 kbps"), ("256", "256 kbps"), ("320", "320 kbps")]
            let bitrate = dsd ? "0" : store.nav?.playbackSettings().bitrate ?? "0"
            PlayerChoice(title: cellular ? "音质 · 移动网络" : "音质 · Wi-Fi", rows: options.map { $0.1 }, selected: options.first { $0.0 == bitrate }?.1 ?? options[0].1) { value in
                guard player.current?.id == item.id, store.nav?.identity == item.raw.string("_account"), let option = options.first(where: { $0.1 == value }) else { return }
                guard !dsd else { return }
                UserDefaults.standard.set(option.0, forKey: key)
                player.reloadQuality()
            }
        } else {
            PlayerChoice(title: "音质", rows: QualityPicker.options.map { $0.1 }, selected: QualityPicker.options.first { $0.0 == quality }?.1 ?? quality) { value in
                guard player.current?.id == item.id, Self.canSelect(item), let option = QualityPicker.options.first(where: { $0.1 == value }) else { return }
                quality = option.0; player.reloadQuality()
            }
        }
    }
}

struct PlaybackPreferencesView: View {
    var music = true
    @AppStorage("player-pause-on-unplug") private var pauseOnUnplug = true
    @AppStorage("player-keep-screen-on") private var keepScreenOn = false
    var body: some View {
        AndroidForm {
            if music { TrackCrossfadeSettings() }
            AndroidSection {
                Toggle("耳机断开时暂停", isOn: $pauseOnUnplug)
                Toggle("播放页保持屏幕常亮", isOn: $keepScreenOn)
            }
            USBAudioOutputSettings()
        }.androidPage("播放设置")
    }
}

struct PlayerLyricSettings: View {
    @EnvironmentObject private var player: Player
    @AppStorage(PlayerLyricPreferences.onlineLibraryKey) private var onlineLyrics = false
    @AppStorage(PlayerLyricPreferences.wordTimingKey) private var wordTiming = true
    @AppStorage(PlayerLyricPreferences.fontSizeKey) private var fontSize = PlayerLyricPreferences.defaultSize

    var body: some View {
        AndroidSection {
            Toggle("在线歌词", isOn: $onlineLyrics)
                .onChange(of: onlineLyrics) { _, enabled in player.reloadLyrics(libraryOnly: true, clear: !enabled) }
            Text("按 Navidrome 曲目的歌名和歌手匹配在线歌词。没有合适的在线歌词时，使用服务器歌词。")
                .font(.caption).foregroundStyle(Palette.muted)
            Toggle("随音乐逐字高亮", isOn: $wordTiming)
                .onChange(of: wordTiming) { _, enabled in
                    if onlineLyrics && player.current?.source == "library" {
                        player.reloadLyrics(libraryOnly: true)
                    } else if enabled && !player.lyrics.contains(where: { !$0.words.isEmpty }) {
                        player.reloadLyrics()
                    }
                }
            Text("有逐字时间的歌词会随播放高亮；普通歌词按行高亮。")
                .font(.caption).foregroundStyle(Palette.muted)
            HStack {
                Text("歌词字号")
                Spacer()
                Text("\(Int(PlayerLyricPreferences.clampedSize(fontSize)))").monospacedDigit().foregroundStyle(Palette.muted)
            }
            Slider(value: $fontSize, in: PlayerLyricPreferences.sizeRange, step: 1)
                .accessibilityLabel("歌词字号")
        }
    }
}

struct TrackCrossfadeSettings: View {
    @EnvironmentObject private var player: Player
    @AppStorage(TrackCrossfade.gaplessKey) private var gapless = false
    @AppStorage(TrackCrossfade.settingKey) private var enabled = false
    @Environment(\.androidMaterialSettings) private var material

    var body: some View {
        if material {
            AndroidPreferenceSection(title: "歌曲切换") { controls }
        } else {
            AndroidSection("歌曲切换") { controls }
        }
    }

    @ViewBuilder private var controls: some View {
        Toggle("无缝播放", isOn: $gapless)
            .onChange(of: gapless) { _, _ in player.trackTransitionSettingsChanged() }
        Text("顺接 Navidrome 和本机歌曲中兼容的曲目，减少曲间停顿。")
            .font(.caption).foregroundStyle(Palette.muted)
        Toggle("交叉淡入淡出", isOn: $enabled)
            .onChange(of: enabled) { _, _ in player.trackTransitionSettingsChanged() }
        Text("兼容曲目自动换歌时最多重叠 3 秒。两项都开启时优先使用淡入淡出。")
            .font(.caption).foregroundStyle(Palette.muted)
    }
}

struct USBAudioOutputSettings: View {
    @EnvironmentObject private var player: Player
    @AppStorage(USBAudioOutput.followRateKey) private var followsTrackRate = USBAudioOutput.followsTrackRateByDefault
    @AppStorage(USBAudioOutput.dopKey) private var allowsDoP = false
    @AppStorage(USBAudioOutput.dsdPCMRateKey) private var dsdPCMRate = 88_200

    var body: some View {
        AndroidSection("PCM 音频输出") {
            Toggle("跟随曲目采样率", isOn: $followsTrackRate)
                .accessibilityIdentifier("music-usb-follow-track-rate")
                .onChange(of: followsTrackRate) { _, _ in player.pcmRatePreferenceChanged() }
            Text("从下一首开始向系统请求音频流的采样率。本机、有线、USB DAC 和蓝牙音乐输出的实际采样率见「音频链路」。")
                .font(.caption).foregroundStyle(Palette.muted)
        }
        AndroidSection("USB 音频输出") {
            Toggle("USB DoP（实验）", isOn: $allowsDoP)
            Text("从下一首开始尝试。需要支持 DoP 的 DAC，以及本机或完整缓存的立体声 DSD64／DSD128 DSF 文件。未启用的原因见「音频链路」。请先调低设备音量。")
                .font(.caption).foregroundStyle(Palette.muted)
            Picker("DSD 转 PCM 目标采样率", selection: $dsdPCMRate) {
                ForEach(USBAudioOutput.dsdPCMRates, id: \.self) { rate in
                    Text(PlaybackAudioDetails.frequency(Double(rate))).tag(rate)
                }
            }
            Text("下次打开 DSD 曲目时应用。连接 DAC 后，实际输出采样率见「音频链路」的系统会话读数。")
                .font(.caption).foregroundStyle(Palette.muted)
        }
    }
}
