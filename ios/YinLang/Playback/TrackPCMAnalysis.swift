import AVFoundation
import Foundation

enum TrackPCMAnalysis {
    struct Result: Sendable {
        let rate: Double
        let frames: Int64
        let channels: Int
        let peak: Double
        let rms: Double
        let peakFrames: Int64
        let quietFrames: Int64
        let envelope: [Double]
        var quietSeconds: Double { Double(quietFrames) / rate }

        static func decibels(_ value: Double) -> String {
            value > 0 ? String(format: "%.1f dBFS", 20 * log10(value)) : "−∞ dBFS"
        }
    }

    static func measure(url: URL, access: MusicFolderAccess?) async throws -> Result {
        let task = Task.detached(priority: .utility) {
            try withExtendedLifetime(access) { try read(url) }
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
    }

    private static func read(_ url: URL) throws -> Result {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let channels = Int(format.channelCount)
        let rate = format.sampleRate
        let fileFrames = file.length
        guard rate.isFinite, rate > 0, channels > 0, fileFrames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192) else {
            throw AppFailure.message("无法读取音轨的 PCM 数据")
        }
        var total: Int64 = 0, peaks: Int64 = 0, quiet: Int64 = 0
        var energy = 0.0, peak = 0.0
        var envelope = [Double](repeating: 0, count: 64)
        while total < fileFrames {
            try Task.checkCancellation()
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(8_192, fileFrames - total)))
            if buffer.frameLength == 0 { break }
            guard let samples = buffer.floatChannelData else { throw AppFailure.message("音轨分析未取得 Float32 PCM") }
            for frame in 0..<Int(buffer.frameLength) {
                var maximum = 0.0
                for channel in 0..<channels {
                    let sample = Double(samples[channel][frame])
                    guard sample.isFinite else { throw AppFailure.message("音轨解码含无效 PCM 样本") }
                    energy += sample * sample
                    maximum = max(maximum, abs(sample))
                }
                peak = max(peak, maximum)
                if maximum >= 1 { peaks += 1 }
                if maximum < 0.001 { quiet += 1 }
                let bucket = min(envelope.count - 1, Int(Double(total + Int64(frame)) / Double(fileFrames) * Double(envelope.count)))
                envelope[bucket] = max(envelope[bucket], maximum)
            }
            total += Int64(buffer.frameLength)
        }
        guard total > 0 else { throw AppFailure.message("文件中没有可分析的 PCM 样本") }
        return Result(rate: rate, frames: total, channels: channels, peak: peak,
                      rms: sqrt(energy / (Double(total) * Double(channels))),
                      peakFrames: peaks, quietFrames: quiet, envelope: envelope)
    }
}
