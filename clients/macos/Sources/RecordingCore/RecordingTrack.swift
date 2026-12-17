import AVFoundation

/// One bounded ingress and one serial writer owner per selected output. The
/// capture/coordinator queue never waits for encoder readiness or disk writes.
public final class RecordingTrack: @unchecked Sendable {
    private let queue: DispatchQueue
    private let lock = NSLock()
    private let writer: MovieWriter
    private let archive: AudioArchive?
    private let output: URL
    private let videoURL: URL
    private let finished = RecordingCompletion()
    private var samples: [(sample: CMSampleBuffer, lateness: Double)] = []
    private var ingressHighWater = 0
    private var rejectedVideo: UInt64 = 0
    private var previewDrops: UInt64 = 0
    private var drainScheduled = false
    private var advanceScheduled = false
    private var reduceRate = false
    private var requestedAdvance: (CMTime, Bool)?
    private var end: CMTime?
    private var closed = false
    private var state = Snapshot()

    public struct Snapshot {
        public var videoSamples = 0
        public var audioSamples = 0
        public var droppedVideo = 0
        public var droppedAudio = 0
        public var audioError: String?
        public var audioWriteUptime = 0.0
        public var audioGapCount = 0
        public var insertedAudioFrames: Int64 = 0
        public var trimmedAudioFrames: Int64 = 0
        public var audioGaps: [[Double]] = []
        public var videoCodec = ""
        public var width: Int32 = 0
        public var height: Int32 = 0
        public var firstVideoSeconds: Double?
        public var lastVideoSeconds: Double = 0
        public var lastAudioSeconds: Double = 0
        public var lastCapturedVideoSeconds: Double = 0
        public var diagnostics = RecordingDiagnostics()
        public var error: String?
        public var ingressQueueDepth = 0
        public var ingressQueueHighWaterMark = 0
        public var encoderPreparationSeconds: Double = 0
        public var firstVideoAppendSeconds: Double = 0
        public var firstAudioAppendSeconds: Double = 0
        public var ownerProgressUptime = ProcessInfo.processInfo.systemUptime
    }

    public let includesAudio: Bool
    public let videoBitRate: Int
    public let encoderPolicy: String

    public init(url: URL, epoch: CMTime, videoBitRate: Int = 12_000_000, includesAudio: Bool = true) {
        output = url
        let stem = url.deletingPathExtension().lastPathComponent
        let dir = url.deletingLastPathComponent()
        videoURL = includesAudio ? dir.appendingPathComponent("\(stem)-video.mp4") : url
        archive = includesAudio ? AudioArchive(url: dir.appendingPathComponent("\(stem)-audio.mp4"), epoch: epoch) : nil
        writer = MovieWriter(url: videoURL, epoch: epoch, videoBitRate: videoBitRate, includesAudio: false, frameBudget: 4)
        queue = DispatchQueue(label: "zsir.writer.\(url.lastPathComponent)")
        self.includesAudio = includesAudio
        self.videoBitRate = videoBitRate
        encoderPolicy = writer.encoderPolicy
    }

    public var snapshot: Snapshot {
        lock.lock(); defer { lock.unlock() }
        var copy = state
        if let audio = archive?.status {
            copy.audioSamples = audio.packets
            copy.droppedAudio = audio.dropped
            copy.audioError = audio.error
            copy.audioWriteUptime = audio.lastWrite
            copy.lastAudioSeconds = audio.end
            copy.firstAudioAppendSeconds = audio.firstAppend
            copy.audioGapCount = audio.gapCount
            copy.insertedAudioFrames = audio.insertedFrames
            copy.trimmedAudioFrames = audio.trimmedFrames
            copy.audioGaps = audio.gaps
        }
        copy.ingressQueueDepth = samples.count
        copy.ingressQueueHighWaterMark = ingressHighWater
        return copy
    }
    public var videoSamples: Int { snapshot.videoSamples }
    public var audioSamples: Int { snapshot.audioSamples }
    public var droppedVideo: Int { snapshot.droppedVideo }
    public var droppedAudio: Int { snapshot.droppedAudio }
    public var width: Int32 { snapshot.width }
    public var height: Int32 { snapshot.height }
    public var firstVideoSeconds: Double? { snapshot.firstVideoSeconds }
    public var lastVideoSeconds: Double { snapshot.lastVideoSeconds }
    public var lastAudioSeconds: Double { snapshot.lastAudioSeconds }
    public var lastCapturedVideoSeconds: Double { snapshot.lastCapturedVideoSeconds }
    public var diagnostics: RecordingDiagnostics { snapshot.diagnostics }

    public func prepareVideo(_ sample: CMSampleBuffer, completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async { [self] in
            lock.lock(); let stopped = closed; lock.unlock()
            guard !stopped else { completion(.failure(RecordingError("编码器准备已取消"))); return }
            perform { try writer.prepareVideo(sample) }
            if let error = snapshot.error { completion(.failure(RecordingError(error))) }
            else { completion(.success(())) }
        }
    }

    public func begin(at epoch: CMTime, firstVideo: CMSampleBuffer?, audio: [CMSampleBuffer]) {
        archive?.begin(epoch)
        for sample in audio { archive?.offer(sample) }
        queue.async { [self] in
            perform {
                try writer.begin(at: epoch)
                if let firstVideo {
                    try writer.append(firstVideo, isVideo: true)
                    try writer.advance(to: epoch)
                }
            }
        }
    }

    package func noteAudioLoss(_ amount: Int = 1) { archive?.noteLoss(amount) }

