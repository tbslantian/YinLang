import AudioToolbox
import DSDDecoder
import Foundation

/// Sends stereo PCM decoded by FFmpeg to the system audio route.
final class DSDPCMOutput: DSDTransport, @unchecked Sendable {
    private let worker = DispatchQueue(label: "app.yinlang.dsd-pcm", qos: .userInitiated)
    private let callbacks = DispatchQueue(label: "app.yinlang.dsd-pcm.callback", qos: .userInitiated)
    private let event: @Sendable (DSDAudioBackend.Event) -> Void
    private let url: URL
    private let pcmRate: Int
    private let access: MusicFolderAccess?
    private var decoder: OpaquePointer?
    private var queue: AudioQueueRef?
    private var timer: DispatchSourceTimer?
    private var state = DSDAudioBackend.State()
    private var origin = 0.0
    private var lastProgress = 0.0
    private var submittedFrames: UInt64 = 0
    private var generation = 0
    private var inputEnded = false
    private var draining = false
    private var playing = false
    private var terminal = false

    init(url: URL, pcmRate: Int, access: MusicFolderAccess?,
         event: @escaping @Sendable (DSDAudioBackend.Event) -> Void) {
        self.url = url
        self.pcmRate = pcmRate
        self.access = access
        self.event = event
    }

