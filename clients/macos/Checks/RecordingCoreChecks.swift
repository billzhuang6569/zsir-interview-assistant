import AVFoundation
import VideoToolbox
import RecordingCore
import Darwin

final class RecordingCoreChecks {
    var folders: [URL] = []

    func checkAudioSessionIsolation() throws {
        try runCaptureEngineCheck("--check-audio-session-isolation", name: "audio session isolation")
        print("PASS: audio session interruption does not stop recording")
    }

    func checkSessionCoordinator() throws {
        try runCaptureEngineCheck("--check-session-coordinator", name: "session coordinator")
        print("PASS: video interruption preserves recording, recovery cancels the old deadline, and a sustained interruption leaves healthy tracks running")
    }

    private func runCaptureEngineCheck(_ argument: String, name: String) throws {
        // CaptureEngine belongs to the app executable. Run its device-free checks in place.
        let app = Process()
        app.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
            .deletingLastPathComponent().appendingPathComponent("ZSirCapture")
        app.arguments = [argument]
        do {
            try app.run()
            app.waitUntilExit()
            guard app.terminationReason == .exit, app.terminationStatus == 0 else {
                throw RecordingError("CaptureEngine check exited with status \(app.terminationStatus)")
            }
        } catch {
            print("FAIL: \(name): \(RecordingError.describe(error))")
            throw error
        }
    }
    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        folders.append(url)
        return url
    }

    func testEncoderPreparationBeforeEpoch() async throws {
        let root = try temporaryFolder()
        let initial = CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(value: 86, timescale: 1000))
        let formatSample = try videoSample(at: initial, width: 1920, height: 1080, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let writer = MovieWriter(url: root.appendingPathComponent("prepared.mp4"), epoch: .invalid, videoBitRate: 4_000_000, includesAudio: false)
        try writer.prepareVideo(formatSample)
        expectEqual(writer.videoSamples, 0)
        // A deliberately slow preparation period must precede the chosen epoch,
        // rather than consume the recording deadline or produce dummy frames.
        try await Task.sleep(nanoseconds: 180_000_000)
        let epoch = CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(value: 86, timescale: 1000))
        let fresh = try MediaClock.videoSample(formatSample, at: epoch)
        try writer.begin(at: epoch)
        try writer.append(fresh, isVideo: true)
        try writer.advance(to: epoch)
        try writer.advance(to: CMClockGetTime(CMClockGetHostTimeClock()))
        expectEqual(writer.diagnostics.lateFrames, 0)
        let frames = writer.videoSamples
        expectGreater(frames, 1)
        expectEqual(writer.diagnostics.capturedFrames, 1)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            writer.finish(at: CMTimeAdd(epoch, CMTime(value: Int64(frames), timescale: 30))) { c.resume(with: $0) }
        }
        let asset = AVURLAsset(url: root.appendingPathComponent("prepared.mp4"))
        let track = try unwrap(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output); expect(reader.startReading())
        var decoded = 0
        while let sample = output.copyNextSampleBuffer() {
            expectEqual(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), CMTime(value: Int64(decoded), timescale: 30)), 0)
            decoded += 1
        }
        expectEqual(decoded, writer.videoSamples)
        expectEqual(reader.status, .completed)
        // Stopping after startWriting but before begin must not pass an invalid
        // endSession time or report a successful recording with no video.
        let aborted = MovieWriter(url: root.appendingPathComponent("aborted.mp4"), epoch: .invalid, includesAudio: false)
        try aborted.prepareVideo(formatSample)
        let closed = RecordingCompletion()
        aborted.whenClosed { closed.complete(.success(())) }
        await withCheckedContinuation { c in
            aborted.finish(at: CMClockGetTime(CMClockGetHostTimeClock())) { result in
                if case .success = result { fatalError("Unbegun prepared writer falsely succeeded") }
                c.resume()
            }
        }
        await withCheckedContinuation { c in closed.observe { _ in c.resume() } }
        print("PASS: cold setup + 180ms prepare before epoch; real 86ms source delay still within unchanged budget; \(decoded) zero-start frames decode; unbegun prepared writer closes as failure")
    }

    func testNonGridStopKeepsFinalFrame() async throws {
        let root = try temporaryFolder()
        let epoch = CMTime(value: 8275073364, timescale: 100000) // Real camera-clock scale from the failed Take.
        for (name, end, frames) in [("short", CMTime(value: 1010001, timescale: 1000000), 31),
                                     ("long", CMTime(value: 41710001, timescale: 1000000), 1252)] {
            let writer = MovieWriter(url: root.appendingPathComponent("\(name).mp4"), epoch: epoch, includesAudio: false)
            for frame in 0..<frames {
                let time = CMTimeAdd(epoch, CMTime(value: Int64(frame), timescale: 30))
                try writer.append(videoSample(at: time), isVideo: true)
                try writer.advance(to: time)
                try await Task.sleep(nanoseconds: 33_333_333)
            }
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                writer.finish(at: CMTimeAdd(epoch, end)) { c.resume(with: $0) }
            }
            let asset = AVURLAsset(url: root.appendingPathComponent("\(name).mp4"))
            let track = try unwrap(try await asset.loadTracks(withMediaType: .video).first)
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            reader.add(output); expect(reader.startReading())
            var decoded = 0
            while let sample = output.copyNextSampleBuffer() {
                expectEqual(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), CMTime(value: Int64(decoded), timescale: 30)), 0)
                decoded += 1
            }
            expectEqual(reader.status, .completed)
            expectEqual(decoded, frames)
            expectEqual(decoded, writer.videoSamples)
            expectEqual(CMTimeCompare(try await track.load(.timeRange).duration, CMTime(value: Int64(frames), timescale: 30)), 0)
            print("PASS stop \(name): requested \(end.seconds)s, encoded/decoded \(decoded), full end \(Double(frames) / 30)s")
        }
    }

    func measureColdEncoderStartupClock() async throws {
        let root = try temporaryFolder()
        let epoch = CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(value: 1, timescale: 5))
        let sample = try videoSample(at: epoch, width: 1920, height: 1080, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let writer = MovieWriter(url: root.appendingPathComponent("cold.mp4"), epoch: epoch, videoBitRate: 4_000_000)
        let start = ProcessInfo.processInfo.systemUptime
        try writer.append(sample, isVideo: true)
        try writer.advance(to: epoch)
        let firstVideo = ProcessInfo.processInfo.systemUptime - start
        try writer.append(audioSample(at: epoch), isVideo: false)
        let firstAudio = ProcessInfo.processInfo.systemUptime - start - firstVideo
        let elapsed = CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), epoch).seconds
        print("COLD START: firstVideo=\(firstVideo)s firstAudio=\(firstAudio)s hostMinusSourceEpoch=\(elapsed)s preparation=\(writer.encoderPreparationSeconds)s videoAppend=\(writer.firstVideoAppendSeconds)s audioAppend=\(writer.firstAudioAppendSeconds)s")
        try writer.advance(to: CMClockGetTime(CMClockGetHostTimeClock()))
        print("COLD START: catch-up wrote \(writer.videoSamples) frames, skipped \(writer.diagnostics.lateFrames) late ticks")
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            writer.finish(at: CMTimeAdd(epoch, CMTime(value: 1, timescale: 30))) { c.resume(with: $0) }
        }
    }

    func testFinishDeadlinePreservesOpenOriginal() async throws {
        let root = try temporaryFolder()
        let take = try TakeFiles.create(in: root)
        let url = take.appendingPathComponent("desktop.mp4")
        let lease = try TakeLease(folder: take)
        defer { withExtendedLifetime(lease) {} }
        try TakeFiles.writeReport(["state": "needs_review"], in: take)
        let writer = MovieWriter(url: url, epoch: .zero, includesAudio: false)
        for frame in 0..<35 {
            let time = CMTime(value: Int64(frame), timescale: 30)
            try writer.append(videoSample(at: time), isVideo: true)
            try writer.advance(to: time)
            try await Task.sleep(nanoseconds: 33_333_333)
        }
        let release = RecordingCompletion()
        let closed = RecordingCompletion()
        writer.whenClosed { closed.complete(.success(())) }
        await withCheckedContinuation { c in
            writer.finishWhenReleasedForCheck(at: CMTime(value: 35, timescale: 30), release: release, timeout: 0.05) { result in
                if case .success = result { fatalError("Held finalization falsely succeeded") }
                c.resume()
            }
        }
        expect(FileManager.default.fileExists(atPath: url.path))
        expect(!closed.isCompleted)
        expectEqual(try RecordingRecovery.scan(root: root).count, 0)
        expectGreater(try Data(contentsOf: url).count, 0)
        // A repeated finish must return the deadline failure without claiming
        // physical closure or restarting finalization.
        await withCheckedContinuation { c in
            writer.finish { result in
                if case .success = result { fatalError("Deadline failure changed into success") }
                c.resume()
            }
        }
        expect(!closed.isCompleted)
        release.complete(.success(()))
        await withCheckedContinuation { c in closed.observe { _ in c.resume() } }
        expect(FileManager.default.fileExists(atPath: url.path))
        let asset = AVURLAsset(url: url)
        let video = try unwrap(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: video, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output); expect(reader.startReading())
        var count = 0
        while output.copyNextSampleBuffer() != nil { count += 1 }
        expectEqual(reader.status, .completed)
        expectEqual(count, 35)
    }

    func testDelayedCommonStartupEpoch() async throws {
        var soundFirst = RecordingStartup(sources: ["camera", "desktop"])
        soundFirst.offer(try audioSample(at: CMTime(value: 42, timescale: 1)), source: "camera", video: false)
        expect(!soundFirst.ready)
        let partial = try soundFirst.activate(allowPartial: true)
        expectEqual(partial.epoch.seconds, 42)
        expectEqual(partial.audio["camera"]?.count, 1)
        expect(partial.video.isEmpty)
        var dark = RecordingStartup(sources: ["camera"])
        let darkSource = try videoSample(at: .zero, width: 64, height: 36, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        for frame in 0..<8 {
            dark.offer(try MediaClock.videoSample(darkSource, at: CMTime(value: Int64(frame), timescale: 30)), source: "camera", video: true)
        }
        let described = try dark.activate()
        let summaries = described.diagnostics["sourceFrameSummaries"] as! [String: [[String: Any]]]
        let prime = (described.diagnostics["primeFrameSummaries"] as! [String: [String: Any]])["camera"]!
        expectEqual(summaries["camera"]!.count, 4)
        expectEqual(prime["sampledLumaMin"] as? Int, 80)
        expectEqual(prime["sampledLumaMax"] as? Int, 80)
        expectEqual(prime["sampledLumaMean"] as? Double, 80)
        expectEqual(prime["lumaRange"] as? String, "video_16_235")
        expectEqual(prime["sourcePTSSeconds"] as? Double, 7.0 / 30.0)
        expectEqual(prime["selectedAsPrime"] as? Bool, true)
        let root = try temporaryFolder()
        // Cross-source callback order differs from PTS order: desktop's older
        // first image arrives after the camera has already offered a newer one.
        var reordered = RecordingStartup(sources: ["camera", "desktop"])
        let oldCamera = try videoSample(at: CMTime(value: 2, timescale: 10))
        let newCamera = try videoSample(at: CMTime(value: 18, timescale: 10))
        reordered.offer(oldCamera, source: "camera", video: true)
        reordered.offer(newCamera, source: "camera", video: true)
        reordered.offer(try videoSample(at: CMTime(value: 17, timescale: 10)), source: "desktop", video: true)
        let reorderedReady = try reordered.activate()
        expectEqual(CMTimeCompare(reorderedReady.epoch, CMTime(value: 18, timescale: 10)), 0)
        let selected = try unwrap(CMSampleBufferGetImageBuffer(try unwrap(reorderedReady.video["camera"])))
        let newest = try unwrap(CMSampleBufferGetImageBuffer(newCamera))
        let oldest = try unwrap(CMSampleBufferGetImageBuffer(oldCamera))
        expectEqual(Unmanaged.passUnretained(selected).toOpaque(), Unmanaged.passUnretained(newest).toOpaque())
        expectNotEqual(Unmanaged.passUnretained(selected).toOpaque(), Unmanaged.passUnretained(oldest).toOpaque())
        var barrier = RecordingStartup(sources: ["camera", "desktop"])
        let cameraFirst = try videoSample(at: CMTime(value: 1002, timescale: 10))
        barrier.offer(cameraFirst, source: "camera", video: true)
        expect(!barrier.ready)
        do { _ = try barrier.activate(); fatalError("Barrier started without desktop") } catch {}
        for index in 0..<70 {
            barrier.offer(try audioSample(at: CMTime(value: Int64(100_000 + index * 10), timescale: 1000)), source: "camera", video: false)
        }
        expectEqual(barrier.audioBufferEvictions["camera"], 6)
        try await Task.sleep(nanoseconds: 50_000_000) // A real delayed second offer, without any writer yet.
        let recent = try videoSample(at: CMTime(value: 10169, timescale: 100))
        barrier.offer(recent, source: "camera", video: true)
        for source in ["camera", "desktop"] {
            barrier.offer(try audioSample(at: CMTime(value: 10169, timescale: 100), nonInterleaved: source == "desktop"), source: source, video: false)
        }
        barrier.offer(try videoSample(at: CMTime(value: 1017, timescale: 10)), source: "desktop", video: true)
        expect(barrier.ready)
        let ready = try barrier.activate()
        expectEqual(CMTimeCompare(ready.epoch, CMTime(value: 1017, timescale: 10)), 0)
        expect(CFEqual(CMSampleBufferGetImageBuffer(try unwrap(ready.video["camera"])), CMSampleBufferGetImageBuffer(recent)))
        var writers: [String: RecordingTrack] = [:]
        for source in ["camera", "desktop"] {
            let video = try unwrap(ready.video[source])
            expectEqual(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(video), ready.epoch), 0)
            let audio = try unwrap(ready.audio[source]?.last)
            expectEqual(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(audio), ready.epoch), 0)
            expectEqual(CMSampleBufferGetNumSamples(audio), 1120)
            let writer = RecordingTrack(url: root.appendingPathComponent("\(source).mp4"), epoch: ready.epoch)
            writers[source] = writer
            try writer.append(video, isVideo: true)
            try writer.advance(to: ready.epoch)
            try writer.append(audio, isVideo: false)
        }
        for frame in 1..<30 {
            let time = CMTimeAdd(ready.epoch, CMTime(value: Int64(frame), timescale: 30))
            for (source, writer) in writers {
                do {
                    try writer.advance(to: time) // Static source repeats are valid and share the same grid.
                    try writer.append(audioSample(at: time, nonInterleaved: source == "desktop"), isVideo: false)
                } catch { throw RecordingError("Startup fixture \(source) frame \(frame): \(error)") }
            }
            try await Task.sleep(nanoseconds: 33_333_333)
        }
        for (source, writer) in writers {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                writer.finish(at: CMTimeAdd(ready.epoch, CMTime(value: 1, timescale: 1))) { result in
                    if case .failure(let error) = result { c.resume(throwing: RecordingError("Startup finish \(source): \(error)")) }
                    else { c.resume() }
                }
            }
            expectEqual(writer.videoSamples, 30)
            expectEqual(writer.firstVideoSeconds, 0)
            expectEqual(writer.diagnostics.repeatedFrames, 29)
            expectEqual(writer.diagnostics.consecutiveRepeatedFrames, 29)
            expectEqual(writer.diagnostics.consecutiveRepeatedFramesMax, 29)
            let asset = AVURLAsset(url: root.appendingPathComponent("\(source).mp4"))
            let video = try unwrap(try await asset.loadTracks(withMediaType: .video).first)
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: video, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            reader.add(output); expect(reader.startReading())
            var count = 0
            while let sample = output.copyNextSampleBuffer() {
                expectEqual(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), CMTime(value: Int64(count), timescale: 30)), 0)
                count += 1
            }
            expectEqual(count, 30); expectEqual(reader.status, .completed)
            let audio = try unwrap(try await asset.loadTracks(withMediaType: .audio).first)
            expectLess(abs(try await audio.load(.timeRange).start.seconds), 0.1)
        }
    }

    func testSoundWithoutCamera() async throws {
        let root = try temporaryFolder()
        let folder = try TakeFiles.create(in: root)
        let track = RecordingTrack(url: folder.appendingPathComponent("camera.mp4"), epoch: .zero)
        for n in 0..<90 {
            // The source clock is 0.7 samples ahead of the 48 kHz grid.
            let pts = CMTime(value: Int64(n * 16000 + 7), timescale: 480000)
            try track.append(audioSample(at: pts, tone: true), isVideo: false)
        }
        let result = await withCheckedContinuation { c in
            track.finish { c.resume(returning: $0) }
        }
        if case .success = result { throw RecordingError("Missing camera was reported as a complete movie") }
        expectEqual(track.audioSamples, 90)
        expectEqual(track.snapshot.insertedAudioFrames, 0)
        expectEqual(track.snapshot.trimmedAudioFrames, 0)
        let copy = try await RecordingRecovery.recover(try unwrap(RecordingRecovery.scan(root: root).first))
        expectEqual(copy.files.map { $0.lastPathComponent }, ["camera-audio.mp4"])
        expect(copy.errors.isEmpty)
        let length = try await AVURLAsset(url: copy.files[0]).load(.duration).seconds
        expect(abs(length - 3) < 0.05)
        print("PASS: camera absent, 90 fractional-phase packets, no fractional silence or repeated trims, audio-only recovery decodes")
    }

    func testLongSoundGap() async throws {
        let root = try temporaryFolder()
        let take = try TakeFiles.create(in: root)
        let track = RecordingTrack(url: take.appendingPathComponent("camera.mp4"), epoch: .zero)
        for n in 0..<120 {
            let time = CMTime(value: Int64(n + (n >= 60 ? 9000 : 0)), timescale: 30)
            try track.append(audioSample(at: time, tone: true), isVideo: false)
        }
        let result = await withCheckedContinuation { c in track.finish { c.resume(returning: $0) } }
        if case .success = result { throw RecordingError("Long audio interruption cannot be a complete movie") }
        expectEqual(track.snapshot.audioGaps, [[2, 302]])
        expectEqual(track.audioSamples, 120)
        expectEqual(track.snapshot.insertedAudioFrames, 0)
        let copy = try await RecordingRecovery.recover(try unwrap(RecordingRecovery.scan(root: root).first))
        expect(copy.errors.isEmpty)
        expectEqual(copy.files.map { $0.lastPathComponent }.sorted(), ["camera-audio-at-302000000us.mp4", "camera-audio.mp4"])
        for file in copy.files {
            let seconds = try await AVURLAsset(url: file).load(.duration).seconds
            expect(abs(seconds - 2) < 0.05)
        }
        print("PASS: 300s microphone gap, two decodable clips at 0s and 302s, 120 packets retained")
    }

    func testSoundDuringVideoBlock(withGap: Bool = false) async throws {
        let root = try temporaryFolder()
        let folder = try TakeFiles.create(in: root)
        let output = folder.appendingPathComponent("camera.mp4")
        let track = RecordingTrack(url: output, epoch: .zero)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        for n in 0..<150 {
            if withGap {
                if n == 30 { track.setReducedRate(true) }
                if n == 120 { track.setReducedRate(false) }
            } else if n == 30 { await track.blockOwnerForCheck(until: release) }
            let time = CMTime(value: Int64(n), timescale: 30)
            try track.append(videoSample(at: time), isVideo: true)
            if !withGap || !(45..<69).contains(n) {
                try track.append(audioSample(at: time, tone: [15, 105, 135].contains(n)), isVideo: false)
            }
            try track.advance(to: time)
            try await Task.sleep(nanoseconds: 33_333_333)
            if n == 119 { release.signal() }
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            track.finish(at: CMTime(value: 5, timescale: 1)) { c.resume(with: $0) }
        }
        if withGap {
            let gaps = track.snapshot.audioGaps
            expectEqual(gaps.count, 1)
            expect(abs(gaps[0][0] - 1.5) < 0.001 && abs(gaps[0][1] - 2.3) < 0.001)
            expect((95...110).contains(track.videoSamples))
        }
        guard track.droppedAudio == 0, track.audioSamples == (withGap ? 126 : 150) else {
            throw RecordingError("blocked video lost \(track.droppedAudio) packets; wrote \(track.audioSamples) of 150")
        }
        let asset = AVURLAsset(url: output)
        let audio = try unwrap(try await asset.loadTracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: asset)
        let pcm = AVAssetReaderTrackOutput(track: audio, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false
        ])
        reader.add(pcm)
        expect(reader.startReading())
        var markers: [Double] = []
        while let sample = pcm.copyNextSampleBuffer() {
            let buffer = try unwrap(CMSampleBufferGetDataBuffer(sample))
            let size = CMBlockBufferGetDataLength(buffer)
            var samples = [Int16](repeating: 0, count: size / 2)
            expectEqual(samples.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(buffer, atOffset: 0, dataLength: size, destination: $0.baseAddress!)
            }, noErr)
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            if let first = samples.firstIndex(where: { abs(Int($0)) > 4000 }) {
                let onset = time + Double(first / 2) / 48_000
                if onset - (markers.last ?? -1) > 0.2 { markers.append(onset) }
            }
        }
        guard reader.status == .completed, markers.count == 3,
              zip(markers, [0.5, 3.5, 4.5]).allSatisfy({ abs($0 - $1) < 0.08 }) else {
            throw RecordingError("Unexpected tone times \(markers)")
        }
        if withGap {
            print("PASS: 30/15/30 fps, \(track.videoSamples) frames, 800ms missing PCM, decoded tones at \(markers)")
            return
        }
        print("PASS: 3s blocked video, 150 PCM packets, decoded tones at \(markers)")
        for bad in ["", "{"] {
            if !bad.isEmpty { try Data(bad.utf8).write(to: folder.appendingPathComponent("report.json")) }
            guard try RecordingRecovery.scan(root: root).count == 1 else { throw RecordingError("Lost media with missing or invalid report") }
        }
        let result = try await RecordingRecovery.recover(try unwrap(RecordingRecovery.scan(root: root).first))
        expect(result.errors.isEmpty && !result.files.isEmpty)
        print("PASS: recovery with missing and damaged report")
    }

    func testIndependentBoundedTracks() async throws {
        let root = try temporaryFolder()
        let blocked = RecordingTrack(url: root.appendingPathComponent("blocked.mp4"), epoch: .zero, includesAudio: false)
        let healthy = RecordingTrack(url: root.appendingPathComponent("healthy.mp4"), epoch: .zero, includesAudio: false)
        let release = DispatchSemaphore(value: 0)
        await blocked.blockOwnerForCheck(until: release)
        for frame in 0..<91 { try blocked.append(videoSample(at: CMTime(value: Int64(frame), timescale: 30)), isVideo: true) }
        expectEqual(blocked.snapshot.ingressQueueDepth, 4)
        expectEqual(blocked.snapshot.ingressQueueHighWaterMark, 4)
        expectEqual(blocked.snapshot.error, nil)
        // The healthy owner must continue encoding while its sibling is blocked.
        for frame in 0..<30 {
            let time = CMTime(value: Int64(frame), timescale: 30)
            try healthy.append(videoSample(at: time), isVideo: true)
            try healthy.advance(to: time)
            try await Task.sleep(nanoseconds: 33_333_333)
        }
        expectGreater(healthy.videoSamples, 25)
        expectEqual(blocked.videoSamples, 0)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            healthy.finish(at: CMTime(value: 1, timescale: 1)) { c.resume(with: $0) }
        }
        release.signal()
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            blocked.finish(at: CMTime(value: 91, timescale: 30)) { c.resume(with: $0) }
        }
        expectEqual(blocked.diagnostics.backpressureFrames, 87)
        expectEqual(blocked.videoSamples, 4)
        expectEqual(blocked.firstVideoSeconds, 87.0 / 30.0)
        expectEqual(healthy.videoSamples, 30)
        let asset = AVURLAsset(url: root.appendingPathComponent("healthy.mp4"))
        let tracks = try await asset.loadTracks(withMediaType: .video)
        expectEqual(tracks.count, 1)
        expectEqual(CMTimeCompare(try await tracks[0].load(.timeRange).duration, CMTime(value: 1, timescale: 1)), 0)
    }

    func testConcurrentCompletion() {
        let gate = RecordingCompletion()
        let lock = NSLock()
        var calls = 0
        for _ in 0..<20 {
            gate.observe { _ in lock.lock(); calls += 1; lock.unlock() }
        }
        DispatchQueue.concurrentPerform(iterations: 100) { index in
            if index == 0 { gate.complete(.failure(RecordingError("deadline"))) }
            else { gate.complete(.success(())) }
        }
        expectEqual(calls, 20)
        gate.observe { _ in calls += 1 }
        expectEqual(calls, 21)
        expectEqual(gate.complete(.success(())), false)
    }

    static func checkFaultInjection() async throws {
        let checks = RecordingCoreChecks()
        let root = try checks.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let cases: [(name: String, sourceDelayMs: Double, writerStallMs: Double)] = [
            ("A (source stall only)", 250, 0),
            ("B (writer stall only)", 0, 250),
            ("C (combined)", 100, 100)
        ]
        let frameCount = 90
        var failures = 0
        for (name, sourceDelayMs, writerStallMs) in cases {
            let writer = MovieWriter(url: root.appendingPathComponent("\(name).mp4"), epoch: .zero)
            writer.faultInjection.sourceDelayMs = sourceDelayMs
            writer.faultInjection.writerStallMs = writerStallMs
            var problems: [String] = []
            do {
                for frame in 0..<frameCount {
                    let time = CMTime(value: Int64(frame), timescale: 30)
                    try writer.append(checks.videoSample(at: time), isVideo: true)
                    try writer.advance(to: time)
                    try writer.append(checks.audioSample(at: time), isVideo: false)
                    // Keep the real encoder at normal cadence for every case.
                    try await Task.sleep(nanoseconds: 33_333_333)
                }
            } catch {
                problems.append(RecordingError.describe(error))
            }
            let end = CMTime(value: Int64(frameCount), timescale: 30)
            do {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                    writer.finish(at: problems.isEmpty ? end : nil) { c.resume(with: $0) }
                }
            } catch {
                problems.append("finish: \(RecordingError.describe(error))")
            }
            let diagnostics = writer.diagnostics
            if writer.videoSamples != frameCount || writer.audioSamples != frameCount {
                problems.append("expected \(frameCount) video frames and audio packets")
            }
            if (diagnostics.sourceStallEvents > 0) != (sourceDelayMs > 0) || diagnostics.sourceStallMaxMs != sourceDelayMs {
                problems.append("unexpected source stall diagnostics")
            }
            if (diagnostics.writerNotReadyEvents > 0) != (writerStallMs > 0) || diagnostics.writerNotReadyMaxMs < writerStallMs {
                problems.append("unexpected writer readiness diagnostics")
            }
            if diagnostics.writerLastSuccessfulWriteUptime <= 0 {
                problems.append("missing successful write uptime")
            }
            if !problems.isEmpty { failures += 1 }
            let status = problems.isEmpty ? "PASS" : "FAIL"
            print("\(status): fault injection \(name), video=\(writer.videoSamples), audio=\(writer.audioSamples), sourceStallEvents=\(diagnostics.sourceStallEvents), sourceStallMaxMs=\(diagnostics.sourceStallMaxMs), writerNotReadyEvents=\(diagnostics.writerNotReadyEvents), writerNotReadyMaxMs=\(diagnostics.writerNotReadyMaxMs)")
            for problem in problems { print("  \(problem)") }
        }

        func checkPressure(_ name: String, end: CMTime, exercise: (MovieWriter) async throws -> Void,
                           validate: (MovieWriter) -> Bool) async {
            let writer = MovieWriter(url: root.appendingPathComponent("\(name).mp4"), epoch: .zero, includesAudio: false)
            do {
                try await exercise(writer)
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                    writer.finish(at: end) { c.resume(with: $0) }
                }
                guard validate(writer) else { throw RecordingError("Unexpected queue or writer diagnostics") }
                let diagnostics = writer.diagnostics
                print("PASS: fault injection \(name), writtenFrames=\(diagnostics.writtenFrames), droppedVideo=\(writer.droppedVideo), backpressureFrames=\(diagnostics.backpressureFrames), lateFrames=\(diagnostics.lateFrames), writerNotReadyEvents=\(diagnostics.writerNotReadyEvents)")
            } catch {
                failures += 1
                print("FAIL: fault injection \(name), \(RecordingError.describe(error))")
            }
        }

        await checkPressure("D (source queue saturation)", end: CMTime(value: 150, timescale: 30)) { writer in
            for frame in 0..<150 {
                try writer.append(checks.videoSample(at: CMTime(value: Int64(frame), timescale: 30)), isVideo: true)
            }
            try writer.advance(to: CMTime(value: 149, timescale: 30))
        } validate: { writer in
            writer.droppedVideo > 0 && writer.diagnostics.backpressureFrames >= 60 &&
                writer.diagnostics.queueHighWaterMark == 4 && writer.diagnostics.writtenFrames > 0
        }
        await checkPressure("E (advance debt)", end: CMTime(value: 121, timescale: 30)) { writer in
            try writer.append(checks.videoSample(at: .zero), isVideo: true)
            try writer.advance(to: CMTime(value: 120, timescale: 30))
        } validate: { writer in
            writer.diagnostics.writtenFrames > 0 && writer.diagnostics.lateFrames == 117 &&
                writer.diagnostics.scheduledFrames == 4
        }
        await checkPressure("F (writer readiness baseline)", end: CMTime(value: 200, timescale: 30)) { writer in
            for frame in 0..<200 {
                let time = CMTime(value: Int64(frame), timescale: 30)
                try writer.append(checks.videoSample(at: time), isVideo: true)
                try writer.advance(to: time)
                try await Task.sleep(nanoseconds: 33_333_333)
            }
        } validate: { writer in
            writer.diagnostics.writerNotReadyEvents == 0 && writer.diagnostics.writtenFrames == 200
        }
        guard failures == 0 else { throw RecordingError("\(failures) fault injection cases failed") }
    }

    func testBoundedCFRAdmissionAndFirstAvailability() async throws {
        let root = try temporaryFolder()
        let writer = MovieWriter(url: root.appendingPathComponent("availability.mp4"), epoch: .zero, includesAudio: false)
        try writer.append(videoSample(at: CMTime(value: 1, timescale: 100)), isVideo: true)
        try writer.advance(to: .zero)
        expectEqual(writer.videoSamples, 0) // The future image cannot fill tick zero.
        try writer.advance(to: CMTime(value: 1, timescale: 30))
        expectEqual(writer.videoSamples, 1)
        expectEqual(writer.firstVideoSeconds, 1.0 / 30.0)
        try writer.advance(to: CMTime(value: 5, timescale: 30))
        expectEqual(writer.videoSamples, 5)
        expectEqual(writer.diagnostics.lateFrames, 0)
        expectEqual(writer.diagnostics.consecutiveRepeatedFrames, 4)
        let next = CMTime(value: 6, timescale: 30)
        try writer.append(videoSample(at: next), isVideo: true)
        try writer.advance(to: next)
        expectEqual(writer.diagnostics.consecutiveRepeatedFrames, 0)
        expectEqual(writer.diagnostics.consecutiveRepeatedFramesMax, 4)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            writer.finish(at: CMTime(value: 7, timescale: 30)) { c.resume(with: $0) }
        }
        // A repeated finish observes the same terminal result without touching AVAssetWriter.
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            writer.finish(at: CMTime(value: 99, timescale: 30)) { c.resume(with: $0) }
        }
    }

    func testQualityAndSilentRecovery() async throws {
        expectEqual(try RecordingQuality.standard.desktopBitRate(width: 1920, height: 1080), 12_000_000)
        expectEqual(try RecordingQuality.high.desktopBitRate(width: 3840, height: 2160), 72_000_000)
        expectEqual(try RecordingQuality.compact.desktopBitRate(width: 720, height: 1280), 6_000_000)
        expectEqual(try RecordingQuality.standard.desktopBitRate(width: 3841, height: 2161), 48_000_000)
        do { _ = try RecordingQuality.high.desktopBitRate(width: 0, height: 1080); fatalError("invalid size accepted") } catch {}
        for quality in RecordingQuality.allCases {
            let root = try temporaryFolder()
            let take = try TakeFiles.create(in: root)
            let url = take.appendingPathComponent("desktop.mp4")
            try TakeFiles.writeReport(["state": "needs_review", "systemAudio": false], in: take)
            let writer = MovieWriter(url: url, epoch: .zero, videoBitRate: quality.cameraBitRate, includesAudio: false)
            for frame in 0..<20 {
                try writer.append(videoSample(at: CMTime(value: Int64(frame), timescale: 30)), isVideo: true)
                try writer.advance(to: CMTime(value: Int64(frame), timescale: 30))
                try await Task.sleep(nanoseconds: 33_333_333)
            }
            for frame in 20..<30 {
                try writer.advance(to: CMTime(value: Int64(frame), timescale: 30))
                try await Task.sleep(nanoseconds: 33_333_333)
            }
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in writer.finish(at: CMTime(seconds: 1, preferredTimescale: 600)) { c.resume(with: $0) } }
            let asset = AVURLAsset(url: url)
            expectEqual(try await asset.loadTracks(withMediaType: .audio).count, 0)
            try await RecordingRecovery.validate(url, requiresAudio: false)
            let original = try Data(contentsOf: url)
            let candidate = try unwrap(RecordingRecovery.scan(root: root).first)
            let result = try await RecordingRecovery.recover(candidate)
            expect(result.errors.isEmpty); expectEqual(result.files.count, 1)
            expectEqual(try Data(contentsOf: url), original)
        }
    }

    func testTakeDirectoriesNeverOverwriteExistingMedia() throws {
        let root = try temporaryFolder()
        let first = try TakeFiles.create(in: root)
        let media = first.appendingPathComponent("camera.mp4")
        try Data("keep".utf8).write(to: media)
        let second = try TakeFiles.create(in: root)
        expectNotEqual(first, second)
        try TakeFiles.writeReport(["state": "preparing"], in: first)
        try TakeFiles.writeReport(["state": "needs_review"], in: first)
        expectEqual(try String(contentsOf: media), "keep")
        let report = try JSONSerialization.jsonObject(with: Data(contentsOf: first.appendingPathComponent("report.json"))) as? [String: String]
        expectEqual(report?["state"], "needs_review")
    }

    func testNoSamplesCannotReportSuccessfulSave() async throws {
        let root = try temporaryFolder()
        let writer = MovieWriter(url: root.appendingPathComponent("empty.mp4"), epoch: .zero)
        let result: Result<Void, Error> = await withCheckedContinuation { continuation in
            writer.finish { continuation.resume(returning: $0) }
        }
        if case .success = result { fatalError("Empty capture must not succeed") }
    }

    func testSyntheticVideoAndAudioProduceReadableMP4() async throws {
        let root = try temporaryFolder()
        let url = root.appendingPathComponent("synthetic.mp4")
        let epoch = CMTime(seconds: 100, preferredTimescale: 48_000)
        let writer = MovieWriter(url: url, epoch: epoch, videoBitRate: 8_000_000)
        let early = try videoSample(at: CMTime(seconds: 99, preferredTimescale: 30))
        try writer.append(early, isVideo: true)
        expectEqual(writer.videoSamples, 0)
        for frame in 0..<360 {
            let time = CMTimeAdd(epoch, CMTime(value: Int64(frame), timescale: 30))
            let video = try videoSample(at: time)
            let retimed = try MediaClock.hostSample(video, from: CMClockGetHostTimeClock())
            expectEqual(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(retimed), time), 0)
            do { try writer.append(retimed, isVideo: true) }
            catch { throw RecordingError("Video frame \(frame): \(error)") }
            try writer.advance(to: time)
            do { try writer.append(audioSample(at: time), isVideo: false) }
            catch { throw RecordingError("Audio frame \(frame): \(error)") }
            try await Task.sleep(nanoseconds: 33_333_333)
        }
        for frame in 360..<420 {
            try writer.advance(to: CMTimeAdd(epoch, CMTime(value: Int64(frame), timescale: 30)))
            try await Task.sleep(nanoseconds: 33_333_333)
        }
        print("Synthetic samples written: video=\(writer.videoSamples), audio=\(writer.audioSamples)")
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writer.finish(at: CMTimeAdd(epoch, CMTime(seconds: 14, preferredTimescale: 600))) { continuation.resume(with: $0) }
        }
        expectGreater(writer.videoSamples, 300)
        expectGreater(writer.audioSamples, 300)
        print("Writer finalized")
        let asset = AVURLAsset(url: url)
        let videos = try await asset.loadTracks(withMediaType: .video)
        let audios = try await asset.loadTracks(withMediaType: .audio)
        expectEqual(videos.count, 1)
        expectEqual(audios.count, 1)
        let duration = try await asset.load(.duration)
        print("Encoded duration: \(duration.seconds)")
        expectGreater(duration.seconds, 13.9)
        expectLess(duration.seconds, 14.2)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: videos[0], outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        expect(reader.startReading())
        var count = 0
        while let frame = output.copyNextSampleBuffer() {
            let actual = CMSampleBufferGetPresentationTimeStamp(frame)
            let expected = CMTime(value: Int64(count), timescale: 30)
            if CMTimeCompare(actual, expected) != 0 { print("CFR mismatch frame \(count): \(actual) expected \(expected)") }
            expectEqual(CMTimeCompare(actual, expected), 0)
            count += 1
        }
        expectEqual(reader.status, .completed)
        expectEqual(count, 420)
        expectEqual(count, writer.videoSamples)
        // AVAssetReader supplies invalid/zero durations for this fragmented MP4
        // on some macOS versions. Check the track duration and every PTS instead;
        // the external timeline checker also validates encoded packet durations.
        let timeRange = try await videos[0].load(.timeRange)
        expectEqual(CMTimeCompare(timeRange.duration, CMTime(value: 420, timescale: 30)), 0)
        let audioReader = try AVAssetReader(asset: asset)
        let audioOutput = AVAssetReaderTrackOutput(track: audios[0], outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
        audioReader.add(audioOutput)
        expect(audioReader.startReading())
        var audioFrames = 0
        while let sample = audioOutput.copyNextSampleBuffer() { audioFrames += CMSampleBufferGetNumSamples(sample) }
        expectEqual(audioReader.status, .completed)
        expectGreater(audioFrames, 500_000)
    }

    func testErrorDescriptions() {
        var error = NSError(domain: "NSOSStatusErrorDomain", code: -12903)
        error = NSError(domain: "AVFoundationErrorDomain", code: -11800, userInfo: [NSUnderlyingErrorKey: error])
        expect(RecordingError.describe(error).contains("NSOSStatusErrorDomain: -12903"))
        expectEqual(RecordingError.describe(RecordingError("已保留素材")), "已保留素材")
        for _ in 0..<12 { error = NSError(domain: "wrapper", code: 1, userInfo: [NSUnderlyingErrorKey: error]) }
        expectEqual(RecordingError.describe(error).components(separatedBy: " → ").count, 8)
    }

    func testDesktop5KPreservesPixels() async throws {
        let root = try temporaryFolder()
        let url = root.appendingPathComponent("desktop-5k.mp4")
        let writer = MovieWriter(url: url, epoch: .zero, videoBitRate: 42_666_666)
        for frame in 0..<30 {
            let time = CMTime(value: Int64(frame), timescale: 30)
            try writer.append(videoSample(at: time, width: 5120, height: 2880,
                pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange), isVideo: true)
            try writer.advance(to: time)
            try writer.append(audioSample(at: time), isVideo: false)
            try await Task.sleep(nanoseconds: 33_333_333)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writer.finish(at: CMTime(value: 30, timescale: 30)) { continuation.resume(with: $0) }
        }
        let asset = AVURLAsset(url: url)
        let track = try unwrap(try await asset.loadTracks(withMediaType: .video).first)
        expectEqual(try await track.load(.naturalSize), CGSize(width: 5120, height: 2880))
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        reader.add(output)
        expect(reader.startReading())
        var frames = 0
        while let sample = output.copyNextSampleBuffer() {
            expectEqual(CMSampleBufferGetPresentationTimeStamp(sample), CMTime(value: Int64(frames), timescale: 30))
            frames += 1
        }
        expectEqual(reader.status, .completed)
        expectEqual(frames, 30)
        expectEqual(writer.videoCodec, .hevc)
        expectGreater(writer.audioSamples, 0)
        expectEqual(try await asset.loadTracks(withMediaType: .audio).count, 1)
        print("PASS native 5120x2880: 30 CFR frames with an AAC track encoded and decoded without resizing")
    }

    func testDesktop4KPreservesPixels() async throws {
        let root = try temporaryFolder()
        let url = root.appendingPathComponent("desktop-4k.mp4")
        let writer = MovieWriter(url: url, epoch: .zero, videoBitRate: 48_000_000)
        for frame in 0..<30 {
            let time = CMTime(value: Int64(frame), timescale: 30)
            try writer.append(videoSample(at: time, width: 3840, height: 2160), isVideo: true)
            try writer.advance(to: time)
            try writer.append(audioSample(at: time), isVideo: false)
            try await Task.sleep(nanoseconds: 33_333_333)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writer.finish(at: CMTime(seconds: 1, preferredTimescale: 600)) { continuation.resume(with: $0) }
        }
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try unwrap(tracks.first)
        let size = try await track.load(.naturalSize)
        expectEqual(size, CGSize(width: 3840, height: 2160))
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        expect(reader.startReading())
        var count = 0
        while let sample = output.copyNextSampleBuffer() {
            let pixel = try unwrap(CMSampleBufferGetImageBuffer(sample))
            expectEqual(CVPixelBufferGetWidth(pixel), 3840)
            expectEqual(CVPixelBufferGetHeight(pixel), 2160)
            count += 1
        }
        expectEqual(reader.status, .completed)
        expectGreater(count, 20)
    }

    func testSelectedTracksOnlyCreateSelectedFiles() async throws {
        let root = try temporaryFolder()
        for (mode, expected) in [(RecordingMode.camera, ["camera.mp4"]), (.desktop, ["desktop.mp4"]), (.both, ["camera.mp4", "desktop.mp4"])] {
            let folder = try TakeFiles.create(in: root)
            var writers: [MovieWriter] = []
            if mode.includesCamera { writers.append(MovieWriter(url: folder.appendingPathComponent("camera.mp4"), epoch: .zero, videoBitRate: 8_000_000)) }
            if mode.includesDesktop { writers.append(MovieWriter(url: folder.appendingPathComponent("desktop.mp4"), epoch: .zero)) }
            for frame in 0..<15 {
                let time = CMTime(value: Int64(frame), timescale: 30)
                for writer in writers {
                    try writer.append(videoSample(at: time), isVideo: true)
                    try writer.advance(to: time)
            try writer.append(audioSample(at: time), isVideo: false)
                }
                try await Task.sleep(nanoseconds: 33_333_333)
            }
            for writer in writers {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    writer.finish(at: CMTime(seconds: 0.5, preferredTimescale: 600)) { continuation.resume(with: $0) }
                }
            }
            expectEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), Set(expected))
            for name in expected {
                let asset = AVURLAsset(url: folder.appendingPathComponent(name))
                expectEqual(try await asset.loadTracks(withMediaType: .video).count, 1)
                expectEqual(try await asset.loadTracks(withMediaType: .audio).count, 1)
            }
        }
    }

    func testLivePreviewDoesNotChangeRecordingSamples() throws {
        for frame in 0..<60 {
            let time = CMTime(value: Int64(frame), timescale: 30)
            let source = try videoSample(at: time)
            let preview = try unwrap(LivePreviewSample.make(from: source))
            expect(source !== preview)
            expect(CMSampleBufferGetImageBuffer(source) === CMSampleBufferGetImageBuffer(preview))
            expectEqual(CMSampleBufferGetPresentationTimeStamp(preview), time)
            let previewAttachments = CMSampleBufferGetSampleAttachmentsArray(preview, createIfNecessary: false) as? [[String: Any]]
            expectEqual(previewAttachments?.first?[kCMSampleAttachmentKey_DisplayImmediately as String] as? Bool, true)
            let sourceAttachments = CMSampleBufferGetSampleAttachmentsArray(source, createIfNecessary: false) as? [[String: Any]]
            expect(sourceAttachments?.first?[kCMSampleAttachmentKey_DisplayImmediately as String] == nil)
        }
        expect(LivePreviewSample.make(from: try audioSample(at: .zero)) == nil)
    }

    func crashFixture(folder: URL) async throws {
        let lease = try TakeLease(folder: folder)
        defer { withExtendedLifetime(lease) {} }
        try TakeFiles.writeReport(["state": "recording"], in: folder)
        let writer = MovieWriter(url: folder.appendingPathComponent("desktop.mp4"), epoch: .zero)
        let camera = RecordingTrack(url: folder.appendingPathComponent("camera.mp4"), epoch: .zero)
        for frame in 0..<1800 {
            let time = CMTime(value: Int64(frame), timescale: 30)
            if frame == 0 { try writer.append(videoSample(at: time), isVideo: true) }

            try writer.advance(to: time)
            try writer.append(audioSample(at: time), isVideo: false)
            if frame == 0 { try camera.append(videoSample(at: time), isVideo: true) }
            try camera.advance(to: time)
            try camera.append(audioSample(at: time, tone: frame % 30 == 0), isVideo: false)
            if frame == 750 { try Data().write(to: folder.appendingPathComponent("ready")) }
            try await Task.sleep(nanoseconds: 33_333_333)
        }
    }

    func testKilledProcessRecoveryPreservesOriginal() async throws {
        let root = try temporaryFolder()
        let folder = try TakeFiles.create(in: root)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        child.arguments = ["--crash-fixture", folder.path]
        try child.run()
        defer { if child.isRunning { kill(child.processIdentifier, SIGKILL); child.waitUntilExit() } }
        var ready = false
        for _ in 0..<450 {
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent("ready").path) { ready = true; break }
            if !child.isRunning { throw RecordingError("Synthetic child exited early") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard ready else { throw RecordingError("Synthetic crash fixture timed out") }
        expectEqual(try RecordingRecovery.scan(root: root).count, 0)
        kill(child.processIdentifier, SIGKILL)
        child.waitUntilExit()
        let source = folder.appendingPathComponent("desktop.mp4")
        let original = try Data(contentsOf: source)
        let candidates = try RecordingRecovery.scan(root: root)
        expectEqual(candidates.count, 1)
        let result = try await RecordingRecovery.recover(candidates[0])
        guard result.errors.isEmpty else { throw RecordingError(result.errors.joined(separator: "; ")) }
        let combined = try unwrap(result.files.first { $0.lastPathComponent == "camera.mp4" })
        try await RecordingRecovery.validate(combined)
        let audioDuration = try await unwrap(try await AVURLAsset(url: combined).loadTracks(withMediaType: .audio).first).load(.timeRange).duration.seconds
        expectGreater(audioDuration, 18)
        print("PASS: recovered independent audio after SIGKILL, seconds", audioDuration)
        expectEqual(try Data(contentsOf: source), original)
        let restored = try unwrap(result.files.first { $0.lastPathComponent == "desktop.mp4" })
        let duration = try await AVURLAsset(url: restored).load(.duration).seconds
        expectGreater(duration, 1)
        expectLess(duration, 26)
        expectEqual(try RecordingRecovery.scan(root: root).count, 0)
        print("Recovered static desktop after SIGKILL: \(duration)s; original \(original.count) bytes unchanged")

        let invalid = try TakeFiles.create(in: root)
        try TakeFiles.writeReport(["state": "recording"], in: invalid)
        let broken = invalid.appendingPathComponent("camera.mp4")
        try Data("incomplete".utf8).write(to: broken)
        let failed = try await RecordingRecovery.recover(try unwrap(RecordingRecovery.scan(root: root).first))
        expect(failed.files.isEmpty && !failed.errors.isEmpty)
        expectEqual(try String(contentsOf: broken), "incomplete")
        try FileManager.default.createSymbolicLink(at: invalid.appendingPathComponent("desktop.mp4"), withDestinationURL: source)
        expectEqual(try RecordingRecovery.scan(root: root).first?.files.count, 1)
    }

    private func videoSample(at time: CMTime, width: Int = 320, height: Int = 180, pixelFormat: OSType = kCVPixelFormatType_32BGRA) throws -> CMSampleBuffer {
        var pixel: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, pixelFormat,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixel)
        expectEqual(status, kCVReturnSuccess)
        let buffer = try unwrap(pixel)
        CVPixelBufferLockBaseAddress(buffer, [])
        if CVPixelBufferIsPlanar(buffer) {
            for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
                memset(CVPixelBufferGetBaseAddressOfPlane(buffer, plane), 80, CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane))
            }
        } else { memset(CVPixelBufferGetBaseAddress(buffer), 80, CVPixelBufferGetDataSize(buffer)) }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        var format: CMVideoFormatDescription?
        expectEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &format), noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        expectEqual(CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
            formatDescription: try unwrap(format), sampleTiming: &timing, sampleBufferOut: &sample), noErr)
        return try unwrap(sample)
    }

    private func audioSample(at time: CMTime, nonInterleaved: Bool = false, tone: Bool = false) throws -> CMSampleBuffer {
        var description = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | (nonInterleaved ? kAudioFormatFlagIsNonInterleaved : 0),
            mBytesPerPacket: nonInterleaved ? 2 : 4, mFramesPerPacket: 1, mBytesPerFrame: nonInterleaved ? 2 : 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        expectEqual(CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &description,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format), noErr)
        var block: CMBlockBuffer?
        expectEqual(CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: 6400, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: 6400, flags: 0, blockBufferOut: &block), noErr)
        let data = try unwrap(block)
        expectEqual(CMBlockBufferFillDataBytes(with: 0, blockBuffer: data, offsetIntoDestination: 0, dataLength: 6400), noErr)
        if tone {
            let stereo = (0..<3200).map { Int16(18000 * sin(Double($0 / 2) * .pi / 24)) }
            expectEqual(stereo.withUnsafeBytes {
                CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: data, offsetIntoDestination: 0, dataLength: $0.count)
            }, noErr)
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000), presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var size = 4
        var sample: CMSampleBuffer?
        expectEqual(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: data,
            formatDescription: try unwrap(format), sampleCount: 1600, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample), noErr)
        return try unwrap(sample)
    }
}

