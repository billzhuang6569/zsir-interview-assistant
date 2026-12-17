using System.Collections.Concurrent;
using System.Diagnostics;
using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading.Channels;

namespace ZSirCapture;

internal sealed record MuxDecision(bool CanMux, string TrackState, string? Reason);

internal sealed class Recorder
{
    internal const double ShortGapLimitSeconds = 0.5;
    static readonly ConcurrentDictionary<string, bool> PreviewGateCache = new(StringComparer.OrdinalIgnoreCase);
    static readonly JsonSerializerOptions ReportJsonOptions = new() {
        Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping, WriteIndented = true
    };
    bool cameraTrack;
    bool MicrophoneOnly => mode == "microphone";
    internal bool RejectCameraForTest;
    internal Task? CameraDelayForTest;
    readonly CancellationTokenSource skipCamera = new();
    volatile bool startingVideo;
    internal bool CanSkipCamera => Bridge == null && startingVideo && cameraTrack && !MicrophoneOnly && HasActiveAudio && !videoIsolated && !skipCamera.IsCancellationRequested;
    internal void SkipCameraStartup()
    {
        if (!CanSkipCamera) return;
        skipCamera.Cancel();
        if (cameraInput != null) cameraStopTask = cameraInput.StopAsync();
    }
    string cameraId = "";
    internal const string ReleaseNotice = "已停止本次人像录制，其余轨道继续";
    bool cameraReleasedByUser;
    internal bool CameraReleasedByUser => cameraTrack ? cameraReleasedByUser : cameraRecorder?.cameraReleasedByUser == true;
    internal Task ReleaseCameraAsync()
    {
        lock (stopGate)
        {
            if (!cameraTrack || stopping || videoIsolated || !HasActiveVideo) return videoIsolateTask ?? Task.CompletedTask;
            cameraReleasedByUser = true;
            return IsolateVideoAsync(ReleaseNotice);
        }
    }
    internal float MicrophonePeak => cameraTrack ? audio.Peak : cameraRecorder?.audio.Peak ?? 0;
    internal bool CameraReleasePending => cameraStopTask?.IsCompleted == false;
    string mode = "desktop";
    string microphoneId = "";
    CameraDevice? cameraDevice;
    CameraFormat? cameraFormat;
    Recorder? cameraRecorder;
    SharedCameraInput? cameraInput;
    internal HdCameraBridge? Bridge;
    CameraFramePipe? bridgePipe;
    Task? StopCamera() => bridgePipe == null ? cameraInput?.StopAsync() : Bridge!.Detach(bridgePipe);
    Task? cameraStopTask;
    Task? quitTask, inputsStopTask, videoIsolateTask;
    double? stopRequestedUnix, quitSentUnix, encoderExitedUnix;
    Task? cameraStartTask;
    bool sharedFolder;
    string Track => cameraTrack ? "camera" : "desktop";
    string AudioFileName => cameraTrack ? "microphone.wav" : "system-audio.wav";
    internal Action<byte[]>? CameraPreview;
    internal bool SyntheticDesktopForTest;
    internal bool SkipEncoderProbeForTest;
    internal double ClockOffsetDriftForTest;
    internal Func<string, Task>? SendInputOverrideForTest;
    bool stealthInCapture = true;
    readonly string tools;
    readonly Loopback audio = new();
    readonly TaskCompletionSource videoReady = new(TaskCreationOptions.RunContinuationsAsynchronously);
    Process? process;
    Task? previewTask;
    Task? processExitTask;
    Task? copyTask;
    Task? finalizerExitTask;
    object? finalizationPolicy;
    internal bool CleanupPending => cameraRecorder?.CleanupPending == true || stopping && (audio.IsActive || new[] { cameraStopTask, quitTask, inputsStopTask, videoIsolateTask, processExitTask, previewTask, logTask, copyTask, finalizerExitTask }.Any(task => task != null && !task.IsCompleted));
    StreamWriter? log;
    readonly Channel<string> logLines = Channel.CreateBounded<string>(new BoundedChannelOptions(256) { SingleReader = true, FullMode = BoundedChannelFullMode.Wait });
    Task? logTask;
    long droppedLogLines;
    FileStream? lease;
    double? videoStartUnix;
    double recordingStartQpc;
    long lastSoundFrame;
    double lastSoundProgress;
    bool soundStalled;
    double stoppedSeconds;
    long videoSecondsBits;
    double clockOffset;
    volatile bool stopping;
    volatile bool videoIsolated;
    string? videoIsolationReason;
    double? videoIsolatedUnix;
    volatile bool audioIsolated;
    string? audioIsolationReason;
    double? audioIsolatedUnix;
    volatile bool previewForcedOff;
    string? previewDegradedReason;
    MemoryPressureLevel memoryPressure = MemoryPressureLevel.Normal;
    long memoryPressureEvents;
    long previewControlErrors;
    string trackState = "preparing";
    string? trackOutput;
    readonly object warningGate = new();
    string? activeWarning;
    readonly List<string> warningHistory = [];
    Task<string>? stopTask;
    readonly object stopGate = new();
    readonly object processGate = new();
    long startupCommitBudget;
    internal Task<string>? Completion { get { lock (stopGate) return stopTask; } }
    CancellationTokenSource? watchdogCancellation;
    Task? watchdogTask;
    long writtenFrames;
    long previewFrames;
    internal long PreviewFrames => Interlocked.Read(ref previewFrames);
    long duplicatedFrames;
    long droppedFrames;
    long lastProgress = Stopwatch.GetTimestamp();
    string outputProfile = "native";
    (int Width, int Height) outputSize;
    readonly int encoderThreads = Math.Clamp(Environment.ProcessorCount / 2, 1, 4);
    bool systemAudio = true;
    string quality = "standard";
    int targetVideoBitRate;
    Rectangle captureBounds;
    public Rectangle CaptureBounds => captureBounds;
    public string? Folder { get; private set; }
    public string? Failure { get; private set; }
    public float Peak => Math.Max(audio.Peak, cameraRecorder?.Peak ?? 0);
    public long AudioPackets => audio.Packets;
    public long AudioWrittenFrames => audio.WrittenFrames;
    public long AudioDroppedFrames => audio.DroppedFrames;
    public int AudioDiscontinuities => audio.Discontinuities;
    public bool VideoIsolated => videoIsolated;
    public bool AudioIsolated => audioIsolated;
    public bool PreviewForcedOff => previewForcedOff;
    public long PreviewControlErrors => Interlocked.Read(ref previewControlErrors);
    public long MemoryPressureEvents => Interlocked.Read(ref memoryPressureEvents);
    public string TrackState => trackState;
    public bool HasActiveVideo => !stopping && !videoIsolated && process != null;
    public bool HasActiveAudio => !stopping && systemAudio && !audioIsolated && audio.IsActive && audio.Failure == null;
    public bool HasAnyEffectiveTrack => HasActiveVideo || (HasActiveAudio && !soundStalled) || (cameraRecorder?.HasAnyEffectiveTrack == true);
    public bool IsDegraded => soundStalled || previewForcedOff || videoIsolated || audioIsolated || memoryPressure != MemoryPressureLevel.Normal || audio.DroppedPackets > 0 || (cameraRecorder?.IsDegraded == true);
    public string? ActiveWarning
    {
        get
        {
            string? own;
            lock (warningGate) own = activeWarning;
            string? child = cameraRecorder?.ActiveWarning;
            if (own == null) return child;
            if (child == null || child == own) return own;
            return own + "；" + child;
        }
    }
    public double Seconds
    {
        get
        {
            if (stopping && stoppedSeconds > 0) return stoppedSeconds;
            double videoSecs = BitConverter.Int64BitsToDouble(Interlocked.Read(ref videoSecondsBits));
            if (recordingStartQpc == 0) return videoSecs;
            if (videoIsolated) return Math.Max(videoSecs, Math.Max(0, Clock.Qpc - recordingStartQpc));
            return videoSecs > 0 ? videoSecs : Math.Max(0, Clock.Qpc - recordingStartQpc);
        }
    }
    volatile bool previewEnabled = true;
    bool previewGateSupported;
    int previewGateState = -1;
    readonly SemaphoreSlim inputGate = new(1, 1);
    string captureBackend = "gdigrab";
    string captureProbe = "not probed";
    string cameraError = "";
    string encoder = "libx264";
    string encoderProbe = "not probed";
    public bool PreviewEnabled { get => previewEnabled; set { previewEnabled = value; if (cameraRecorder != null) cameraRecorder.PreviewEnabled = value; } }
    public Action<byte[]>? Preview;
    public string DeviceName => audio.DeviceName;
    internal Process? Encoder => process;
    internal Process? CameraEncoder => cameraTrack ? process : cameraRecorder?.process;
    internal Recorder? CameraTrackRecorder => cameraTrack ? this : cameraRecorder;
    public Recorder(string toolsDirectory) { tools = toolsDirectory; }

    public async Task StartAsync(string root, Rectangle bounds, string audioDevice, string quality = "standard", bool systemAudio = true, string outputProfile = "native", bool stealthInCapture = true,
        string mode = "desktop", string cameraId = "", string microphoneId = "")
    {
        if (mode is not ("desktop" or "camera" or "both" or "meeting")) throw new ArgumentException("无效的录制机位", nameof(mode));
        if (Folder != null) throw new InvalidOperationException("每个录制实例只能使用一次");
        this.mode = mode; this.microphoneId = microphoneId; this.cameraId = cameraId;
        // A missing sole video source must still be reported before creating a take.
        // For dual capture, enumeration is part of starting the optional video, after the mic.
        if (mode == "camera") cameraDevice = Bridge?.Device ?? await CameraDevices.ResolveAsync(tools, cameraId);
        if (mode is "camera" or "both" or "meeting")
        {
            if (!CameraDevices.Fake)
            {
                CapturePrivacy.Check("microphone");
                var microphones = CoreAudio.Devices(1);
                if (microphones.Count == 1) throw new InvalidOperationException("未检测到麦克风，请连接麦克风后点击重新检测");
                if (microphoneId.Length != 0 && !microphones.Any(d => d.Id == microphoneId))
                    throw new InvalidOperationException("所选麦克风已断开，请连接原麦克风或在设置中重新选择");
            }
        }
        cameraTrack = mode == "camera";
        await StartTrackAsync(root, bounds, audioDevice, quality, cameraTrack || systemAudio, outputProfile, stealthInCapture);
    }

