using System.Buffers;
using System.Diagnostics;
using System.Globalization;
using System.Text;
using System.Text.Json;

namespace ZSirCapture;

// Headless, hardware-free synthetic resilience & fault-isolation regression suite.
// Designed to run over SSH on Windows without an interactive desktop, camera, or WASAPI device:
//   ZSirCapture.Windows.exe --check-faults [report.json] [--tools <toolsDir>]
internal static class ResilienceChecks
{
    // Opt-in only. Two independent DirectShow Probe processes can observe this pattern.
    internal static async Task<int> CheckBridgeAsync(string tools, string root)
    {
        Directory.CreateDirectory(root);
        CameraDevices.SmokeTestEnabled = true;
        Environment.SetEnvironmentVariable("ZSIR_FAKE_CAMERA", "1");
        var bridge = new HdCameraBridge(new CameraDevice("test-hd", "synthetic HD"));
        using var cancel = new CancellationTokenSource();
        Task producer = Task.CompletedTask;
        try
        {
            await bridge.StartAsync();
            // A paused DirectShow client retains its read handle across stop/restart.
            using var paused = System.IO.MemoryMappedFiles.MemoryMappedFile.OpenExisting(
                @"Local\ZSir.Camera.HD.v1", System.IO.MemoryMappedFiles.MemoryMappedFileRights.Read);
            var other = new HdCameraBridge(bridge.Device);
            try
            {
                await other.StartAsync();
                throw new InvalidOperationException("Concurrent writer accepted");
            }
            catch (IOException) { }
            finally { await other.StopAsync(); }
            await bridge.StopAsync();
            bridge = new HdCameraBridge(bridge.Device);
            await bridge.StartAsync();
            producer = Task.Run(async () =>
            {
                using var timer = new PeriodicTimer(TimeSpan.FromMilliseconds(33));
                byte green = 0;
                while (!cancel.IsCancellationRequested && await timer.WaitForNextTickAsync())
                {
                    byte[] pixels = ArrayPool<byte>.Shared.Rent(1920 * 1080 * 4);
                    int middle = 1920 * 540 * 4;
                    Array.Fill(pixels, (byte)0, 0, middle * 2);
                    for (int i = 0; i < middle; i += 4)
                    {
                        pixels[i] = 200; pixels[i + 1] = green; pixels[i + 2] = 30;
                        pixels[i + middle] = 20; pixels[i + middle + 1] = green; pixels[i + middle + 2] = 220;
                    }
                    green++;
                    bridge.Publish(pixels);
                }
            });
            await Task.Delay(900);
            foreach (string mode in new[] { "camera", "both" })
            {
                var recorder = new Recorder(tools) { Bridge = bridge, SyntheticDesktopForTest = true,
                    SkipEncoderProbeForTest = true, PreviewEnabled = false };
                await recorder.StartAsync(root, new Rectangle(0, 0, 640, 360), "", mode: mode);
                await Task.Delay(2500);
                await recorder.StopAsync();
                if (!bridge.Healthy || recorder.Failure != null || !File.Exists(Path.Combine(recorder.Folder!, "camera.mp4")))
                    throw new IOException(recorder.Failure ?? "HD track or live output missing");
                await Task.Delay(1000);
            }
            return 0;
        }
        catch (Exception ex)
        {
            File.WriteAllText(Path.Combine(root, "hd-error.txt"), ex.ToString());
            return 1;
        }
        finally
        {
            cancel.Cancel();
            await bridge.StopAsync();
            await producer;
        }
    }

