import Foundation
import DSDDecoder

// The libmpv handle, event queue and destruction all belong to this one queue.
// No decoding, synchronous C calls or termination run on the UI thread.
final class DSDAudioBackend: DSDTransport, @unchecked Sendable {
    struct State: Sendable {
        var position = 0.0
        var duration = 0.0
        var buffered = 0.0
        var sourceSampleRate = 0.0
        var sourceChannels = 0.0
        var decodedPCMSampleRate = 0.0
        var decodedPCMFormat = ""
        var pcmSampleRate = 0.0
        var pcmChannels = 0.0
        var pcmFormat = ""
        var dopIdle = false
    }
    enum Event: Sendable {
        case ready
        case state(State)
        case ended
        case failure(String, audioOutput: Bool = false)
    }
    // libmpv's AudioUnit teardown can deactivate the shared audio session.
    // Serialize it with initialization of a replacement libmpv instance.
    private static let audioWorker = DispatchQueue(label: "app.yinlang.dsd", qos: .userInitiated)
    private var worker: DispatchQueue { Self.audioWorker }
    private let event: @Sendable (Event) -> Void
    private var handle: OpaquePointer?
    private var timer: DispatchSourceTimer?
    private var fileLoaded = false
    private var terminal = false
    private var pendingSeek: Double?
    private var waitForUSBOutput = false
    private var readyReported = false
    private var outputDeadline = 0.0

    init(event: @escaping @Sendable (Event) -> Void) { self.event = event }

