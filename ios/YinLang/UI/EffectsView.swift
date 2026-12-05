import SwiftUI
import UIKit

struct EffectsView: View {
    @StateObject private var effects = AudioEffects.shared
    @EnvironmentObject private var player: Player
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var savePreset = false
    @State private var more = false
    private var rate: Double { player.audioInfo.sampleRate >= 8000 ? player.audioInfo.sampleRate : 48000 }
    var body: some View {
        NavigationStack {
            AndroidForm {
                Text(effects.outputPath).font(.system(size: 13)).foregroundStyle(Palette.muted)
                Picker("输出模式", selection: $effects.config.enabled) { Text("原声").tag(false); Text("音效").tag(true) }.pickerStyle(.segmented)
                presets
                equalizer
                loudness
                DisclosureGroup("更多音效", isExpanded: $more) { extraEffects.padding(.top, 12) }.font(.system(size: 16, weight: .bold)).padding(16).androidSurface(radius: 18)
                AndroidSection("媒体音量") { SystemVolume().frame(height: 40) }
                Text("频响图为当前 EQ 与增益配置的预览。音效用于支持 PCM 音频处理的本机音轨；DSD、部分流媒体及外部设备播放可能旁路。原声模式保留所有设置。").font(.system(size: 12)).foregroundStyle(Palette.muted)
            }.androidPage("音效") { Button("完成") { effects.flush(); dismiss() } }
                .alert("保存预设", isPresented: $savePreset) {
                    TextField("预设名称", text: $name)
                    Button("保存") { effects.save(name); name = "" }
                    Button("取消", role: .cancel) {}
                }
        }.onDisappear { effects.flush() }
    }
    private var presets: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(AudioEffects.presets, id: \.0) { preset in Button(preset.0) { effects.preset(preset.1) } }
                if !effects.custom.isEmpty {
                    Section("自定义预设") { ForEach(effects.custom.keys.sorted(), id: \.self) { key in Button(key) { if let value = effects.custom[key] { effects.config = value } } } }
                }
            } label: { Label("预设", systemImage: "slider.horizontal.3") }
            Button("保存") { savePreset = true }
            Spacer(minLength: 0)
            Button("重置") { effects.resetAll() }
        }
    }
    private var equalizer: some View {
        AndroidSection {
            Picker("均衡器模式", selection: $effects.config.parametric) { Text("图形 EQ").tag(false); Text("参数 EQ").tag(true) }.pickerStyle(.segmented)
            EffectsResponseGraph(configuration: effects.config, rate: rate).frame(height: 138).accessibilityLabel("均衡器频响预览")
            EffectSlider(title: "前置增益", value: $effects.config.preamp, range: -24...12, unit: "dB", step: 0.5)
            if effects.config.parametric { parametric } else { graphic }
            Button("重置均衡器") { effects.resetEQ() }
        }
    }
    private var graphic: some View {
        GeometryReader { proxy in ScrollView(.horizontal, showsIndicators: false) { HStack(alignment: .top, spacing: 0) {
            ForEach(0..<10, id: \.self) { index in
                VStack(spacing: 8) {
                    Text(String(format: "%+.0f", effects.config.gains[index])).font(.system(size: 10).monospacedDigit()).foregroundStyle(Palette.accent)
                    VerticalEQSlider(value: Binding(get: { effects.config.gains[index] }, set: { effects.config.gains[index] = $0 })).frame(height: 150)
                        .accessibilityLabel(AudioEffects.frequencies[index] + " Hz")
                    Text(AudioEffects.frequencies[index]).font(.system(size: 10)).foregroundStyle(Palette.muted)
                }.frame(minWidth: 39, maxWidth: .infinity)
            }
        }.frame(minWidth: max(390, proxy.size.width)).padding(.vertical, 5) } }.frame(height: 202)
    }
    private var parametric: some View {
        VStack(spacing: 12) {
            ForEach($effects.config.bands) { $band in
                ParametricBandEditor(band: $band) { effects.config.bands.removeAll { $0.id == band.id } }
            }
            Button { effects.config.bands.append(AudioEffects.Band()) } label: { Label("添加频段（\(effects.config.bands.count)／10）", systemImage: "plus") }.disabled(effects.config.bands.count >= 10)
            if effects.config.bands.isEmpty { Text("添加频段以调整频率、增益、Q 值及滤波类型。").font(.caption).foregroundStyle(Palette.muted) }
        }
    }
    private var loudness: some View {
        AndroidSection("响度与保护") {
            Picker("ReplayGain", selection: $effects.config.replayGain) { Text("关闭").tag("off"); Text("单曲").tag("track"); Text("专辑").tag("album") }.pickerStyle(.segmented)
            Text(effects.config.replayGain == "off" ? "ReplayGain 已关闭" : String(format: "当前曲目增益 %+.1f dB（无标签时为 0）", effects.replayDB)).font(.system(size: 13)).foregroundStyle(Palette.muted)
            Toggle("峰值保护", isOn: $effects.config.peakProtection)
            EffectsLimiterStatus(enabled: effects.config.enabled && effects.config.peakProtection)
        }
    }
    private var extraEffects: some View {
        VStack(alignment: .leading, spacing: 16) {
            Picker("环境混响", selection: $effects.config.room) { ForEach(["关闭", "小房间", "室内", "影院", "大厅", "教堂", "板式"], id: \.self) { Text($0).tag($0) } }
            EffectSlider(title: "干声 DRY", value: floatBinding(\.dry), range: 0...100, unit: "%", step: 1)
            EffectSlider(title: "混响 WET", value: floatBinding(\.wet), range: 0...100, unit: "%", step: 1)
            EffectSlider(title: "音调", value: Binding(get: { pow(2, Double(effects.config.pitch) / 12) }, set: { effects.config.pitch = Float(12 * log2($0)) }), range: 0.5...2, unit: "×", step: 0.01, decimals: 2)
            Toggle("耳机立体声环绕", isOn: Binding(get: { effects.config.surround > 0 }, set: { effects.config.surround = $0 ? 1 : 0 }))
            EffectSlider(title: "环绕速度", value: Binding(get: { Double(effects.config.surroundSpeed) }, set: { effects.config.surroundSpeed = Float($0) }), range: 1...50, unit: "", step: 1)
            EffectSlider(title: "环绕距离", value: Binding(get: { Double(effects.config.surroundDistance) }, set: { effects.config.surroundDistance = Float($0) }), range: 1...30, unit: "", step: 1)
        }.font(.system(size: 14))
    }
    private func floatBinding(_ path: WritableKeyPath<AudioEffects.Configuration, Float>) -> Binding<Double> {
        Binding(get: { Double(effects.config[keyPath: path]) * 100 }, set: { effects.config[keyPath: path] = Float($0 / 100) })
    }
}