    public func append(_ sample: CMSampleBuffer, isVideo: Bool) throws {
        try append(sample, isVideo: isVideo, sourceLatenessMs: 0)
    }

    package func append(_ sample: CMSampleBuffer, isVideo: Bool, sourceLatenessMs: Double) throws {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        if !isVideo {
            archive?.offer(sample)
            lock.unlock()
            return
        }
        if let error = state.error { lock.unlock(); throw RecordingError(error) }
        let bytes = CMSampleBufferGetImageBuffer(sample).map { CVPixelBufferGetDataSize($0) } ?? 0
        let limit = min(4, max(1, 24_000_000 / max(1, bytes)))
        while samples.count >= limit {
            samples.removeFirst()
            rejectedVideo += 1
        }
        samples.append((sample, sourceLatenessMs))
        ingressHighWater = max(ingressHighWater, samples.count)
        let schedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if schedule { queue.async { [self] in drain() } }
    }

    public func noteIngressRejection(_ count: UInt64) {
        lock.lock(); rejectedVideo += count; lock.unlock()
    }
    public func notePreviewDrop() {
        lock.lock(); previewDrops += 1; lock.unlock()
    }

    package func setReducedRate(_ reduced: Bool) {
        lock.lock(); reduceRate = reduced; lock.unlock()
    }

    /// Coalesce scheduler wakeups, including while this writer is blocked. A
    /// delayed owner sees the newest deadline and applies MovieWriter's CFR budget.
    public func advance(to time: CMTime, exclusive: Bool = false) throws {
        lock.lock()
        if let error = state.error { lock.unlock(); throw RecordingError(error) }
        guard !closed else { lock.unlock(); return }
        requestedAdvance = (time, exclusive)
        let schedule = !advanceScheduled
        advanceScheduled = true
        lock.unlock()
        if schedule {
            queue.async { [self] in
                lock.lock()
                writer.halfRate = reduceRate
                let target = requestedAdvance
                let boundary = end
                requestedAdvance = nil
                advanceScheduled = false
                lock.unlock()
                if let target {
                    perform {
                        if let boundary, CMTimeCompare(target.0, boundary) >= 0 { try writer.advance(to: boundary, exclusive: true) }
                        else { try writer.advance(to: target.0, exclusive: target.1) }
                    }
                }
            }
        }
    }

    public func checkHealth() throws {
        if let error = snapshot.error { throw RecordingError(error) }
    }

    private func drain() {
        lock.lock()
        let batch = samples
        samples.removeAll()
        let rejected = rejectedVideo; rejectedVideo = 0
        let drops = previewDrops; previewDrops = 0
        drainScheduled = false
        let boundary = end
        lock.unlock()
        writer.noteIngressRejection(rejected)
        for _ in 0..<drops { writer.notePreviewDrop() }
        perform {
            for (sample, sourceLatenessMs) in batch {
                if let boundary, CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), boundary) >= 0 { continue }
                try writer.append(sample, isVideo: true, sourceLatenessMs: sourceLatenessMs)
            }
        }
    }

    private func perform(_ operation: () throws -> Void) {
        do { try operation(); try writer.checkHealth() }
        catch {
            lock.lock(); state.error = state.error ?? RecordingError.describe(error); lock.unlock()
        }
        publish()
    }

    private func publish() {
        lock.lock()
        state.videoSamples = writer.videoSamples; state.audioSamples = writer.audioSamples
        state.droppedVideo = writer.droppedVideo; state.droppedAudio = writer.droppedAudio
        state.videoCodec = writer.videoCodec.rawValue
        state.width = writer.width; state.height = writer.height
        state.firstVideoSeconds = writer.firstVideoSeconds
        state.lastVideoSeconds = writer.lastVideoSeconds; state.lastAudioSeconds = writer.lastAudioSeconds
        state.lastCapturedVideoSeconds = writer.lastCapturedVideoSeconds
        state.diagnostics = writer.diagnostics
        state.encoderPreparationSeconds = writer.encoderPreparationSeconds
        state.firstVideoAppendSeconds = writer.firstVideoAppendSeconds
        state.firstAudioAppendSeconds = writer.firstAudioAppendSeconds
        state.ownerProgressUptime = ProcessInfo.processInfo.systemUptime
        lock.unlock()
    }

    public func finish(at boundary: CMTime? = nil, beforeExport: @escaping () -> Void = {},
                       _ completion: @escaping (Result<Void, Error>) -> Void) {
        finished.observe(completion)
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true; end = boundary; lock.unlock()
        let sound = RecordingCompletion()
        if let archive { archive.finish { sound.complete($0) } }
        else { sound.complete(.success(())) }
        queue.async { [self] in
            drain()
            writer.finish(at: boundary) { [self] result in
                sound.observe { [self] soundResult in
                    queue.async { [self] in
                        publish()
                        do {
                            try result.get()
                            if let error = snapshot.error { throw RecordingError(error) }
                            try soundResult.get()
                        } catch { self.finished.complete(.failure(error)); return }
                        guard let archive else { self.finished.complete(.success(())); return }
                        beforeExport()
                        Task { [self] in
                            do {
                                try await AudioArchive.combine(video: self.videoURL, audio: archive.url, output: self.output)
                                self.finished.complete(.success(()))
                            } catch { self.finished.complete(.failure(error)) }
                        }
                    }
                }
            }
        }
    }
    public func whenClosed(_ completion: @escaping () -> Void) { writer.whenClosed(completion) }

    /// Device-free fault injection used by the synthetic checks.
    public func blockOwnerForCheck(until signal: DispatchSemaphore) async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(); signal.wait() }
        }
    }
}
