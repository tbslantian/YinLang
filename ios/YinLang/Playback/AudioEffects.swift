import Foundation

@MainActor
final class AudioEffects: ObservableObject {
    static let shared = AudioEffects()
    static let frequencies = ["31", "62", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]
    static let presets: [(String, [Float])] = [
        ("原声", [0,0,0,0,0,0,0,0,0,0]),
        ("流行", [6,5,-3,-2,5,4,-4,-3,6,4]),
        ("舞曲", [4,3,-4,-6,0,0,3,4,4,5]),
        ("摇滚", [7,6,2,1,-3,-4,2,1,4,5]),
        ("古典", [6,7,1,2,-1,1,-4,-6,-7,-8]),
        ("人声", [-5,-6,-4,-3,3,4,5,4,-3,-3]),
        ("慢歌", [5,4,2,0,-2,0,3,6,7,8]),
        ("电子乐", [6,5,0,-5,-4,0,6,8,8,7]),
        ("重低音", [8,7,5,4,0,0,0,0,0,0]),
        ("柔和", [-5,-5,-4,-4,3,2,4,4,0,0])
    ]
    enum FilterKind: String, Codable, CaseIterable, Identifiable, Sendable {
        case peak, lowShelf, highShelf, lowPass, highPass
        var id: String { rawValue }
        var label: String { switch self { case .peak: return "峰值"; case .lowShelf: return "低架"; case .highShelf: return "高架"; case .lowPass: return "低通"; case .highPass: return "高通" } }
        var code: Int32 { switch self { case .peak: return 0; case .lowShelf: return 1; case .highShelf: return 2; case .lowPass: return 3; case .highPass: return 4 } }
    }
    struct Band: Codable, Identifiable, Sendable {
        var id = UUID().uuidString
        var type: FilterKind = .peak
        var frequency = 1000.0
        var gain = 0.0
        var q = 1.0
        var enabled = true
    }
    struct Configuration: Codable, Sendable {
        var enabled = true
        var gains: [Float] = Array(repeating: 0, count: 10)
        var wet: Float = 0.25
        var dry: Float = 1
        var room: String = "关闭"
        var pitch: Float = 0
        var surround: Float = 0
        var parametric = false
        var bands: [Band] = []
        var preamp = 0.0
        var replayGain = "off"
        var peakProtection = true
        var surroundSpeed: Float = 25
        var surroundDistance: Float = 5
        init() {}
        enum CodingKeys: String, CodingKey { case enabled,gains,wet,dry,room,pitch,surround,parametric,bands,preamp,replayGain,peakProtection,surroundSpeed,surroundDistance }
        init(from decoder: Decoder) throws {
            self.init()
            let values = try decoder.container(keyedBy: CodingKeys.self)
            enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
            let stored = try values.decodeIfPresent([Float].self, forKey: .gains) ?? []
            gains = (0..<10).map { index in let v = stored.indices.contains(index) ? stored[index] : 0; return v.isFinite ? min(12, max(-12, v)) : 0 }
            wet = try values.decodeIfPresent(Float.self, forKey: .wet) ?? 0.25
            dry = try values.decodeIfPresent(Float.self, forKey: .dry) ?? 1
            room = try values.decodeIfPresent(String.self, forKey: .room) ?? "关闭"
            pitch = try values.decodeIfPresent(Float.self, forKey: .pitch) ?? 0
            surround = try values.decodeIfPresent(Float.self, forKey: .surround) ?? 0
            parametric = try values.decodeIfPresent(Bool.self, forKey: .parametric) ?? false
            bands = Array((try values.decodeIfPresent([Band].self, forKey: .bands) ?? []).prefix(10))
            for index in bands.indices {
                if !bands[index].frequency.isFinite { bands[index].frequency = 1000 }
                if !bands[index].gain.isFinite { bands[index].gain = 0 }
                if !bands[index].q.isFinite { bands[index].q = 1 }
                bands[index].frequency = min(20_000, max(20, bands[index].frequency)); bands[index].gain = min(12, max(-12, bands[index].gain)); bands[index].q = min(12, max(0.1, bands[index].q))
            }
            preamp = try values.decodeIfPresent(Double.self, forKey: .preamp) ?? 0
            preamp = preamp.isFinite ? min(12, max(-24, preamp)) : 0
            replayGain = try values.decodeIfPresent(String.self, forKey: .replayGain) ?? "off"
            peakProtection = try values.decodeIfPresent(Bool.self, forKey: .peakProtection) ?? true
            surroundSpeed = try values.decodeIfPresent(Float.self, forKey: .surroundSpeed) ?? 25
            surroundDistance = try values.decodeIfPresent(Float.self, forKey: .surroundDistance) ?? 5
        }
    }
    @Published var config: Configuration = Disk.read("effects.json", fallback: Configuration()) { didSet { apply() } }
    @Published var custom: [String: Configuration] = Disk.read("effects-presets.json", fallback: [:])
    @Published private(set) var currentItem: MediaItem?
    @Published private(set) var outputPath = "音效将在音乐播放时应用"
    private let persistence = DispatchQueue(label: "app.yinlang.effects.persistence", qos: .utility)
    private var pendingSave: DispatchWorkItem?
    private init() { if config.gains.count != 10 { config.gains = Array(repeating: 0, count: 10) }; apply() }
    func apply() {
        let rooms: [String: (Float, Float)] = ["小房间":(0.5,0.4), "室内":(0.8,0.55), "影院":(1.4,0.65), "大厅":(2,0.78), "教堂":(3.2,0.88), "板式":(0.7,0.8)]
        let room = rooms[config.room]
        YLSetEnvironment(room == nil ? 1 : config.dry, room?.0 ?? 1, room?.1 ?? 0.67)
        config.gains.withUnsafeBufferPointer { YLSetEffects(config.enabled, $0.baseAddress, room == nil ? 0 : config.wet, config.pitch, config.surround) }
        var bands: [YLFilterBand] = config.bands.prefix(10).map { band in
            var value = YLFilterBand(); value.type = band.type.code; value.frequency = band.frequency; value.gain = band.gain; value.q = band.q; value.enabled = band.enabled; return value
        }
        bands.withUnsafeMutableBufferPointer { YLSetParametric(config.parametric, $0.baseAddress, $0.count, Float(config.preamp), Float(replayDB), config.peakProtection) }
        YLSetSpatial(config.surroundSpeed, config.surroundDistance)
        scheduleSave()
    }
    var replayDB: Double { replayGainValue ?? 0 }
    var replayGainValue: Double? {
        let key = config.replayGain == "track" ? "trackGain" : config.replayGain == "album" ? "albumGain" : ""
        guard !key.isEmpty, let currentItem else { return nil }
        let text = currentItem.raw.object("replayGain").string(key).lowercased().replacingOccurrences(of: "db", with: "").trimmingCharacters(in: .whitespaces)
        guard let value = Double(text), value.isFinite else { return nil }
        return min(20, max(-40, value))
    }
    func bind(_ item: MediaItem?, path: String, updateDSP: Bool = true) {
        currentItem = item; outputPath = path
        if updateDSP { apply() }
    }
    func path(_ text: String) { if outputPath != text { outputPath = text } }
    func resetEQ() { config.gains = Array(repeating: 0, count: 10); config.bands = []; config.preamp = 0 }
    func resetAll() { let enabled = config.enabled; config = Configuration(); config.enabled = enabled }
    private func scheduleSave(immediate: Bool = false) {
        pendingSave?.cancel(); let value = config
        let work = DispatchWorkItem { Disk.save(value, "effects.json") }; pendingSave = work
        if immediate { persistence.async(execute: work) } else { persistence.asyncAfter(deadline: .now() + 0.3, execute: work) }
    }
    func flush() { scheduleSave(immediate: true) }
    func preset(_ gains: [Float]) { config.gains = gains; config.parametric = false; config.enabled = true }
    func save(_ name: String) { guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }; custom[name] = config; Disk.save(custom, "effects-presets.json") }
}
