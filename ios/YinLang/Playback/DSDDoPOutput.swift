import AudioToolbox
import AVFoundation
import Foundation

protocol DSDTransport: AnyObject {
    func resume()
    func pause()
    func rate(_ value: Float)
    func seek(_ seconds: Double)
    func stop()
}

/// A system USB audio stream carrying packed DoP. All queue and file operations
/// are serialized, including completions, seeks and disposal.
final class DSDDoPOutput: DSDTransport, @unchecked Sendable {
    private let worker = DispatchQueue(label: "app.yinlang.dop", qos: .userInitiated)
    private let callbacks = DispatchQueue(label: "app.yinlang.dop.callback", qos: .userInitiated)
    private let event: @Sendable (DSDAudioBackend.Event) -> Void
    private let url: URL
    private let format: DSFDoPReader.Format
    private let portID: String
    private let access: MusicFolderAccess?
    private var reader: DSFDoPReader?
    private var queue: AudioQueueRef?
    private var timer: DispatchSourceTimer?
    private var startFrame: UInt64 = 0
    private var carrierOrigin: UInt64 = 0
    private var queuedCarrierFrames: UInt64 = 0
    private var position = 0.0
    private var lastProgress = 0.0
    private var terminal = false
    private var playing = false
    private var draining = false
    private var generation = 0

    init(url: URL, format: DSFDoPReader.Format, portID: String, access: MusicFolderAccess?,
         event: @escaping @Sendable (DSDAudioBackend.Event) -> Void) {
        self.url = url
        self.format = format
        self.portID = portID
        self.access = access
        self.event = event
    }