private struct EffectSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let unit: String
    var step = 0.5
    var decimals = 1
    @State private var editing = false
    @State private var input = ""
    var body: some View {
        VStack(spacing: 3) {
            HStack {
                Text(title); Spacer()
                Button { input = String(format: "%.2f", value); editing = true } label: {
                    Text(String(format: decimals == 2 ? "%.2f %@" : decimals == 0 || step >= 1 ? "%.0f %@" : "%.1f %@", value, unit)).monospacedDigit().foregroundStyle(Palette.accent).padding(.vertical, 4)
                }.buttonStyle(.plain)
            }.font(.system(size: 13))
            Slider(value: $value, in: range, step: step).tint(Palette.accent).accessibilityLabel(title)
        }.alert(title, isPresented: $editing) {
            TextField(unit, text: $input).keyboardType(.numbersAndPunctuation)
            Button("确定") { if let number = Double(input.replacingOccurrences(of: ",", with: ".")), number.isFinite { value = min(range.upperBound, max(range.lowerBound, number)) } }
            Button("取消", role: .cancel) {}
        } message: { Text(String(format: "%g…%g %@", range.lowerBound, range.upperBound, unit)) }
    }
}

private struct ParametricBandEditor: View {
    @Binding var band: AudioEffects.Band
    let remove: () -> Void
    @State private var editingFrequency = false
    @State private var input = ""
    private var frequencyPosition: Binding<Double> { Binding(get: { log10(band.frequency) }, set: { band.frequency = pow(10, $0) }) }
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Toggle("频段", isOn: $band.enabled).labelsHidden().accessibilityLabel("启用此频段")
                Picker("滤波类型", selection: $band.type) { ForEach(AudioEffects.FilterKind.allCases) { type in Text(type.label).tag(type) } }
                Spacer(minLength: 0)
                Button(role: .destructive, action: remove) { Image(systemName: "trash").frame(width: 36, height: 36) }.buttonStyle(.plain).accessibilityLabel("删除频段")
            }
            HStack {
                Text("频率"); Spacer()
                Button { input = String(format: "%.0f", band.frequency); editingFrequency = true } label: { Text(String(format: "%.0f Hz", band.frequency)).monospacedDigit().foregroundStyle(Palette.accent) }.buttonStyle(.plain)
            }.font(.system(size: 13))
            Slider(value: frequencyPosition, in: log10(20)...log10(20_000)).tint(Palette.accent).accessibilityLabel("频率")
            if band.type != .lowPass && band.type != .highPass { EffectSlider(title: "增益", value: $band.gain, range: -12...12, unit: "dB") }
            EffectSlider(title: "Q 值", value: $band.q, range: 0.1...12, unit: "", step: 0.1)
        }.padding(12).background(Palette.soft.opacity(0.8), in: RoundedRectangle(cornerRadius: 12))
            .alert("频率（20…20000 Hz）", isPresented: $editingFrequency) {
                TextField("Hz", text: $input).keyboardType(.decimalPad)
                Button("确定") { if let number = Double(input), number.isFinite { band.frequency = min(20000, max(20, number)) } }
                Button("取消", role: .cancel) {}
            }
    }
}

