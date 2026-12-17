import AVFoundation

/// Passthrough exports share the destination disk. Serialize the capacity
/// check and the whole export so two movies cannot reserve the same space.
private actor ExportSlot {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}

/// Only the audio owner waits for AAC readiness. Preserve the source clock even
/// when a device drops packets: missing PCM becomes timed silence, never a splice.
final class AudioArchive: @unchecked Sendable {
    struct Status {
        var packets = 0, dropped = 0
        var lastWrite = 0.0, end = 0.0, firstAppend = 0.0
        var error: String?
        var gaps: [[Double]] = []
        var gapCount = 0
        var insertedFrames: Int64 = 0
        var trimmedFrames: Int64 = 0
    }

    let url: URL
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var state = Status()
    private var buffered = 0.0, bytes = 0, count = 0
    private var closed = false
    private var epoch: CMTime
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var cursor = CMTime.zero
    private var segmentStart = CMTime.zero
    private var segmentError: String?
    private let sealed = DispatchGroup()

    init(url: URL, epoch: CMTime) {
        self.url = url
        self.epoch = epoch
        queue = DispatchQueue(label: "zsir.sound.\(url.lastPathComponent)", qos: .userInitiated)
    }

    var status: Status {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    func begin(_ time: CMTime) { queue.async { self.epoch = time } }

    func noteLoss(_ amount: Int = 1) {
        lock.lock(); state.dropped += amount; lock.unlock()
    }

    func offer(_ sample: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sample), CMSampleBufferGetNumSamples(sample) > 0 else { return }
        let size = CMSampleBufferGetTotalSampleSize(sample)
        var seconds = CMSampleBufferGetDuration(sample).seconds
        if !seconds.isFinite || seconds <= 0,
           let format = CMSampleBufferGetFormatDescription(sample),
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format) {
            seconds = Double(CMSampleBufferGetNumSamples(sample)) / asbd.pointee.mSampleRate
        }
        lock.lock()
        defer { lock.unlock() }
        guard !closed, state.error == nil else { return }
        guard seconds.isFinite, seconds > 0, buffered + seconds <= 10,
              size <= 16_777_216 - bytes, count < 4096 else {
            state.dropped += 1
            return
        }
        buffered += seconds; bytes += size; count += 1
        queue.async { [self] in
            defer {
                lock.lock(); buffered -= seconds; bytes -= size; count -= 1; lock.unlock()
            }
            guard status.error == nil else { return }
            do { try write(sample) }
            catch {
                lock.lock(); state.error = RecordingError.describe(error); lock.unlock()
            }
        }
    }

    private func open() throws {
        let micros = CMTimeConvertScale(segmentStart, timescale: 1_000_000, method: .roundHalfAwayFromZero).value
        let destination = micros == 0 ? url : url.deletingLastPathComponent().appendingPathComponent(
            url.deletingPathExtension().lastPathComponent + "-at-\(micros)us.mp4")
        let file = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        file.movieFragmentInterval = CMTime(value: 2, timescale: 1)
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000
        ])
        audio.expectsMediaDataInRealTime = true
        guard file.canAdd(audio) else { throw RecordingError("无法建立独立音频文件") }
        file.add(audio)
        guard file.startWriting() else { throw file.error ?? RecordingError("无法开始保存声音") }
        file.startSession(atSourceTime: .zero)
        writer = file; input = audio
    }

    private func append(_ sample: CMSampleBuffer) throws {
        guard let writer, let input else { throw RecordingError("声音写入器未启动") }
        let deadline = DispatchTime.now() + 10
        while !input.isReadyForMoreMediaData && writer.status == .writing && DispatchTime.now() < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        guard writer.status == .writing, input.isReadyForMoreMediaData, input.append(sample) else {
            throw writer.error ?? RecordingError("声音写入停滞，已保留此前声音")
        }
    }

    private func write(_ sample: CMSampleBuffer) throws {
        guard epoch.isNumeric, let description = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              asbd.pointee.mFormatID == kAudioFormatLinearPCM,
              asbd.pointee.mSampleRate > 0, asbd.pointee.mSampleRate <= 384_000 else {
            throw RecordingError("无效的 PCM 声音格式或录制起点")
        }
        let rate = Int32(asbd.pointee.mSampleRate.rounded())
        let time = CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sample), epoch)
        let delta = CMTimeSubtract(time, CMTimeAdd(segmentStart, cursor))
        guard time.isNumeric, abs(delta.seconds) < 86400 else { throw RecordingError("声音时间戳跳变") }
        if abs(delta.seconds) > 0.02 {
            lock.lock()
            state.gapCount += 1
            if state.gaps.count < 256 { state.gaps.append([segmentStart.seconds + cursor.seconds, time.seconds]) }
            lock.unlock()
        }
        // Avoid accumulating rounding drift when converting between timebases.
        // Do not spend minutes encoding silence ahead of the returning voice.
        // The filename embeds its absolute Take offset even after a crash.
        if delta.seconds > 5 {
            sealSegment()
            segmentStart = time
            cursor = .zero
        }
        if writer == nil { try open() }
        var missing = delta.seconds > 5 ? 0 : CMTimeConvertScale(delta, timescale: rate, method: .roundTowardZero).value
        let inserted = max(0, missing)
        while missing > 0 {
            let n = Int(min(missing, 8192))
            let format = AVAudioFormat(cmAudioFormatDescription: description)
            guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else {
                throw RecordingError("无法保留声音缺口")
            }
            pcm.frameLength = AVAudioFrameCount(n)
            for buffer in UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: rate), presentationTimeStamp: cursor, decodeTimeStamp: .invalid)
            var silence: CMSampleBuffer?
            guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
                makeDataReadyCallback: nil, refcon: nil, formatDescription: description, sampleCount: n,
                sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0,
                sampleSizeArray: nil, sampleBufferOut: &silence) == noErr, let silence,
                CMSampleBufferSetDataBufferFromAudioBufferList(silence, blockBufferAllocator: kCFAllocatorDefault,
                    blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: pcm.audioBufferList) == noErr,
                CMSampleBufferSetDataReady(silence) == noErr else { throw RecordingError("无法生成声音占位样本") }
            try append(silence)
            cursor = CMTimeAdd(cursor, CMTime(value: Int64(n), timescale: rate))
            missing -= Int64(n)
        }
        let relative = try MediaClock.relativeSample(sample, to: CMTimeAdd(epoch, segmentStart))
        // Only trim an actual overlap. Rounding a fractional tick upwards on
        // every packet would alternately discard and insert individual samples.
        let trimmed: CMSampleBuffer
        if missing < 0 {
            let overlapEnd = CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(relative), CMTime(value: missing, timescale: rate))
            guard let cut = try MediaClock.audioSample(relative, atOrAfter: overlapEnd) else { noteLoss(); return }
            trimmed = cut
        } else { trimmed = relative }
        let start = ProcessInfo.processInfo.systemUptime
        try append(trimmed)
        cursor = CMTimeAdd(cursor, CMTime(value: Int64(CMSampleBufferGetNumSamples(trimmed)), timescale: rate))
        lock.lock()
        state.lastWrite = ProcessInfo.processInfo.systemUptime
        if state.packets == 0 { state.firstAppend = state.lastWrite - start }
        state.insertedFrames += inserted
        state.trimmedFrames += Int64(CMSampleBufferGetNumSamples(sample) - CMSampleBufferGetNumSamples(trimmed))
        state.packets += 1
        state.end = segmentStart.seconds + cursor.seconds
        lock.unlock()
    }

    private func sealSegment() {
        guard let file = writer else { return }
        defer { writer = nil; input = nil }
        guard file.status == .writing else {
            segmentError = file.error?.localizedDescription ?? "独立声音写入失败"
            return
        }
        input?.markAsFinished()
        sealed.enter()
        file.finishWriting { [self] in
            queue.async { [self] in
                if file.status != .completed { segmentError = file.error?.localizedDescription ?? "独立声音封装失败" }
                sealed.leave()
            }
        }
    }

    func finish(_ callback: @escaping (Result<Void, Error>) -> Void) {
        lock.lock(); closed = true; lock.unlock()
        queue.async { [self] in
            sealSegment()
            sealed.notify(queue: queue) { [self] in
                if let error = status.error ?? segmentError { callback(.failure(RecordingError(error))) }
                else if status.packets == 0 { callback(.failure(RecordingError("未收到声音"))) }
                else if segmentStart > .zero {
                    callback(.failure(RecordingError("声音长时中断，已按原时间分段保存，文件名 at 后为起始微秒数")))
                } else { callback(.success(())) }
            }
        }
    }

    // The 15 s device deadline does not apply to a multi-GB passthrough.
    // Keep the lease until the export actually acknowledges cancellation.
    static func runExport(_ export: AVAssetExportSession, bytes: Int64) async {
        let monitor = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "zsir.export.progress", qos: .utility))
        let deadline = DispatchTime.now() + 120 + Double(bytes) / 5_000_000
        var lastChange = DispatchTime.now()
        var progress: Float = 0
        var written = 0
        monitor.schedule(deadline: .now() + 5, repeating: 5)
        monitor.setEventHandler {
            let size = (try? export.outputURL?.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if export.progress > progress || size > written {
                lastChange = .now()
                progress = export.progress
                written = size
            }
            if DispatchTime.now() >= deadline || DispatchTime.now() >= lastChange + 90 {
                export.cancelExport()
                monitor.cancel()
            }
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            monitor.resume()
            export.exportAsynchronously { monitor.cancel(); c.resume() }
        }
    }

    private static let slot = ExportSlot()
    static func combine(video: URL, audio: URL, output: URL) async throws {
        await slot.acquire()
        defer { Task { await slot.release() } }
        let dir = output.deletingLastPathComponent()
        let size = try [video, audio].reduce(Int64(0)) { sum, file in
            sum + Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
        let free = try dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? 0
        guard free > size + 512_000_000 else { throw RecordingError("导出空间不足，已保留分离素材") }
        let composition = AVMutableComposition()
        for (url, kind) in [(video, AVMediaType.video), (audio, .audio)] {
            let asset = AVURLAsset(url: url)
            guard let source = try await asset.loadTracks(withMediaType: kind).first,
                  let dest = composition.addMutableTrack(withMediaType: kind, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw RecordingError("分离素材缺少轨道：\(url.lastPathComponent)")
            }
            let range = try await source.load(.timeRange)
            try dest.insertTimeRange(range, of: source, at: CMTimeMaximum(.zero, range.start))
        }
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw RecordingError("无法创建合流任务")
        }
        let temp = dir.appendingPathComponent("mux-\(UUID().uuidString).mp4")
        export.outputURL = temp; export.outputFileType = .mp4
        defer { try? FileManager.default.removeItem(at: temp) }
        await runExport(export, bytes: size)
        guard export.status == .completed else { throw export.error ?? RecordingError("合流失败，分离素材已保存") }
        try await RecordingRecovery.validate(temp)
        try FileManager.default.moveItem(at: temp, to: output)
    }
}