    func open(position: Double, autoplay: Bool) {
        worker.async { [self] in
            guard !terminal, url.isFileURL else { return }
            var error: Int32 = 0
            let source = withExtendedLifetime(access) {
                url.path.withCString { yl_dsd_pcm_open($0, Int32(pcmRate), &error) }
            }
            guard let source else { fail(AppFailure.message("无法通过 FFmpeg 打开 DSD（\(error)）")); return }
            decoder = source
            let rate = Double(yl_dsd_pcm_decoded_rate(source))
            let channels = Double(yl_dsd_pcm_decoded_channels(source))
            let sourceFormat = yl_dsd_pcm_decoded_format(source).map { String(cString: $0) } ?? ""
            state = .init(duration: yl_dsd_pcm_duration(source), sourceSampleRate: rate * 8,
                          sourceChannels: channels, decodedPCMSampleRate: rate, decodedPCMFormat: sourceFormat)
            do {
                try prepare(at: position, seeking: position > 0)
                if autoplay { try startQueue() }
                let clock = DispatchSource.makeTimerSource(queue: worker)
                clock.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100),
                               leeway: .milliseconds(20))
                clock.setEventHandler { [weak self] in self?.tick() }
                timer = clock
                clock.resume()
                publish()
                event(.ready)
            } catch { fail(error) }
        }
    }

    func resume() {
        worker.async { [self] in
            guard !terminal, !playing, decoder != nil else { return }
            do {
                if queue == nil { try prepare(at: state.position, seeking: true) }
                try startQueue()
            } catch { fail(error) }
        }
    }

    func pause() {
        worker.sync {
            guard playing, let queue else { return }
            readPosition(queue)
            playing = false
            if draining || AudioQueuePause(queue) != noErr { releaseQueue() }
            publish()
        }
    }

    func seek(_ seconds: Double) {
        worker.async { [self] in
            guard !terminal, decoder != nil, seconds.isFinite else { return }
            let shouldPlay = playing
            releaseQueue()
            do {
                try prepare(at: seconds, seeking: true)
                if shouldPlay { try startQueue() }
                publish()
            } catch { fail(error) }
        }
    }

    func rate(_ value: Float) {
        if value != 1 {
            worker.async { [self] in fail(AppFailure.message("当前 AudioQueue 路径使用 1× 播放")) }
        }
    }

    func stop() { worker.sync { finish() } }

    private func prepare(at seconds: Double, seeking: Bool) throws {
        guard let decoder else { return }
        let end = state.duration > 0 ? max(0, state.duration - 0.01) : .greatestFiniteMagnitude
        origin = min(end, max(0, seconds))
        state.position = origin
        submittedFrames = 0
        inputEnded = false
        if seeking {
            let code = yl_dsd_pcm_seek(decoder, origin)
            if code < 0 { throw AppFailure.message("DSD 定位失败（\(code)）") }
        }
        var format = AudioStreamBasicDescription(
            mSampleRate: Double(pcmRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        let tag = generation
        var output: AudioQueueRef?
        try check(AudioQueueNewOutputWithDispatchQueue(&output, &format, 0, callbacks) { [weak self] queue, buffer in
            guard let self else { return }
            self.worker.async { [weak self] in self?.refill(queue, buffer, tag: tag) }
        })
        guard let output else { throw AppFailure.message("无法建立 PCM AudioQueue") }
        queue = output
        let capacity = UInt32(pcmRate / 40) * format.mBytesPerFrame
        for _ in 0..<4 where !inputEnded {
            var buffer: AudioQueueBufferRef?
            try check(AudioQueueAllocateBuffer(output, capacity, &buffer))
            guard let buffer else { throw AppFailure.message("无法分配 PCM AudioQueue 缓冲") }
            try enqueue(buffer, on: output)
        }
        guard submittedFrames > 0 else { throw AppFailure.message("DSD 文件没有可播放的 PCM") }
        state.pcmSampleRate = Double(pcmRate)
        state.pcmChannels = 2
        state.pcmFormat = "s32"
    }

    private func startQueue() throws {
        guard let queue else { return }
        try check(AudioQueueStart(queue, nil))
        playing = true
        lastProgress = ProcessInfo.processInfo.systemUptime
    }

    private func enqueue(_ buffer: AudioQueueBufferRef, on output: AudioQueueRef) throws {
        guard let decoder else { return }
        let samples = buffer.pointee.mAudioData.assumingMemoryBound(to: Int32.self)
        let capacity = Int32(buffer.pointee.mAudioDataBytesCapacity / 8)
        let frames = yl_dsd_pcm_read(decoder, samples, capacity)
        if frames < 0 { throw AppFailure.message("DSD 解码或重采样失败（\(frames)）") }
        inputEnded = frames < capacity
        if frames > 0 {
            buffer.pointee.mAudioDataByteSize = UInt32(frames) * 8
            try check(AudioQueueEnqueueBuffer(output, buffer, 0, nil))
            submittedFrames += UInt64(frames)
        }
    }

    private func refill(_ output: AudioQueueRef, _ buffer: AudioQueueBufferRef, tag: Int) {
        guard generation == tag, queue == output, !draining else { return }
        do {
            if !inputEnded { try enqueue(buffer, on: output) }
            else if playing {
                draining = true
                try check(AudioQueueStop(output, false))
            }
        } catch { fail(error) }
    }

    private func readPosition(_ output: AudioQueueRef) {
        var stamp = AudioTimeStamp()
        guard AudioQueueGetCurrentTime(output, nil, &stamp, nil) == noErr,
              stamp.mFlags.contains(.sampleTimeValid), stamp.mSampleTime.isFinite,
              stamp.mSampleTime >= 0 else { return }
        let frames = min(stamp.mSampleTime, Double(submittedFrames))
        let elapsed = origin + frames / Double(pcmRate)
        let rendered = state.duration > 0 ? min(state.duration, elapsed) : elapsed
        if rendered > state.position {
            state.position = rendered
            lastProgress = ProcessInfo.processInfo.systemUptime
        }
    }

    private func publish() {
        state.buffered = origin + Double(submittedFrames) / Double(pcmRate)
        event(.state(state))
    }

    private func tick() {
        guard playing, let queue else { return }
        readPosition(queue)
        publish()
        if draining {
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            let status = AudioQueueGetProperty(queue, kAudioQueueProperty_IsRunning, &running, &size)
            if status != noErr { fail(AppFailure.message("无法读取 PCM 播放状态（\(status)）")); return }
            if running == 0 { finish(); event(.ended); return }
        }
        if ProcessInfo.processInfo.systemUptime - lastProgress > 3 {
            fail(AppFailure.message("PCM AudioQueue 播放未推进"))
        }
    }

    private func check(_ status: OSStatus) throws {
        if status != noErr { throw AppFailure.message("PCM AudioQueue 输出失败（\(status)）") }
    }

    private func releaseQueue() {
        generation += 1
        playing = false
        draining = false
        if let output = queue {
            queue = nil
            AudioQueueStop(output, true)
            AudioQueueDispose(output, true)
        }
    }

    private func finish() {
        terminal = true
        releaseQueue()
        timer?.cancel()
        timer = nil
        if let decoder { yl_dsd_pcm_close(decoder); self.decoder = nil }
    }

    private func fail(_ error: Error) {
        guard !terminal else { return }
        finish()
        event(.failure(error.localizedDescription))
    }

    deinit {
        if let queue { AudioQueueDispose(queue, true) }
        if let decoder { yl_dsd_pcm_close(decoder) }
        timer?.cancel()
    }
}
