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
    private let admissionLock = NSLock()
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
    private var rejectedCameraVideo: UInt64 = 0
    private var rejectedDesktopVideo: UInt64 = 0
    private var heartbeat = ProcessInfo.processInfo.systemUptime
    private var watchdog: DispatchSourceTimer?

    private func offer(_ sample: CMSampleBuffer, camera: Bool, video: Bool) {
        let arrival = video ? CMClockGetTime(CMClockGetHostTimeClock()) : nil
        admissionLock.lock()
        guard admissionOpen else { admissionLock.unlock(); return }
        let limit = video ? 3 : 64
        let matching = admissions.indices.filter { admissions[$0].camera == camera && admissions[$0].video == video }
        if matching.count >= limit, let oldest = matching.first {
            admissionOverflowEvents += 1
            if video {
                admissions.remove(at: oldest)
                admissions.append((sample, camera, video, arrival))
                if camera { rejectedCameraVideo += 1 } else { rejectedDesktopVideo += 1 }
            }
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
        camera?.noteIngressRejection(cameraRejected)
        desktop?.noteIngressRejection(desktopRejected)
        for (sample, isCamera, video, arrival) in batch {
            if previewOnly { if video { preview(sample, name: isCamera ? "camera" : "desktop") }; continue }
            if isCamera { recoverCapture(video: video) }
            do {
                let normalized: CMSampleBuffer
                if isCamera {
                    guard let cameraClock else { continue }
                    normalized = try MediaClock.hostSample(sample, from: cameraClock)
                } else { normalized = sample }
                if startup != nil {
                    startup?.offer(normalized, source: isCamera ? "camera" : "desktop", video: video)
                    if startup?.ready == true, !encoderPreparationInProgress { try prepareStartupEncoders() }
                } else { write(normalized, to: isCamera ? camera : desktop, video: video, arrival: arrival) }
            } catch {
                if !firstFrames.isCompleted {
                    startup = nil
                    firstFrames.complete(.failure(error))
                }
                fail(RecordingError.describe(error))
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
            let stalled = now - self.heartbeat > 30 || tracks.contains { now - $0.snapshot.ownerProgressUptime > 30 }
            self.admissionLock.unlock()
            if stalled {
                watch.cancel()
                self.publishFailure("媒体处理超过 30 秒无响应，正在保留素材供恢复", writeFailure: true)
            }
        }
        watchdog = watch
        watch.resume()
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
    private var displaySize: CGSize?

    private func releaseResources() {
        for (center, observer) in observers { center.removeObserver(observer) }
        observers.removeAll()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        watchdog?.cancel()
        watchdog = nil
        lease = nil
    }

    deinit { releaseResources() }

    private func watchInterruptions() {
        let center = NotificationCenter.default
        for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification] {
            let observer = center.addObserver(forName: name, object: session, queue: nil) { [weak self] notification in
                let recovered = name == AVCaptureSession.runtimeErrorNotification && notification.userInfo?[AVCaptureSessionErrorKey] == nil
                self?.mediaQueue.async { [weak self] in
                    guard let self else { return }
                    if recovered { self.recoverCapture(video: true) }
                    else if self.previewOnly { self.fail("摄像头采集被中断，正在保存已有素材") }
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
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let observer = workspaceCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in
            self?.mediaQueue.async { [weak self] in self?.fail("系统即将睡眠，正在保存已有素材；唤醒后请检查素材") }
        }
        observers.append((workspaceCenter, observer))
    }

    // Called on mediaQueue, which also writes the final report.
    func noteAudioSessionInterruption(_ message: String = "话筒采集被中断") {
        audioSessionInterruptions += 1
        logger.warning("Microphone capture interrupted (\(self.audioSessionInterruptions)): \(message, privacy: .public)")
        guard recordingAdmissionOpen(), captureError == nil, audioInterruptedSince == nil else { return }
        audioInterruptedSince = ProcessInfo.processInfo.systemUptime
        publishSessionHealth(videoInterruptedSince == nil ? "话筒中断，摄像头仍在录制" : "摄像头和话筒均已中断")
    }

    private func interruptVideo(since: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard recordingAdmissionOpen(), captureError == nil, videoInterruptedSince == nil else { return }
        videoInterruptedSince = since
        publishSessionHealth(audioInterruptedSince == nil ? "摄像头中断，话筒仍在保存" : "摄像头和话筒均已中断")
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            self?.mediaQueue.async { [weak self] in self?.expireVideoInterruption(since: since) }
        }
    }

    private func expireVideoInterruption(since: TimeInterval) {
        guard videoInterruptedSince == since, recordingAdmissionOpen() else { return }
        fail("摄像头中断超过 30 秒，正在保存已录制内容")
    }

    private func recoverCapture(video: Bool) {
        guard (video ? videoInterruptedSince : audioInterruptedSince) != nil else { return }
        guard recordingAdmissionOpen(), captureError == nil else { return }
        if video {
            videoInterruptedSince = nil
            lastVideoRecoveryUptime = ProcessInfo.processInfo.systemUptime
            publishSessionHealth(audioInterruptedSince == nil ? "摄像头已恢复" : "摄像头已恢复，话筒仍中断")
        } else {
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
                try await sessionWork { [self] in session.startRunning() }
                await withCheckedContinuation { continuation in
                    mediaQueue.async { [self] in cameraClock = session.synchronizationClock; continuation.resume() }
                }
                try await sessionWork { [self] in audioSession.startRunning() }
            }
            guard recordingAdmissionOpen() else { throw RecordingError("录制设备启动已取消") }
            if let stream { try await stream.startCapture() }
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

    private func prepareStartupEncoders() throws {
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
            guard let sample = startup.latestVideo[source] else { throw RecordingError("所选源尚未提供视频格式") }
            group.enter()
            writer.prepareVideo(sample) { [self] result in
                mediaQueue.async {
                    if case .failure(let error) = result { self.fail(RecordingError.describe(error)) }
                    group.leave()
                }
            }
        }
        group.notify(queue: mediaQueue) { [self] in
            guard self.startup != nil, recordingAdmissionOpen() else { return }
            do { try activateStartup() }
            catch { self.startup = nil; firstFrames.complete(.failure(error)) }
        }
    }

    private func activateStartup() throws {
        guard recordingAdmissionOpen() else { throw RecordingError("录制启动已取消") }
        guard let startup else { throw RecordingError("没有待启动的录制会话") }
        let ready = try startup.activate()
        let epoch = ready.epoch
        takeEpoch = epoch
        lastCameraVideoArrival = nil
        startupDiagnostics = ready.diagnostics
        startupDiagnostics["sourceEpochToAdmissionSeconds"] = CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), epoch).seconds
        self.startup = nil
        startupDiagnostics["encoderPreparationBeforeEpoch"] = true
        for (source, writer) in activeWriters {
            guard let first = ready.video[source] else { throw RecordingError("所选源缺少首帧") }
            writer.begin(at: epoch, firstVideo: first, audio: ready.audio[source] ?? [])
        }
        accepting = true
        startWatchdog()
        startedAt = Date()
        startedUptime = ProcessInfo.processInfo.systemUptime
        let watch = DispatchSource.makeTimerSource(queue: mediaQueue)
        watch.schedule(deadline: .now(), repeating: .nanoseconds(33_333_333), leeway: .milliseconds(2))
        watch.setEventHandler { [weak self] in
            guard let self, self.accepting else { return }
            do {
                let now = CMClockGetTime(CMClockGetHostTimeClock())
                self.admissionLock.lock()
                let boundary = self.requestedEnd
                self.admissionLock.unlock()
                for (_, writer) in self.activeWriters { try writer.advance(to: boundary ?? now, exclusive: boundary != nil) }
            } catch { self.fail(RecordingError.describe(error)) }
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
        try await sessionWork { [self] in
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            for input in session.inputs { session.removeInput(input) }
            for output in session.outputs { session.removeOutput(output) }
            if !previewOnly {
                if session.canSetSessionPreset(.hd1920x1080) { session.sessionPreset = .hd1920x1080 }
                else { session.sessionPreset = .high }
            }
            let input = try AVCaptureDeviceInput(device: videoDevice)
            guard session.canAddInput(input) else { throw RecordingError("设备不可用：\(videoDevice.localizedName)") }
            session.addInput(input)
            if !previewOnly, videoDevice.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }) {
                try videoDevice.lockForConfiguration()
                videoDevice.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
                videoDevice.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
                videoDevice.unlockForConfiguration()
            }
            let dimensions = CMVideoFormatDescriptionGetDimensions(videoDevice.activeFormat.formatDescription)
            devices["cameraFormat"] = ["width": Int(dimensions.width), "height": Int(dimensions.height),
                "minimumFrameSeconds": videoDevice.activeVideoMinFrameDuration.seconds,
                "maximumFrameSeconds": videoDevice.activeVideoMaxFrameDuration.seconds]
            let video = AVCaptureVideoDataOutput()
            video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            video.alwaysDiscardsLateVideoFrames = true
            video.setSampleBufferDelegate(self, queue: captureQueue)
            guard session.canAddOutput(video) else { throw RecordingError("无法创建摄像头输出") }
            session.addOutput(video)
        }
        if previewOnly {
            try await sessionWork { [self] in
                guard let video = session.outputs.compactMap({ $0 as? AVCaptureVideoDataOutput }).first else { return }
                let source = CMVideoFormatDescriptionGetDimensions(videoDevice.activeFormat.formatDescription)
                let size = try Self.idlePreviewDimensions(width: Int(source.width), height: Int(source.height))
                video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                    kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height]
                // Limit this output connection, not the camera shared with a meeting app.
                if let connection = video.connection(with: .video), connection.isVideoMinFrameDurationSupported {
                    connection.videoMinFrameDuration = CMTime(value: 1, timescale: 10)
                }
            }
        } else if let audioDevice {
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
                audio.setSampleBufferDelegate(self, queue: captureQueue)
                guard audioSession.canAddOutput(audio) else { throw RecordingError("无法创建话筒输出") }
                audioSession.addOutput(audio)
            }
        }
    }

    private func stopCameraSessions() {
        audioSession.stopRunning()
        session.stopRunning()
    }

    private static func idlePreviewDimensions(width: Int, height: Int) throws -> (width: Int, height: Int) {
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
        displaySize = CGSize(width: CGDisplayPixelsWide(display.displayID), height: CGDisplayPixelsHigh(display.displayID))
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
        try screenStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        if #available(macOS 13, *), systemAudio { try screenStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: captureQueue) }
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

    private func healthCheck() {
        guard accepting, let folder else { return }
        let writers = activeWriters
        if mode.includesDesktop, let id = devices["displayID"] as? UInt32, let size = displaySize,
           CGDisplayIsActive(id) == 0 || size != CGSize(width: CGDisplayPixelsWide(id), height: CGDisplayPixelsHigh(id)) {
            fail("录制目标屏幕已断开或尺寸变化，正在保存已有素材"); return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let seconds = now - startedUptime
        if mode.includesCamera, videoInterruptedSince == nil {
            let timeWithoutFrame = lastCameraVideoArrival.map {
                CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), $0).seconds
            } ?? seconds
            if timeWithoutFrame > 8, now - (lastVideoRecoveryUptime ?? startedUptime) > 8 { interruptVideo() }
        }
        var ready = !writers.isEmpty
        var droppedVideo = 0
        var stalledWrites: [String] = []
        for (name, writer) in writers {
            let snapshot = writer.snapshot
            let source = name == "camera" ? "摄像头机位" : "桌面机位"
            if let error = snapshot.error {
                fail(error, writeFailure: true)
                return
            }
            ready = ready && snapshot.videoSamples > 0 && (!writer.includesAudio || snapshot.audioSamples > 0)
            droppedVideo += snapshot.droppedVideo
            let lastWrite = snapshot.diagnostics.writerLastSuccessfulWriteUptime
            if now - max(startedUptime, lastWrite) > 3 {
                let lastWriteText = lastWrite > 0 ? "最后写入在 \(Int(now - lastWrite)) 秒前" : "尚未写入"
                stalledWrites.append("\(source)写盘停滞（\(lastWriteText)）")
            }
        }
        let status = "正在写入本机 · 丢帧 \(droppedVideo)"
        let stallMessage = stalledWrites.isEmpty ? nil : stalledWrites.joined(separator: " · ")
        DispatchQueue.main.async { [weak self] in
            self?.onWriteStatus?(droppedVideo, stallMessage)
            self?.onUpdate?(status, ready, seconds)
        }
        if seconds > 12, let desktop, desktop.videoSamples == 0 || (desktop.includesAudio && desktop.audioSamples == 0) {
            fail("12 秒内未收到所选机位的画面或所选屏幕的系统声音；请检查设备权限和所选设备后重试")
            return
        }
        if seconds > 12, let desktop, desktop.includesAudio, seconds - desktop.lastAudioSeconds > 8 {
            fail("desktop 音频超过 8 秒没有新数据，正在保留已有素材")
            return
        }
        do {
            guard let free = try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage else {
                throw RecordingError("无法检查剩余磁盘空间")
            }
            if free < 2_000_000_000 { fail("剩余空间不足 2 GB，已停止录制并保留素材", writeFailure: true) }
        } catch {
            fail("无法检查输出磁盘：\(RecordingError.describe(error))", writeFailure: true)
        }
    }

    private func write(_ sample: CMSampleBuffer, to writer: RecordingTrack?, video: Bool, arrival: CMTime?) {
        guard accepting, let writer else { return }
        admissionLock.lock()
        let boundary = requestedEnd
        admissionLock.unlock()
        if let boundary, CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), boundary) >= 0 { return }
        do {
            let admitted: CMSampleBuffer
            if video { admitted = sample }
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
        catch { fail(RecordingError.describe(error)) }
    }

    private func preview(_ sample: CMSampleBuffer, name: String) {
        let now = ProcessInfo.processInfo.systemUptime
        admissionLock.lock()
        let enabled = previewEnabled
        let token = previewToken
        admissionLock.unlock()
        guard enabled else { return }
        guard now - (lastPreview[name] ?? 0) >= 0.1, !previewPending.contains(name) else {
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
        offer(sampleBuffer, camera: true, video: output is AVCaptureVideoDataOutput)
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
        mediaQueue.async { [weak self] in self?.fail("屏幕采集停止：\(RecordingError.describe(error))") }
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
                continuation.resume()
            }
        }
        let stopIssue = await sourceStop.value
        stream = nil
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            mediaQueue.async { [self] in
                let writers = activeWriters
                guard let folder, !writers.isEmpty else {
                    continuation.resume(throwing: RecordingError("没有活动录制"))
                    return
                }
                let group = DispatchGroup()
                let issues = MediaIssues(queue: mediaQueue, values: [captureError, stopIssue].compactMap { $0 })
                for (name, writer) in writers {
                    group.enter()
                    writer.finish(at: endTime) { result in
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
                group.notify(queue: mediaQueue) { [self] in
                    if let timeout = stopGate.failureDescription { issues.append(timeout) }
                    let report: [String: Any] = [
                        "state": issues.values.isEmpty ? "finalized_unverified" : "needs_review",
                        "devices": devices, "mode": mode.rawValue, "stealthInCapture": stealthInCapture, "errors": issues.values,
                        "audioSources": Dictionary(uniqueKeysWithValues: writers.map { ($0.0, $0.1.includesAudio ? ($0.0 == "camera" ? "microphone" : "system") : "none") }), "startup": startupDiagnostics,
                        "profile": profile.rawValue, "quality": quality.rawValue, "qualityVersion": 1, "systemAudio": systemAudio,
                        "durationSeconds": Date().timeIntervalSince(startedAt),
                        "admissionOverflowEvents": totalAdmissionOverflowEvents,
                        "audioSessionInterruptions": audioSessionInterruptions,
                        "tracks": Dictionary(uniqueKeysWithValues: writers.map { ($0.0, self.metrics($0.1)) }),
                        "note": "封装完成不代表实机验收通过；需听检、检查首尾、Final Cut Pro 导入和长时同步。"
                    ]
                    do { try TakeFiles.writeReport(report, in: folder) }
                    catch { issues.append("检查报告保存失败：\(RecordingError.describe(error))") }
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
              messages == ["摄像头中断，话筒仍在保存"], failure == nil else {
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
        guard !expired, engine.sessionHealth == .stopping,
              failure == "摄像头中断超过 30 秒，正在保存已录制内容" else {
            throw RecordingError("Sustained video interruption did not stop the session")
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