func expect(_ value: Bool, file: StaticString = #file, line: UInt = #line) {
    precondition(value, "Check failed", file: file, line: line)
}
func expectEqual<T: Equatable>(_ lhs: T, _ rhs: T, file: StaticString = #file, line: UInt = #line) {
    precondition(lhs == rhs, "Expected \(lhs) == \(rhs)", file: file, line: line)
}
func expectNotEqual<T: Equatable>(_ lhs: T, _ rhs: T) { precondition(lhs != rhs) }
func expectGreater<T: Comparable>(_ lhs: T, _ rhs: T) { precondition(lhs > rhs) }
func expectLess<T: Comparable>(_ lhs: T, _ rhs: T) { precondition(lhs < rhs) }
func unwrap<T>(_ value: T?) throws -> T {
    guard let value else { throw RecordingError("Missing synthetic test value") }
    return value
}
@main struct RunChecks {
    /// Exit 78 means explicitly unsupported hardware, never a successful test.
    /// Invalid-session, resource-busy and all other unexpected errors still fail.
    static func hardwareEncoderPreflight() -> Int32 {
        var evidence: [String: Any] = ["scope": "H264 hardware-required 1920x1080 VT session preflight; no device capture", "hardwareRequired": true]
        func finish(_ result: String, reason: String, code: Int32) -> Int32 {
            evidence["result"] = result; evidence["reason"] = reason
            if let data = try? JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]),
               let text = String(data: data, encoding: .utf8) { print(text) }
            return code
        }
        var list: CFArray?
        let listStatus = VTCopyVideoEncoderList(nil, &list)
        evidence["encoderListStatus"] = listStatus
        guard listStatus == noErr, let entries = list as? [[String: Any]] else {
            return finish("FAIL", reason: "Encoder enumeration failed; unsupported hardware is not established", code: 1)
        }
        let h264 = entries.filter { ($0[kVTVideoEncoderList_CodecType as String] as? NSNumber)?.uint32Value == kCMVideoCodecType_H264 }
        evidence["h264Encoders"] = h264.map { item in
            ["id": item[kVTVideoEncoderList_EncoderID as String] ?? "unknown",
             "hardware": item[kVTVideoEncoderList_IsHardwareAccelerated as String] ?? "unknown"]
        }
        if h264.isEmpty || h264.allSatisfy({ ($0[kVTVideoEncoderList_IsHardwareAccelerated as String] as? Bool) == false }) {
            return finish("SKIP", reason: "Successful VT enumeration exposes no hardware H264 encoder; synthetic hardware-encoding suite not run", code: 78)
        }
        var session: VTCompressionSession?
        let specification = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true,
                             kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true] as CFDictionary
        let createStatus = VTCompressionSessionCreate(allocator: kCFAllocatorDefault, width: 1920, height: 1080,
            codecType: kCMVideoCodecType_H264, encoderSpecification: specification,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: { _, _, _, _, _ in }, refcon: nil, compressionSessionOut: &session)
        evidence["createStatus"] = createStatus
        if createStatus == kVTCouldNotFindVideoEncoderErr {
            return finish("SKIP", reason: "RequireHardware H264 session returned kVTCouldNotFindVideoEncoderErr (-12908)", code: 78)
        }
        guard createStatus == noErr, let session else {
            return finish("FAIL", reason: "Unexpected hardware-session creation error; invalid-session (-12903) and temporary unavailability are not skips", code: 1)
        }
        defer { VTCompressionSessionInvalidate(session) }
        let prepareStatus = VTCompressionSessionPrepareToEncodeFrames(session)
        evidence["prepareStatus"] = prepareStatus
        if prepareStatus == kVTCouldNotFindVideoEncoderErr {
            return finish("SKIP", reason: "Hardware session preparation returned kVTCouldNotFindVideoEncoderErr (-12908)", code: 78)
        }
        guard prepareStatus == noErr else {
            return finish("FAIL", reason: "Unexpected hardware-session preparation error", code: 1)
        }
        var hardware: Unmanaged<CFBoolean>?
        let propertyStatus = VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
            allocator: kCFAllocatorDefault, valueOut: &hardware)
        evidence["hardwarePropertyStatus"] = propertyStatus
        let usingHardware = hardware.map { CFBooleanGetValue($0.takeRetainedValue()) } ?? false
        evidence["usingHardwareEncoder"] = usingHardware
        guard propertyStatus == noErr, usingHardware else {
            return finish("FAIL", reason: "RequireHardware session did not confirm hardware acceleration", code: 1)
        }
        return finish("AVAILABLE", reason: "Hardware-required H264 session prepared; run full synthetic suite", code: 0)
    }

    static func main() async throws {
        setbuf(stdout, nil)
        if CommandLine.arguments.contains("--hardware-preflight") { exit(hardwareEncoderPreflight()) }
        let checks = RecordingCoreChecks()
        checks.testErrorDescriptions()
        if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--crash-fixture" {
            try await checks.crashFixture(folder: URL(fileURLWithPath: CommandLine.arguments[2]))
            return
        }
        defer { for folder in checks.folders { try? FileManager.default.removeItem(at: folder) } }
        if CommandLine.arguments.contains("--5k-only") {
            try await checks.testDesktop5KPreservesPixels()
            return
        }
        if CommandLine.arguments.contains("--recovery-only") {
            try await checks.testKilledProcessRecoveryPreservesOriginal()
            return
        }
        if CommandLine.arguments.contains("--prepared-start-only") {
            try await checks.testEncoderPreparationBeforeEpoch()
            return
        }
        if CommandLine.arguments.contains("--stop-boundary-only") {
            try await checks.testNonGridStopKeepsFinalFrame()
            return
        }
        if CommandLine.arguments.contains("--cold-start-only") {
            try await checks.measureColdEncoderStartupClock()
            return
        }
        if CommandLine.arguments.contains("--finish-timeout-only") {
            try await checks.testFinishDeadlinePreservesOpenOriginal()
            print("PASS: finish deadline preserves open original; whenClosed waits for actual completion; late finish decodes all frames")
            return
        }
        if CommandLine.arguments.contains("--startup-only") {
            try await checks.testDelayedCommonStartupEpoch()
            print("PASS: delayed common epoch startup and PCM boundary trims")
            return
        }
        if CommandLine.arguments.contains("--cfr-only") {
            try await checks.testSyntheticVideoAndAudioProduceReadableMP4()
            return
        }
        if CommandLine.arguments.contains("--fault-injection-only") {
            try await RecordingCoreChecks.checkFaultInjection()
            return
        }
        try await checks.testLongSoundGap()
        try await checks.testSoundWithoutCamera()
        try await checks.testSoundDuringVideoBlock()
        try await checks.testSoundDuringVideoBlock(withGap: true)
        if CommandLine.arguments.contains("--audio-pressure-only") { return }
        try checks.checkAudioSessionIsolation()
        try checks.checkSessionCoordinator()
        try await checks.testDesktop5KPreservesPixels()
        try await checks.testEncoderPreparationBeforeEpoch()
        try await checks.testNonGridStopKeepsFinalFrame()
        try await checks.testFinishDeadlinePreservesOpenOriginal()
        print("PASS: finalization deadline preserves open original and cannot falsely close it")
        try await checks.testDelayedCommonStartupEpoch()
        print("PASS: delayed two-source barrier shares zero epoch; PCM boundary trims interleaved/non-interleaved; startup audio evictions are separate; both static CFR files decode from zero")
        try await checks.testIndependentBoundedTracks()
        print("PASS: blocked track evicts its oldest frame and saves; sibling independently encodes 30 CFR frames")
        checks.testConcurrentCompletion()
        print("PASS: concurrent deadline/completion resolves once, including late observers")
        try await checks.testBoundedCFRAdmissionAndFirstAvailability()
        print("PASS: short scheduler catch-up, frame-hold reset, first availability and repeated finish")
        try await checks.testQualityAndSilentRecovery()
        print("PASS: quality rates, invalid sizes, three silent MP4 files and recovery preserve originals")
        try await checks.testKilledProcessRecoveryPreservesOriginal()
        print("PASS: active Take lock, SIGKILL recovery, original preservation, invalid input and symlink exclusion")
        try checks.testLivePreviewDoesNotChangeRecordingSamples()
        print("PASS: 60 live preview samples share pixels, display immediately, preserve recording metadata, and reject audio")
        try checks.testTakeDirectoriesNeverOverwriteExistingMedia()
        print("PASS: unique folders and atomic reports preserve media")
        try await checks.testNoSamplesCannotReportSuccessfulSave()
        print("PASS: empty capture cannot report success")
        try await checks.testSelectedTracksOnlyCreateSelectedFiles()
        print("PASS: camera-only, desktop-only and dual synthetic outputs")
        try await checks.testDesktop4KPreservesPixels()
        print("PASS: 4K desktop H.264/AAC encoding and full-resolution decode")
        try await checks.testSyntheticVideoAndAudioProduceReadableMP4()
        print("PASS: 12-second H.264/AAC fragmented MP4, clock mapping, tracks, duration and full video decode")
        try await RecordingCoreChecks.checkFaultInjection()
    }
}