    async Task StartTrackAsync(string root, Rectangle bounds, string audioDevice, string quality, bool systemAudio, string outputProfile, bool stealthInCapture, string? takeFolder = null)
    {
        this.stealthInCapture = stealthInCapture;
        this.quality = quality; this.systemAudio = systemAudio; captureBounds = bounds;
        this.outputProfile = outputProfile;
        // Reserve up to 1080p without opening a separate camera probe session.
        outputSize = cameraTrack ? (1920, 1080) : RecordingOptions.OutputSize(outputProfile, bounds.Width, bounds.Height);
        targetVideoBitRate = cameraTrack ? RecordingOptions.CameraBitRate(quality) : RecordingOptions.BitRate(quality, outputSize.Width, outputSize.Height);
        startupCommitBudget = ResourceBudget.EstimateStartup(cameraTrack ? outputSize.Width : bounds.Width, cameraTrack ? outputSize.Height : bounds.Height, outputSize.Width, outputSize.Height, encoderThreads);
        if (mode == "both") startupCommitBudget += ResourceBudget.EstimateStartup(1920, 1080, 1920, 1080, encoderThreads) - ResourceBudget.SafetyFloor;
        if (cameraTrack || mode == "both") startupCommitBudget += ResourceBudget.CameraInputBuffer;
        if (takeFolder == null) ResourceBudget.Check(startupCommitBudget);
        if (Folder != null) throw new InvalidOperationException("每个录制实例只能使用一次");
        foreach (string tool in new[] { "ffmpeg.exe", "ffprobe.exe" })
            if (!File.Exists(Path.Combine(tools, tool))) throw new FileNotFoundException("录制组件缺失，请重新下载完整安装包并完整解压后打开；不要只复制 EXE。已有录制素材不会受影响", tool);
        Directory.CreateDirectory(root);
        if (takeFolder == null) CheckSpace(root, mode == "both" ? 12_000_000_000 : 10_000_000_000);
        Folder = takeFolder ?? Path.Combine(root, "Take-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + "-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(Folder);
        sharedFolder = takeFolder != null;
        if (!sharedFolder) lease = new(Path.Combine(Folder, ".recording.lock"), FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None);
        try
        {
            previewGateSupported = sharedFolder || await CheckPreviewGateAsync();
            if (!previewGateSupported) throw new InvalidOperationException("录制组件缺少按需预览能力，请使用 0.4.0 配套工具包");
            if (!cameraTrack)
            {
                if (SyntheticDesktopForTest)
                {
                    captureBackend = "lavfi-synthetic";
                    captureProbe = "synthetic desktop test source";
                }
                else await ProbeCaptureAsync(bounds);
                if (!SkipEncoderProbeForTest) await ProbeEncoderAsync();
                else encoderProbe = "bounded libx264 (probe skipped for test)";
            }
            else
            {
                captureBackend = Bridge != null ? "mediaframe-hd-bridge" : CameraDevices.Fake ? "lavfi" : "mediaframe-shared-readonly";
            }
            clockOffset = Clock.Unix - Clock.Qpc;
            if (mode == "meeting")
            {
                // Reuse the microphone writer and its cleanup/lease, without any camera or video setup.
                cameraRecorder = new Recorder(tools) { cameraTrack = true, mode = "microphone", microphoneId = microphoneId,
                    Folder = Folder, sharedFolder = true, captureBackend = "none", stealthInCapture = stealthInCapture };
                cameraStartTask = cameraRecorder.StartMicrophoneOnlyAsync(SyntheticDesktopForTest);
            }
            if (mode == "both")
            {
                cameraRecorder = new Recorder(tools) { cameraTrack = true, mode = "camera", microphoneId = microphoneId,
                    Bridge = Bridge, cameraId = cameraId, PreviewEnabled = PreviewEnabled,
                    SkipEncoderProbeForTest = SkipEncoderProbeForTest, RejectCameraForTest = RejectCameraForTest, CameraDelayForTest = CameraDelayForTest,
                    Preview = bytes => CameraPreview?.Invoke(bytes) };
                cameraStartTask = cameraRecorder.StartTrackAsync(root, bounds, "", quality, true, outputProfile, stealthInCapture, Folder);
            }
            Report("preparing");
            bool useSyntheticAudio = (cameraTrack && CameraDevices.Fake) || (!cameraTrack && SyntheticDesktopForTest);
            if (systemAudio) await audio.StartAsync(Path.Combine(Folder, AudioFileName), cameraTrack ? microphoneId : audioDevice, cameraTrack, useSyntheticAudio).WaitAsync(TimeSpan.FromSeconds(10));
            startingVideo = true;
            try { await StartVideoAsync(bounds); }
            catch (Exception ex) when ((!cameraTrack || Bridge == null) && (HasActiveAudio || cameraRecorder != null) && ex is not OutOfMemoryException)
            {
                // The user has already selected and started this sound source.
                // Do not throw away their audio if the shared reader cannot start.
                string reason = (cameraTrack ? "摄像头未启动，话筒继续录制" : "桌面未启动，保留其余轨道") + "：" + ex.Message;
                await IsolateVideoAsync(skipCamera.IsCancellationRequested ? "已跳过人像，话筒另存 WAV" : reason);
            }
            finally { startingVideo = false; }
            recordingStartQpc = lastSoundProgress = Clock.Qpc;
            if (!videoIsolated) trackState = "recording";
            if (cameraStartTask != null && cameraRecorder != null)
            {
                try { await cameraStartTask; cameraDevice = cameraRecorder.cameraDevice; cameraFormat = cameraRecorder.cameraFormat; }
                catch (Exception ex) when (Bridge == null && (HasActiveVideo || HasActiveAudio) && ex is not OutOfMemoryException)
                {
                    cameraRecorder.videoIsolated = cameraRecorder.audioIsolated = true;
                    cameraRecorder.Failure ??= ex.Message;
                    SetWarning((mode == "meeting" ? "话筒未能启动，其余轨道继续：" : "人物机位未能启动，其余轨道继续：") + ex.Message);
                }
            }
            if (!sharedFolder)
            {
                if (!HasAnyEffectiveTrack) throw new IOException(ActiveWarning ?? "没有可用的录制轨道");
                watchdogCancellation = new();
                watchdogTask = Task.Run(() => WatchHealthAsync(watchdogCancellation.Token));
            }
            Report(IsDegraded ? "degraded" : "recording", new { bounds, audio.Rate, audio.Channels, videoStartUnix, audioStartUnix = audio.OriginUnix });
        }
        catch (Exception ex)
        {
            Failure ??= ex.Message;
            trackState = "start_failed";
            stopping = true;
            watchdogCancellation?.Cancel();
            string? cleanupError = null;
            try
            {
                try { await StopAllInputsAsync(); }
                catch (Exception cleanup) { cleanupError = cleanup.Message; }
                try { Report("start_failed", new { error = Failure, cleanupError }); }
                catch (Exception reportError) when (reportError is IOException or UnauthorizedAccessException)
                { /* Preserve the primary startup failure even if the report disk is unavailable. */ }
            }
            finally { ReleaseLeaseAfterCleanup(); }
            throw;
        }
    }

    async Task StartMicrophoneOnlyAsync(bool synthetic)
    {
        Report("preparing");
        try
        {
            await audio.StartAsync(Path.Combine(Folder!, AudioFileName), microphoneId, microphone: true, synthetic: synthetic)
                .WaitAsync(TimeSpan.FromSeconds(10));
            recordingStartQpc = lastSoundProgress = Clock.Qpc;
            trackState = "recording";
            Report("recording");
        }
        catch
        {
            SignalStopInputs(Clock.Qpc, Clock.Unix);
            await StopInputsAsync();
            throw;
        }
    }

    async Task StartVideoAsync(Rectangle bounds)
    {
        if (cameraTrack)
        {
            var token = skipCamera.Token;
            token.ThrowIfCancellationRequested();
            if (CameraDelayForTest != null && CameraDevices.Fake) await CameraDelayForTest.WaitAsync(token);
            cameraDevice ??= Bridge?.Device ?? await CameraDevices.ResolveAsync(tools, cameraId).WaitAsync(token);
            token.ThrowIfCancellationRequested();
            if (Bridge != null) cameraFormat = Bridge.Format;
            else if (CameraDevices.Fake)
            {
                if (RejectCameraForTest) throw new IOException("模拟共享摄像头不可用");
                cameraFormat = CameraDevices.ChooseFormat(await CameraDevices.FormatsAsync(tools, cameraDevice));
            }
        }
        if (cameraTrack && Bridge == null && !CameraDevices.Fake)
        {
            CapturePrivacy.Check("webcam");
            Task startCamera;
            lock (stopGate)
            {
                if (stopping) throw new InvalidOperationException("录制已停止，原始素材已保留");
                cameraInput = new SharedCameraInput(cameraDevice!);
                startCamera = cameraInput.StartAsync();
            }
            await startCamera.WaitAsync(TimeSpan.FromSeconds(10), skipCamera.Token);
            cameraFormat = cameraInput.Format;
        }
        if (cameraTrack)
        {
            skipCamera.Token.ThrowIfCancellationRequested();
            outputSize = (cameraFormat!.Width, cameraFormat.Height);
            if (!SkipEncoderProbeForTest) await ProbeEncoderAsync();
            else encoderProbe = "bounded libx264 camera encoder (probe skipped for test)";
            skipCamera.Token.ThrowIfCancellationRequested();
            if (Bridge != null)
            {
                lock (stopGate)
                {
                    if (stopping) throw new IOException("录制已停止");
                    bridgePipe = Bridge.Attach();
                }
            }
        }
        int width = bounds.Width / 2 * 2, height = bounds.Height / 2 * 2;
        int rate = targetVideoBitRate;
        log = new StreamWriter(Path.Combine(Folder!, cameraTrack ? "camera-capture.log" : "capture.log"), false) { AutoFlush = true };
        logTask = Task.Run(WriteLogAsync);
        string[] videoInputArgs;
        if (cameraTrack)
            videoInputArgs = CameraDevices.Input(cameraDevice!, cameraFormat!, bridgePipe?.Path ?? cameraInput?.PipePath);
        else if (captureBackend == "lavfi-synthetic")
            videoInputArgs = ["-re", "-readrate_initial_burst", "0.001", "-readrate_catchup", "1", "-f", "lavfi", "-i",
                $"color=c=0x305030:size={outputSize.Width}x{outputSize.Height}:rate=30,setpts=PTS+ceil(RTCSTART/(TB*1000000))"];
        else if (captureBackend == "ddagrab")
            videoInputArgs = ["-f", "lavfi", "-use_wallclock_as_timestamps", "1", "-i", $"ddagrab=output_idx=0:framerate=30:video_size={width}x{height}"];
        else
            videoInputArgs = ["-f", "gdigrab", "-framerate", "30", "-offset_x", N(bounds.X), "-offset_y", N(bounds.Y), "-video_size", $"{width}x{height}", "-i", "desktop"];
        // FFmpeg polls stdin after stats_period; bound q latency to 100 ms.
        process = new Process { StartInfo = StartInfo("ffmpeg.exe", [
            "-hide_banner", "-n", "-nostats", "-stats_period", "0.1", "-progress", "pipe:2",
            "-filter_complex_threads", "1", "-thread_queue_size", "3",
            ..videoInputArgs,
            "-filter_complex",  $"[0:v]{(captureBackend == "ddagrab" ? "hwdownload,format=bgra," : "")}split=2[raw][p];[raw]scale={outputSize.Width}:{outputSize.Height}[v];[p]fps=10,select@preview=1,scale=320:-2[pv]",
            "-map", "[v]", "-an", "-c:v", encoder,
            ..(encoder == "libx264" ? new[] { "-preset", "veryfast", "-x264-params", $"rc-lookahead=10:sync-lookahead=0:threads={encoderThreads}" } : new[] { "-hw_encoding", "1", "-scenario", "camera_record", "-rate_control", "cbr" }), "-b:v", N(rate), "-g", "60", "-bf", "0",
            "-threads:v", N(encoderThreads),
            "-r:v", N(RecordingOptions.FramesPerSecond), "-fps_mode:v", "cfr",
            "-pix_fmt", "yuv420p", "-flush_packets", "1", "-movflags", "+frag_keyframe+empty_moov+default_base_moof",
            Path.Combine(Folder!, Track + "-video.mp4"),
            "-map", "[pv]", "-an", "-c:v", "mjpeg", "-fps_mode:v", "passthrough", "-q:v", "5", "-f", "image2pipe", "pipe:1"
        ]) };
        process.StartInfo.RedirectStandardInput = true;
        process.ErrorDataReceived += (_, e) =>
        {
            if (e.Data == null) return;
            string line = e.Data;
            if (cameraTrack && cameraError.Length < 65536) cameraError += line + "\n";
            if (!logLines.Writer.TryWrite(line)) Interlocked.Increment(ref droppedLogLines);
            var match = Regex.Match(line, @"Duration: N/A, start: ([0-9]+\.[0-9]+)");
            if (match.Success) videoStartUnix = double.Parse(match.Groups[1].Value, CultureInfo.InvariantCulture);
            if (line.StartsWith("out_time_us=") && long.TryParse(line[12..], out long us))
                Interlocked.Exchange(ref videoSecondsBits, BitConverter.DoubleToInt64Bits(us / 1_000_000.0));
            if (line.StartsWith("dup_frames=") && long.TryParse(line[11..], out long duplicates)) Interlocked.Exchange(ref duplicatedFrames, duplicates);
            if (line.StartsWith("drop_frames=") && long.TryParse(line[12..], out long drops)) Interlocked.Exchange(ref droppedFrames, drops);
            if (line.StartsWith("frame=") && long.TryParse(line[6..].Trim(), out long frames) && frames > Interlocked.Read(ref writtenFrames))
            {
                Interlocked.Exchange(ref writtenFrames, frames);
                Interlocked.Exchange(ref lastProgress, Stopwatch.GetTimestamp());
                videoReady.TrySetResult();
            }
        };
        lock (processGate)
        {
            if (stopping) throw new InvalidOperationException("录制已停止，原始素材已保留");
            process.Start();
        }
        process.BeginErrorReadLine();
        processExitTask = process.WaitForExitAsync();
        previewGateState = 1;
        Stream previewStream = process.StandardOutput.BaseStream;
        previewTask = Task.Run(() => ReadPreviewAsync(previewStream));
        var exited = process.WaitForExitAsync();
        var first = await Task.WhenAny(videoReady.Task, exited, Task.Delay(15_000, skipCamera.Token));
        skipCamera.Token.ThrowIfCancellationRequested();
        if (first != videoReady.Task || !videoStartUnix.HasValue)
            throw new InvalidOperationException(cameraTrack ? CameraDevices.Error(cameraError) : "未能启动桌面采集，请查看 capture.log");
    }

    async Task<bool> CheckPreviewGateAsync()
    {
        string key = Path.GetFullPath(tools);
        if (PreviewGateCache.TryGetValue(key, out bool cached)) return cached;
        var gate = await RunAsync("ffmpeg.exe", ["-hide_banner", "-h", "filter=select"], TimeSpan.FromSeconds(5));
        bool supported = (gate.Output + gate.Error).Contains("ZSir preview gate v1.");
        if (supported) PreviewGateCache[key] = true;
        return supported;
    }

    void SetWarning(string message)
    {
        lock (warningGate)
        {
            activeWarning = message;
            if (warningHistory.Count < 32 && (warningHistory.Count == 0 || warningHistory[^1] != message))
                warningHistory.Add(message);
        }
    }

    internal void ForcePreviewOff(string reason)
    {
        previewForcedOff = true;
        previewDegradedReason ??= reason;
        SetWarning(reason);
        cameraRecorder?.ForcePreviewOff(reason);
    }

    internal Task IsolateDesktopVideoAsync(string reason)
    {
        if (cameraTrack) return Task.CompletedTask;
        return IsolateVideoAsync(reason);
    }

    internal Task IsolateVideoAsync(string reason)
    {
        lock (stopGate)
        {
            if (stopping || videoIsolated) return videoIsolateTask ?? Task.CompletedTask;
            videoIsolated = true;
            videoIsolationReason = reason;
            videoIsolatedUnix = Clock.Unix;
            trackState = HasActiveAudio ? "degraded_audio_only" : "degraded_video_stopped";
            SetWarning(reason);
            return videoIsolateTask = IsolateVideoCoreAsync(reason);
        }
    }

    async Task IsolateVideoCoreAsync(string reason)
    {
        Task? stopCameraInput = cameraStopTask = StopCamera();
        Process? current;
        lock (processGate) current = process;
        if (current != null)
        {
            try
            {
                if (!current.HasExited)
                {
                    try { await SendInputAsync("q\n"); } catch { }
                    try { await current.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(6)); }
                    catch (TimeoutException)
                    {
                        try { current.Kill(entireProcessTree: true); } catch { }
                        try { await current.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(3)); } catch { }
                    }
                }
                else
                {
                    try { await current.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(3)); } catch { }
                }
                encoderExitedUnix ??= Clock.Unix;
            }
            catch (InvalidOperationException) { }
            finally
            {
                if (previewTask != null)
                {
                    try { await previewTask.WaitAsync(TimeSpan.FromSeconds(2)); }
                    catch (TimeoutException) { try { current.StandardOutput.Close(); } catch { } }
                }
                lock (processGate)
                {
                    var ownedProcess = process;
                    process = null;
                    if (ownedProcess != null)
                    {
                        if (processExitTask?.IsCompleted == false)
                            _ = processExitTask.ContinueWith(_ => ownedProcess.Dispose());
                        else ownedProcess.Dispose();
                    }
                }
                logLines.Writer.TryComplete();
                if (logTask != null)
                {
                    try { await logTask.WaitAsync(TimeSpan.FromSeconds(2)); }
                    catch (TimeoutException) { }
                }
                log = null;
            }
        }
        if (stopCameraInput != null)
        {
            try { await stopCameraInput.WaitAsync(TimeSpan.FromSeconds(5)); } catch { }
        }
        try { Report("degraded", BuildDegradedDetails(reason)); }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { }
    }

    object BuildDegradedDetails(string? latestReason = null) => new
    {
        latestReason,
        videoIsolated,
        videoIsolationReason,
        videoIsolatedUnix,
        audioIsolated,
        audioIsolationReason,
        audioIsolatedUnix,
        previewForcedOff,
        previewDegradedReason,
        memoryPressure = memoryPressure.ToString(),
        memoryPressureEvents = Interlocked.Read(ref memoryPressureEvents),
        previewControlErrors = Interlocked.Read(ref previewControlErrors),
        audioDroppedFrames = audio.DroppedFrames,
        audioDroppedPackets = audio.DroppedPackets,
        audioGapCount = audio.TotalGapCount,
        audioMaxGapSeconds = audio.MaxGapSeconds,
        audioGapsTruncated = audio.GapsTruncated,
        audioGaps = audio.SnapshotGaps(),
        hasActiveVideo = HasActiveVideo,
        hasActiveAudio = HasActiveAudio,
        hasAnyEffectiveTrack = HasAnyEffectiveTrack
    };

    // Non-throwing per-track health monitor: degrades preview or isolates only the affected track
    // while keeping all remaining effective tracks recording. Returns an unrecoverable session stop
    // reason only when zero effective tracks remain or disk free space drops below the audio seal floor.
    internal async Task<string?> CheckHealthAsync()
    {
        if (stopping) return null;

        // 1. Memory pressure: degrade preview first (<512 MiB), release video only at critical (<256 MiB); never stop healthy audio.
        var pressure = ResourceBudget.Sample();
        memoryPressure = pressure.Level;
        if (pressure.Level == MemoryPressureLevel.Elevated)
        {
            Interlocked.Increment(ref memoryPressureEvents);
            if (!previewForcedOff)
            {
                ForcePreviewOff("系统提交内存紧张，已关闭预览，录制继续");
                TryReportDegraded("memory_pressure_elevated");
            }
        }
        else if (pressure.Level == MemoryPressureLevel.Critical)
        {
            Interlocked.Increment(ref memoryPressureEvents);
            ForcePreviewOff("可用内存告急，已关闭预览");
            // Give the desktop encoder a chance to release memory before
            // sacrificing the camera. Never stop the only video-only source here.
            if (!videoIsolated)
            {
                if (cameraRecorder?.HasActiveVideo == true)
                    await IsolateVideoAsync("可用内存告急，已停止桌面画面，人物机位继续录制");
                else if (HasActiveAudio || cameraRecorder?.HasActiveAudio == true)
                    await IsolateVideoAsync("可用内存告急，已停止视频，继续保存声音");
            }
            else if (cameraRecorder?.HasActiveVideo == true && (HasActiveAudio || cameraRecorder.HasActiveAudio))
                await cameraRecorder.IsolateVideoAsync("内存持续紧张，已停止摄像头画面，继续保存声音");
        }

        // Input video PTS still uses wall time. Preserve QPC audio across a clock jump.
        if ((!videoIsolated || (cameraRecorder is { MicrophoneOnly: false, videoIsolated: false })) &&
            Math.Abs(Clock.Unix - Clock.Qpc - clockOffset + ClockOffsetDriftForTest) > .25)
        {
            string wallReason = "系统时间发生跳变，已暂停受影响视频编码，音频继续保存";
            if (!videoIsolated) await IsolateVideoAsync(wallReason);
            if (cameraRecorder is { MicrophoneOnly: false, videoIsolated: false })
                await cameraRecorder.IsolateVideoAsync(wallReason);
            clockOffset = Clock.Unix - Clock.Qpc + ClockOffsetDriftForTest;
        }

        // 3. Per-track video / audio health checks (own track + camera child track independently).
        await CheckOwnTrackHealthAsync();
        if (cameraRecorder != null) await cameraRecorder.CheckOwnTrackHealthAsync();

        // 4. Disk space escalation: release video before audio; stop whole session only below critical 256 MB seal floor.
        if (Folder != null)
        {
            try
            {
                long free = new DriveInfo(Path.GetPathRoot(Path.GetFullPath(Folder))!).AvailableFreeSpace;
                if (free < 256_000_000L)
                    return "磁盘可用空间不足 256 MB，已安全停止并保留原始素材";
                // Export space can be made available later. Never sacrifice the
                // remaining live recording merely to reserve a second copy.
                if (free < 2_000_000_000L && (HasActiveAudio || cameraRecorder?.HasActiveAudio == true))
                {
                    if (!videoIsolated) await IsolateVideoAsync("磁盘可用空间紧张，已暂停视频编码，音频继续保存");
                    if (cameraRecorder is { MicrophoneOnly: false, videoIsolated: false })
                        await cameraRecorder.IsolateVideoAsync("磁盘可用空间紧张，已暂停摄像头视频编码，话筒继续保存");
                }
            }
            catch (IOException) { }
        }

        if (!HasAnyEffectiveTrack)
            return Failure ?? "所有录制轨道均无有效进展，正在封存已有素材";
        return null;
    }

    async Task CheckOwnTrackHealthAsync()
    {
        if (stopping) return;
        if (!MicrophoneOnly && !videoIsolated)
        {
            if (cameraInput?.Failure != null || bridgePipe?.Failure != null || (cameraTrack && Bridge?.Failure != null))
                await IsolateVideoAsync("共享摄像头采集失败，原视频已保留，其余轨道继续");
            else if (cameraInput?.SourceIdleSeconds > 8 || (cameraTrack && Bridge?.IdleSeconds > 8))
                await IsolateVideoAsync("摄像头超过 8 秒没有新画面，已暂停画面采集，其余轨道继续");
            else if (Stopwatch.GetElapsedTime(Interlocked.Read(ref lastProgress)).TotalSeconds > 15)
                await IsolateVideoAsync((cameraTrack ? "摄像头" : "桌面") + "编码器超过 15 秒无进展，已封存当前视频，其余轨道继续");
            else
            {
                bool exited;
                lock (processGate) exited = !stopping && !videoIsolated && process?.HasExited == true;
                if (exited)
                    await IsolateVideoAsync(cameraTrack ? "摄像头视频编码已退出，原视频已保留，其余轨道继续" : "桌面视频编码已退出，原视频已保留，其余轨道继续");
            }
        }
        if (systemAudio && !audioIsolated)
        {
            long frames = audio.WrittenFrames;
            if (frames > lastSoundFrame)
            {
                lastSoundFrame = frames;
                lastSoundProgress = Clock.Qpc;
                soundStalled = false;
            }
            else if (lastSoundProgress > 0 && Clock.Qpc - lastSoundProgress > 30)
            {
                soundStalled = true;
                SetWarning((cameraTrack ? "话筒" : "系统声音") + "超过 30 秒没有写入进展，请检查素材");
            }
            if (audio.Failure != null)
            {
                audioIsolated = true;
                audioIsolationReason = (cameraTrack ? "麦克风采集中断：" : "系统声音采集中断：") + audio.Failure.Message;
                audioIsolatedUnix = Clock.Unix;
                SetWarning((cameraTrack ? "麦克风已中断" : "系统声音已中断") + "，其余轨道继续录制");
                TryReportDegraded(audioIsolationReason);
            }
            else if (audio.DroppedPackets > 0)
            {
                SetWarning("磁盘写入繁忙，音频已记录缺口并保持时间对齐，录制继续");
            }
        }
    }

    void TryReportDegraded(string reason)
    {
        try { Report("degraded", BuildDegradedDetails(reason)); }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { }
    }

    public Task<string> StopAsync(string? reason = null)
    {
        lock (stopGate) return stopTask ??= StopCoreAsync(reason);
    }

    async Task<string> StopCoreAsync(string? reason)
    {
        if (Folder == null) throw new InvalidOperationException("没有可停止的录制");
        stoppedSeconds = Seconds;
        stopping = true;
        watchdogCancellation?.Cancel();
        if (!string.IsNullOrWhiteSpace(reason)) Failure ??= reason;
        try
        {
            try { await StopAllInputsAsync(); }
            catch (Exception ex) { Failure ??= "部分设备未正常关闭：" + ex.Message; }

            // Finalize camera and desktop tracks independently so a failure in one never skips finalizing the other.
            string? cameraOutput = null;
            string? cameraErrorSummary = null;
            if (cameraRecorder != null)
            {
                try { cameraOutput = await StopCameraAsync(reason); }
                catch (Exception ex) { cameraErrorSummary = ex.Message; }
                cameraErrorSummary ??= cameraRecorder.Failure;
            }

            string? ownOutput = null;
            string? ownErrorSummary = null;
            try { ownOutput = await FinalizeOwnTrackAsync(reason); }
            catch (Exception ex) { ownErrorSummary = ex.Message; trackState = "needs_review"; }

            var summaryErrors = new List<string>();
            if (!string.IsNullOrWhiteSpace(Failure)) summaryErrors.Add(Failure);
            if (!string.IsNullOrWhiteSpace(ownErrorSummary)) summaryErrors.Add(ownErrorSummary);
            if (!string.IsNullOrWhiteSpace(cameraErrorSummary) && !summaryErrors.Contains(cameraErrorSummary))
                summaryErrors.Add(cameraErrorSummary);
            if (summaryErrors.Count > 0) Failure = string.Join("；", summaryErrors);

            string overallState = Failure == null && trackState == "finalized_unverified" &&
                (cameraRecorder == null || cameraRecorder.trackState == "finalized_unverified")
                ? "finalized_unverified"
                : "needs_review";

            Report(overallState, new
            {
                reason,
                error = Failure,
                ownTrack = BuildTrackSummary(),
                cameraTrack = cameraRecorder?.BuildTrackSummary(),
                warnings = SnapshotWarnings()
            });

            if (ownOutput != null) return ownOutput;
            if (cameraOutput != null) return cameraOutput;
            return Folder;
        }
        catch (Exception ex)
        {
            Failure ??= ex.Message;
            try { Report("needs_review", new { error = Failure, ownTrack = BuildTrackSummary(), cameraTrack = cameraRecorder?.BuildTrackSummary() }); }
            catch (Exception reportEx) when (reportEx is IOException or UnauthorizedAccessException) { }
            throw;
        }
        finally { ReleaseLeaseAfterCleanup(); }
    }

    async Task<string?> FinalizeOwnTrackAsync(string? reason)
    {
        if (audio.IsActive || processExitTask?.IsCompleted == false || videoIsolateTask?.IsCompleted == false)
        {
            trackState = "needs_review";
            Failure ??= "此路原件仍在写入，完成清理后可恢复副本";
            return null;
        }
        string rawVideo = Path.Combine(Folder!, Track + "-video.mp4");
        string rawAudio = Path.Combine(Folder!, AudioFileName);

        JsonElement? videoInfo = null;
        double? videoDuration = null;
        bool hasVideoStream = false;
        if (File.Exists(rawVideo))
        {
            try
            {
                videoInfo = await ProbeAsync(rawVideo);
                double parsed = double.Parse(videoInfo.Value.GetProperty("format").GetProperty("duration").GetString()!, CultureInfo.InvariantCulture);
                hasVideoStream = videoInfo.Value.GetProperty("streams").EnumerateArray().Any(x => x.GetProperty("codec_type").GetString() == "video");
                if (double.IsFinite(parsed) && parsed > 0 && hasVideoStream) videoDuration = parsed;
            }
            catch (Exception) { videoDuration = null; }
        }

        double? audioDuration = null;
        if (systemAudio && File.Exists(rawAudio))
        {
            try
            {
                var audioInfo = await ProbeAsync(rawAudio);
                double parsed = double.Parse(audioInfo.GetProperty("format").GetProperty("duration").GetString()!, CultureInfo.InvariantCulture);
                if (double.IsFinite(parsed) && parsed > 0) audioDuration = parsed;
            }
            catch (Exception) { audioDuration = null; }
        }

        if (MicrophoneOnly)
        {
            if (!audioDuration.HasValue || audioIsolated || audio.Failure != null || audio.Discontinuities > 0 || audio.MaxGapSeconds > 0 || audio.DroppedFrames > 0)
                Failure ??= "独立话筒文件缺失或存在中断，请检查 microphone.wav";
            trackState = Failure == null ? "finalized_unverified" : "needs_review";
            return trackOutput = audioDuration.HasValue ? rawAudio : null;
        }
        if (!systemAudio)
        {
            if (!videoDuration.HasValue)
            {
                trackState = "needs_review";
                Failure ??= (cameraTrack ? "摄像头" : "桌面") + "原视频不可用，保留目录以供检查";
                return null;
            }
            string silentOutput = Path.Combine(Folder!, Track + ".mp4");
            CheckSpace(Folder!, new FileInfo(rawVideo).Length + 512_000_000);
            string copyPartial = Path.Combine(Folder!, Track + "-partial.mp4");
            var copyBudget = FinalizationBudget.Calculate(new FileInfo(rawVideo).Length, videoDuration.Value, false, false);
            finalizationPolicy = FinalizationBudget.Describe(copyBudget);
            Report("finalizing", new { duration = videoDuration.Value, finalizationPolicy });
            using var copyCancellation = new CancellationTokenSource();
            long copiedBytes = 0;
            var copy = copyTask = Task.Run(async () =>
            {
                await using var source = new FileStream(rawVideo, FileMode.Open, FileAccess.Read, FileShare.Read, 65536, FileOptions.Asynchronous);
                await using var destination = new FileStream(copyPartial, FileMode.CreateNew, FileAccess.Write, FileShare.None, 65536, FileOptions.Asynchronous);
                byte[] buffer = new byte[65536]; int count;
                while ((count = await source.ReadAsync(buffer, copyCancellation.Token)) > 0)
                {
                    await destination.WriteAsync(buffer.AsMemory(0, count), copyCancellation.Token);
                    Interlocked.Add(ref copiedBytes, count);
                }
                await destination.FlushAsync(copyCancellation.Token);
            });
            try { await FinalizationBudget.WaitAsync(copy, () => (ulong)Interlocked.Read(ref copiedBytes), copyBudget); }
            catch
            {
                copyCancellation.Cancel();
                _ = copy.ContinueWith(faulted => { _ = faulted.Exception; }, TaskContinuationOptions.OnlyOnFaulted);
                throw;
            }
            File.Move(copyPartial, silentOutput);
            trackOutput = silentOutput;
            trackState = Failure == null && !videoIsolated ? "finalized_unverified" : "needs_review";
            if (videoIsolated) Failure ??= videoIsolationReason ?? "视频采集曾中断，已保留已完成片段";
            return silentOutput;
        }

        double? offset = videoStartUnix.HasValue ? videoStartUnix.Value - audio.OriginUnix : null;
        var decision = EvaluateMuxEligibility(videoDuration, audioDuration, offset, videoIsolated, audioIsolated, audio.TotalDroppedSeconds, audio.MaxGapSeconds);
        if (cameraReleasedByUser && audioDuration.HasValue && videoDuration.HasValue && !audioIsolated &&
            audio.Failure == null && audio.DroppedFrames == 0 && audio.MaxGapSeconds == 0 && audio.Discontinuities == 0 &&
            cameraStopTask?.IsCompletedSuccessfully != false)
        {
            // The camera was deliberately released earlier. Never trim the full speech to the short clip.
            trackState = Failure == null ? "finalized_unverified" : "needs_review";
            return trackOutput = rawAudio;
        }
        if (!decision.CanMux)
        {
            trackState = decision.TrackState;
            string detail = videoIsolationReason ?? audioIsolationReason ?? decision.Reason ?? "音画存在缺口，已保留独立原件";
            Failure ??= cameraReleasedByUser ? "人像已提前停止，请检查独立视频和话筒文件" : detail;
            Report(trackState, new
            {
                track = Track,
                trackState,
                reason = decision.Reason,
                videoDuration,
                audioDuration,
                offset,
                durationDifference = videoDuration.HasValue && audioDuration.HasValue && offset.HasValue
                    ? (double?)Math.Abs(videoDuration.Value - (audioDuration.Value - offset.Value)) : null,
                preservedVideo = File.Exists(rawVideo) ? Track + "-video.mp4" : null,
                preservedAudio = File.Exists(rawAudio) ? AudioFileName : null,
                audioGapCount = audio.TotalGapCount,
                audioMaxGapSeconds = audio.MaxGapSeconds,
                audioGapsTruncated = audio.GapsTruncated,
                audioGaps = audio.SnapshotGaps(),
                audioDroppedFrames = audio.DroppedFrames,
                videoIsolationReason,
                audioIsolationReason,
                error = Failure
            });
            if (File.Exists(rawAudio) && audioDuration.HasValue) return rawAudio;
            if (File.Exists(rawVideo) && videoDuration.HasValue) return rawVideo;
            return null;
        }

        double duration = videoDuration!.Value;
        double validOffset = offset!.Value;
        CheckSpace(Folder!, new FileInfo(rawVideo).Length + (long)(duration * 24_000) + 512_000_000);
        string partial = Path.Combine(Folder!, Track + "-partial.mp4");
        var muxBudget = FinalizationBudget.Calculate(checked(new FileInfo(rawVideo).Length + new FileInfo(rawAudio).Length), duration, true, true);
        finalizationPolicy = FinalizationBudget.Describe(muxBudget);
        Report("finalizing", new { duration, offset = validOffset, reason, finalizationPolicy });
        var result = await RunAsync("ffmpeg.exe", ["-hide_banner", "-nostdin", "-n", "-ss", N(validOffset), "-i", rawAudio,
            "-i", rawVideo, "-map", "1:v:0", "-map", "0:a:0", "-c:v", "copy",
            "-c:a", "aac", "-b:a", "192k", "-ar", "48000", "-ac", "2", "-af", "apad", "-t", N(duration),
            "-movflags", "+faststart", partial], muxBudget, monitorIo: true);
        await File.WriteAllTextAsync(Path.Combine(Folder!, cameraTrack ? "camera-finalize.log" : "finalize.log"), result.Error);
        if (result.Code != 0) throw new InvalidOperationException("音画合成失败，原视频和音频均已保留");
        var final = await ProbeAsync(partial);
        var streams = final.GetProperty("streams").EnumerateArray().ToArray();
        if (!streams.Any(x => x.GetProperty("codec_type").GetString() == "video") || !streams.Any(x => x.GetProperty("codec_type").GetString() == "audio"))
            throw new InvalidOperationException("输出缺少音频或视频轨道");
        string output = Path.Combine(Folder!, Track + ".mp4");
        File.Move(partial, output);
        trackOutput = output;
        Failure ??= audio.Failure?.Message;
        if (audio.DroppedFrames > 0 || audio.MaxGapSeconds > 0) Failure ??= "音轨中有缺口，已保留时间位置，请按报告检查";
        if (audio.Discontinuities > 0) Failure ??= (cameraTrack ? "麦克风" : "系统声音") + "发生不连续，请检查音轨";
        trackState = Failure == null && !videoIsolated && !audioIsolated ? "finalized_unverified" : "needs_review";
        return output;
    }

    object BuildTrackSummary() => new
    {
        track = Track,
        state = trackState,
        output = trackOutput != null ? Path.GetFileName(trackOutput) : null,
        rawVideo = Folder != null && File.Exists(Path.Combine(Folder, Track + "-video.mp4")) ? Track + "-video.mp4" : null,
        rawAudio = Folder != null && systemAudio && File.Exists(Path.Combine(Folder, AudioFileName)) ? AudioFileName : null,
        videoStartUnix,
        audioStartUnix = systemAudio ? (double?)audio.OriginUnix : null,
        offset = systemAudio && videoStartUnix.HasValue ? (double?)(videoStartUnix.Value - audio.OriginUnix) : null,
        videoIsolated,
        videoIsolationReason,
        videoIsolatedUnix,
        audioIsolated,
        audioIsolationReason,
        audioIsolatedUnix,
        audioPackets = audio.Packets,
        audioWrittenFrames = audio.WrittenFrames,
        audioDiscontinuities = audio.Discontinuities,
        audioDroppedPackets = audio.DroppedPackets,
        audioDroppedFrames = audio.DroppedFrames,
        audioHighWaterBytes = audio.HighWaterBytes,
        audioMaxBufferedBytes = audio.MaxBufferedBytes,
        audioGapCount = audio.TotalGapCount,
        audioMaxGapSeconds = audio.MaxGapSeconds,
        audioGapsTruncated = audio.GapsTruncated,
        audioGaps = audio.SnapshotGaps(),
        error = Failure
    };

    string[] SnapshotWarnings()
    {
        lock (warningGate) return warningHistory.ToArray();
    }

    async Task<string?> StopCameraAsync(string? reason)
    {
        if (cameraRecorder == null) return null;
        if (cameraStartTask != null)
            try { await cameraStartTask; } catch { /* The child has already performed startup cleanup. */ }
        if (cameraRecorder.Folder != null) return await cameraRecorder.StopAsync(reason);
        return null;
    }

    void ReleaseLeaseAfterCleanup()
    {
        var ownedLease = lease;
        if (ownedLease == null) return;
        lease = null;
        if (!CleanupPending) { ownedLease.Dispose(); return; }
        // A timed-out writer still owns the Take. Keep its exclusion lease until
        // actual worker completion, even after the UI leaves the saving state.
        var workers = new[] { cameraRecorder?.WaitForCleanupAsync(), cameraStartTask, cameraStopTask, quitTask, inputsStopTask, videoIsolateTask, audio.Cleanup, processExitTask, previewTask, logTask, copyTask, finalizerExitTask }
            .Where(task => task != null).Cast<Task>().ToArray();
        _ = ReleaseCleanupLeaseAsync(ownedLease, workers);
    }

    async Task WaitForCleanupAsync()
    {
        var workers = new[] { audio.Cleanup, cameraStopTask, quitTask, inputsStopTask, videoIsolateTask, processExitTask, previewTask, logTask, copyTask, finalizerExitTask };
        foreach (var task in workers) if (task != null) try { await task; } catch { }
    }

    internal static async Task ReleaseCleanupLeaseAsync(FileStream ownedLease, Task[] workers)
    {
        foreach (var worker in workers)
            try { await worker; } catch { /* Completion, not success, releases ownership. */ }
        ownedLease.Dispose();
    }

    async Task ProbeCaptureAsync(Rectangle bounds)
    {
        // DXGI output indices are adapter-local, not Screen.AllScreens indices.
        // Only the unambiguous single-output case is admitted until multi-adapter
        // mapping has native acceptance; all other layouts retain explicit GDI fallback.
        if (Screen.AllScreens.Length != 1 || Screen.AllScreens[0].Bounds != bounds)
        { captureProbe = "multiple/changed displays require GDI fallback; DXGI mapping not accepted"; return; }
        try
        {
            var result = await RunAsync("ffmpeg.exe", ["-hide_banner", "-nostdin", "-f", "lavfi", "-i",
                $"ddagrab=output_idx=0:framerate=30:video_size={bounds.Width / 2 * 2}x{bounds.Height / 2 * 2}",
                "-vf", "hwdownload,format=bgra", "-frames:v", "3", "-an", "-c:v", "wrapped_avframe", "-f", "null", "NUL"], TimeSpan.FromSeconds(8));
            if (result.Code == 0) { captureBackend = "ddagrab"; captureProbe = "Desktop Duplication delivered 3 frames; CPU download retained for shared preview/scaling"; }
            else captureProbe = "Desktop Duplication initialization failed; GDI fallback";
        }
        catch (Exception ex) when (ex is IOException or InvalidOperationException or TimeoutException)
        { captureProbe = "Desktop Duplication unavailable; GDI fallback: " + ex.Message; }
    }

    async Task ProbeEncoderAsync()
    {
        string probe = Path.Combine(Folder!, $"encoder-probe-{Track}.mp4");
        try
        {
            var result = await RunAsync("ffmpeg.exe", ["-hide_banner", "-nostdin", "-n", "-f", "lavfi", "-i",
                $"color=size={outputSize.Width}x{outputSize.Height}:rate=30", "-frames:v", "12", "-an",
                "-c:v", "h264_mf", "-hw_encoding", "1", "-scenario", "camera_record", "-rate_control", "cbr",
                "-b:v", N(targetVideoBitRate), "-pix_fmt", "yuv420p", probe], TimeSpan.FromSeconds(12), cancellation: skipCamera.Token);
            if (result.Code != 0) { encoderProbe = "MediaFoundation hardware initialization failed; bounded libx264 fallback"; return; }
            var media = await ProbeAsync(probe, skipCamera.Token);
            if (media.GetProperty("streams").EnumerateArray().Any(x => x.GetProperty("codec_type").GetString() == "video" &&
                x.GetProperty("codec_name").GetString() == "h264" && x.TryGetProperty("nb_frames", out var frames) && frames.GetString() == "12"))
            { encoder = "h264_mf"; encoderProbe = "hardware-only MediaFoundation initialized and encoded 12 frames at requested dimensions; not a throughput guarantee"; }
            else encoderProbe = "MediaFoundation probe output validation failed; bounded libx264 fallback";
        }
        catch (Exception ex) when (ex is IOException or InvalidOperationException or TimeoutException)
        { encoderProbe = "MediaFoundation probe unavailable: " + ex.Message; }
        finally { if (File.Exists(probe)) File.Delete(probe); }
    }

    async Task SendInputAsync(string command)
    {
        if (SendInputOverrideForTest != null) { await SendInputOverrideForTest(command); return; }
        if (!await inputGate.WaitAsync(TimeSpan.FromSeconds(2))) throw new TimeoutException("编码器控制通道繁忙");
        try
        {
            var current = process;
            if (current == null || current.HasExited) return;
            await current.StandardInput.WriteAsync(command).WaitAsync(TimeSpan.FromSeconds(2));
            await current.StandardInput.FlushAsync().WaitAsync(TimeSpan.FromSeconds(2));
            if (command == "q\n") quitSentUnix = Clock.Unix;
        }
        finally { inputGate.Release(); }
    }

    internal async Task UpdatePreviewGateAsync()
    {
        int wanted = PreviewEnabled && !previewForcedOff ? 1 : 0;
        if (MicrophoneOnly || stopping || videoIsolated || wanted == previewGateState) return;
        try
        {
            await SendInputAsync($"cselect@preview -1 expr {wanted}\n");
            previewGateState = wanted;
        }
        catch (Exception ex) when (ex is IOException or TimeoutException or InvalidOperationException or ObjectDisposedException)
        {
            // Preview control failures must NEVER abort recording.
            Interlocked.Increment(ref previewControlErrors);
            previewForcedOff = true;
            previewDegradedReason ??= "预览控制繁忙，已暂停预览，录制继续：" + ex.Message;
            SetWarning("预览控制繁忙，已暂停预览，录制继续");
        }
    }

    async Task WatchHealthAsync(CancellationToken token)
    {
        try
        {
            var healthInterval = Stopwatch.StartNew();
            while (true)
            {
                await Task.Delay(TimeSpan.FromMilliseconds(200), token);
                try
                {
                    await UpdatePreviewGateAsync();
                    if (cameraRecorder != null) await cameraRecorder.UpdatePreviewGateAsync();
                    if (healthInterval.Elapsed.TotalSeconds < 1) continue;
                    healthInterval.Restart();
                    string? fatalStopReason = await CheckHealthAsync();
                    if (fatalStopReason != null)
                    {
                        Failure ??= fatalStopReason;
                        try { await StopAsync(Failure); } catch { /* StopCore persists the recoverable failure. */ }
                        return;
                    }
                }
                catch (OperationCanceledException) when (token.IsCancellationRequested) { return; }
                catch (Exception ex)
                {
                    // Unexpected monitor error must not abruptly terminate active audio/video if effective tracks remain.
                    SetWarning("健康检查出现异常，录制继续：" + ex.Message);
                    if (!HasAnyEffectiveTrack)
                    {
                        Failure ??= ex.Message;
                        try { await StopAsync(Failure); } catch { }
                        return;
                    }
                }
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
    }

    void SignalStopInputs(double boundaryQpc, double boundaryUnix)
    {
        lock (stopGate)
        {
            stopping = true;
            watchdogCancellation?.Cancel();
            if (stopRequestedUnix.HasValue) return;
            stopRequestedUnix = boundaryUnix;
            if (systemAudio) audio.RequestStop(boundaryQpc);
            if (!MicrophoneOnly && !videoIsolated)
            {
                quitTask = SendInputAsync("q\n");
                cameraStopTask = StopCamera();
            }
        }
    }

    async Task StopAllInputsAsync()
    {
        double boundaryQpc = Clock.Qpc, boundaryUnix = Clock.Unix;
        // Dispatch all stop signals before any encoder drain or track finalization.
        SignalStopInputs(boundaryQpc, boundaryUnix);
        cameraRecorder?.SignalStopInputs(boundaryQpc, boundaryUnix);
        if (cameraStartTask != null)
            try { await cameraStartTask; } catch { /* Startup has its own bounded cleanup. */ }
        // Drain each track independently so an audio/encoder stop timeout on one track never blocks finalizing its sibling;
        // the Take lease stays held until CleanupPending clears after the stalled worker truly exits.
        async Task DrainIsolatedAsync(Recorder target)
        {
            try { await target.StopInputsAsync(); }
            catch (Exception ex) { target.Failure ??= ex.Message; }
        }
        await Task.WhenAll(DrainIsolatedAsync(this), cameraRecorder != null ? DrainIsolatedAsync(cameraRecorder) : Task.CompletedTask);
    }

    Task StopInputsAsync()
    {
        lock (stopGate) return inputsStopTask ??= DrainInputsAsync();
    }

    async Task DrainInputsAsync()
    {
        Task audioStop = systemAudio ? audio.StopAsync() : Task.CompletedTask;
        try
        {
            if (videoIsolateTask != null)
            {
                // One owner drains the encoder. Never race its disposal with another quit sequence.
                try { await videoIsolateTask.WaitAsync(TimeSpan.FromSeconds(28)); }
                catch (TimeoutException) { Failure ??= "画面仍在封存，请检查独立文件"; return; }
            }
            Process? current;
            lock (processGate) current = process;
            if (current == null && quitTask != null)
                try { await quitTask.WaitAsync(TimeSpan.FromSeconds(2)); } catch { }
            if (current != null)
            {
                try
                {
                    if (!current.HasExited)
                    {
                        if (quitTask != null) await quitTask;
                        try { await current.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(20)); }
                        catch (TimeoutException) { current.Kill(entireProcessTree: true); await current.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(5)); Failure ??= "编码进程未及时结束，已保留碎片文件"; }
                    }
                    await current.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(5));
                    encoderExitedUnix = Clock.Unix;
                    if (current.ExitCode != 0 && !videoIsolated) Failure ??= cameraTrack ? "摄像头采集异常退出" : "桌面采集异常退出";
                }
                catch (InvalidOperationException) { /* Process.Start can fail before a process exists. */ }
                catch (Exception ex) when (ex is IOException or TimeoutException) { Failure ??= "无法正常通知编码器停止"; if (!current.HasExited) { current.Kill(true); await current.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(5)); } }
                finally
                {
                    if (previewTask != null)
                    {
                        try { await previewTask.WaitAsync(TimeSpan.FromSeconds(3)); }
                        catch (TimeoutException) { current.StandardOutput.Close(); Failure ??= "预览管道未及时结束"; }
                    }
                    lock (processGate)
                    {
                        var ownedProcess = process;
                        process = null;
                        if (ownedProcess != null)
                        {
                            if (processExitTask?.IsCompleted == false)
                                _ = processExitTask.ContinueWith(_ => ownedProcess.Dispose());
                            else ownedProcess.Dispose();
                        }
                    }
                    logLines.Writer.TryComplete();
                    if (logTask != null)
                    {
                        try { await logTask.WaitAsync(TimeSpan.FromSeconds(3)); }
                        catch (TimeoutException) { Failure ??= "日志写入未及时结束"; }
                    }
                    // The log worker owns disposal, including after a timed-out disk write.
                    log = null;
                }
            }
        }
        finally
        {
            try { if (cameraStopTask != null) await cameraStopTask.WaitAsync(TimeSpan.FromSeconds(5)); }
            finally { await audioStop; }
        }
    }

    async Task WriteLogAsync()
    {
        using var writer = log!;
        try
        {
            await foreach (string line in logLines.Reader.ReadAllAsync()) await writer.WriteLineAsync(line);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ObjectDisposedException)
        { Failure ??= "录制日志写入失败：" + ex.Message; }
    }

    async Task ReadPreviewAsync(Stream source)
    {
        byte[] chunk = new byte[16384]; using var jpeg = new MemoryStream(); int previous = -1; bool inside = false;
        try
        {
            int count;
            while ((count = await source.ReadAsync(chunk)) > 0)
                for (int i = 0; i < count; i++)
                {
                    int value = chunk[i];
                    if (!inside && previous == 255 && value == 216) { jpeg.SetLength(0); jpeg.WriteByte(255); inside = true; }
                    if (inside) jpeg.WriteByte((byte)value);
                    if (inside && previous == 255 && value == 217)
                    {
                        Interlocked.Increment(ref previewFrames);
                        if (PreviewEnabled && !previewForcedOff)
                        {
                            try { Preview?.Invoke(jpeg.ToArray()); }
                            catch (Exception) { /* A preview subscriber must not terminate stdout draining or recording. */ }
                        }
                        inside = false;
                    }
                    if (jpeg.Length > 2_000_000) { inside = false; jpeg.SetLength(0); }
                    previous = value;
                }
        }
        catch (Exception ex) when (ex is IOException or ObjectDisposedException) { /* Closed during bounded encoder teardown. */ }
    }

    public async Task<string[]> RecoverUnfinishedAsync(string root)
    {
        stopping = true; // Recovery also retains ownership if its finalizer cannot exit.
        var outputs = new List<string>();
        if (!Directory.Exists(root)) return [];
        var errors = new List<string>();
        foreach (string take in Directory.EnumerateDirectories(root, "Take-*"))
        {
            FileStream? held = null;
            try
            {
                string lockFile = Path.Combine(take, ".recording.lock");
                // Also create a lease for legacy takes: two recovery operations must not race.
                held = new FileStream(lockFile, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
                string? recovered = null;
                foreach (var track in RecoveryTrack.Find(take))
                {
                    try
                    {
                        using var source = new FileStream(track.Video, FileMode.Open, FileAccess.Read, FileShare.Read);
                        var media = await ProbeAsync(track.Video);
                        double duration = double.Parse(media.GetProperty("format").GetProperty("duration").GetString()!, CultureInfo.InvariantCulture);
                        if (!double.IsFinite(duration) || duration <= 0) throw new IOException("原视频没有可恢复的时长");
                        var plan = track;
                        if (track.AudioOffset is double shift)
                        {
                            try
                            {
                                var audioInfo = await ProbeAsync(track.Audio);
                                double seconds = double.Parse(audioInfo.GetProperty("format").GetProperty("duration").GetString()!, CultureInfo.InvariantCulture);
                                if (!EvaluateMuxEligibility(duration, seconds, shift, false, false, 0, 0).CanMux)
                                    plan = track with { AudioOffset = null };
                            }
                            catch (Exception ex) when (ex is IOException or InvalidOperationException or JsonException or FormatException or KeyNotFoundException)
                            { plan = track with { AudioOffset = null }; }
                        }
                        bool withAudio = plan.AudioOffset.HasValue;
                        long recoveryBytes = checked(source.Length + (withAudio ? new FileInfo(track.Audio).Length : 0));
                        CheckSpace(take, checked(recoveryBytes + (long)(duration * 24_000) + 512_000_000));
                        recovered ??= Path.Combine(take, "Recovery-" + DateTime.UtcNow.ToString("yyyyMMdd-HHmmss") + "-" + Guid.NewGuid().ToString("N")[..8]);
                        Directory.CreateDirectory(recovered);
                        string partial = Path.Combine(recovered, track.Name + "-partial.mp4");
                        var args = new List<string> { "-hide_banner", "-nostdin", "-n", "-i", track.Video };
                        args.AddRange(plan.AudioArguments());
                        args.AddRange(["-c:v", "copy", "-t", N(duration), "-movflags", "+faststart", partial]);
                        var budget = FinalizationBudget.Calculate(recoveryBytes, duration, withAudio, true);
                        string reportPath = Path.Combine(recovered, track.Name + "-report.json");
                        await File.WriteAllTextAsync(reportPath, JsonSerializer.Serialize(new {
                            state = "recovering", source = take, track = track.Name, finalizationPolicy = FinalizationBudget.Describe(budget) }, ReportJsonOptions));
                        var result = await RunAsync("ffmpeg.exe", args, budget, monitorIo: true);
                        await File.WriteAllTextAsync(Path.Combine(recovered, track.Name + "-recovery.log"), result.Error);
                        if (result.Code != 0) throw new IOException("恢复副本失败，原素材未修改");
                        var final = await ProbeAsync(partial);
                        var streams = final.GetProperty("streams").EnumerateArray().ToArray();
                        if (!streams.Any(x => x.GetProperty("codec_type").GetString() == "video") ||
                            withAudio && !streams.Any(x => x.GetProperty("codec_type").GetString() == "audio"))
                            throw new IOException("恢复副本缺少所需音视频轨道");
                        string output = Path.Combine(recovered, track.Name + ".mp4");
                        File.Move(partial, output);
                        await File.WriteAllTextAsync(reportPath, JsonSerializer.Serialize(new {
                            state = "needs_review", source = take, output, track = track.Name, withAudio,
                            audioSource = withAudio ? (track.Name == "camera" ? "microphone" : "system") : "none",
                            offset = track.AudioOffset, finalizationPolicy = FinalizationBudget.Describe(budget),
                            note = withAudio ? "恢复副本，请核对音画和末尾" : "仅恢复视频；原音频保留，无法确认起点时不猜测同步",
                            updatedAt = DateTimeOffset.UtcNow }, ReportJsonOptions));
                        outputs.Add(output);
                        if (!withAudio && File.Exists(track.Audio))
                        {
                            var standalone = await TryCopyAudioOnlyRecoveryAsync(take, recovered, track.Name, track.Audio);
                            if (standalone.Output != null) outputs.Add(standalone.Output);
                        }
                    }
                    catch (Exception ex) when (ex is IOException or InvalidOperationException or TimeoutException or JsonException or FormatException)
                    {
                        // If video is unrecoverable but audio WAV is intact, preserve an audio-only recovery copy without altering originals.
                        if (File.Exists(track.Audio) && (recovered == null || !File.Exists(Path.Combine(recovered, track.Name + ".mp4"))))
                        {
                            try
                            {
                                var audioCopy = await TryCopyAudioOnlyRecoveryAsync(take, recovered, track.Name, track.Audio);
                                recovered = audioCopy.RecoveredDir;
                                if (audioCopy.Output != null) outputs.Add(audioCopy.Output);
                            }
                            catch { }
                        }
                        errors.Add(take + " / " + track.Name + "：" + ex.Message);
                        if (finalizerExitTask?.IsCompleted == false) throw;
                    }
                }
                foreach (var audioTrack in RecoveryTrack.FindAudioOnly(take))
                {
                    try
                    {
                        var audioCopy = await TryCopyAudioOnlyRecoveryAsync(take, recovered, audioTrack.Name, audioTrack.Audio);
                        recovered = audioCopy.RecoveredDir;
                        if (audioCopy.Output != null) outputs.Add(audioCopy.Output);
                    }
                    catch (Exception ex) when (ex is IOException or InvalidOperationException or TimeoutException or JsonException or FormatException)
                    {
                        errors.Add(take + " / " + audioTrack.Name + "：" + ex.Message);
                    }
                }
            }
            catch (IOException ex) when (held == null && (ex.HResult & 0xffff) is 32 or 33)
            { /* Active takes and other recovery operations retain their exclusive lease. */ }
            finally
            {
                if (held != null && finalizerExitTask?.IsCompleted == false)
                    _ = ReleaseCleanupLeaseAsync(held, [finalizerExitTask]);
                else held?.Dispose();
            }
        }
        if (errors.Count != 0) throw new IOException($"已生成 {outputs.Count} 份恢复副本；其他素材需检查：\n" + string.Join("\n", errors));
        return outputs.ToArray();
    }

    async Task<(string? Output, string? RecoveredDir)> TryCopyAudioOnlyRecoveryAsync(string take, string? recovered, string trackName, string audioPath)
    {
        var info = await ProbeAsync(audioPath);
        double duration = double.Parse(info.GetProperty("format").GetProperty("duration").GetString()!, CultureInfo.InvariantCulture);
        if (!double.IsFinite(duration) || duration <= 0) return (null, recovered);
        recovered ??= Path.Combine(take, "Recovery-" + DateTime.UtcNow.ToString("yyyyMMdd-HHmmss") + "-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(recovered);
        string output = Path.Combine(recovered, Path.GetFileName(audioPath));
        if (!File.Exists(output))
        {
            CheckSpace(take, new FileInfo(audioPath).Length + 512_000_000);
            await using var source = new FileStream(audioPath, FileMode.Open, FileAccess.Read, FileShare.Read, 65536, true);
            await using var destination = new FileStream(output, FileMode.CreateNew, FileAccess.Write, FileShare.None, 65536, true);
            await source.CopyToAsync(destination);
        }
        string reportPath = Path.Combine(recovered, trackName + "-audio-report.json");
        await File.WriteAllTextAsync(reportPath, JsonSerializer.Serialize(new
        {
            state = "audio_only_preserved",
            source = take,
            output,
            track = trackName,
            duration,
            note = "原视频不可用或缺失，已完整复制独立音频副本且未修改原文件",
            updatedAt = DateTimeOffset.UtcNow
        }, ReportJsonOptions));
        return (output, recovered);
    }

    public async Task<JsonElement> ProbeAsync(string path, CancellationToken cancellation = default)
    {
        var result = await RunAsync("ffprobe.exe", ["-v", "error", "-show_streams", "-show_format", "-of", "json", path], TimeSpan.FromSeconds(30), cancellation: cancellation);
        if (result.Code != 0) throw new InvalidOperationException("无法读取媒体文件：" + result.Error);
        using var json = JsonDocument.Parse(result.Output); return json.RootElement.Clone();
    }
    public async Task<(int Code, string Output, string Error)> RunAsync(string name, IEnumerable<string> args, TimeSpan timeout, string? workingDirectory = null, bool monitorIo = false, CancellationToken cancellation = default)
    {
        var command = new Process { StartInfo = StartInfo(name, monitorIo ? new[] { "-nostats", "-loglevel", "error" }.Concat(args) : args) };
        Task? exited = null;
        try
        {
            if (workingDirectory != null) command.StartInfo.WorkingDirectory = workingDirectory;
            command.Start();
            exited = command.WaitForExitAsync();
            if (monitorIo) finalizerExitTask = exited;
            var output = ReadBoundedTextAsync(command.StandardOutput); var error = ReadBoundedTextAsync(command.StandardError);
            try
            {
                if (monitorIo) await FinalizationBudget.WaitAsync(exited, () => ProcessIoBytes(command), timeout);
                else await exited.WaitAsync(timeout, cancellation);
            }
            catch
            {
                if (!command.HasExited) { command.Kill(true); await exited.WaitAsync(TimeSpan.FromSeconds(5)); }
                throw;
            }
            return (command.ExitCode, await output, await error);
        }
        finally
        {
            if (exited?.IsCompleted == false) _ = exited.ContinueWith(_ => command.Dispose());
            else command.Dispose();
        }
    }

    static ulong ProcessIoBytes(Process command)
    {
        if (command.HasExited) return 0;
        if (!GetProcessIoCounters(command.Handle, out var io))
        {
            if (command.HasExited) return 0;
            throw new IOException("无法读取素材处理进度，停止并保留原素材");
        }
        return io.ReadTransferCount + io.WriteTransferCount;
    }
    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
    struct IoCounters
    {
        public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount;
        public ulong ReadTransferCount, WriteTransferCount, OtherTransferCount;
    }
    [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
    [return: System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.Bool)]
    static extern bool GetProcessIoCounters(IntPtr process, out IoCounters counters);

    static async Task<string> ReadBoundedTextAsync(StreamReader reader)
    {
        const int limit = 1_000_000;
        var text = new System.Text.StringBuilder();
        char[] buffer = new char[4096]; int count;
        bool truncated = false;
        while ((count = await reader.ReadAsync(buffer)) > 0)
        {
            int keep = Math.Min(count, limit - text.Length);
            if (keep > 0) text.Append(buffer, 0, keep);
            if (keep < count) truncated = true;
        }
        if (truncated) text.Append("\n[diagnostic output truncated at 1 MB]\n");
        return text.ToString();
    }

    ProcessStartInfo StartInfo(string name, IEnumerable<string> args)
    {
        var info = new ProcessStartInfo(Path.Combine(tools, name)) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardError = true, RedirectStandardOutput = true, StandardOutputEncoding = new UTF8Encoding(false), StandardErrorEncoding = new UTF8Encoding(false) };
        foreach (string arg in args) info.ArgumentList.Add(arg);
        return info;
    }
    readonly object reportGate = new();
    void Report(string state, object? details = null)
    {
        lock (reportGate)
        {
            if (stopping && state == "degraded") return;
            WriteReport(state, details);
        }
    }
    void WriteReport(string state, object? details)
    {
        if (Folder == null) return;
        string path = Path.Combine(Folder, sharedFolder ? "camera-report.json" : "report.json"), temporary = path + ".tmp";
        File.WriteAllText(temporary, JsonSerializer.Serialize(new { state, platform = "windows", mode, cameraReleasedByUser = CameraReleasedByUser,
            microphoneOffsetFromDesktopSeconds = !cameraTrack && videoStartUnix.HasValue && cameraRecorder?.audio.OriginUnix > 0
                ? (double?)(cameraRecorder.audio.OriginUnix - videoStartUnix.Value) : null,
            camera = cameraDevice == null || cameraFormat == null ? null : new { name = cameraDevice.Name, id = cameraDevice.Id,
            format = cameraFormat.Vcodec ?? cameraFormat.PixelFormat, vcodec = cameraFormat.Vcodec, pixel_format = cameraFormat.PixelFormat,
            width = cameraFormat.Width, height = cameraFormat.Height, fps = cameraFormat.Fps },
            hdBridge = bridgePipe == null ? null : new { camera = "ZSir Camera", sourceWidth = 1920, sourceHeight = 1080, bridgePipe.DroppedFrames, error = (Bridge?.Failure ?? bridgePipe.Failure)?.Message },
            sharedCamera = cameraInput == null ? null : new { sharingMode = "SharedReadOnly", cameraInput.SourceWidth, cameraInput.SourceHeight, cameraInput.CapturedFrames, cameraInput.DroppedFrames, error = cameraInput.Failure?.Message },
            audioSources = new { desktop = cameraTrack ? null : systemAudio ? "system" : "none", camera = cameraTrack || mode is "both" or "meeting" ? "microphone" : null },
            microphone = cameraRecorder?.audio.DeviceName ?? (cameraTrack ? audio.DeviceName : null),
            tracks = TrackStarts(), outputFiles = (CameraReleasedByUser ? new[] { "desktop.mp4", "camera-video.mp4", "microphone.wav" } : mode == "meeting" || MicrophoneOnly ? new[] { "desktop.mp4", "microphone.wav" } : new[] { "camera.mp4", "desktop.mp4" }).Where(name => File.Exists(Path.Combine(Folder!, name))).ToArray(), stealthInCapture, videoStartUnix, audioStartUnix = audio.OriginUnix, quality, qualityVersion = 1, systemAudio = !cameraTrack && systemAudio, outputProfile, outputWidth = outputSize.Width, outputHeight = outputSize.Height, framesPerSecond = 30, captureBackend, captureProbe, encoder, encoderProbe, previewGateSupported, previewGateState, previewForcedOff, previewControlErrors = Interlocked.Read(ref previewControlErrors), memoryPressure = memoryPressure.ToString(), memoryPressureEvents = Interlocked.Read(ref memoryPressureEvents), videoIsolated, videoIsolationReason, audioIsolated, audioIsolationReason, encoderThreads, resourcePolicy = "non-stopping pressure degradation: preview off <512 MiB, video release <256 MiB, audio preserved; startup estimate is conservative admission heuristic", startupCommitBudgetBytes = startupCommitBudget, runtimeCommitSafetyFloorBytes = ResourceBudget.SafetyFloor, runtimeCommitCriticalFloorBytes = ResourceBudget.CriticalFloor, filterThreads = 1, inputQueuePackets = 3, lookaheadFrames = 10, diagnostics = new { droppedLogLines = Interlocked.Read(ref droppedLogLines), writtenFrames = Interlocked.Read(ref writtenFrames), encoderDuplicatedFrames = Interlocked.Read(ref duplicatedFrames), encoderDroppedFrames = Interlocked.Read(ref droppedFrames), audioWrittenFrames = audio.WrittenFrames, audioDroppedPackets = audio.DroppedPackets, audioDroppedFrames = audio.DroppedFrames, audioHighWaterBytes = audio.HighWaterBytes, audioMaxBufferedBytes = audio.MaxBufferedBytes, audioGapCount = audio.TotalGapCount, audioMaxGapSeconds = audio.MaxGapSeconds, audioGapsTruncated = audio.GapsTruncated, audioGaps = audio.SnapshotGaps(), capturedFrames = (long?)null, scheduledFrames = (long?)null, note = "FFmpeg output progress + bounded async audio sink counters" }, targetVideoBitRate, captureBounds, finalizationPolicy, cleanupPending = CleanupPending, device = audio.DeviceName, details, updatedAt = DateTimeOffset.UtcNow }, ReportJsonOptions));
        File.Move(temporary, path, true);
    }
    bool PreserveSeparate => videoIsolated || audioIsolated || audio.MaxGapSeconds > ShortGapLimitSeconds ||
        audio.TotalDroppedSeconds > ShortGapLimitSeconds || trackState == "preserved_separate";

    object TrackStarts() => new {
        desktop = cameraTrack ? null : new { videoStartUnix, audioStartUnix = systemAudio ? (double?)audio.OriginUnix : null, stopRequestedUnix, quitSentUnix, encoderExitedUnix, videoIsolated, audioIsolated, preserveSeparate = PreserveSeparate },
        camera = cameraTrack ? new { videoStartUnix, audioStartUnix = (double?)audio.OriginUnix, stopRequestedUnix, quitSentUnix, encoderExitedUnix, videoIsolated, audioIsolated, preserveSeparate = PreserveSeparate } :
            cameraRecorder == null ? null : new { videoStartUnix = cameraRecorder.videoStartUnix, audioStartUnix = (double?)cameraRecorder.audio.OriginUnix,
                stopRequestedUnix = cameraRecorder.stopRequestedUnix, quitSentUnix = cameraRecorder.quitSentUnix, encoderExitedUnix = cameraRecorder.encoderExitedUnix,
                videoIsolated = cameraRecorder.videoIsolated, audioIsolated = cameraRecorder.audioIsolated, preserveSeparate = cameraRecorder.PreserveSeparate }
    };
    internal static MuxDecision EvaluateMuxEligibility(double? videoDuration, double? audioDuration, double? offset, bool videoIsolated, bool audioIsolated, double totalAudioDroppedSeconds, double maxAudioGapSeconds)
    {
        if (!videoDuration.HasValue || !double.IsFinite(videoDuration.Value) || videoDuration.Value <= 0)
        {
            if (audioDuration.HasValue && double.IsFinite(audioDuration.Value) && audioDuration.Value > 0)
                return new(false, "audio_only_preserved", "原视频不可用，已保留独立音频原件");
            return new(false, "needs_review", "音视频原始时长无效，已保留原始素材");
        }
        if (!audioDuration.HasValue || !double.IsFinite(audioDuration.Value) || audioDuration.Value <= 0)
            return new(false, "video_only_preserved", "音频不可用，已保留独立视频原件");
        if (!offset.HasValue || !double.IsFinite(offset.Value) || offset.Value < 0 || offset.Value > 30 || audioDuration.Value <= offset.Value)
            return new(false, "preserved_separate", "音画起始偏移超出自动合流范围，已保留独立原件与偏移记录，不压缩时间");
        if (videoIsolated || audioIsolated)
            return new(false, "preserved_separate", "录制中发生轨道中断，已保留独立音视频和偏移记录");
        if (maxAudioGapSeconds > ShortGapLimitSeconds || totalAudioDroppedSeconds > ShortGapLimitSeconds)
            return new(false, "preserved_separate", $"音频存在超过 {ShortGapLimitSeconds:0.#} 秒的缺口，已保留独立原件与偏移记录，不压缩时间");
        double difference = Math.Abs(videoDuration.Value - (audioDuration.Value - offset.Value));
        if (difference > ShortGapLimitSeconds)
            return new(false, "preserved_separate", $"音画时长相差 {difference.ToString("0.000", CultureInfo.InvariantCulture)} 秒（超过 {ShortGapLimitSeconds:0.#} 秒），已保留独立原件与偏移记录，不压缩时间");
        return new(true, "mux_eligible", null);
    }
    internal static bool ShouldIsolateDesktopForDisplayChange(bool includesDesktop, string targetScreenId, Rectangle originalBounds, IEnumerable<(string Id, Rectangle Bounds)> currentScreens)
    {
        if (!includesDesktop) return false;
        var list = currentScreens.ToList();
        if (list.Count == 0) return true;
        var matched = string.IsNullOrEmpty(targetScreenId)
            ? list.FirstOrDefault(s => s.Bounds == originalBounds)
            : list.FirstOrDefault(s => string.Equals(s.Id, targetScreenId, StringComparison.OrdinalIgnoreCase));
        if (string.IsNullOrEmpty(matched.Id)) return true;
        return matched.Bounds != originalBounds;
    }
    internal static void ValidateTrackDurations(double videoDuration, double audioDuration, double offset, bool camera)
    {
        double difference = Math.Abs(videoDuration - (audioDuration - offset));
        if (!double.IsFinite(videoDuration) || !double.IsFinite(audioDuration) || !double.IsFinite(offset) || videoDuration <= 0 || audioDuration <= offset || offset < 0)
            throw new InvalidOperationException("音视频原始时长或起点无效，已保留原始素材");
        if (difference > ShortGapLimitSeconds)
            throw new InvalidOperationException((camera ? "摄像头画面与话筒" : "桌面画面与系统声音") + "时长相差 " + difference.ToString("0.000", CultureInfo.InvariantCulture) + " 秒，已保留原始素材，请检查音画同步");
    }
    static string N(object value) => Convert.ToString(value, CultureInfo.InvariantCulture)!;
    public static void CheckSpace(string path, long minimum)
    {
        var drive = new DriveInfo(Path.GetPathRoot(Path.GetFullPath(path))!);
        if (drive.AvailableFreeSpace < minimum) throw new IOException($"磁盘可用空间不足 {minimum / 1_000_000_000} GB");
    }
}
