import AppKit
import AVFoundation
import OSLog
import ScreenCaptureKit
import RecordingCore

enum SessionHealth: Equatable {
    case healthy
    case videoInterrupted(since: TimeInterval)
    case audioInterrupted(since: TimeInterval)
    case bothInterrupted(since: TimeInterval)
    case stopping
}

final class CaptureEngine: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
    AVCaptureAudioDataOutputSampleBufferDelegate, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    // CaptureModel serializes lifecycle calls; mediaQueue coordinates bounded per-track writer owners.
    // Device session work and media writes never run on the UI thread.
    private let sessionQueue = DispatchQueue(label: "zsir.session")
    private let mediaQueue = DispatchQueue(label: "zsir.media")
    private let captureQueue = DispatchQueue(label: "zsir.capture")
    private let soundQueue = DispatchQueue(label: "zsir.microphone", qos: .userInitiated)
    private let systemQueue = DispatchQueue(label: "zsir.systemAudio", qos: .userInitiated)
    private let desktopQueue = DispatchQueue(label: "zsir.display")
    private let diskQueue = DispatchQueue(label: "zsir.space", qos: .utility)
    private var spaceCheckPending = false
    private var diskWarning: String?
    private var diskAudioOnly = false
    private var previewPausedUntil: TimeInterval = 0
    private var previousDrops = 0
    private var previousAudioIssues: [String: Int] = [:]
    private weak var reducedTrack: RecordingTrack?
    private var lastCameraPTS: CMTime?
    private(set) var reviewSummary: String?
    private var pressureSamples = 0
    private var reducedRate = false
    private var memoryMonitor: DispatchSourceMemoryPressure?
    private var memoryPressure = false
    private var interruptions: [[String: Any]] = []
    private var desktopInterrupted = false
    private var lastProgress: TimeInterval = 0
    private var audioClock: CMClock?
    private let sealed = RecordingCompletion()
    private let admissionLock = NSLock()
    // Published under admissionLock only once the common epoch is fixed.
    private var liveAudio: [Bool: (track: RecordingTrack, clock: CMClock?, epoch: CMTime)] = [:]
    private var admissions: [(sample: CMSampleBuffer, camera: Bool, video: Bool, arrival: CMTime?)] = []
    private var lastCameraVideoArrival: CMTime?
    private var drainScheduled = false
    private var admissionOpen = true
    private let stopGate = RecordingCompletion()
    private let cleanupGate = RecordingCompletion()
    private let previewStartupSettled = RecordingCompletion()
    private let recordingDevicesSettled = RecordingCompletion()
    private var recordingDevicesRequested = false
    private var previewStartupRequested = false
    private var stopRequested = false
    private var requestedEnd: CMTime?
    private var admissionOverflowEvents: UInt64 = 0
    private var totalAdmissionOverflowEvents: UInt64 = 0
    private var rejectedSound = [true: 0, false: 0]
    private var rejectedCameraVideo: UInt64 = 0
    private var rejectedDesktopVideo: UInt64 = 0
    private var heartbeat = ProcessInfo.processInfo.systemUptime
    private var watchdog: DispatchSourceTimer?

    private func offer(_ sample: CMSampleBuffer, camera: Bool, video: Bool) {
        let arrival = video ? CMClockGetTime(CMClockGetHostTimeClock()) : nil
        admissionLock.lock()
        guard admissionOpen else { admissionLock.unlock(); return }
        if !video, let route = liveAudio[camera] {
            admissionLock.unlock()
            do {
                let normalized = try route.clock.map { try MediaClock.hostSample(sample, from: $0) } ?? sample
                if let audio = try MediaClock.audioSample(normalized, atOrAfter: route.epoch) {
                    try route.track.append(audio, isVideo: false)
                }
            } catch { route.track.noteAudioLoss(1) }
            return
        }
        let limit = video ? 3 : 64
        let matching = admissions.indices.filter { admissions[$0].camera == camera && admissions[$0].video == video }
        if matching.count >= limit, let oldest = matching.first {
            admissionOverflowEvents += 1
            if video {
                admissions.remove(at: oldest)
                admissions.append((sample, camera, video, arrival))
                if camera { rejectedCameraVideo += 1 } else { rejectedDesktopVideo += 1 }
            } else { rejectedSound[camera, default: 0] += 1 }
        } else { admissions.append((sample, camera, video, arrival)) }
        let schedule = !drainScheduled
        drainScheduled = true
        admissionLock.unlock()
        if schedule { mediaQueue.async { [weak self] in self?.drainAdmissions() } }
    }

    private func drainAdmissions() {
        admissionLock.lock()
        let batch = admissions
        let overflowEvents = admissionOverflowEvents
        let lost = rejectedSound
        rejectedSound.removeAll(keepingCapacity: true)
        let cameraRejected = rejectedCameraVideo
        let desktopRejected = rejectedDesktopVideo
        rejectedCameraVideo = 0
        rejectedDesktopVideo = 0
        admissions.removeAll(keepingCapacity: true)
        admissionOverflowEvents = 0
        drainScheduled = false
        heartbeat = ProcessInfo.processInfo.systemUptime
        admissionLock.unlock()
        totalAdmissionOverflowEvents += overflowEvents
        camera?.noteAudioLoss(lost[true] ?? 0)
        desktop?.noteAudioLoss(lost[false] ?? 0)
        camera?.noteIngressRejection(cameraRejected)
        desktop?.noteIngressRejection(desktopRejected)
        for (sample, isCamera, video, arrival) in batch {
            if previewOnly { if video { preview(sample, name: isCamera ? "camera" : "desktop") }; continue }
            do {
                let normalized: CMSampleBuffer
                if isCamera {
                    if video && cameraClock == nil { cameraClock = session.synchronizationClock }
                    if !video && audioClock == nil { installAudioClock(audioSession.synchronizationClock) }
                    guard let clock = video ? cameraClock : audioClock else { continue }
                    normalized = try MediaClock.hostSample(sample, from: clock)
                } else { normalized = sample }
                if startup != nil {
                    startup?.offer(normalized, source: isCamera ? "camera" : "desktop", video: video)
                    if !encoderPreparationInProgress, startup?.ready == true || allowPartialStartup && startup?.hasAnySource == true {
                        try prepareStartupEncoders(allowPartial: allowPartialStartup)
                    }
                } else { write(normalized, to: isCamera ? camera : desktop, video: video, arrival: arrival) }
            } catch {
                if startup != nil && !encoderPreparationInProgress {
                    // A malformed packet cannot veto the other selected sources.
                    recordEvent(isCamera ? "camera" : "desktop", "invalidPacket")
                    continue
                }
                if accepting {
                    if !video { (isCamera ? camera : desktop)?.noteAudioLoss(1) }
                    else if isCamera { interruptVideo() }
                } else { fail(RecordingError.describe(error)) }
            }
        }
    }

    private func startWatchdog() {
        admissionLock.lock()
        heartbeat = ProcessInfo.processInfo.systemUptime
        admissionLock.unlock()
        let tracks = activeWriters.map(\.1)
        let watch = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        watch.schedule(deadline: .now() + 2, repeating: 2)
        watch.setEventHandler { [weak self] in
            guard let self else { return }
            self.admissionLock.lock()
            let now = ProcessInfo.processInfo.systemUptime
            let stalled = now - self.heartbeat > 30 && self.admissionOpen
            self.admissionLock.unlock()
            if stalled && !tracks.contains(where: { $0.includesAudio && now - $0.snapshot.audioWriteUptime < 3 }) {
                watch.cancel()
                self.publishFailure("媒体处理超过 30 秒无响应，正在保留素材供恢复", writeFailure: true)
            }
        }
        watchdog = watch
        watch.resume()
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: mediaQueue)
        pressure.setEventHandler { [weak self] in
            guard let self, let source = self.memoryMonitor else { return }
            self.memoryPressure = !source.data.contains(.normal)
        }
        memoryMonitor = pressure
        pressure.resume()
    }
    private let session = AVCaptureSession()
    private let audioSession = AVCaptureSession()
    private let logger = Logger(subsystem: "ZSirCapture", category: "capture")
    private(set) var audioSessionInterruptions: UInt64 = 0
    private var stream: SCStream?
    private var camera: RecordingTrack?
    private var desktop: RecordingTrack?
    private var accepting = false
    private var folder: URL?
    private var timer: DispatchSourceTimer?
    private var startedAt = Date()
    private var startedUptime = ProcessInfo.processInfo.systemUptime
    private var captureError: String?
    private var devices: [String: Any] = [:]
    private var cameraClock: CMClock?
    private var endTime = CMTime.invalid
    private var takeEpoch = CMTime.invalid
    private var startup: RecordingStartup?
    private let firstFrames = RecordingCompletion()
    private var startupBitRate = 0
    private var allowPartialStartup = false
    private var encoderPreparationInProgress = false
    private var startupDiagnostics: [String: Any] = [:]
    // Interruption timestamps are owned by mediaQueue. SwiftUI reads the main-actor snapshot.
    private var videoInterruptedSince: TimeInterval?
    private var audioInterruptedSince: TimeInterval?
    private var lastVideoRecoveryUptime: TimeInterval?
    @MainActor private(set) var sessionHealth: SessionHealth = .healthy
    var onUpdate: ((String, Bool, TimeInterval) -> Void)?
    var onFailure: ((String) -> Void)?
    var onPreview: ((String, CMSampleBuffer, Date) -> Void)?
    var onStatusChange: ((String, Bool) -> Void)?
    var onPreviewPaused: ((Bool) -> Void)?
    var onWriteStatus: ((Int, String?) -> Void)?
    private var previewEnabled = true
    private var previewToken: UInt64 = 0
    private var previewPending: Set<String> = []
    private var stealthInCapture = true
    private var mode: RecordingMode = .both
    private var lease: TakeLease?
    private var activity: NSObjectProtocol?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var selection = DeviceSelection()
    private var quality: RecordingQuality = .standard
    private var profile: RecordingProfile = .native
    private var previewOnly = false
    private var lastPreview: [String: TimeInterval] = [:]
    private var lastHealth: TimeInterval = 0
    private var systemAudio = true

    private func releaseResources() {
        for (center, observer) in observers { center.removeObserver(observer) }
        observers.removeAll()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        memoryMonitor?.cancel()
        watchdog?.cancel()
        watchdog = nil
        lease = nil
    }

    deinit { releaseResources() }

    private func watchInterruptions() {
        let center = NotificationCenter.default
        for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification] {
            let observer = center.addObserver(forName: name, object: session, queue: nil) { [weak self] notification in
                self?.mediaQueue.async { [weak self] in
                    guard let self else { return }
                    if self.previewOnly { self.fail("摄像头采集被中断，正在保存已有素材") }
                    else { self.interruptVideo() }
                }
            }
            observers.append((center, observer))
            let audioObserver = center.addObserver(forName: name, object: audioSession, queue: nil) { [weak self] notification in
                let error = (notification.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription
                self?.mediaQueue.async { [weak self] in
                    self?.noteAudioSessionInterruption(error ?? "话筒采集被中断")
                }
            }
            observers.append((center, audioObserver))
        }
        // Event-driven only. Never poll or take over an in-use meeting device.
        for source in [session, audioSession] {
            let ended = center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: source, queue: nil) { [weak self] _ in
                self?.resumeSelectedInput(source)
            }
            observers.append((center, ended))
        }
        let plugged = center.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: nil) { [weak self] note in
            guard let self, let device = note.object as? AVCaptureDevice else { return }
            self.resumeSelectedInput(self.session, connected: device)
            self.resumeSelectedInput(self.audioSession, connected: device)
        }
        observers.append((center, plugged))
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let observer = workspaceCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in
            self?.mediaQueue.async { [weak self] in self?.fail("系统即将睡眠，正在保存已有素材；唤醒后请检查素材") }
        }
        observers.append((workspaceCenter, observer))
    }

    private func installAudioClock(_ clock: CMClock?) {
        audioClock = clock
        admissionLock.lock()
        defer { admissionLock.unlock() }
        if let clock, let camera, accepting, admissionOpen {
            liveAudio[true] = (camera, clock, takeEpoch)
        } else { liveAudio.removeValue(forKey: true) }
    }

    private func resumeSelectedInput(_ source: AVCaptureSession, connected device: AVCaptureDevice? = nil) {
        sessionQueue.async { [weak self] in
            guard let self, self.recordingAdmissionOpen(), !self.previewOnly,
                  let original = source.inputs.first as? AVCaptureDeviceInput else { return }
            let video = source === self.session
            guard AVCaptureDevice.authorizationStatus(for: video ? .video : .audio) == .authorized else { return }
            if let device {
                guard device.uniqueID == original.device.uniqueID, device.isConnected else { return }
                if !original.device.isConnected, let replacement = try? AVCaptureDeviceInput(device: device) {
                    source.beginConfiguration()
                    source.removeInput(original)
                    if source.canAddInput(replacement) { source.addInput(replacement) }
                    else if source.canAddInput(original) { source.addInput(original) }
                    source.commitConfiguration()
                }
            }
            guard self.recordingAdmissionOpen(), !source.inputs.isEmpty else { return }
            if !source.isRunning { source.startRunning() }
            let clock = source.synchronizationClock
            self.mediaQueue.async {
                guard self.recordingAdmissionOpen() else { return }
                if video { self.cameraClock = clock }
                else { self.installAudioClock(clock) }
            }
        }
    }

    // Called on mediaQueue, which also writes the final report.
    func noteAudioSessionInterruption(_ message: String = "话筒采集被中断") {
        audioSessionInterruptions += 1
        logger.warning("Microphone capture interrupted (\(self.audioSessionInterruptions)): \(message, privacy: .public)")
        guard recordingAdmissionOpen(), captureError == nil, audioInterruptedSince == nil else { return }
        recordEvent("microphone", "interrupted")
        audioInterruptedSince = ProcessInfo.processInfo.systemUptime
        publishSessionHealth(videoInterruptedSince == nil ? "话筒中断，摄像头仍在录制" : "摄像头和话筒均已中断")
    }

    private func interruptVideo(since: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard recordingAdmissionOpen(), captureError == nil, videoInterruptedSince == nil else { return }
        videoInterruptedSince = since
        recordEvent("camera", "interrupted")
        let recent = camera.map { ProcessInfo.processInfo.systemUptime - $0.snapshot.audioWriteUptime < 2 } ?? false
        publishSessionHealth(audioInterruptedSince != nil ? "摄像头和话筒均已中断" :
            (recent ? "摄像头中断，话筒仍在保存" : "摄像头中断，正在等待恢复"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            self?.mediaQueue.async { [weak self] in self?.expireVideoInterruption(since: since) }
        }
    }

    private func expireVideoInterruption(since: TimeInterval) {
        guard videoInterruptedSince == since, recordingAdmissionOpen() else { return }
        publishSessionHealth("摄像头持续中断，正在保留其余可用素材")
    }

    private func recordEvent(_ track: String, _ event: String) {
        guard interruptions.count < 512 else { return }
        interruptions.append(["track": track, "event": event,
            "seconds": max(0, ProcessInfo.processInfo.systemUptime - startedUptime)])
    }

    private func recoverCapture(video: Bool) {
        guard (video ? videoInterruptedSince : audioInterruptedSince) != nil else { return }
        guard recordingAdmissionOpen(), captureError == nil else { return }
        if video {
            recordEvent("camera", "resumed")
            videoInterruptedSince = nil
            lastVideoRecoveryUptime = ProcessInfo.processInfo.systemUptime
            publishSessionHealth(audioInterruptedSince == nil ? "摄像头已恢复" : "摄像头已恢复，话筒仍中断")
        } else {
            recordEvent("microphone", "resumed")
            audioInterruptedSince = nil
            publishSessionHealth(videoInterruptedSince == nil ? "话筒已恢复" : "话筒已恢复，摄像头仍中断")
        }
    }

    private func publishSessionHealth(_ message: String) {
        let health: SessionHealth
        switch (videoInterruptedSince, audioInterruptedSince) {
        case (let video?, let audio?): health = .bothInterrupted(since: min(video, audio))
        case (let video?, nil): health = .videoInterrupted(since: video)
        case (nil, let audio?): health = .audioInterrupted(since: audio)
        case (nil, nil): health = .healthy
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.sessionHealth != .stopping else { return }
            self.sessionHealth = health
            self.onStatusChange?(message, false)
        }
    }
    private var activeWriters: [(String, RecordingTrack)] {
        var result: [(String, RecordingTrack)] = []
        if let camera { result.append(("camera", camera)) }
        if let desktop { result.append(("desktop", desktop)) }
        return result
    }

    func setPreviewEnabled(_ enabled: Bool) {
        admissionLock.lock()
        previewEnabled = enabled
        previewToken &+= 1
        admissionLock.unlock()
    }

    private func sessionWork(_ work: @escaping () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sessionQueue.async {
                do { try work(); continuation.resume() }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func markRecordingDeviceStartup() {
        admissionLock.lock(); recordingDevicesRequested = true; admissionLock.unlock()
    }

    private func needsRecordingDeviceBarrier() -> Bool {
        admissionLock.lock(); defer { admissionLock.unlock() }
        return recordingDevicesRequested
    }

    func start(in root: URL, mode: RecordingMode, selection: DeviceSelection, quality: RecordingQuality = .standard, systemAudio: Bool = true, profile: RecordingProfile = .native, stealthInCapture: Bool = true) async throws -> URL {
        markRecordingDeviceStartup()
        let gate = RecordingResult<URL>()
        Task { [self] in
            do {
                let take = try await startResources(in: root, mode: mode, selection: selection, quality: quality, systemAudio: systemAudio, profile: profile, stealthInCapture: stealthInCapture)
                if !gate.complete(.success(take)) { try? await stop() }
            } catch {
                recordingDevicesSettled.complete(.success(()))
                completeFailedStartCleanup()
                gate.complete(.failure(error))
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15) {
            let error = RecordingError("启动超过 15 秒；未收到所有选中源首帧，正在释放设备")
            if gate.complete(.failure(error)) {
                self.mediaQueue.async { self.firstFrames.complete(.failure(error)); self.startup = nil }
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            gate.observe { continuation.resume(with: $0) }
        }
    }

    private func completeFailedStartCleanup() {
        admissionLock.lock(); let stopping = stopRequested; admissionLock.unlock()
        if !stopping { cleanupGate.complete(.success(())) }
    }

    private func startResources(in root: URL, mode: RecordingMode, selection: DeviceSelection, quality: RecordingQuality, systemAudio: Bool, profile: RecordingProfile, stealthInCapture: Bool) async throws -> URL {
        self.stealthInCapture = stealthInCapture
        self.mode = mode
        self.selection = selection
        self.quality = quality
        self.profile = profile
        previewOnly = false
        lastPreview.removeAll()
        self.systemAudio = systemAudio && RecordingCapabilities.systemAudio
        let systemAudio = self.systemAudio
        let capacity = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard (capacity.volumeAvailableCapacityForImportantUsage ?? 0) > 10_000_000_000 else {
            throw RecordingError("至少需要 10 GB 可用空间，请更换输出目录")
        }
        let take = try TakeFiles.create(in: root)
        folder = take
        lease = try TakeLease(folder: take)
        devices = ["system": ProcessInfo.processInfo.operatingSystemVersionString]
        captureError = nil
        try TakeFiles.writeReport(["state": "preparing", "mode": mode.rawValue, "stealthInCapture": stealthInCapture], in: take)
        do {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "正在录制采访素材")
            watchInterruptions()
            if mode.includesCamera { try await prepareCamera() }
            let desktopBitRate = mode.includesDesktop ? try await prepareDesktop() : 0
            guard recordingAdmissionOpen() else { throw RecordingError("录制设备准备已取消") }
            await withCheckedContinuation { continuation in
                mediaQueue.async { [self] in
                    startupBitRate = desktopBitRate
                    startup = RecordingStartup(sources: Set([mode.includesCamera ? "camera" : nil, mode.includesDesktop ? "desktop" : nil].compactMap { $0 }))
                    continuation.resume()
                }
            }
            if mode.includesCamera {
                try await sessionWork { [self] in audioSession.startRunning() }
                await withCheckedContinuation { continuation in
                    mediaQueue.async { [self] in installAudioClock(audioSession.synchronizationClock); continuation.resume() }
                }
                try await sessionWork { [self] in
                    if !session.inputs.isEmpty && recordingAdmissionOpen() { session.startRunning() }
                }
                await withCheckedContinuation { continuation in
                    mediaQueue.async { [self] in cameraClock = session.synchronizationClock; continuation.resume() }
                }
            }
            guard recordingAdmissionOpen() else { throw RecordingError("录制设备启动已取消") }
            if let stream {
                do { try await stream.startCapture() }
                catch {
                    guard mode.includesCamera else { throw error }
                    mediaQueue.async { [self] in interruptDesktop() }
                }
            }
            mediaQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.recordingAdmissionOpen(), self.startup != nil else { return }
                self.allowPartialStartup = true
                guard self.startup?.hasAnySource == true, !self.encoderPreparationInProgress else { return }
                do { try self.prepareStartupEncoders(allowPartial: true) }
                catch { self.fail(RecordingError.describe(error)) }
            }
            recordingDevicesSettled.complete(.success(()))
            try await withCheckedThrowingContinuation { continuation in
                firstFrames.observe { continuation.resume(with: $0) }
            }
            try TakeFiles.writeReport(["state": "recording", "mode": mode.rawValue, "stealthInCapture": stealthInCapture, "quality": quality.rawValue, "systemAudio": systemAudio,
                "startedAt": ISO8601DateFormatter().string(from: Date()), "devices": devices,
                "startup": startupDiagnostics], in: take)
        } catch {
            // No code after this point can open another device. Resolve this
            // narrower barrier before a catch path awaits stop, avoiding a cycle.
            recordingDevicesSettled.complete(.success(()))
            if !activeWriters.isEmpty {
                try? await stop()
                throw error
            }
            if let stream { try? await stream.stopCapture() }
            if mode.includesCamera { try? await sessionWork { [self] in stopCameraSessions() } }
            try? TakeFiles.writeReport(["state": "start_failed", "mode": mode.rawValue, "stealthInCapture": stealthInCapture, "error": RecordingError.describe(error)], in: take)
            stream = nil
            releaseResources()
            throw error
        }
        return take
    }

    private func recordingAdmissionOpen() -> Bool {
        admissionLock.lock(); defer { admissionLock.unlock() }
        return admissionOpen && !stopRequested
    }

    private func prepareStartupEncoders(allowPartial: Bool = false) throws {
        guard recordingAdmissionOpen() else { throw RecordingError("录制启动已取消") }
        guard let startup, let folder else { throw RecordingError("没有待准备的录制会话") }
        encoderPreparationInProgress = true
        if mode.includesCamera, camera == nil {
            camera = RecordingTrack(url: folder.appendingPathComponent("camera.mp4"), epoch: .invalid, videoBitRate: quality.cameraBitRate)
        }
        if mode.includesDesktop, desktop == nil {
            desktop = RecordingTrack(url: folder.appendingPathComponent("desktop.mp4"), epoch: .invalid, videoBitRate: startupBitRate, includesAudio: systemAudio)
        }
        let group = DispatchGroup()
        for (source, writer) in activeWriters {
            guard let sample = startup.latestVideo[source] else { continue }
            group.enter()
            writer.prepareVideo(sample) { [self] result in
                mediaQueue.async {
                    if case .failure(let error) = result {
                        if self.activeWriters.count == 1 && !writer.includesAudio { self.fail(RecordingError.describe(error)) }
                        else { self.recordEvent(source, "encoderUnavailable") }
                    }
                    group.leave()
                }
            }
        }
        // A slow video encoder may finish preparing after sound has started.
        // Its serial owner queues begin() behind prepareVideo(), in that order.
        mediaQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.startup != nil, self.recordingAdmissionOpen() else { return }
            do {
                try self.activateStartup(allowPartial: true, preparedBeforeEpoch: false)
            } catch { self.startup = nil; self.firstFrames.complete(.failure(error)) }
        }
        group.notify(queue: mediaQueue) { [self] in
            guard self.startup != nil, recordingAdmissionOpen() else { return }
            do { try activateStartup(allowPartial: allowPartial) }
            catch { self.startup = nil; firstFrames.complete(.failure(error)) }
        }
    }

    private func activateStartup(allowPartial: Bool, preparedBeforeEpoch: Bool = true) throws {
        guard recordingAdmissionOpen() else { throw RecordingError("录制启动已取消") }
        guard let startup else { throw RecordingError("没有待启动的录制会话") }
        let ready = try startup.activate(allowPartial: allowPartial)
        let epoch = ready.epoch
        takeEpoch = epoch
        lastCameraVideoArrival = nil
        startupDiagnostics = ready.diagnostics
        startupDiagnostics["sourceEpochToAdmissionSeconds"] = CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), epoch).seconds
        self.startup = nil
        startupDiagnostics["encoderPreparationBeforeEpoch"] = preparedBeforeEpoch
        for (source, writer) in activeWriters {
            let first = ready.video[source]
            writer.begin(at: epoch, firstVideo: first, audio: ready.audio[source] ?? [])
        }
        accepting = true
        // Switch at a FIFO barrier. Drain packets admitted during encoder preparation
        // before allowing the audio callbacks to bypass the shared video coordinator.
        admissionLock.lock()
        let pending = admissions.filter { !$0.video }
        admissions.removeAll { !$0.video }
        for packet in pending {
            guard let track = packet.camera ? camera : desktop else { continue }
            do {
                let sample: CMSampleBuffer
                if packet.camera {
                    guard let audioClock else { track.noteAudioLoss(); continue }
                    sample = try MediaClock.hostSample(packet.sample, from: audioClock)
                } else { sample = packet.sample }
                if let audio = try MediaClock.audioSample(sample, atOrAfter: epoch) {
                    try track.append(audio, isVideo: false)
                }
            } catch { track.noteAudioLoss() }
        }
        if let camera, let audioClock { liveAudio[true] = (camera, audioClock, epoch) }
        if let desktop, desktop.includesAudio { liveAudio[false] = (desktop, nil, epoch) }
        admissionLock.unlock()
        startWatchdog()
        startedAt = Date()
        startedUptime = ProcessInfo.processInfo.systemUptime
        lastProgress = startedUptime
        if mode.includesCamera && ready.video["camera"] == nil { interruptVideo() }
        if mode.includesDesktop && ready.video["desktop"] == nil { interruptDesktop() }
        let watch = DispatchSource.makeTimerSource(queue: mediaQueue)
        watch.schedule(deadline: .now(), repeating: .nanoseconds(33_333_333), leeway: .milliseconds(2))
        watch.setEventHandler { [weak self] in
            guard let self, self.accepting else { return }
            let tick = CMClockGetTime(CMClockGetHostTimeClock())
            self.admissionLock.lock()
            let boundary = self.requestedEnd
            self.admissionLock.unlock()
            for (name, writer) in self.activeWriters {
                if self.diskAudioOnly { continue }
                if name == "desktop" && self.desktopInterrupted { continue }
                if name == "camera", let since = self.videoInterruptedSince,
                   ProcessInfo.processInfo.systemUptime - since > 0.5,
                   self.lastCameraVideoArrival.map({ CMTimeSubtract(tick, $0).seconds > 0.5 }) ?? true { continue }
                // A terminal video error remains in the track snapshot. Sound has its own writer.
                try? writer.advance(to: boundary ?? tick, exclusive: boundary != nil)
            }
            let now = ProcessInfo.processInfo.systemUptime
            self.admissionLock.lock()
            self.heartbeat = now
            self.admissionLock.unlock()
            if now - self.lastHealth >= 1 { self.lastHealth = now; self.healthCheck() }
        }
        timer = watch
        watch.resume()
        firstFrames.complete(.success(()))
    }

    private func prepareCamera() async throws {
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            throw RecordingError("未获得摄像头权限，请在系统设置中允许后重试")
        }
        if !previewOnly {
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                throw RecordingError("未获得话筒权限，请在系统设置中允许后重试")
            }
        }
        guard let videoDevice = selection.cameraID.isEmpty ? AVCaptureDevice.default(for: .video) : AVCaptureDevice(uniqueID: selection.cameraID) else {
            throw RecordingError("所选摄像头或话筒不可用，请刷新设备列表后重选")
        }
        let audioDevice = selection.microphoneID.isEmpty ? AVCaptureDevice.default(for: .audio) : AVCaptureDevice(uniqueID: selection.microphoneID)
        guard previewOnly || audioDevice != nil else { throw RecordingError("所选话筒不可用") }
        devices["camera"] = videoDevice.localizedName
        devices["microphone"] = audioDevice?.localizedName ?? "none"
        do {
            try await sessionWork { [self] in
                session.beginConfiguration()
                defer { session.commitConfiguration() }
                for input in session.inputs { session.removeInput(input) }
                for output in session.outputs { session.removeOutput(output) }
                // Use the system-negotiated format. Cadence and scaling belong to our output.
                let input = try AVCaptureDeviceInput(device: videoDevice)
                guard session.canAddInput(input) else { throw RecordingError("设备不可用：\(videoDevice.localizedName)") }
                session.addInput(input)
                let dimensions = CMVideoFormatDescriptionGetDimensions(videoDevice.activeFormat.formatDescription)
                devices["cameraFormat"] = ["width": Int(dimensions.width), "height": Int(dimensions.height),
                    "minimumFrameSeconds": videoDevice.activeVideoMinFrameDuration.seconds,
                    "maximumFrameSeconds": videoDevice.activeVideoMaxFrameDuration.seconds]
                let video = AVCaptureVideoDataOutput()
                video.alwaysDiscardsLateVideoFrames = true
                video.setSampleBufferDelegate(self, queue: captureQueue)
                guard session.canAddOutput(video) else { throw RecordingError("无法创建摄像头输出") }
                session.addOutput(video)
                let source = dimensions
                let size = previewOnly ? try Self.idlePreviewDimensions(width: Int(source.width), height: Int(source.height))
                    : try RecordingProfile.balanced.dimensions(width: Int(source.width), height: Int(source.height))
                video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                    kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height]
            }
        } catch {
            guard !previewOnly else { throw error }
            devices["cameraSetupError"] = RecordingError.describe(error)
            try await sessionWork { [self] in
                for input in session.inputs { session.removeInput(input) }
            }
        }
        if !previewOnly, let audioDevice {
            try await sessionWork { [self] in
                audioSession.beginConfiguration()
                defer { audioSession.commitConfiguration() }
                // AVAudioSession routing controls are unavailable on native macOS.
                #if os(iOS) || os(tvOS)
                audioSession.usesApplicationAudioSession = false
                #endif
                for input in audioSession.inputs { audioSession.removeInput(input) }
                for output in audioSession.outputs { audioSession.removeOutput(output) }
                let input = try AVCaptureDeviceInput(device: audioDevice)
                guard audioSession.canAddInput(input) else { throw RecordingError("设备不可用：\(audioDevice.localizedName)") }
                audioSession.addInput(input)
                let audio = AVCaptureAudioDataOutput()
                audio.setSampleBufferDelegate(self, queue: soundQueue)
                guard audioSession.canAddOutput(audio) else { throw RecordingError("无法创建话筒输出") }
                audioSession.addOutput(audio)
            }
        }
    }

    private func stopCameraSessions() {
        audioSession.stopRunning()
        session.stopRunning()
    }

    static func idlePreviewDimensions(width: Int, height: Int) throws -> (width: Int, height: Int) {
        let bounded = try RecordingProfile.balanced.dimensions(width: width, height: height)
        let scale = min(1, 640 / Double(max(bounded.width, bounded.height)))
        return (max(2, Int(Double(bounded.width) * scale) / 2 * 2), max(2, Int(Double(bounded.height) * scale) / 2 * 2))
    }

    static func checkIdlePreviewDimensions() throws {
        for (width, height) in [(5120, 2880), (2880, 5120), (320, 240), (2, 2), (3456, 2234)] {
            let size = try idlePreviewDimensions(width: width, height: height)
            precondition(max(size.width, size.height) <= 640 && size.width <= width && size.height <= height)
            precondition(size.width % 2 == 0 && size.height % 2 == 0)
        }
        let size = try idlePreviewDimensions(width: 1920, height: 1080)
        precondition(size.width == 640 && size.height == 360)
        print("PASS: idle preview <=640 pixels, even dimensions, landscape/portrait/tiny sources never enlarged")
    }

    private func prepareDesktop() async throws -> Int {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == (selection.displayID == 0 ? CGMainDisplayID() : selection.displayID) }) else {
            throw RecordingError("所选显示器已断开，请重新选择")
        }
        devices["displayID"] = display.displayID
        let ownApps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        guard !ownApps.isEmpty else { throw RecordingError("无法排除本工具窗口，已取消录制") }
        let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
        let configuration = SCStreamConfiguration()
        let size = try DisplayCaptureCompatibility.pixelSize(display: display, filter: filter)
        let dimensions = previewOnly ? try Self.idlePreviewDimensions(width: Int(size.width), height: Int(size.height)) : try profile.dimensions(width: Int(size.width), height: Int(size.height))
        configuration.width = dimensions.width
        configuration.height = dimensions.height
        let desktopBitRate = try quality.desktopBitRate(width: configuration.width, height: configuration.height)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: previewOnly ? 10 : 30)
        configuration.queueDepth = 3
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        if #available(macOS 13, *) {
            configuration.capturesAudio = systemAudio
            configuration.excludesCurrentProcessAudio = false
            configuration.sampleRate = 48_000
            configuration.channelCount = 2
        }
        let screenStream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try screenStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: desktopQueue)
        if #available(macOS 13, *), systemAudio { try screenStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: systemQueue) }
        stream = screenStream
        return desktopBitRate
    }

    private func publishFailure(_ message: String, writeFailure: Bool = false) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.sessionHealth != .stopping else { return }
            self.sessionHealth = .stopping
            if writeFailure { self.onWriteStatus?(0, message) }
            self.onStatusChange?(message, true)
            self.onFailure?(message)
        }
    }

    private func fail(_ message: String, writeFailure: Bool = false) {
        if startup != nil {
            startup = nil
            firstFrames.complete(.failure(RecordingError(message)))
            return
        }
        if previewOnly {
            setPreviewEnabled(false)
            admissionLock.lock(); admissionOpen = false; admissionLock.unlock()
            captureError = message
            publishFailure(message)
            return
        }
        guard accepting else { return }
        accepting = false
        captureError = message
        publishFailure(message, writeFailure: writeFailure)
    }

    private func interruptDesktop() {
        guard !desktopInterrupted else { return }
        desktopInterrupted = true
        recordEvent("desktop", "interrupted")
    }

    private func healthCheck() {
        guard accepting, let folder else { return }
        if mode.includesDesktop, let id = devices["displayID"] as? UInt32,
           CGDisplayIsActive(id) == 0 { interruptDesktop() }
        let now = ProcessInfo.processInfo.systemUptime
        let seconds = now - startedUptime
        let cameraIdle = lastCameraVideoArrival.map {
            CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), $0).seconds
        } ?? seconds
        var dropped = 0, progressing = false
        var warnings: [String] = []
        for (name, writer) in activeWriters {
            let snap = writer.snapshot
            let isCamera = name == "camera"
            let source = isCamera ? "摄像头" : "桌面"
            let sound = isCamera ? "话筒" : "系统声音"
            let write = snap.diagnostics.writerLastSuccessfulWriteUptime
            let videoLive = !diskAudioOnly && snap.error == nil && snap.videoSamples > 0 && now - write < 3
                && (isCamera ? cameraIdle < 2 : !desktopInterrupted)
            let audioLive = writer.includesAudio && snap.audioError == nil && snap.audioSamples > 0 && now - snap.audioWriteUptime < 3
            progressing = progressing || videoLive || audioLive
            if isCamera {
                if videoLive, let arrival = lastCameraVideoArrival,
                   arrival.seconds > (videoInterruptedSince ?? 0), write > (videoInterruptedSince ?? 0) {
                    recoverCapture(video: true)
                } else if !videoLive && seconds > 2 { interruptVideo() }
                if audioLive && snap.audioWriteUptime > (audioInterruptedSince ?? 0) { recoverCapture(video: false) }
                else if seconds > 3, audioInterruptedSince == nil { noteAudioSessionInterruption("话筒没有写入进展") }
            }
            if let error = snap.error { warnings.append("\(source)写入失败：\(error)") }
            else if !videoLive && seconds > 3 { warnings.append("\(source)画面中断") }
            if let error = snap.audioError { warnings.append("\(sound)写入失败：\(error)") }
            else if writer.includesAudio && !audioLive && seconds > 3 { warnings.append("\(sound)没有写入进展") }
            else if snap.droppedAudio + snap.audioGapCount > previousAudioIssues[name, default: 0] { warnings.append("\(sound)存在缺口，请检查") }
            previousAudioIssues[name] = snap.droppedAudio + snap.audioGapCount
            dropped += snap.droppedVideo
            if snap.ingressQueueDepth >= 3 || snap.diagnostics.consecutiveRepeatedFrames > 15 && isCamera {
                previewPausedUntil = now + 30
            }
        }
        if progressing { lastProgress = now }
        if now - lastProgress > 30 {
            fail("所有已选轨道持续 30 秒无有效数据，正在保留已有素材", writeFailure: true)
            return
        }
        let thermal = ProcessInfo.processInfo.thermalState
        let pressured = memoryPressure || thermal == .serious || thermal == .critical || dropped - previousDrops >= 3
        pressureSamples = pressured ? min(3, pressureSamples + 1) : 0
        if pressured { previewPausedUntil = now + 30 }
        let target = desktopInterrupted || desktop?.snapshot.error != nil ? camera : (desktop ?? camera)
        let shouldReduce = pressureSamples >= 3 || thermal == .critical || (reducedRate && now < previewPausedUntil)
        let next = shouldReduce && !diskAudioOnly ? target : nil
        if reducedTrack !== next {
            if let previous = reducedTrack {
                previous.setReducedRate(false)
                recordEvent(previous === camera ? "camera" : "desktop", "rate30")
            }
            if let next {
                next.setReducedRate(true)
                recordEvent(next === camera ? "camera" : "desktop", "rate15")
            }
            reducedTrack = next
            reducedRate = next != nil
        }
        previousDrops = dropped
        if let diskWarning { warnings.append(diskWarning) }
        if diskAudioOnly { warnings.append("空间紧张，已停止视频，仅保存声音") }
        let status = reducedRate ? "已降至 15 fps，声音优先" : now < previewPausedUntil ? "电脑繁忙，已暂停预览" : "正在写入本机 · 丢帧 \(dropped)"
        let warning = warnings.isEmpty ? nil : warnings.joined(separator: " · ")
        let paused = now < previewPausedUntil
        DispatchQueue.main.async { [weak self, dropped, progressing] in
            self?.onPreviewPaused?(paused)
            self?.onWriteStatus?(dropped, warning)
            self?.onUpdate?(status, progressing, seconds)
        }
        guard !spaceCheckPending else { return }
        spaceCheckPending = true
        let canPreserveSound = activeWriters.contains {
            let status = $0.1.snapshot
            return $0.1.includesAudio && status.audioError == nil && status.audioSamples > 0 && now - status.audioWriteUptime < 3
        }
        diskQueue.async { [weak self] in
            let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
            self?.mediaQueue.async { [weak self] in
                guard let self, self.accepting else { return }
                self.spaceCheckPending = false
                guard let free else { self.diskWarning = "无法查询剩余空间，正在重试"; return }
                self.diskWarning = free < 5_000_000_000 ? "空间不足 5 GB，合流可能需要稍后恢复" : nil
                if free < 512_000_000 || free < 2_000_000_000 && !canPreserveSound && !self.diskAudioOnly {
                    self.fail("剩余空间已到安全底线，正在封存素材", writeFailure: true)
                } else if free < 2_000_000_000 && !self.diskAudioOnly {
                    self.diskAudioOnly = true
                    self.recordEvent("video", "lowSpaceAudioOnly")
                }
            }
        }
    }

    private func write(_ sample: CMSampleBuffer, to writer: RecordingTrack?, video: Bool, arrival: CMTime?) {
        guard accepting, let writer, !(video && diskAudioOnly) else { return }
        admissionLock.lock()
        let boundary = requestedEnd
        admissionLock.unlock()
        if let boundary, CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), boundary) >= 0 { return }
        do {
            let admitted: CMSampleBuffer
            if video {
                if writer === desktop && desktopInterrupted {
                    desktopInterrupted = false
                    recordEvent("desktop", "resumed")
                }
                admitted = sample
            }
            else {
                guard let cropped = try MediaClock.audioSample(sample, atOrAfter: takeEpoch) else { return }
                admitted = cropped
            }
            var sourceLatenessMs = 0.0
            if let arrival {
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                if pts.isNumeric {
                    sourceLatenessMs = max(0, CMTimeSubtract(arrival, pts).seconds * 1000)
                }
                // A camera can resume with fresh timestamps after a delivery gap.
                if writer === camera {
                    if let previous = lastCameraVideoArrival {
                        let frameInterval = 1 / Double(RecordingTimeline.framesPerSecond)
                        sourceLatenessMs = max(sourceLatenessMs, (CMTimeSubtract(arrival, previous).seconds - frameInterval) * 1000)
                    }
                    lastCameraVideoArrival = arrival
                }
            }
            try writer.append(admitted, isVideo: video, sourceLatenessMs: sourceLatenessMs)
            if video {
                preview(sample, name: writer === camera ? "camera" : "desktop")
            }
        }
        catch {
            if !video { writer.noteAudioLoss(1) }
            else if writer === camera { interruptVideo() }
            else { interruptDesktop() }
        }
    }

    private func preview(_ sample: CMSampleBuffer, name: String) {
        let now = ProcessInfo.processInfo.systemUptime
        admissionLock.lock()
        let enabled = previewEnabled
        let token = previewToken
        admissionLock.unlock()
        guard enabled else { return }
        guard now >= previewPausedUntil, now - (lastPreview[name] ?? 0) >= 0.1, !previewPending.contains(name) else {
            (name == "camera" ? camera : desktop)?.notePreviewDrop()
            return
        }
        guard let displaySample = LivePreviewSample.make(from: sample) else { return }
        lastPreview[name] = now
        previewPending.insert(name)
        let capturedAt = Date()
        DispatchQueue.main.async { [self] in
            admissionLock.lock()
            let valid = previewEnabled && previewToken == token && admissionOpen
            admissionLock.unlock()
            if valid { onPreview?(name, displaySample, capturedAt) }
            mediaQueue.async { [self] in previewPending.remove(name) }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let video = output is AVCaptureVideoDataOutput
        if video {
            // Throttle only this application's callbacks, never the shared device.
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let interval = 1.0 / (previewOnly ? 10.0 : 30.0)
            if let previous = lastCameraPTS {
                let elapsed = CMTimeSubtract(pts, previous).seconds
                if elapsed > 0 && elapsed < interval * 0.90 { return }
            }
            lastCameraPTS = pts
        }
        offer(sampleBuffer, camera: true, video: video)
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard output is AVCaptureVideoDataOutput else { return }
        admissionLock.lock()
        if admissionOpen { rejectedCameraVideo += 1 }
        admissionLock.unlock()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .screen {
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = attachments.first?[.status] as? Int,
                  SCFrameStatus(rawValue: raw) == .complete else { return }
            offer(sampleBuffer, camera: false, video: true)
        } else if #available(macOS 13, *), type == .audio {
            offer(sampleBuffer, camera: false, video: false)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        mediaQueue.async { [weak self] in
            guard let self, self.recordingAdmissionOpen() else { return }
            if self.accepting || self.mode.includesCamera && self.startup != nil { self.interruptDesktop() }
            else { self.fail("屏幕采集停止：\(RecordingError.describe(error))") }
        }
    }

    private func markPreviewStartup() {
        admissionLock.lock(); previewStartupRequested = true; admissionLock.unlock()
    }

    private func needsPreviewStartupBarrier() -> Bool {
        admissionLock.lock(); defer { admissionLock.unlock() }
        return previewStartupRequested
    }

    func startPreview(mode: RecordingMode, selection: DeviceSelection) async throws {
        try await startPreviewBounded { [self] in
            try await startPreviewResources(mode: mode, selection: selection)
        }
    }

    private func startPreviewBounded(timeout: TimeInterval = 15, operation: @escaping () async throws -> Void) async throws {
        markPreviewStartup()
        let gate = RecordingCompletion()
        Task { [self] in
            do {
                try await operation()
                previewStartupSettled.complete(.success(()))
                if !gate.complete(.success(())) { try? await stop() }
            } catch {
                previewStartupSettled.complete(.success(()))
                gate.complete(.failure(error))
                try? await stop()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
            gate.complete(.failure(RecordingError("预览启动超过 15 秒；正在清理设备，可退出并重新打开")))
        }
        try await withCheckedThrowingContinuation { continuation in
            gate.observe { continuation.resume(with: $0) }
        }
    }

    private func startPreviewResources(mode: RecordingMode, selection: DeviceSelection) async throws {
        self.mode = mode
        self.selection = selection
        self.profile = .balanced
        self.systemAudio = false
        previewOnly = true
        previewEnabled = true
        lastPreview.removeAll()
        watchInterruptions()
        if mode.includesCamera { try await prepareCamera(); try await sessionWork { self.session.startRunning() } }
        if mode.includesDesktop { _ = try await prepareDesktop(); try await stream?.startCapture() }
    }

    private func requestStop() -> Bool {
        admissionLock.lock()
        let first = !stopRequested
        stopRequested = true
        if first { requestedEnd = CMClockGetTime(CMClockGetHostTimeClock()) }
        admissionOpen = false
        admissionLock.unlock()
        return first
    }

    func waitForCleanup() async {
        await withCheckedContinuation { continuation in
            cleanupGate.observe { _ in continuation.resume() }
        }
    }

    func stop() async throws {
        if requestStop() {
            let boundary = requestedEnd ?? CMClockGetTime(CMClockGetHostTimeClock())
            let take = folder
            DispatchQueue.main.async { [weak self] in self?.sessionHealth = .stopping }
            // An unstructured cleanup task may outlive the deadline. It retains this
            // engine and its Take lease until writers really stop, preventing recovery
            // from racing an encoder that is still touching the original files.
            Task { [self] in
                do { try await stopResources(at: boundary); cleanupGate.complete(.success(())); stopGate.complete(.success(())) }
                catch { cleanupGate.complete(.failure(error)); stopGate.complete(.failure(error)) }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15) { [self] in
                guard !sealed.isCompleted else { return }
                let error = RecordingError("停止超过 15 秒，素材需要检查；后台仍在清理设备，请勿开始新录制，必要时退出后恢复副本")
                if stopGate.complete(.failure(error)), let take {
                    // A separate atomic marker cannot overwrite the eventual detailed report.
                    let marker: [String: Any] = ["state": "needs_review", "error": RecordingError.describe(error),
                        "recovery": "Wait for device cleanup or quit the app before recovering a copy."]
                    if let data = try? JSONSerialization.data(withJSONObject: marker, options: [.sortedKeys]) {
                        try? data.write(to: take.appendingPathComponent("stop-timeout.json"), options: .atomic)
                    }
                }
            }
        }
        try await withCheckedThrowingContinuation { continuation in
            stopGate.observe { continuation.resume(with: $0) }
        }
    }

    private func stopResources(at boundary: CMTime) async throws {
        if needsRecordingDeviceBarrier() {
            await withCheckedContinuation { continuation in
                recordingDevicesSettled.observe { _ in continuation.resume() }
            }
        }
        // A late startup must settle before cleanup so it cannot reopen a device
        // after stop has already completed. The public stop deadline stays independent.
        if needsPreviewStartupBarrier() {
            await withCheckedContinuation { continuation in
                previewStartupSettled.observe { _ in continuation.resume() }
            }
        }
        if previewOnly {
            previewOnly = false
            previewEnabled = false
            if let stream { try? await stream.stopCapture() }
            stream = nil
            if mode.includesCamera { try await sessionWork { self.stopCameraSessions() } }
            releaseResources()
            return
        }
        defer { releaseResources() }
        // Stop capture independently of a potentially blocked media writer.
        let sourceStop = Task { [self] () -> String? in
            var issue: String?
            if let stream {
                do { try await stream.stopCapture() }
                catch { issue = RecordingError.describe(error) }
            }
            if mode.includesCamera {
                do { try await sessionWork { [self] in stopCameraSessions() } }
                catch { issue = issue ?? RecordingError.describe(error) }
            }
            return issue
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            mediaQueue.async { [self] in
                // Invalidate preparation before draining/finishing so a late
                // encoder-ready callback cannot begin media or restart timers.
                startup = nil
                firstFrames.complete(.failure(RecordingError("录制启动已取消")))
                drainAdmissions()
                accepting = false
                // All tracks receive the same raw stop. MovieWriter rounds the
                // relative end once, directly to the rational 30fps grid.
                endTime = boundary
                timer?.cancel()
                timer = nil
                memoryMonitor?.cancel()
                memoryMonitor = nil
                continuation.resume()
            }
        }
        let stopIssue = await sourceStop.value
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            soundQueue.async { [self] in systemQueue.async { c.resume() } }
        }
        stream = nil
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            mediaQueue.async { [self] in
                admissionLock.lock(); liveAudio.removeAll(); admissionLock.unlock()
                let writers = activeWriters
                guard let folder, !writers.isEmpty else {
                    continuation.resume(throwing: RecordingError("没有活动录制"))
                    return
                }
                let group = DispatchGroup()
                let sealing = DispatchGroup()
                let issues = MediaIssues(queue: mediaQueue, values: [captureError, stopIssue].compactMap { $0 })
                for (name, writer) in writers {
                    group.enter()
                    sealing.enter()
                    let seal = RecordingCompletion()
                    seal.observe { _ in sealing.leave() }
                    let snapshot = writer.snapshot
                    // Do not extend a stopped camera or a space-limited movie with
                    // a stale last frame. Independent sound still runs to endTime.
                    let videoStopped = diskAudioOnly || (name == "camera" ? videoInterruptedSince != nil : desktopInterrupted)
                    let videoEnd = videoStopped && snapshot.videoSamples > 0 && takeEpoch.isNumeric
                        ? CMTimeAdd(takeEpoch, CMTime(seconds: snapshot.lastVideoSeconds + 1.0 / 30, preferredTimescale: 30))
                        : endTime
                    writer.finish(at: videoEnd, beforeExport: { seal.complete(.success(())) }) { result in
                        seal.complete(.success(()))
                        writer.whenClosed {
                            self.mediaQueue.async {
                                if writer.videoSamples == 0 || (writer.includesAudio && writer.audioSamples == 0) {
                                    issues.append("\(name) 未收到完整音视频")
                                }
                                if case .failure(let error) = result { issues.append("\(name)：\(RecordingError.describe(error))") }
                                group.leave()
                            }
                        }
                    }
                }
                sealing.notify(queue: mediaQueue) { [self] in
                    sealed.complete(.success(()))
                    // Bound the user-visible wait even if the OS never calls the
                    // export completion. The task retains its lease until it does.
                    let seconds = max(0, ProcessInfo.processInfo.systemUptime - startedUptime)
                    let megabits = writers.reduce(0.0) { $0 + Double($1.1.videoBitRate) / 1_000_000 + 0.2 }
                    let limit = 180 + seconds * megabits / 32
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + limit) { [weak self] in
                        self?.stopGate.complete(.failure(RecordingError("合流超时，原轨已保存，后台完成清理后可恢复副本")))
                    }
                }
                group.notify(queue: mediaQueue) { [self] in
                    if let timeout = stopGate.failureDescription { issues.append(timeout) }
                    let warnings = writers.compactMap { name, writer -> String? in
                        let s = writer.snapshot
                        if s.droppedAudio > 0 || s.audioGapCount > 0 { return "\(name) 声音有缺口" }
                        if s.diagnostics.lateFrames > 0 || s.droppedVideo > 0 { return "\(name) 有跳帧" }
                        return nil
                    }
                    let report: [String: Any] = [
                        "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "development",
                        "events": interruptions, "warnings": warnings, "finalized": issues.values.isEmpty,
                        "state": issues.values.isEmpty && warnings.isEmpty && interruptions.isEmpty ? "finalized_unverified" : "needs_review",
                        "devices": devices, "mode": mode.rawValue, "stealthInCapture": stealthInCapture, "errors": issues.values,
                        "audioSources": Dictionary(uniqueKeysWithValues: writers.map { ($0.0, $0.1.includesAudio ? ($0.0 == "camera" ? "microphone" : "system") : "none") }), "startup": startupDiagnostics,
                        "profile": profile.rawValue, "quality": quality.rawValue, "qualityVersion": 1, "systemAudio": systemAudio,
                        "durationSeconds": takeEpoch.isNumeric ? CMTimeSubtract(endTime, takeEpoch).seconds : 0,
                        "admissionOverflowEvents": totalAdmissionOverflowEvents,
                        "audioSessionInterruptions": audioSessionInterruptions,
                        "tracks": Dictionary(uniqueKeysWithValues: writers.map { ($0.0, self.metrics($0.1)) }),
                        "note": "封装完成不代表实机验收通过；需听检、检查首尾、Final Cut Pro 导入和长时同步。"
                    ]
                    do { try TakeFiles.writeReport(report, in: folder) }
                    catch { issues.append("检查报告保存失败：\(RecordingError.describe(error))") }
                    if !warnings.isEmpty || !interruptions.isEmpty {
                        let detail = warnings.isEmpty ? "采集中断过，请检查对应时间段" : warnings.joined(separator: " · ")
                        self.reviewSummary = detail
                    }
                    self.camera = nil
                    self.desktop = nil
                    if issues.values.isEmpty { continuation.resume() }
                    else { continuation.resume(throwing: RecordingError(issues.values.joined(separator: "\n"))) }
                }
            }
        }
    }

    static func checkAudioSessionIsolation() throws {
        let engine = CaptureEngine()
        try engine.mediaQueue.sync {
            engine.accepting = true
            engine.noteAudioSessionInterruption()
            guard engine.audioSessionInterruptions == 1, engine.accepting, engine.captureError == nil else {
                throw RecordingError("Microphone interruption was not counted or stopped recording")
            }
        }
    }

    @MainActor
    static func checkSessionCoordinator() async throws {
        let engine = CaptureEngine()
        let since = ProcessInfo.processInfo.systemUptime
        var messages: [String] = []
        var failure: String?
        engine.onStatusChange = { message, _ in messages.append(message) }
        engine.onFailure = { failure = $0 }

        func transition(_ action: @escaping () -> Void) async -> Bool {
            await withCheckedContinuation { continuation in
                engine.mediaQueue.async {
                    action()
                    let recording = engine.accepting && engine.captureError == nil
                    DispatchQueue.main.async { continuation.resume(returning: recording) }
                }
            }
        }

        let interrupted = await transition {
            engine.accepting = true
            engine.interruptVideo(since: since)
            engine.interruptVideo(since: since + 1)
        }
        guard interrupted, engine.sessionHealth == .videoInterrupted(since: since),
              messages == ["摄像头中断，正在等待恢复"], failure == nil else {
            throw RecordingError("Video interruption did not preserve recording or the first interruption time")
        }

        let recovered = await transition {
            engine.recoverCapture(video: true)
            engine.expireVideoInterruption(since: since)
        }
        guard recovered, engine.sessionHealth == .healthy, messages.last == "摄像头已恢复", failure == nil else {
            throw RecordingError("Video recovery was not published or a stale deadline stopped the session")
        }

        let expired = await transition {
            engine.interruptVideo(since: since + 2)
            engine.expireVideoInterruption(since: since)
            engine.expireVideoInterruption(since: since + 2)
        }
        guard expired, engine.sessionHealth == .videoInterrupted(since: since + 2),
              failure == nil, messages.last == "摄像头持续中断，正在保留其余可用素材" else {
            throw RecordingError("A single interrupted camera stopped the session")
        }
    }

    static func checkPreparationStopRaces() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        func engineWithTake() throws -> CaptureEngine {
            let engine = CaptureEngine()
            engine.mode = .desktop; engine.systemAudio = false
            let take = try TakeFiles.create(in: root)
            engine.folder = take; engine.lease = try TakeLease(folder: take)
            try TakeFiles.writeReport(["state": "preparing"], in: take)
            try Data([0]).write(to: take.appendingPathComponent("camera.mp4"))
            return engine
        }
        // A delayed regular-device startup must settle before stop can release
        // its lease, even while no stream or writer has been published yet.
        let devices = try engineWithTake()
        devices.markRecordingDeviceStartup()
        Task { try? await devices.stop() }
        try await Task.sleep(nanoseconds: 50_000_000)
        precondition(!devices.cleanupGate.isCompleted)
        let activeTakes = try RecordingRecovery.scan(root: root)
        precondition(activeTakes.isEmpty)
        devices.recordingDevicesSettled.complete(.success(()))
        await devices.waitForCleanup()
        precondition(devices.cleanupGate.isCompleted)
        // Block the real per-track owner before prepare. A late preparation
        // completion must not reactivate the canceled coordinator or its timer.
        let preparing = try engineWithTake()
        let worker = RecordingTrack(url: preparing.folder!.appendingPathComponent("desktop.mp4"), epoch: .invalid, includesAudio: false)
        preparing.desktop = worker
        let release = DispatchSemaphore(value: 0)
        await worker.blockOwnerForCheck(until: release)
        var pixel: CVPixelBuffer?
        precondition(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &pixel) == kCVReturnSuccess)
        var format: CMVideoFormatDescription?
        precondition(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixel!, formatDescriptionOut: &format) == noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        precondition(CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixel!, formatDescription: format!, sampleTiming: &timing, sampleBufferOut: &sample) == noErr)
        preparing.startup = RecordingStartup(sources: ["desktop"])
        preparing.startup?.offer(sample!, source: "desktop", video: true)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            preparing.mediaQueue.async {
                do { try preparing.prepareStartupEncoders(); c.resume() }
                catch { c.resume(throwing: error) }
            }
        }
        Task { try? await preparing.stop() }
        try await Task.sleep(nanoseconds: 50_000_000)
        precondition(!preparing.cleanupGate.isCompleted)
        precondition(preparing.firstFrames.failureDescription != nil)
        release.signal()
        await preparing.waitForCleanup()
        await withCheckedContinuation { c in
            preparing.mediaQueue.async {
                precondition(preparing.startup == nil && !preparing.accepting && preparing.timer == nil)
                c.resume()
            }
        }
        precondition(worker.videoSamples == 0)
        print("PASS: stop retains lease during late regular-device startup; canceled encoder preparation cannot begin, restart timers or publish startup success")
    }

    static func checkBoundedPreviewStartup() async throws {
        let engine = CaptureEngine()
        engine.mode = .desktop
        engine.previewOnly = true
        let release = RecordingCompletion()
        let started = ProcessInfo.processInfo.systemUptime
        do {
            try await engine.startPreviewBounded(timeout: 0.1) {
                await withCheckedContinuation { continuation in
                    release.observe { _ in continuation.resume() }
                }
            }
            throw RecordingError("blocked preview startup incorrectly succeeded")
        } catch {
            precondition(ProcessInfo.processInfo.systemUptime - started < 1)
        }
        // Stop must not falsely finish while a startup can still open devices.
        let stopped = RecordingCompletion()
        Task { try? await engine.stop(); stopped.complete(.success(())) }
        try await Task.sleep(nanoseconds: 50_000_000)
        precondition(!stopped.isCompleted)
        release.complete(.success(()))
        await engine.waitForCleanup()
        print("PASS: preview startup deadline returns independently; cleanup waits for late startup and then closes once")
    }

    /// Device-free fault injection: block the real media owner, exercise concurrent
    /// stop requests, and verify the lease remains held until cleanup resumes.
    static func checkBoundedStop() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = CaptureEngine()
        engine.mode = .desktop
        let take = try TakeFiles.create(in: root)
        engine.folder = take
        engine.lease = try TakeLease(folder: take)
        try TakeFiles.writeReport(["state": "recording"], in: take)
        try Data([0]).write(to: take.appendingPathComponent("desktop.mp4"))
        let blocked = DispatchSemaphore(value: 0)
        await withCheckedContinuation { continuation in
            engine.mediaQueue.async { continuation.resume(); blocked.wait() }
        }
        let start = ProcessInfo.processInfo.systemUptime
        async let first: Void = engine.stop()
        async let second: Void = engine.stop()
        do { _ = try await (first, second); throw RecordingError("blocked stop incorrectly succeeded") }
        catch {
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            precondition(elapsed >= 14 && elapsed < 18)
            let active = try RecordingRecovery.scan(root: root)
            precondition(active.isEmpty)
        }
        // The timeout observer resumes before its best-effort disk marker; wait
        // for that independent write without holding the media owner.
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: take.appendingPathComponent("stop-timeout.json").path) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        precondition(FileManager.default.fileExists(atPath: take.appendingPathComponent("stop-timeout.json").path))
        blocked.signal()
        await engine.waitForCleanup()
        // Even a late completed report must not hide deadline failure evidence.
        try TakeFiles.writeReport(["state": "finalized_unverified"], in: take)
        let candidates = try RecordingRecovery.scan(root: root)
        precondition(candidates.count == 1)
        print("PASS: blocked media owner exits saving in 15s; concurrent stop is idempotent; active lease excludes recovery; timeout marker survives late completion")
    }

    private func metrics(_ writer: RecordingTrack) -> [String: Any] {
        let diagnostics = writer.diagnostics
        return ["videoSamples": writer.videoSamples, "audioSamples": writer.audioSamples,
         "audioGaps": writer.snapshot.audioGaps, "audioGapCount": writer.snapshot.audioGapCount,
         "audioLastWriteUptime": writer.snapshot.audioWriteUptime,
         "insertedAudioFrames": writer.snapshot.insertedAudioFrames, "trimmedAudioFrames": writer.snapshot.trimmedAudioFrames,
         "droppedVideo": writer.droppedVideo, "droppedAudio": writer.droppedAudio,
         "diagnostics": ["capturedFrames": diagnostics.capturedFrames,
            "scheduledFrames": diagnostics.scheduledFrames, "writtenFrames": diagnostics.writtenFrames,
            "repeatedFrames": diagnostics.repeatedFrames, "lateFrames": diagnostics.lateFrames,
            "backpressureFrames": diagnostics.backpressureFrames, "previewDroppedFrames": diagnostics.previewDroppedFrames, "queueDepth": diagnostics.queueDepth,
            "queueHighWaterMark": diagnostics.queueHighWaterMark,
            "sourceStallEvents": diagnostics.sourceStallEvents, "sourceStallMaxMs": diagnostics.sourceStallMaxMs,
            "writerNotReadyEvents": diagnostics.writerNotReadyEvents, "writerNotReadyMaxMs": diagnostics.writerNotReadyMaxMs,
            "writerLastSuccessfulWriteUptime": diagnostics.writerLastSuccessfulWriteUptime,
            "consecutiveRepeatedFrames": diagnostics.consecutiveRepeatedFrames,
            "consecutiveRepeatedFramesMax": diagnostics.consecutiveRepeatedFramesMax],
         "ingressQueueDepth": writer.snapshot.ingressQueueDepth,
         "ingressQueueHighWaterMark": writer.snapshot.ingressQueueHighWaterMark,
         "encoderPreparationSeconds": writer.snapshot.encoderPreparationSeconds,
         "firstVideoAppendSeconds": writer.snapshot.firstVideoAppendSeconds,
         "firstAudioAppendSeconds": writer.snapshot.firstAudioAppendSeconds,
         "videoCodec": writer.snapshot.videoCodec, "encoderPolicy": writer.encoderPolicy, "includesAudio": writer.includesAudio, "width": writer.width, "height": writer.height, "targetVideoBitRate": writer.videoBitRate,
         "firstVideoSeconds": writer.firstVideoSeconds ?? -1, "lastVideoSeconds": writer.lastVideoSeconds,
         "lastAudioSeconds": writer.lastAudioSeconds]
    }
}

/// Finalization aggregation belongs exclusively to mediaQueue, including finish callbacks.
private final class MediaIssues: @unchecked Sendable {
    private let queue: DispatchQueue
    private var storage: [String]
    init(queue: DispatchQueue, values: [String]) { self.queue = queue; storage = values }
    var values: [String] {
        dispatchPrecondition(condition: .onQueue(queue))
        return storage
    }
    func append(_ message: String) {
        dispatchPrecondition(condition: .onQueue(queue))
        storage.append(message)
    }
}