private struct EffectsLimiterStatus: View {
    let enabled: Bool
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.18)) { _ in
            Text(enabled ? String(format: "峰值保护 −1 dBFS · 当前衰减 %.1f dB", YLReadGainReduction()) : "峰值保护未启用")
                .font(.system(size: 12)).foregroundStyle(Palette.muted)
        }
    }
}

private struct EffectsResponseGraph: View {
    let configuration: AudioEffects.Configuration
    let rate: Double
    var body: some View {
        Canvas { context, size in
            let plot = CGRect(x: 27, y: 9, width: max(1, size.width - 35), height: max(1, size.height - 30))
            func point(_ fraction: Double, _ gain: Double) -> CGPoint { CGPoint(x: plot.minX + plot.width * fraction, y: plot.midY - plot.height * min(24, max(-24, gain)) / 48) }
            for db in [-24, -12, 0, 12, 24] {
                let y = point(0, Double(db)).y
                var grid = Path(); grid.move(to: CGPoint(x: plot.minX, y: y)); grid.addLine(to: CGPoint(x: plot.maxX, y: y))
                context.stroke(grid, with: .color(Palette.muted.opacity(db == 0 ? 0.4 : 0.15)), lineWidth: 0.5)
                context.draw(Text("\(db)").font(.system(size: 9)).foregroundStyle(Palette.muted), at: CGPoint(x: 12, y: y))
            }
            for hz in [20.0, 100, 1000, 10000, 20000] {
                let x = point(log10(hz / 20) / 3, 0).x
                var grid = Path(); grid.move(to: CGPoint(x: x, y: plot.minY)); grid.addLine(to: CGPoint(x: x, y: plot.maxY))
                context.stroke(grid, with: .color(Palette.muted.opacity(0.15)), lineWidth: 0.5)
                context.draw(Text(hz >= 1000 ? "\(Int(hz / 1000))k" : "\(Int(hz))").font(.system(size: 9)).foregroundStyle(Palette.muted), at: CGPoint(x: x, y: plot.maxY + 13))
            }
            var curve = Path()
            for index in 0..<128 {
                let fraction = Double(index) / 127, hz = 20 * pow(1000, fraction)
                let db = configuration.enabled ? YLResponseDB(hz, rate) : 0
                let p = point(fraction, db)
                if index == 0 { curve.move(to: p) } else { curve.addLine(to: p) }
            }
            context.stroke(curve, with: .color(Palette.accent), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }.background(Palette.soft, in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct VerticalEQSlider: UIViewRepresentable {
    @Binding var value: Float
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> VerticalSliderSurface {
        let view = VerticalSliderSurface()
        view.slider.minimumValue = -12; view.slider.maximumValue = 12
        view.slider.minimumTrackTintColor = UIColor(Palette.accent)
        view.slider.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        return view
    }
    func updateUIView(_ view: VerticalSliderSurface, context: Context) { context.coordinator.parent = self; if !view.slider.isTracking { view.slider.value = value } }
    final class Coordinator: NSObject {
        var parent: VerticalEQSlider
        init(_ parent: VerticalEQSlider) { self.parent = parent }
        @objc func changed(_ slider: UISlider) { parent.value = (slider.value * 2).rounded() / 2 }
    }
}

private final class VerticalSliderSurface: UIView {
    let slider = UISlider()
    override init(frame: CGRect) { super.init(frame: frame); slider.transform = CGAffineTransform(rotationAngle: -.pi / 2); addSubview(slider) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() { super.layoutSubviews(); slider.bounds = CGRect(x: 0, y: 0, width: max(1, bounds.height - 8), height: 28); slider.center = CGPoint(x: bounds.midX, y: bounds.midY) }
}