    public static async Task<int> RunAsync(string tools, string? reportPath = null)
    {
        var results = new List<object>();
        string root = Path.Combine(Path.GetTempPath(), "zsir-fault-checks-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(root);
        string? prevFakeCamera = Environment.GetEnvironmentVariable("ZSIR_FAKE_CAMERA");
        bool prevSmokeEnabled = CameraDevices.SmokeTestEnabled;
        try
        {
            void Pass(string name, object? detail = null)
            {
                results.Add(new { check = name, status = "passed", detail });
                Console.WriteLine($"[PASS] {name}");
            }

            // 1. Memory pressure threshold classification (non-stopping degradation policy).
            CheckMemoryPressurePolicy();
            Pass("memory_pressure_thresholds");

            // 2. Shared reader sizing & camera quality bitrate mapping.
            CheckReaderSizeAndBitrate();
            Pass("shared_reader_size_and_bitrate");

            // 3. Display change isolation policy (camera-only and non-target displays ignored).
            CheckDisplayChangeIsolationPolicy();
            Pass("display_change_isolation_policy");

            // 4. Short-gap (<=0.5s) vs long-gap (>0.5s) mux decision policy.
            CheckGapMuxPolicy();
            Pass("short_vs_long_gap_mux_policy");

            // 5. Audio-only / corrupt-report recovery discovery.
            CheckAudioOnlyRecoveryDiscovery(root);
            Pass("audio_only_recovery_discovery");

            // 6. WASAPI bounded async sink: immediate producer return, slow-disk overflow gap, exact QPC timeline preservation.
            var audioSinkDetail = CheckAsyncAudioSinkSlowDisk(root);
            Pass("wasapi_async_sink_slow_disk_and_timeline", audioSinkDetail);

            // 6b. Silent packet count cap + coalesced RequestPad (no unbounded queue under slow disk).
            var silentPadDetail = CheckSilentAndPadBounded(root);
            Pass("wasapi_silent_and_pad_bounded", silentPadDetail);

            // 6c. Bounded gap details list with exact uncapped total count and max duration.
            var gapCapDetail = CheckGapsCappedWithExactAggregates(root);
            Pass("wasapi_gaps_capped_with_exact_aggregates", gapCapDetail);

            // 6d. Complete timeout must keep Take lease held until writer truly exits and closes the WAV.
            var leaseTimeoutDetail = await CheckCompleteTimeoutHoldsLeaseAsync(tools, root);
            Pass("wasapi_complete_timeout_holds_lease_until_real_exit", leaseTimeoutDetail);

            // 7. Synthetic FFmpeg encoder & fault-isolation regressions (zero desktop/camera/audio hardware required).
            bool hasFfmpeg = File.Exists(Path.Combine(tools, "ffmpeg.exe")) && File.Exists(Path.Combine(tools, "ffprobe.exe"));
            if (!hasFfmpeg)
            {
                throw new FileNotFoundException("缺少 ffmpeg.exe 或 ffprobe.exe，无法运行合成编码器故障回归；请通过 --tools 指定 tools 目录", tools);
            }

            CameraDevices.SmokeTestEnabled = true;
            Environment.SetEnvironmentVariable("ZSIR_FAKE_CAMERA", "1");

            foreach (string scenario in new[] { "meeting", "meeting_no_system", "camera_missing", "camera_busy", "camera_skip", "camera_release" })
                Pass("synthetic_" + scenario, await CheckMeetingAsync(tools, root, scenario));

            var pressureDetail = await CheckMemoryPressureAndPreviewControlIsolationAsync(tools, root);
            Pass("synthetic_memory_pressure_and_preview_control_isolation", pressureDetail);

            var wallclockDetail = await CheckWallclockJumpIsolatesVideoKeepsAudioAsync(tools, root);
            Pass("synthetic_wallclock_jump_isolates_video_keeps_audio", wallclockDetail);

            var dualTrackDetail = await CheckDualTrackCameraKillIndependentFinalizationAsync(tools, root);
            Pass("synthetic_dual_track_camera_kill_independent_finalization", dualTrackDetail);

            var audioRecoveryDetail = await CheckAudioOnlyCorruptReportRecoveryAsync(tools, root);
            Pass("synthetic_audio_only_corrupt_report_recovery", audioRecoveryDetail);

            WriteReport(reportPath, passed: true, results, error: null);
            Console.WriteLine($"ALL {results.Count} WINDOWS RESILIENCE CHECKS PASSED.");
            return 0;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine($"[FAIL] {ex.Message}");
            Console.Error.WriteLine(ex);
            WriteReport(reportPath, passed: false, results, error: ex.ToString());
            return 1;
        }
        finally
        {
            ResourceBudget.SamplerOverrideForTest = null;
            CameraDevices.SmokeTestEnabled = prevSmokeEnabled;
            Environment.SetEnvironmentVariable("ZSIR_FAKE_CAMERA", prevFakeCamera);
            try { Directory.Delete(root, recursive: true); } catch { }
        }
    }

    static void WriteReport(string? reportPath, bool passed, List<object> results, string? error)
    {
        if (string.IsNullOrWhiteSpace(reportPath)) return;
        string? dir = Path.GetDirectoryName(Path.GetFullPath(reportPath));
        if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
        File.WriteAllText(reportPath, JsonSerializer.Serialize(new
        {
            passed,
            checks = results,
            error,
            timestamp = DateTimeOffset.UtcNow
        }, new JsonSerializerOptions { WriteIndented = true }));
    }

    static void CheckMemoryPressurePolicy()
    {
        const ulong mib = 1024UL * 1024UL;
        if (ResourceBudget.Evaluate(512 * mib, 4096 * mib, 60).Level != MemoryPressureLevel.Normal)
            throw new Exception("512 MiB commit must be classified Normal");
        if (ResourceBudget.Evaluate(400 * mib, 2048 * mib, 80).Level != MemoryPressureLevel.Elevated)
            throw new Exception("400 MiB commit (<512 MiB) must be classified Elevated (preview off, keep recording)");
        if (ResourceBudget.Evaluate(128 * mib, 512 * mib, 95).Level != MemoryPressureLevel.Critical)
            throw new Exception("128 MiB commit (<256 MiB) must be classified Critical (shed video, keep audio)");
    }

    static void CheckReaderSizeAndBitrate()
    {
        if (SharedCameraInput.ReaderSize(2560, 1920) != (1440, 1080) ||
            SharedCameraInput.ReaderSize(1920, 2560) != (1080, 1440) ||
            SharedCameraInput.ReaderSize(3840, 2160) != (1920, 1080) ||
            SharedCameraInput.ReaderSize(640, 480) != (640, 480))
            throw new Exception("Reader resize must preserve aspect ratio and fit camera limits");
        if (RecordingOptions.CameraBitRate("compact") != 4_000_000 ||
            RecordingOptions.CameraBitRate("standard") != 8_000_000 ||
            RecordingOptions.CameraBitRate("high") != 12_000_000)
            throw new Exception("CameraBitRate mapping mismatch");
    }

    static void CheckDisplayChangeIsolationPolicy()
    {
        var primary = new Rectangle(0, 0, 1920, 1080);
        var secondary = new Rectangle(1920, 0, 2560, 1440);
        // Camera-only mode must completely ignore display changes.
        if (Recorder.ShouldIsolateDesktopForDisplayChange(false, "\\\\.\\DISPLAY1", primary, []))
            throw new Exception("Camera-only mode must ignore display changes");
        // Non-target monitor removed/resized must NOT affect target monitor.
        if (Recorder.ShouldIsolateDesktopForDisplayChange(true, "\\\\.\\DISPLAY1", primary, [(@"\\.\DISPLAY1", primary)]))
            throw new Exception("Unplugging non-target display must not isolate desktop video");
        if (Recorder.ShouldIsolateDesktopForDisplayChange(true, "\\\\.\\DISPLAY1", primary, [(@"\\.\DISPLAY1", primary), (@"\\.\DISPLAY2", new Rectangle(1920, 0, 1280, 720))]))
            throw new Exception("Resizing non-target display must not isolate desktop video");
        // Target monitor resized or removed must isolate desktop video.
        if (!Recorder.ShouldIsolateDesktopForDisplayChange(true, "\\\\.\\DISPLAY1", primary, [(@"\\.\DISPLAY1", new Rectangle(0, 0, 1280, 720))]))
            throw new Exception("Resizing target display must isolate desktop video");
        if (!Recorder.ShouldIsolateDesktopForDisplayChange(true, "\\\\.\\DISPLAY1", primary, [(@"\\.\DISPLAY2", secondary)]))
            throw new Exception("Unplugging target display must isolate desktop video");
    }

    static void CheckGapMuxPolicy()
    {
        var ok = Recorder.EvaluateMuxEligibility(10.0, 10.5, 0.2, false, false, 0, 0);
        if (!ok.CanMux) throw new Exception("0.3s difference must be mux-eligible");
        var edge = Recorder.EvaluateMuxEligibility(10.0, 10.5, 0.0, false, false, 0, 0);
        if (!edge.CanMux) throw new Exception("Exact 0.5s difference must remain within short-gap threshold");
        var longGap = Recorder.EvaluateMuxEligibility(10.0, 10.55, 0.0, false, false, 0, 0);
        if (longGap.CanMux || longGap.TrackState != "preserved_separate")
            throw new Exception("0.55s difference (>0.5s) must preserve separate raw files without compressing time");
        var droppedAudioGap = Recorder.EvaluateMuxEligibility(10.0, 10.0, 0.0, false, false, 0.8, 0.8);
        if (droppedAudioGap.CanMux || droppedAudioGap.TrackState != "preserved_separate")
            throw new Exception("Audio drop gap >0.5s must preserve separate raw files");
        var interrupted = Recorder.EvaluateMuxEligibility(10.0, 10.0, 0.0, true, false, 0, 0);
        if (interrupted.CanMux) throw new Exception("A clock-discontinuous video must not be auto-merged even with matching durations");
        var audioOnly = Recorder.EvaluateMuxEligibility(null, 12.0, null, true, false, 0, 0);
        if (audioOnly.CanMux || audioOnly.TrackState != "audio_only_preserved")
            throw new Exception("Missing video with valid audio must report audio_only_preserved");
    }

    static void CheckAudioOnlyRecoveryDiscovery(string root)
    {
        string take = Path.Combine(root, "Take-audio-discovery");
        Directory.CreateDirectory(take);
        File.WriteAllText(Path.Combine(take, "report.json"), "{corrupt json");
        File.WriteAllBytes(Path.Combine(take, "microphone.wav"), [1, 2, 3, 4]);
        var found = RecoveryTrack.FindAudioOnly(take).ToArray();
        if (found.Length != 1 || found[0].Name != "camera")
            throw new Exception("FindAudioOnly must discover standalone microphone.wav even with corrupt report.json");
        File.WriteAllBytes(Path.Combine(take, "camera-video.mp4"), [1, 2, 3, 4]);
        if (RecoveryTrack.FindAudioOnly(take).Any())
            throw new Exception("FindAudioOnly must skip tracks that already have raw video (handled by RecoveryTrack.Find)");
    }

    static object CheckAsyncAudioSinkSlowDisk(string root)
    {
        const int rate = 48_000;
        const int alignment = 2; // 1ch 16-bit PCM
        const int packetFrames = 480; // 10ms
        const int packetBytes = packetFrames * alignment;
        string wavPath = Path.Combine(root, "slow-disk-test.wav");

        byte[] format;
        using (var mem = new MemoryStream())
        {
            using var bw = new BinaryWriter(mem);
            bw.Write((ushort)1); bw.Write((ushort)1); bw.Write(rate);
            bw.Write(rate * alignment); bw.Write((ushort)alignment); bw.Write((ushort)16); bw.Write((ushort)0);
            format = mem.ToArray();
        }

        using var writerGate = new ManualResetEventSlim(true);
        using var writerEnteredBlock = new ManualResetEventSlim(false);
        int writesSeen = 0;
        var file = new AudioFile(wavPath, format, alignment);
        // 0.6s buffer budget so blocking writes during 0.8s..3.2s deterministically overflows the queue.
        using var sink = new AsyncAudioSink(file, rate, alignment, floating: false, bits: 16,
            maxBufferedBytes: rate * alignment * 6 / 10,
            beforeWrite: () =>
            {
                int n = Interlocked.Increment(ref writesSeen);
                if (n == 60) // ~0.6s written
                {
                    writerEnteredBlock.Set();
                    writerGate.Wait(TimeSpan.FromSeconds(10));
                }
            });

        var enqueueTimer = Stopwatch.StartNew();
        // Push 0.0s .. 3.5s: tone marker #1 at 0.40s..0.55s, dropped tone at 1.80s..2.20s while disk is blocked.
        for (int p = 0; p < 350; p++)
        {
            long frame = (long)p * packetFrames;
            double sec = frame / (double)rate;
            if (p == 58) writerGate.Reset();
            if (p == 65) writerEnteredBlock.Wait(TimeSpan.FromSeconds(5));
            bool tone = (sec >= 0.40 && sec < 0.55) || (sec >= 1.80 && sec < 2.20);
            byte[] buf = ArrayPool<byte>.Shared.Rent(packetBytes);
            FillPcm16(buf, packetFrames, rate, frame, tone ? 1000.0 : 0.0, tone ? 0.4 : 0.0);
            sink.TryEnqueue(frame, buf, packetBytes, packetFrames, silent: false);
        }
        double producerBlockedMs = enqueueTimer.Elapsed.TotalMilliseconds;
        if (sink.DroppedPackets == 0 || sink.DroppedFrames == 0 || sink.SnapshotGaps().Count == 0)
            throw new Exception("Slow-disk simulation must trigger bounded queue overflow and record exact gap");

        // Unblock disk writer and push 3.5s .. 5.0s with tone marker #2 at 4.20s..4.35s.
        writerGate.Set();
        // Wait briefly for queue to drain below budget before feeding post-stall marker.
        var drainWait = Stopwatch.StartNew();
        while (sink.WrittenFrames < 60 * packetFrames && drainWait.Elapsed.TotalSeconds < 5) Thread.Sleep(10);
        for (int p = 350; p < 500; p++)
        {
            long frame = (long)p * packetFrames;
            double sec = frame / (double)rate;
            bool tone = sec >= 4.20 && sec < 4.35;
            byte[] buf = ArrayPool<byte>.Shared.Rent(packetBytes);
            FillPcm16(buf, packetFrames, rate, frame, tone ? 1000.0 : 0.0, tone ? 0.4 : 0.0);
            while (!sink.TryEnqueue(frame, buf, packetBytes, packetFrames, silent: false))
            {
                Thread.Sleep(5);
                buf = ArrayPool<byte>.Shared.Rent(packetBytes);
                FillPcm16(buf, packetFrames, rate, frame, tone ? 1000.0 : 0.0, tone ? 0.4 : 0.0);
            }
        }
        sink.Complete(rate * 5L, TimeSpan.FromSeconds(10));

        // Verify RF64 WAV content: marker #1 at 0.40s, marker #2 STILL at 4.20s (NOT shifted earlier!).
        byte[] raw = File.ReadAllBytes(wavPath);
        int dataStart = 48 + 8 + format.Length + (format.Length % 2) + 8;
        if (Encoding.ASCII.GetString(raw, dataStart - 8, 4) != "data")
            throw new Exception("RF64 data chunk header not at expected offset");
        int totalSamples = (raw.Length - dataStart) / 2;
        if (totalSamples != rate * 5)
            throw new Exception($"Expected {rate * 5} samples (5.0s), got {totalSamples}");

        var burstStarts = new List<double>();
        bool active = false;
        for (int f = 0; f + packetFrames <= totalSamples; f += packetFrames)
        {
            double sumSq = 0;
            for (int i = 0; i < packetFrames; i++)
            {
                short s = BitConverter.ToInt16(raw, dataStart + (f + i) * 2);
                double v = s / 32768.0;
                sumSq += v * v;
            }
            double rms = Math.Sqrt(sumSq / packetFrames);
            bool detected = rms > 0.1;
            if (detected && !active) burstStarts.Add(f / (double)rate);
            active = detected;
        }
        if (burstStarts.Count < 2)
            throw new Exception($"Expected 2 tone bursts (0.40s and 4.20s), found {burstStarts.Count}: [{string.Join(", ", burstStarts)}]");
        double firstBurst = burstStarts[0];
        double lastBurst = burstStarts[^1];
        if (Math.Abs(firstBurst - 0.40) > 0.025 || Math.Abs(lastBurst - 4.20) > 0.025)
            throw new Exception($"QPC timeline drifted after overflow! first={firstBurst:0.000}s (expected 0.40s), last={lastBurst:0.000}s (expected 4.20s)");

        return new
        {
            producerElapsedMs = Math.Round(producerBlockedMs, 1),
            droppedPackets = sink.DroppedPackets,
            droppedFrames = sink.DroppedFrames,
            gaps = sink.SnapshotGaps(),
            firstBurstSeconds = firstBurst,
            lastBurstSeconds = lastBurst
        };
    }

    static byte[] CreateMono16Format(int rate)
    {
        using var mem = new MemoryStream();
        using var bw = new BinaryWriter(mem);
        bw.Write((ushort)1); bw.Write((ushort)1); bw.Write(rate);
        bw.Write(rate * 2); bw.Write((ushort)2); bw.Write((ushort)16); bw.Write((ushort)0);
        return mem.ToArray();
    }

    static object CheckSilentAndPadBounded(string root)
    {
        const int rate = 48_000;
        const int packetFrames = 480;
        string wavPath = Path.Combine(root, "silent-pad-bounded.wav");
        using var entered = new ManualResetEventSlim(false);
        using var resume = new ManualResetEventSlim(false);
        using var sink = new AsyncAudioSink(new AudioFile(wavPath, CreateMono16Format(rate), 2), rate, 2, false, 16,
            maxBufferedBytes: 9600,
            beforeWrite: () => { entered.Set(); resume.Wait(TimeSpan.FromSeconds(5)); },
            maxBufferedPackets: 32);
        try
        {
            if (!sink.TryEnqueue(0, null, 0, packetFrames, silent: true) || !entered.Wait(2000))
                throw new Exception("Writer never entered stalled silent write");
            int accepted = 0, rejected = 0;
            for (int i = 1; i <= 500; i++)
            {
                if (sink.TryEnqueue(i * packetFrames, null, 0, packetFrames, silent: true)) accepted++;
                else rejected++;
            }
            for (int i = 1; i <= 500; i++) sink.RequestPad((500 + i) * packetFrames);
            if (accepted != 32 || rejected != 468 || sink.BufferedPackets != 32)
                throw new Exception($"Silent packet cap violated: accepted={accepted}, rejected={rejected}, buffered={sink.BufferedPackets}");
        }
        finally { resume.Set(); }
        sink.Complete(1000L * packetFrames, TimeSpan.FromSeconds(5));
        if (sink.WrittenFrames != 1000L * packetFrames)
            throw new Exception($"Coalesced pad/complete wrote {sink.WrittenFrames} frames, expected {1000L * packetFrames}");
        return new { sink.MaxBufferedPackets, sink.DroppedPackets, sink.WrittenFrames };
    }

    static object CheckGapsCappedWithExactAggregates(string root)
    {
        const int rate = 48_000;
        string wavPath = Path.Combine(root, "gaps-capped.wav");
        using var sink = new AsyncAudioSink(new AudioFile(wavPath, CreateMono16Format(rate), 2), rate, 2, false, 16);
        // Space starts by 2s so the 1.2s post-cap gap cannot overlap its successor.
        for (int i = 0; i < 80; i++)
        {
            long start = i * 2L * rate;
            long length = i == 75 ? (long)(rate * 1.2) : rate / 10; // 1.2s gap beyond MaxGapDetails (64)
            sink.RecordDiscontinuity(start, start + length, "buffer_overflow");
        }
        sink.Complete(rate, TimeSpan.FromSeconds(5));
        var details = sink.SnapshotGaps();
        if (details.Count != AsyncAudioSink.MaxGapDetails)
            throw new Exception($"Expected capped gap detail length {AsyncAudioSink.MaxGapDetails}, got {details.Count}");
        if (!sink.GapsTruncated || sink.TotalGapCount != 80)
            throw new Exception($"Expected GapsTruncated=true and TotalGapCount=80, got truncated={sink.GapsTruncated}, count={sink.TotalGapCount}");
        if (sink.MaxGapSeconds < 1.19)
            throw new Exception($"MaxGapSeconds lost post-cap maximum: got {sink.MaxGapSeconds:0.000}s, expected >= 1.200s");
        return new { detailCount = details.Count, sink.TotalGapCount, sink.MaxGapSeconds, sink.GapsTruncated };
    }

    static async Task<object> CheckCompleteTimeoutHoldsLeaseAsync(string tools, string root)
    {
        const int rate = 48_000;
        string takeRoot = Path.Combine(root, "lease-timeout-root");
        string take = Path.Combine(takeRoot, "Take-stalled-writer");
        Directory.CreateDirectory(take);
        string wavPath = Path.Combine(take, "microphone.wav");
        string lockPath = Path.Combine(take, ".recording.lock");
        var lease = new FileStream(lockPath, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None);

        using var entered = new ManualResetEventSlim(false);
        using var resume = new ManualResetEventSlim(false);
        var sink = new AsyncAudioSink(new AudioFile(wavPath, CreateMono16Format(rate), 2), rate, 2, false, 16,
            beforeWrite: () => { entered.Set(); resume.Wait(TimeSpan.FromSeconds(10)); });
        Task? leaseReleaseTask = null;
        try
        {
            byte[] buf = ArrayPool<byte>.Shared.Rent(960);
            FillPcm16(buf, 480, rate, 0, 440, 0.2);
            if (!sink.TryEnqueue(0, buf, 960, 480, silent: false) || !entered.Wait(2000))
                throw new Exception("Writer never entered stalled write for lease check");

            bool timedOut = false;
            try { sink.Complete(480, TimeSpan.FromMilliseconds(150)); }
            catch (TimeoutException) { timedOut = true; }
            if (!timedOut) throw new Exception("Complete did not time out while writer was blocked");
            if (!sink.IsRunning || sink.Completion.IsCompleted)
                throw new Exception("Sink reported completion while writer thread was still blocked");

            // Dispose on timeout must NOT close handles early or pretend writer exited.
            sink.Dispose();
            if (!sink.IsRunning || sink.Completion.IsCompleted)
                throw new Exception("Dispose after Complete timeout must keep Completion pending until real exit");

            // Hold Take lease until sink.Completion actually finishes (same mechanism as Recorder.ReleaseLeaseAfterCleanup).
            leaseReleaseTask = Recorder.ReleaseCleanupLeaseAsync(lease, [sink.Completion]);

            // While writer is still stalled, lock must remain exclusively held and recovery must skip the Take.
            bool lockStillHeld = false;
            try { using var probe = new FileStream(lockPath, FileMode.Open, FileAccess.ReadWrite, FileShare.None); }
            catch (IOException) { lockStillHeld = true; }
            if (!lockStillHeld) throw new Exception("Take .recording.lock was released while audio writer was still active");

            if (File.Exists(Path.Combine(tools, "ffprobe.exe")))
            {
                var skipped = await new Recorder(tools).RecoverUnfinishedAsync(takeRoot);
                if (skipped.Length != 0) throw new Exception("Recovery ran against a Take whose audio writer had not exited");
            }

            // Now let the writer finish; Completion and lease release must follow promptly.
            resume.Set();
            await sink.Completion.WaitAsync(TimeSpan.FromSeconds(5));
            await leaseReleaseTask.WaitAsync(TimeSpan.FromSeconds(5));

            // Lock must now be acquirable and WAV cleanly closed.
            using (var reopened = new FileStream(lockPath, FileMode.Open, FileAccess.ReadWrite, FileShare.None)) { }
            return new { timedOut, lockHeldDuringStall = lockStillHeld, releasedAfterExit = true };
        }
        finally
        {
            resume.Set();
            if (leaseReleaseTask != null) { try { await leaseReleaseTask.WaitAsync(TimeSpan.FromSeconds(5)); } catch { } }
            else lease.Dispose();
        }
    }

    static void FillPcm16(byte[] buffer, int frames, int rate, long startFrame, double freq, double amplitude)
    {
        if (amplitude <= 0)
        {
            Array.Clear(buffer, 0, frames * 2);
            return;
        }
        for (int i = 0; i < frames; i++)
        {
            short value = (short)(Math.Sin((startFrame + i) * 2 * Math.PI * freq / rate) * 32767 * amplitude);
            buffer[i * 2] = (byte)value;
            buffer[i * 2 + 1] = (byte)(value >> 8);
        }
    }

    static async Task<object> CheckMemoryPressureAndPreviewControlIsolationAsync(string tools, string root)
    {
        var rec = new Recorder(tools) { SkipEncoderProbeForTest = true };
        string takeRoot = Path.Combine(root, "pressure-and-preview");
        await rec.StartAsync(takeRoot, new Rectangle(0, 0, 1280, 720), "", mode: "camera");
        try
        {
            await Task.Delay(1200);
            // Inject <512 MiB Elevated memory pressure: preview must turn off, recording MUST NOT stop.
            ResourceBudget.SamplerOverrideForTest = () => ResourceBudget.Evaluate(400UL * 1024 * 1024, 2UL * 1024 * 1024 * 1024, 82);
            string? fatal = await rec.CheckHealthAsync();
            if (fatal != null || rec.Completion != null)
                throw new Exception("Elevated memory pressure (<512 MiB) must NOT stop recording");
            if (!rec.PreviewForcedOff || !rec.IsDegraded || !rec.HasActiveVideo || !rec.HasActiveAudio)
                throw new Exception("Elevated memory pressure must force preview off while keeping video + audio active");
            ResourceBudget.SamplerOverrideForTest = null;

            // Inject preview control failure: must isolate preview control without stopping recording.
            rec.SendInputOverrideForTest = _ => throw new TimeoutException("injected cselect@preview timeout");
            rec.PreviewEnabled = false;
            try { await rec.UpdatePreviewGateAsync(); }
            finally { rec.SendInputOverrideForTest = null; } // Never intercept the encoder's normal quit command.
            // Even when already forced off, verify direct failure path when state flips:
            var rec2 = new Recorder(tools) { SkipEncoderProbeForTest = true };
            await rec2.StartAsync(takeRoot, new Rectangle(0, 0, 1280, 720), "", mode: "camera");
            try
            {
                await Task.Delay(800);
                rec2.SendInputOverrideForTest = _ => throw new TimeoutException("injected cselect@preview timeout");
                rec2.PreviewEnabled = false;
                await rec2.UpdatePreviewGateAsync();
                if (rec2.PreviewControlErrors < 1 || !rec2.PreviewForcedOff || rec2.Completion != null || !rec2.HasActiveVideo)
                    throw new Exception("Preview control timeout must disable preview without stopping recording");
                rec2.SendInputOverrideForTest = null;
                await Task.Delay(800);
                string output2 = await rec2.StopAsync();
                if (!File.Exists(output2) || !output2.EndsWith("camera.mp4", StringComparison.OrdinalIgnoreCase))
                    throw new Exception("Recording after preview control failure did not finalize camera.mp4 cleanly");
            }
            finally
            {
                rec2.SendInputOverrideForTest = null;
                if (rec2.Completion == null) try { await rec2.StopAsync(); } catch { }
            }

            await Task.Delay(1000);
            string output = await rec.StopAsync();
            if (!File.Exists(output) || !output.EndsWith("camera.mp4", StringComparison.OrdinalIgnoreCase))
                throw new Exception("Recording after memory-pressure preview degradation did not finalize camera.mp4 cleanly");
            return new { output, rec.PreviewForcedOff, rec.MemoryPressureEvents };
        }
        finally
        {
            ResourceBudget.SamplerOverrideForTest = null;
            rec.SendInputOverrideForTest = null;
            if (rec.Completion == null) try { await rec.StopAsync(); } catch { }
        }
    }

    static async Task<object> CheckWallclockJumpIsolatesVideoKeepsAudioAsync(string tools, string root)
    {
        var rec = new Recorder(tools) { SkipEncoderProbeForTest = true };
        string takeRoot = Path.Combine(root, "wallclock-jump");
        await rec.StartAsync(takeRoot, new Rectangle(0, 0, 1280, 720), "", mode: "camera");
        try
        {
            await Task.Delay(1500);
            // Inject >250ms wallclock jump: must isolate video track ONLY and keep QPC audio recording!
            rec.ClockOffsetDriftForTest = 0.8;
            string? fatal = await rec.CheckHealthAsync();
            if (fatal != null || rec.Completion != null)
                throw new Exception("Wallclock jump must NOT stop QPC audio track");
            if (!rec.VideoIsolated || !rec.HasActiveAudio)
                throw new Exception("Wallclock jump must isolate affected video track while keeping audio active");

            long framesBefore = rec.AudioWrittenFrames;
            await Task.Delay(2000);
            long framesAfter = rec.AudioWrittenFrames;
            if (framesAfter <= framesBefore)
                throw new Exception("QPC audio stopped advancing after wallclock video isolation");

            await rec.StopAsync();
            string rawVideo = Path.Combine(rec.Folder!, "camera-video.mp4");
            string rawAudio = Path.Combine(rec.Folder!, "microphone.wav");
            if (!File.Exists(rawVideo) || !File.Exists(rawAudio))
                throw new Exception("Wallclock isolation lost raw video or audio files");
            if (File.Exists(Path.Combine(rec.Folder!, "camera.mp4")))
                throw new Exception("Long-gap wallclock take must preserve separate originals instead of muxing truncated video");

            double videoDuration = await ProbeDurationAsync(rec, rawVideo);
            double audioDuration = await ProbeDurationAsync(rec, rawAudio);
            if (audioDuration <= videoDuration + 0.5)
                throw new Exception($"Audio must outlast wallclock-isolated video by >0.5s: audio={audioDuration:0.000}, video={videoDuration:0.000}");

            return new { folder = rec.Folder, videoDuration, audioDuration, rec.TrackState };
        }
        finally
        {
            if (rec.Completion == null) try { await rec.StopAsync(); } catch { }
        }
    }

    static async Task<object> CheckMeetingAsync(string tools, string root, string scenario)
    {
        bool meeting = scenario.StartsWith("meeting", StringComparison.Ordinal);
        bool system = scenario != "meeting_no_system", busy = scenario is "camera_busy" or "camera_missing" or "camera_skip", release = scenario == "camera_release";
        var options = new RecordingOptions { Mode = meeting ? "meeting" : "both", SystemAudio = system };
        if (options.IncludesCamera == meeting || !options.IncludesDesktop || !options.IncludesMicrophone)
            throw new Exception("Incorrect meeting mode source routing");
        var rec = new Recorder(tools) { SyntheticDesktopForTest = true, SkipEncoderProbeForTest = true, RejectCameraForTest = scenario == "camera_busy" };
        // An invalid selected camera would fail immediately if meeting mode attempted to resolve it.
        if (scenario == "camera_skip") rec.CameraDelayForTest = Task.Delay(30_000);
        var startup = rec.StartAsync(Path.Combine(root, scenario), new Rectangle(0, 0, 1280, 720), "", systemAudio: system,
            mode: options.Mode, cameraId: meeting || scenario == "camera_missing" ? "must-not-open-this-camera" : "");
        if (scenario == "camera_skip")
        {
            var waiting = Stopwatch.StartNew();
            while (rec.CameraTrackRecorder?.CanSkipCamera != true && waiting.Elapsed.TotalSeconds < 5) await Task.Delay(25);
            rec.CameraTrackRecorder?.SkipCameraStartup();
        }
        await startup.WaitAsync(TimeSpan.FromSeconds(15));
        try
        {
            var mic = rec.CameraTrackRecorder ?? throw new Exception("Missing microphone writer");
            if (release)
            {
                if (rec.CameraEncoder == null) throw new Exception("Missing camera before release");
                await Task.Delay(1500);
                await Task.WhenAll(mic.ReleaseCameraAsync(), mic.ReleaseCameraAsync());
            }
            if (rec.CameraEncoder != null || !rec.HasActiveVideo || !mic.HasActiveAudio || rec.HasActiveAudio != system ||
                rec.CameraReleasedByUser != release || mic.VideoIsolated == meeting || rec.IsDegraded == meeting)
                throw new Exception("Camera activity or track routing mismatch: " + scenario);
            long before = mic.AudioWrittenFrames;
            await Task.Delay(2000);
            if (await rec.CheckHealthAsync() != null || mic.AudioWrittenFrames <= before || !rec.HasActiveVideo)
                throw new Exception("Desktop or speech did not continue");
            await rec.StopAsync();
            string FileAt(string name) => Path.Combine(rec.Folder!, name);
            using var report = JsonDocument.Parse(File.ReadAllText(FileAt("report.json")));
            var data = report.RootElement;
            string expected = busy ? "needs_review" : "finalized_unverified";
            if (data.GetProperty("microphoneOffsetFromDesktopSeconds").ValueKind != JsonValueKind.Number ||
                data.GetProperty("state").GetString() != expected || data.GetProperty("mode").GetString() != options.Mode ||
                data.GetProperty("cameraReleasedByUser").GetBoolean() != release ||
                (meeting && data.GetProperty("camera").ValueKind != JsonValueKind.Null) ||
                File.Exists(FileAt("camera-video.mp4")) != release || File.Exists(FileAt("camera.mp4")) ||
                File.Exists(FileAt("system-audio.wav")) != system)
                throw new Exception($"Incorrect {scenario} files or report: {rec.Failure}");
            foreach (string name in new[] { "desktop.mp4", "microphone.wav", "camera-video.mp4" })
            {
                if (!release && name == "camera-video.mp4") continue;
                var check = await rec.RunAsync("ffmpeg.exe", ["-v", "error", "-xerror", "-i", FileAt(name), "-f", "null", "NUL"], TimeSpan.FromSeconds(30));
                if (check.Code != 0) throw new Exception(name + " decode failed: " + check.Error);
            }
            var desktop = await rec.ProbeAsync(FileAt("desktop.mp4"));
            if (desktop.GetProperty("streams").EnumerateArray().Any(s => s.GetProperty("codec_type").GetString() == "audio") != system)
                throw new Exception("System sound preference ignored");
            double video = await ProbeDurationAsync(rec, FileAt("desktop.mp4"));
            double speech = await ProbeDurationAsync(rec, FileAt("microphone.wav"));
            double portrait = release ? await ProbeDurationAsync(rec, FileAt("camera-video.mp4")) : 0;
            if (speech < 1.7 || video < 1.7 || (release && speech - portrait < 1.0))
                throw new Exception("Speech or desktop truncated after release");
            if (!busy && (RecoveryTrack.FindAudioOnly(rec.Folder!).Any() || RecoveryTrack.Find(rec.Folder!).Any()))
                throw new Exception("Completed meeting or released portrait incorrectly offered for recovery");
            return new { state = expected, video, speech, portrait, system };
        }
        finally { if (rec.Completion == null) await rec.StopAsync(); }
    }

    static async Task<object> CheckDualTrackCameraKillIndependentFinalizationAsync(string tools, string root)
    {
        var rec = new Recorder(tools) { SyntheticDesktopForTest = true, SkipEncoderProbeForTest = true };
        string takeRoot = Path.Combine(root, "dual-camera-kill");
        await rec.StartAsync(takeRoot, new Rectangle(0, 0, 1280, 720), "", systemAudio: true, mode: "both");
        try
        {
            await Task.Delay(2000);
            var cam = rec.CameraTrackRecorder ?? throw new Exception("Missing camera child recorder in both mode");
            rec.CameraEncoder!.Kill(entireProcessTree: true);

            var wait = Stopwatch.StartNew();
            while (!cam.VideoIsolated && wait.Elapsed.TotalSeconds < 8)
            {
                await rec.CheckHealthAsync();
                await Task.Delay(100);
            }
            if (!cam.VideoIsolated) throw new Exception("Killed camera video encoder was not isolated");
            if (rec.Completion != null || rec.VideoIsolated || !rec.HasActiveVideo || !rec.HasActiveAudio || !cam.HasActiveAudio)
                throw new Exception("Killing camera video encoder must keep desktop video, desktop audio, and camera microphone recording");

            long micBefore = cam.AudioWrittenFrames;
            long sysBefore = rec.AudioWrittenFrames;
            await Task.Delay(2000);
            if (cam.AudioWrittenFrames <= micBefore || rec.AudioWrittenFrames <= sysBefore)
                throw new Exception("Remaining audio tracks did not continue recording after camera encoder kill");

            string output = await rec.StopAsync();
            string desktopMp4 = Path.Combine(rec.Folder!, "desktop.mp4");
            string cameraMp4 = Path.Combine(rec.Folder!, "camera.mp4");
            string cameraVideo = Path.Combine(rec.Folder!, "camera-video.mp4");
            string micWav = Path.Combine(rec.Folder!, "microphone.wav");
            if (!File.Exists(desktopMp4))
                throw new Exception("Independent dual-track finalization failed to produce healthy desktop.mp4");
            if (File.Exists(cameraMp4))
                throw new Exception("Long-gap camera track must preserve separate camera-video.mp4 and microphone.wav");
            if (!File.Exists(cameraVideo) || !File.Exists(micWav))
                throw new Exception("Camera raw tracks were not preserved after isolation");

            var decode = await rec.RunAsync("ffmpeg.exe", ["-v", "error", "-xerror", "-i", desktopMp4, "-f", "null", "NUL"], TimeSpan.FromSeconds(30));
            if (decode.Code != 0) throw new Exception("Independently finalized desktop.mp4 failed decode: " + decode.Error);

            double desktopDuration = await ProbeDurationAsync(rec, desktopMp4);
            double camVideoDuration = await ProbeDurationAsync(rec, cameraVideo);
            double micDuration = await ProbeDurationAsync(rec, micWav);
            if (micDuration <= camVideoDuration + 0.5)
                throw new Exception($"Microphone did not outlast killed camera video: mic={micDuration:0.000}, camVideo={camVideoDuration:0.000}");

            using var reportDoc = JsonDocument.Parse(File.ReadAllText(Path.Combine(rec.Folder!, "report.json")));
            if (reportDoc.RootElement.GetProperty("state").GetString() != "needs_review")
                throw new Exception("Report state must be needs_review when camera track was isolated");

            return new { output, desktopDuration, camVideoDuration, micDuration, desktopState = rec.TrackState, cameraState = cam.TrackState };
        }
        finally
        {
            if (rec.Completion == null) try { await rec.StopAsync(); } catch { }
        }
    }

    static async Task<object> CheckAudioOnlyCorruptReportRecoveryAsync(string tools, string root)
    {
        string recoveryRoot = Path.Combine(root, "audio-only-recovery");
        string take = Path.Combine(recoveryRoot, "Take-audio-only");
        Directory.CreateDirectory(take);
        // Generate a real 1-second RF64 WAV file + corrupt report.json with NO video.
        byte[] format;
        using (var mem = new MemoryStream())
        {
            using var bw = new BinaryWriter(mem);
            bw.Write((ushort)1); bw.Write((ushort)1); bw.Write(48000);
            bw.Write(96000); bw.Write((ushort)2); bw.Write((ushort)16); bw.Write((ushort)0);
            format = mem.ToArray();
        }
        string wav = Path.Combine(take, "microphone.wav");
        using (var af = new AudioFile(wav, format, 2))
        {
            byte[] buf = new byte[960];
            FillPcm16(buf, 480, 48000, 0, 440, 0.2);
            for (int i = 0; i < 100; i++) af.AppendAt(i * 480L, buf, 480);
        }
        File.WriteAllText(Path.Combine(take, "report.json"), "{broken json");
        string beforeHash = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(File.ReadAllBytes(wav)));

        var recovered = await new Recorder(tools).RecoverUnfinishedAsync(recoveryRoot);
        if (recovered.Length != 1 || !recovered[0].EndsWith("microphone.wav", StringComparison.OrdinalIgnoreCase))
            throw new Exception("Audio-only recovery must preserve a valid copy of microphone.wav");
        string afterHash = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(File.ReadAllBytes(wav)));
        if (beforeHash != afterHash) throw new Exception("Audio-only recovery modified the original WAV file");
        return new { recoveredCopy = recovered[0], originalHashUnchanged = true };
    }

    static async Task<double> ProbeDurationAsync(Recorder recorder, string path)
    {
        var info = await recorder.ProbeAsync(path);
        return double.Parse(info.GetProperty("format").GetProperty("duration").GetString()!, CultureInfo.InvariantCulture);
    }
}
