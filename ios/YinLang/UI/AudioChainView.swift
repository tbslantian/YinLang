import SwiftUI
import Combine

struct AudioChainView: View {
    let details: PlaybackAudioDetails
    let player: Player
    let trackID: String
    @State private var refreshed: PlaybackAudioDetails?
    @State private var panel: Panel?
    @Environment(\.dismiss) private var dismiss
    private enum Panel: String, Identifiable {
        case analysis, settings, effects, route
        var id: String { rawValue }
    }

    var body: some View {
        let snapshot = refreshed ?? details
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(snapshot.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.muted)
                    ForEach(snapshot.rows) { row in
                        stage(row, snapshot: snapshot)
                    }
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            }.androidPage("音频链路", category: "") {
                HStack(spacing: 10) {
                    Button { panel = .settings } label: { YLIcon(systemName: "gearshape", size: 20).frame(width: 36, height: 44) }
                        .accessibilityLabel("播放设置")
                    Button("完成") { dismiss() }
                }
            }
        }.presentationDetents([.medium, .large]).presentationCornerRadius(28).presentationDragIndicator(.visible)
            .accessibilityIdentifier("player-audio-chain")
            .onAppear { if player.current?.id == trackID { player.requestAudioDetails() } }
            .onReceive(player.audioDetailsState.$value.removeDuplicates()) { refresh($0) }
            .onReceive(player.$queueState.map { $0.current?.id }.removeDuplicates()) { activeID in
                if activeID != trackID { dismiss() }
            }
            .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in refresh() }
            .sheet(item: $panel) { target in
                switch target {
                case .analysis: TrackPCMAnalysisView(player: player, trackID: trackID)
                case .settings: NavigationStack { PlaybackPreferencesView(music: player.current?.kind == "song") }.environmentObject(player)
                case .effects: EffectsView()
                case .route: AudioChainRouteView(player: player)
                }
            }
    }

    private func stage(_ row: PlaybackAudioDetails.Row, snapshot: PlaybackAudioDetails) -> some View {
        HStack(alignment: .top, spacing: 10) {
            YLIcon(systemName: icon(row.title), size: 16)
                .foregroundStyle(Palette.accent).frame(width: 32, height: 32)
                .background(Palette.soft, in: RoundedRectangle(cornerRadius: 10)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text(row.title).font(.system(size: 15, weight: .bold)).accessibilityAddTraits(.isHeader)
                Text(row.value.isEmpty ? "未取得" : row.value)
                    .font(.system(size: 14)).foregroundStyle(Palette.muted).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                switch row.title {
                case "音轨": stageLink("音轨分析", .analysis)
                case "信号处理":
                    if snapshot.canAdjustEffects { stageLink("音效设置", .effects) }
                    if let transition = snapshot.transitionStatus { stageLink(transition, .settings) }
                case "音量控制": SystemVolume().frame(height: 32).accessibilityLabel("系统输出音量")
                case "输出": stageLink("播放与音频输出设置", .settings)
                case "输出设备": stageLink("选择输出设备", .route)
                default: EmptyView()
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(12).androidSurface()
    }

    private func stageLink(_ label: String, _ target: Panel) -> some View {
        Button { panel = target } label: {
            HStack {
                Text(label).font(.system(size: 14, weight: .semibold))
                Spacer(minLength: 8)
                YLIcon(systemName: "chevron.right", size: 12)
            }.padding(.horizontal, 10).frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(Palette.accent)
            .background(Palette.soft, in: RoundedRectangle(cornerRadius: 10))
    }

    private func icon(_ title: String) -> String {
        switch title {
        case "音轨": return "music.note"
        case "重采样", "信号处理": return "slider.horizontal.3"
        case "音量控制": return "speaker.wave.1"
        case "输出": return "speaker.wave.2"
        case "输出设备": return "airplayaudio"
        default: return "info.circle"
        }
    }

    private func refresh(_ info: AudioStreamInfo? = nil) {
        let old = refreshed ?? details
        guard player.current?.id == trackID, let updated = player.audioChain(info: info),
              updated.rows != old.rows || updated.transitionStatus != old.transitionStatus ||
                updated.canAdjustEffects != old.canAdjustEffects else { return }
        refreshed = updated
    }
}

private struct AudioChainRouteView: View {
    @ObservedObject var player: Player
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        NavigationStack {
            AndroidForm {
                AndroidSection("当前输出") {
                    Text(player.audioOutputName)
                    if player.dlna.current != nil {
                        Button("停止 DLNA，切回系统音频") { Task { await player.stopCasting() } }
                    } else {
                        HStack {
                            Text("系统播放目标")
                            Spacer()
                            AirPlayPicker(dark: scheme == .dark).frame(width: 44, height: 44)
                        }
                        Text("也可在 iOS 控制中心的播放目标中切换本机扬声器和蓝牙耳机。USB DAC 和有线耳机由系统随连接切换。")
                            .font(.caption).foregroundStyle(Palette.muted)
                    }
                }
            }.androidPage("输出设备", category: "") { Button("完成") { dismiss() } }
        }.presentationDetents([.medium, .large]).presentationCornerRadius(28).presentationDragIndicator(.visible)
    }
}

private struct TrackPCMAnalysisView: View {
    let player: Player
    let trackID: String
    @Environment(\.dismiss) private var dismiss
    @State private var analysis: TrackPCMAnalysis.Result?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let analysis {
                        let rms = TrackPCMAnalysis.Result.decibels(analysis.rms)
                        let peak = TrackPCMAnalysis.Result.decibels(analysis.peak)
                        Text(PlaybackAudioDetails.joined(PlaybackAudioDetails.frequency(analysis.rate),
                                                         "\(analysis.channels) 声道", "\(analysis.frames.formatted()) 帧"))
                        Canvas { context, size in
                            let step = size.width / CGFloat(analysis.envelope.count)
                            for (index, level) in analysis.envelope.enumerated() {
                                let height = max(1, CGFloat(min(1, level)) * size.height)
                                let bar = CGRect(x: CGFloat(index) * step, y: (size.height - height) * 0.5,
                                                 width: max(1, step * 0.7), height: height)
                                context.fill(Path(roundedRect: bar, cornerRadius: 1), with: .color(.accentColor))
                            }
                        }.frame(height: 64).accessibilityLabel("音轨峰值包络")
                        LabeledContent("采样峰值", value: peak)
                        LabeledContent("RMS 电平", value: rms)
                        LabeledContent("达到满刻度的帧", value: analysis.peakFrames.formatted())
                        LabeledContent("低于 −60 dBFS 的总时长", value: String(format: "%.2f 秒", analysis.quietSeconds))
                    } else if let error {
                        Text(error).foregroundStyle(Palette.muted)
                    } else {
                        ProgressView("正在扫描 PCM 样本")
                    }
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            }.androidPage("音轨分析", category: "") { Button("完成") { dismiss() } }
        }
        .task(id: trackID) {
            do { analysis = try await player.analyzeLocalTrack(id: trackID) }
            catch is CancellationError { }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}
