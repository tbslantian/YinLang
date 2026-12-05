import Foundation

// A resolved-source snapshot, never inferred from settings that may have changed
// after playback started. Opening the details does not resolve or fetch again.
struct PlaybackAudioContext {
    var source = ""
    var local = false
    var originalRequest = false
    var hls = false
    var receivedBytes: Int64 = 0
    init() {}
    init(url: URL, source: String, receivedBytes: Int64) {
        self.source = source; local = url.isFileURL; hls = url.pathExtension.lowercased() == "m3u8"
        originalRequest = Navidrome.requestsOriginalAudio(url)
        self.receivedBytes = receivedBytes
        if local { self.receivedBytes = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
}

struct PlaybackAudioDetails: Identifiable {
    struct Row: Identifiable, Equatable { let title: String; let value: String; var id: String { title } }
    let id = UUID()
    let title: String
    let rows: [Row]
    let transitionStatus: String?
    let canAdjustEffects: Bool
    static func joined(_ values: String...) -> String { values.filter { !$0.isEmpty }.joined(separator: " · ") }
    static func number(_ value: Double) -> String { String(format: "%g", locale: Locale(identifier: "en_US_POSIX"), value) }
    static func frequency(_ rate: Double) -> String { rate.isFinite && rate > 0 ? number(rate / 1000) + " kHz" : "" }
    static func size(_ bytes: Int64) -> String { bytes > 0 ? ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) : "" }
    static func positive(_ text: String) -> Double { guard let value = Double(text), value.isFinite, value > 0 else { return 0 }; return value }
    static func bytes(_ raw: JSONObject) -> Int64 { max(0, Int64(raw.string("size")) ?? 0) }
}