    func open(position: Double, autoplay: Bool) {
        worker.async { [self] in
            do {
                let reader = try DSFDoPReader(url: url)
                guard reader.format == format else { throw DSFDoPReader.ReadError.unsupported }
                self.reader = reader
                reader.seek(position)
                self.position = Double(reader.frame) / format.rate
                if autoplay { try start() }
                let clock = DispatchSource.makeTimerSource(queue: worker)
                clock.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(20))
                clock.setEventHandler { [weak self] in self?.tick() }
                timer = clock
                clock.resume()
                publishPosition()
                event(.ready)
            } catch { fail(error) }
        }
    }

    func resume() {
        worker.async { [self] in
            guard !terminal, !playing else { return }
            do { try start() } catch { fail(error) }
        }
    }

    func pause() {
        worker.sync {
            guard let queue, let reader, playing else { return }
            if draining {
                readPosition(queue)
                releaseQueue()
            } else {
                // Let the submitted music finish before the idle frames. The
                // reader remains at the next music frame to submit on resume.
                position = min(format.duration, Double(reader.frame) / format.rate)
                playing = false
            }
            publishPosition()
        }
    }

    func suspend() {
        worker.sync {
            guard let queue else { return }
            readPosition(queue)
            releaseQueue()
            publishPosition()
        }
    }

    func rate(_ value: Float) {
        if value != 1 {
            worker.async { [self] in fail(AppFailure.message("DoP 需要 1× 播放")) }
        }
    }

    func seek(_ seconds: Double) {
        worker.async { [self] in
            guard !terminal, let reader else { return }
            let shouldPlay = playing
            releaseQueue()
            reader.seek(seconds)
            position = Double(reader.frame) / format.rate
            do {
                if shouldPlay { try start() }
                publishPosition()
            } catch { fail(error) }
        }
    }

    func stop() { worker.sync { finish() } }

    func routeChanged() {
        worker.sync {
            guard !terminal else { return }
            do { try verifyRoute() } catch { fail(error) }
        }
    }

    private func verifyRoute() throws {
        let session = AVAudioSession.sharedInstance()
        guard USBAudioOutput.dopPort(in: session)?.uid == portID,
              abs(session.sampleRate - format.rate) < 1, session.outputNumberOfChannels == 2 else {
            throw AppFailure.message("当前 USB 路由未保持 DoP 载波格式")
        }
    }

    private func prepare(at seconds: Double) throws {
        guard let reader else { throw DSFDoPReader.ReadError.unsupported }
        try verifyRoute()
        reader.seek(seconds)
        startFrame = reader.frame
        carrierOrigin = 0
        queuedCarrierFrames = 0
        position = Double(startFrame) / format.rate
        var asbd = AudioStreamBasicDescription(
            mSampleRate: format.rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 6, mFramesPerPacket: 1, mBytesPerFrame: 6,
            mChannelsPerFrame: 2, mBitsPerChannel: 24, mReserved: 0)
        let tag = generation
        var output: AudioQueueRef?
        try check(AudioQueueNewOutputWithDispatchQueue(&output, &asbd, 0, callbacks) { [weak self] queue, buffer in
            guard let self else { return }
            self.worker.async { [weak self] in self?.refill(queue: queue, buffer: buffer, tag: tag) }
        })
        guard let output else { throw AppFailure.message("无法建立 DoP AudioQueue") }
        queue = output
        let bytes = UInt32(format.rate * 0.02) * 6
        for _ in 0..<3 where reader.frame < format.frames {
            var buffer: AudioQueueBufferRef?
            try check(AudioQueueAllocateBuffer(output, bytes, &buffer))
            guard let buffer else { throw AppFailure.message("无法分配 DoP 缓冲") }
            try enqueue(buffer, on: output, idle: false)
        }
    }

    private func start() throws {
        try verifyRoute()
        if queue != nil, let reader {
            startFrame = reader.frame
            carrierOrigin = queuedCarrierFrames
        } else {
            try prepare(at: position)
            guard let queue else { return }
            try check(AudioQueueStart(queue, nil))
        }
        lastProgress = ProcessInfo.processInfo.systemUptime
        playing = true
    }

    private func enqueue(_ buffer: AudioQueueBufferRef, on output: AudioQueueRef, idle: Bool) throws {
        guard let reader else { return }
        let storage = UnsafeMutableBufferPointer(
            start: buffer.pointee.mAudioData.assumingMemoryBound(to: UInt8.self),
            count: Int(buffer.pointee.mAudioDataBytesCapacity))
        let bytes = idle ? DSFDoPReader.fillIdle(storage, carrierFrame: queuedCarrierFrames)
            : try reader.fill(storage, carrierFrame: queuedCarrierFrames)
        if bytes > 0 {
            try verifyRoute()
            buffer.pointee.mAudioDataByteSize = UInt32(bytes)
            try check(AudioQueueEnqueueBuffer(output, buffer, 0, nil))
            queuedCarrierFrames += UInt64(bytes / 6)
        }
    }

    private func refill(queue output: AudioQueueRef, buffer: AudioQueueBufferRef, tag: Int) {
        guard generation == tag, queue == output, !draining, let reader else { return }
        do {
            try verifyRoute()
            if !playing {
                try enqueue(buffer, on: output, idle: true)
            } else if reader.frame == format.frames {
                draining = true
                try check(AudioQueueStop(output, false))
            } else { try enqueue(buffer, on: output, idle: false) }
        } catch { fail(error) }
    }

    private func readPosition(_ output: AudioQueueRef) {
        guard playing else { return }
        var stamp = AudioTimeStamp()
        if AudioQueueGetCurrentTime(output, nil, &stamp, nil) == noErr,
           stamp.mFlags.contains(.sampleTimeValid), stamp.mSampleTime.isFinite, stamp.mSampleTime >= 0 {
            let frames = min(Double(queuedCarrierFrames - carrierOrigin),
                             max(0, stamp.mSampleTime - Double(carrierOrigin)))
            let rendered = min(format.duration, (Double(startFrame) + frames) / format.rate)
            if rendered > position {
                position = rendered
                lastProgress = ProcessInfo.processInfo.systemUptime
            }
        }
    }

    private func publishPosition() {
        event(.state(.init(position: position, duration: format.duration, buffered: format.duration,
                           sourceSampleRate: Double(format.dsdRate), sourceChannels: 2,
                           pcmSampleRate: format.rate, pcmChannels: 2, pcmFormat: "dop24",
                           dopIdle: queue != nil && !playing)))
    }

    private func tick() {
        guard let queue else { return }
        do { try verifyRoute() }
        catch { fail(error); return }
        guard playing else { return }
        readPosition(queue)
        publishPosition()
        if draining {
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            let status = AudioQueueGetProperty(queue, kAudioQueueProperty_IsRunning, &running, &size)
            if status != noErr { fail(AppFailure.message("无法读取 DoP 播放状态（\(status)）")) }
            else if running == 0 { finish(); event(.ended); return }
        }
        if !terminal, ProcessInfo.processInfo.systemUptime - lastProgress > 3 {
            fail(AppFailure.message("DoP 输出未推进"))
        }
    }

    private func check(_ status: OSStatus) throws {
        if status != noErr { throw AppFailure.message("AudioQueue DoP 输出失败（\(status)）") }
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
        reader = nil
    }

    private func fail(_ error: Error) {
        guard !terminal else { return }
        finish()
        event(.failure(error.localizedDescription))
    }

    deinit {
        timer?.cancel()
        if let queue { AudioQueueDispose(queue, true) }
    }
}