    func open(_ url: URL, headers: [String: String], position: Double, rate: Float,
              pcmRate: Int, usbOutput: Bool, autoplay: Bool = true) {
        worker.async { [self] in
            do {
                guard handle == nil else { return }
                guard url.isFileURL || ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw AppFailure.message("DSD 音频地址无效") }
                guard let mpv = mpv_create() else { throw AppFailure.message("无法创建 DSD 本机解码器") }
                handle = mpv
                waitForUSBOutput = usbOutput
                var options = [
                    ("config", "no"), ("terminal", "no"), ("load-scripts", "no"),
                    ("ytdl", "no"), ("osc", "no"), ("input-default-bindings", "no"),
                    ("vid", "no"), ("sid", "no"), ("audio-display", "no"), ("vo", "null"),
                    ("ao", "audiounit"), ("audio-channels", "stereo"),
                    ("audio-format", "float"), ("audio-samplerate", String(pcmRate)),
                    ("cache", "yes"), ("cache-on-disk", "no"),
                    ("demuxer-max-bytes", "33554432"), ("demuxer-readahead-secs", "12"),
                    ("network-timeout", "25"), ("pause", "yes")
                ]
                // The AudioUnit driver uses this option to request a nonmixable
                // AVAudioSession, which can give USB rate preferences priority.
                if usbOutput { options.append(("audio-exclusive", "yes")) }
                if position.isFinite && position > 0 { options.append(("start", String(position))) }
                if !headers.isEmpty {
                    let fields = try headers.sorted { $0.key < $1.key }.map { name, value -> String in
                        guard name.range(of: #"^[A-Za-z0-9!#$%&'*+.^_`|~-]+$"#, options: .regularExpression) != nil,
                              !value.contains("\r"), !value.contains("\n") else { throw AppFailure.message("音频请求头无效") }
                        return (name + ": " + value).replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: ",", with: "\\,")
                    }
                    options.append(("http-header-fields", fields.joined(separator: ",")))
                }
                let optional = Set(["load-scripts", "ytdl", "osc", "audio-exclusive"])
                for (name, value) in options {
                    let result = mpv_set_option_string(mpv, name, value)
                    if !optional.contains(name) { try check(result, action: "设置 DSD 解码参数") }
                }
                try check(mpv_initialize(mpv), action: "初始化 DSD 本机解码器")
                setNumber("speed", Double(rate))
                try check(command(["loadfile", url.isFileURL ? url.path : url.absoluteString, "replace"], reply: 1), action: "打开 DSD 原文件")
                let clock = DispatchSource.makeTimerSource(queue: worker)
                clock.schedule(deadline: .now(), repeating: .milliseconds(250), leeway: .milliseconds(40))
                clock.setEventHandler { [weak self] in self?.poll() }
                timer = clock; clock.resume()
                // Leave USB PCM paused until the player has checked the audio
                // session after AudioUnit initialization.
                if !waitForUSBOutput { setFlag("pause", !autoplay) }
            } catch { fail(error.localizedDescription) }
        }
    }
    func resume() {
        worker.async { [self] in
            if !waitForUSBOutput || readyReported { setFlag("pause", false) }
        }
    }
    func pause() { worker.async { [self] in setFlag("pause", true) } }
    func rate(_ value: Float) { worker.async { [self] in setNumber("speed", Double(value)) } }
    func seek(_ seconds: Double) {
        guard seconds.isFinite else { return }
        worker.async { [self] in
            if fileLoaded { _ = command(["seek", String(max(0, seconds)), "absolute+exact"]) }
            else { pendingSeek = max(0, seconds) }
        }
    }
    func stop() { worker.async { [self] in dispose() } }

    private func poll() {
        guard let handle, !terminal else { return }
        for _ in 0..<64 {
            guard let value = mpv_wait_event(handle, 0) else { break }
            let message = value.pointee
            if message.event_id == MPV_EVENT_NONE { break }
            if message.event_id == MPV_EVENT_FILE_LOADED {
                let codec = string("audio-codec-name").lowercased()
                guard codec.hasPrefix("dsd") || codec == "dst" else { fail("所选原文件未识别为 DSD 音频，请下拉刷新音乐库后重试"); return }
                fileLoaded = true
                if let position = pendingSeek { pendingSeek = nil; _ = command(["seek", String(position), "absolute+exact"]) }
                if waitForUSBOutput { outputDeadline = ProcessInfo.processInfo.systemUptime + 3 }
                else { reportReady() }
            } else if message.event_id == MPV_EVENT_END_FILE, let data = message.data {
                let end = data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                if end.reason == MPV_END_FILE_REASON_EOF { terminal = true; event(.ended); return }
                if end.reason == MPV_END_FILE_REASON_ERROR {
                    let audioOutput = end.error == Int32(truncatingIfNeeded: MPV_ERROR_AO_INIT_FAILED.rawValue)
                    fail(audioOutput ? "AudioUnit 初始化失败（\(end.error)）"
                                     : "DSD 本机解码失败（\(end.error)），未进行服务器转码",
                         audioOutput: audioOutput)
                    return
                }
            } else if message.event_id == MPV_EVENT_SHUTDOWN {
                fail("DSD 本机解码器已停止"); return
            } else if message.event_id == MPV_EVENT_COMMAND_REPLY, message.reply_userdata == 1, message.error < 0 {
                fail("无法读取 DSD 原文件（\(message.error)），未进行服务器转码"); return
            }
        }
        guard fileLoaded else { return }
        let position = number("time-pos"), duration = number("duration")
        let decodedRate = number("audio-params/samplerate")
        let outputRate = number("audio-out-params/samplerate")
        event(.state(State(position: position, duration: duration,
                           buffered: min(duration > 0 ? duration : .greatestFiniteMagnitude, max(position, number("demuxer-cache-time"))),
                           sourceSampleRate: decodedRate * 8,
                           sourceChannels: number("audio-params/channel-count"),
                           decodedPCMSampleRate: decodedRate, decodedPCMFormat: string("audio-params/format"),
                           pcmSampleRate: outputRate,
                           pcmChannels: number("audio-out-params/channel-count"), pcmFormat: string("audio-out-params/format"))))
        if waitForUSBOutput, !readyReported,
           outputRate > 0 || ProcessInfo.processInfo.systemUptime >= outputDeadline {
            reportReady()
        }
    }

    private func reportReady() {
        readyReported = true
        event(.ready)
    }
    private func command(_ values: [String], reply: UInt64 = 0) -> Int32 {
        guard let handle else { return -1 }
        let copies = values.map { strdup($0) }
        defer { for pointer in copies { free(pointer) } }
        var arguments: [UnsafePointer<CChar>?] = copies.map { pointer in pointer.map { UnsafePointer($0) } }
        arguments.append(nil)
        return arguments.withUnsafeMutableBufferPointer { mpv_command_async(handle, reply, $0.baseAddress) }
    }
    private func setFlag(_ name: String, _ enabled: Bool) {
        guard let handle else { return }; var value: Int32 = enabled ? 1 : 0
        _ = mpv_set_property(handle, name, MPV_FORMAT_FLAG, &value)
    }
    private func setNumber(_ name: String, _ value: Double) {
        guard let handle, value.isFinite else { return }; var value = value
        _ = mpv_set_property(handle, name, MPV_FORMAT_DOUBLE, &value)
    }
    private func number(_ name: String) -> Double {
        guard let handle else { return 0 }; var value = 0.0
        if mpv_get_property(handle, name, MPV_FORMAT_DOUBLE, &value) >= 0, value.isFinite { return max(0, value) }
        // Channel counts and sample rates can be exposed as integer properties.
        if let parsed = Double(string(name)), parsed.isFinite { return max(0, parsed) }
        return 0
    }
    private func string(_ name: String) -> String {
        guard let handle, let value = mpv_get_property_string(handle, name) else { return "" }
        defer { mpv_free(value) }; return String(cString: value)
    }
    private func check(_ code: Int32, action: String) throws {
        guard code >= 0 else { throw AppFailure.message("\(action)失败（\(code)）") }
    }
    private func fail(_ message: String, audioOutput: Bool = false) {
        guard !terminal else { return }; terminal = true
        setFlag("pause", true); event(.failure(message, audioOutput: audioOutput))
    }
    private func dispose() {
        terminal = true; timer?.setEventHandler {}; timer?.cancel(); timer = nil
        if let handle { self.handle = nil; mpv_terminate_destroy(handle) }
    }
    deinit {
        timer?.setEventHandler {}; timer?.cancel()
        if let handle { worker.async { mpv_terminate_destroy(handle) } }
    }
}
