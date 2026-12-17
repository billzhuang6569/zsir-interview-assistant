using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

namespace ZSirCapture;

internal interface IRecordingHost
{
    bool IsVisible { get; }
    bool IsMinimized { get; }
    bool IsEnabled { get; }
    bool IsDocked { get; }
    bool ApplyCaptureVisibility(bool stealth);
    bool ConfirmVisibleRecording();
    void ShowError(Exception error);
    void Notify(string message, string title);
    void Reveal(bool activate);
    void ResetIdle();
    void TickEdge();
}

// Owns recording, preview lifetimes and gates; the host supplies window services only.
internal sealed class RecordingController : IDisposable
{
    readonly IRecordingHost host;
    readonly Dispatcher dispatcher;
    readonly DispatcherTimer timer;
    readonly RecordingOptions options = RecordingOptions.Load();
    readonly SemaphoreSlim idlePreviewGate = new(1, 1);
    readonly string preference = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ZSirCapture", "output-directory.txt");
    string root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyVideos), "ZSir Recordings");
    string? lastFolder;
    Recorder? recorder;
    IdlePreview? idlePreview;
    AudioDevice? selectedAudio;
    string idleDesktopId = "";
    int pendingCameraPreview, pendingPreview, idlePreviewGeneration;
    DateTime nextDesktopPreviewAttempt;
    bool disposed, excluded, settingsOpen;
    public MainViewModel ViewModel { get; } = new();
    public string Tools { get; }
    public bool LayoutOnly { get; }
    public bool Automation { get; set; }
    public RecordingOptions Options => options;
    public string OutputDirectory => root;
    public string? LastFolder => lastFolder;
    public Exception? LastError { get; private set; }
    public Recorder? CurrentRecorder => recorder;
    public bool IsRecording => ViewModel.IsRecording;
    public bool IsBusy => ViewModel.IsBusy;
    public string Timecode => ViewModel.Timecode;
    public bool StealthInCapture => options.StealthInCapture;
    HdCameraBridge? bridge;
    public bool Sharing => bridge != null;
    public bool CameraInstalled
    {
        get
        {
            try
            {
                using var key = Microsoft.Win32.Registry.ClassesRoot.OpenSubKey(@"CLSID\{AE0D4D1A-4D9D-4326-B45F-EFAC475230FE}\InprocServer32");
                return key?.GetValue(null) is string path && File.Exists(path);
            }
            catch (Exception ex) when (ex is UnauthorizedAccessException or System.Security.SecurityException or IOException) { return false; }
        }
    }
    bool Ready => !IsBusy && !IsRecording && recorder?.CleanupPending != true;
    public bool CanChangeStealth => Ready && !Sharing;
    public bool CanStartRecording => Ready && (bridge == null || bridge.Healthy) && host.IsEnabled && (!StealthInCapture || excluded);
    public event Action? ControlsChanged;

    public RecordingController(string tools, IRecordingHost host, Dispatcher dispatcher, bool automation = false, bool layoutOnly = false)
    {
        Tools = tools; this.host = host; this.dispatcher = dispatcher; Automation = automation; LayoutOnly = layoutOnly;
        ViewModel.Mode = options.Mode; ViewModel.CameraMessage = IdleCameraMessage; UpdatePreviewState(); ViewModel.Stealth = StealthInCapture;
        ViewModel.Detail = ModeDetail();
        try
        {
            if (File.Exists(preference)) { string saved = File.ReadAllText(preference).Trim(); if (Path.IsPathFullyQualified(saved)) root = saved; }
            RefreshDevices();
        }
        catch (Exception ex) { ShowError(ex); }
        timer = new DispatcherTimer(TimeSpan.FromMilliseconds(500), DispatcherPriority.Background, async (_, _) => await TickAsync(), dispatcher);
        if (layoutOnly) timer.Stop();
    }
    string IdleCameraMessage => Sharing ? "请在飞书查看画面" : "录制时开启";

    public async Task ToggleSharingAsync()
    {
        if (IsBusy || !options.IncludesCamera || (!Sharing && !CanChangeStealth)) return;
        ViewModel.IsBusy = true;
        LastError = null;
        bool ending = Sharing;
        ViewModel.Phase = ending ? "正在结束共享" : "正在开启共享";
        SyncControls();
        try
        {
            if (bridge != null)
            {
                await EndSharingAsync();
                ViewModel.Detail = ModeDetail();
            }
            else
            {
                CapturePrivacy.Check("webcam");
                var device = await CameraDevices.ResolveAsync(Tools, options.CameraId);
                bridge = new HdCameraBridge(device);
                await bridge.StartAsync();
                ViewModel.Detail = "飞书请选择 ZSir Camera，确认对方看到画面后再录制。";
            }
            ViewModel.Phase = "准备就绪";
            ViewModel.CameraAvailable = true;
            ViewModel.CameraMessage = IdleCameraMessage;
        }
        catch (Exception ex)
        {
            if (ending)
            {
                ViewModel.Phase = "共享已停止";
                ShowError(new IOException("摄像头释放延迟，请稍候。若长时间未恢复，请退出助手后重试。", ex), modal: false);
                return;
            }
            try { await EndSharingAsync(); } catch { }
            ViewModel.Phase = "摄像头共享异常";
            ShowError(new IOException("请先关闭飞书的实体摄像头，确认支持 1080p 后重试。" + ex.Message, ex));
        }
        finally { ViewModel.IsBusy = false; SyncSharing(); SyncControls(); UpdatePreviewState(); }
    }

    async Task EndSharingAsync()
    {
        if (bridge == null) return;
        var pending = bridge.StopAsync();
        try { await pending.WaitAsync(TimeSpan.FromSeconds(5)); }
        finally { if (pending.IsCompleted) bridge = null; }
    }

    public async Task CloseSharingAsync()
    {
        ViewModel.IsBusy = true;
        SyncControls();
        try { await EndSharingAsync(); }
        catch (Exception ex) { LastError = ex; }
    }

    void SyncSharing()
    {
        string label = bridge == null ? "" : bridge.Stopping ? "正在释放摄像头" :
            bridge.Healthy ? "1080p 共享中 · ZSir Camera" : "共享中断 · 请检查飞书画面";
        if (ViewModel.SharingText == label) return;
        ViewModel.SharingText = label;
        if (bridge is { Healthy: false, Stopping: false }) host.Reveal(false);
        SyncControls();
    }
    string ModeDetail() => options.Mode switch
    {
        "meeting" => options.SystemAudio ? "桌面 + 系统声音 + 话筒 · 不开摄像头" : "桌面 + 话筒 · 系统声音已关",
        "both" or "camera" when !MainViewModel.SupportsSharing => "直接共用时，先在飞书打开摄像头。",
        "both" or "camera" => "独立录 1080p 请先开启高清共享。直接共用时，先在飞书打开摄像头。",
        _ => options.SystemAudio ? "桌面 + 系统声音 · 素材仅保存在本机" : "仅桌面 · 系统声音已关"
    };
    public async Task ReleaseCameraAsync()
    {
        if (Sharing) return;
        if (!IsRecording && ViewModel.CanSkipCamera && recorder?.CameraTrackRecorder is { CanSkipCamera: true } pending)
        {
            ViewModel.CanSkipCamera = false;
            ViewModel.CameraMessage = "正在释放";
            pending.SkipCameraStartup();
            return;
        }
        if (!IsRecording || recorder?.CameraTrackRecorder is not { HasActiveVideo: true } camera) return;
        ViewModel.CameraAvailable = false;
        ViewModel.CameraImage = null;
        ViewModel.CameraMessage = "正在释放";
        try { await camera.ReleaseCameraAsync(); }
        catch (Exception ex) { ShowError(ex, modal: false); }
        if (IsRecording && recorder?.CameraTrackRecorder == camera) UpdateCameraState(camera);
    }
    void UpdateCameraState(Recorder? camera)
    {
        if (camera?.VideoIsolated != true) return;
        ViewModel.CameraAvailable = false;
        ViewModel.CameraImage = null;
        ViewModel.CameraMessage = camera.CameraReleasePending ? "正在释放" : "未录摄像头";
    }
    async Task TickAsync()
    {
        if (disposed) return;
        if (!IsBusy && bridge?.StopCompleted == true)
        {
            bridge = null;
            ViewModel.CameraMessage = IdleCameraMessage;
            if (ViewModel.Phase == "共享已停止")
            {
                ViewModel.Phase = "准备就绪";
                ViewModel.Detail = ModeDetail();
                LastError = null;
            }
            SyncSharing();
            UpdatePreviewState();
        }
        if (bridge != null && (!IsBusy || IsRecording)) SyncSharing();
        if (!IsRecording && !IsBusy && recorder != null && !recorder.CleanupPending) { recorder = null; SyncControls(); UpdatePreviewState(); }
        if (!IsBusy && recorder?.CleanupPending != true) await UpdateIdlePreviewAsync();
        ViewModel.CanSkipCamera = IsBusy && !IsRecording && options.IncludesCamera && recorder?.CameraTrackRecorder?.CanSkipCamera == true;
        if (ViewModel.CanSkipCamera) ViewModel.Detail = "话筒已启动 · 等待摄像头，可跳过人像";
        if (!IsRecording || recorder == null) return;
        recorder.PreviewEnabled = PreviewWanted;
        ViewModel.Timecode = FormatTimecode(recorder.Seconds);
        UpdateCameraState(recorder.CameraTrackRecorder);
        ViewModel.MicLevel = Math.Clamp(recorder.MicrophonePeak * 100, 0, 100);
        bool degraded = recorder.IsDegraded;
        ViewModel.IsDegraded = degraded;
        if (degraded)
        {
            ViewModel.Phase = "正在录制 · 有提醒";
            ViewModel.Detail = recorder.CameraReleasedByUser && recorder.CameraTrackRecorder?.HasActiveAudio == true && recorder.ActiveWarning == Recorder.ReleaseNotice
                ? (recorder.MicrophonePeak > .001 ? "人像已停 · ● 收到话筒声音" : "人像已停 · ○ 话筒静音")
                : recorder.ActiveWarning ?? "部分轨道已降级，其余轨道继续录制";
            ViewModel.HasWarning = true;
        }
        else
        {
            ViewModel.Phase = "正在录制";
            ViewModel.Detail = options.Mode == "meeting" ? (options.SystemAudio ? "录桌面和系统声 · 话筒另存 WAV" : "仅录桌面和独立话筒 · 系统声已关") : options.IncludesCamera ? (recorder.MicrophonePeak > .001 ? "正在写入本机 · ● 收到话筒声音" : "正在写入本机 · ○ 话筒静音") : !options.SystemAudio ? "正在写入本机 · 系统声音已关闭" : recorder.Peak > .001 ? "正在写入本机 · ● 收到系统声音" : "正在写入本机 · ○ 系统声音静音";
        }
        UpdatePreviewState();
        if (recorder.Completion != null)
        {
            await StopRecordingAsync(recorder.Failure, background: true);
            return;
        }
        host.TickEdge();
    }
    bool PreviewWanted => !disposed && host.IsVisible && !host.IsMinimized && ViewModel.PreviewVisible && !host.IsDocked;
    public static string FormatTimecode(double elapsed) { long seconds = (long)Math.Max(0, elapsed); return $"{seconds / 3600:00}:{seconds / 60 % 60:00}:{seconds % 60:00}"; }
    public void SetTestOutput(string directory) { if (IsBusy) throw new InvalidOperationException(); root = directory; }
    public void SetMode(string mode, bool persist = true)
    {
        if (!CanChangeStealth || mode is not ("camera" or "desktop" or "both" or "meeting")) return;
        string previous = options.Mode; options.Mode = mode;
        try { if (persist) options.Save(); }
        catch (Exception ex) { options.Mode = previous; ShowError(ex); return; }
        ViewModel.Mode = mode;
        if (ViewModel.Phase is "未检测到摄像头" or "摄像头不可用") ViewModel.Phase = "准备就绪";
        ViewModel.CameraImage = null; ViewModel.DesktopImage = null; ViewModel.MicLevel = 0; ViewModel.CameraMessage = IdleCameraMessage;
        ViewModel.CameraAvailable = true; ViewModel.Detail = ModeDetail();
        nextDesktopPreviewAttempt = DateTime.MinValue;
        SyncControls(); UpdatePreviewState(); _ = UpdateIdlePreviewAsync();
    }
    public void TogglePreview()
    {
        ViewModel.PreviewVisible = !ViewModel.PreviewVisible;
        if (ViewModel.PreviewVisible) nextDesktopPreviewAttempt = DateTime.MinValue;
        if (recorder != null) recorder.PreviewEnabled = PreviewWanted;
        _ = UpdateIdlePreviewAsync();
    }
    public void VisibilityChanged()
    {
        if (PreviewWanted) nextDesktopPreviewAttempt = DateTime.MinValue;
        SyncControls();
        if (recorder != null) recorder.PreviewEnabled = PreviewWanted;
        _ = UpdateIdlePreviewAsync();
    }
    public void SetSettingsOpen(bool value)
    {
        settingsOpen = value;
        if (!value)
        {
            nextDesktopPreviewAttempt = DateTime.MinValue;
            if (ViewModel.Phase == "准备就绪") ViewModel.Detail = ModeDetail();
        }
        _ = UpdateIdlePreviewAsync();
    }
    public Task ReleaseIdleForSettingsAsync() => StopIdlePreviewAsync();
    public void DetectDevices()
    {
        if (!CanChangeStealth) return;
        nextDesktopPreviewAttempt = DateTime.MinValue;
        ViewModel.CameraAvailable = true; ViewModel.CameraMessage = IdleCameraMessage;
        RefreshDevices(); SyncControls(); _ = UpdateIdlePreviewAsync();
    }
    void RefreshDevices()
    {
        try
        {
            if (options.ScreenId.Length == 0) options.ScreenId = Screen.PrimaryScreen?.DeviceName ?? "";
            selectedAudio = null;
            selectedAudio = CoreAudio.Devices().FirstOrDefault(x => x.Id == options.AudioId);
        }
        catch (Exception ex) { ShowError(ex); }
    }
    public void ChangeOutputDirectory(string directory)
    {
        if (!CanChangeStealth) return;
        try { Directory.CreateDirectory(Path.GetDirectoryName(preference)!); File.WriteAllText(preference, directory); root = directory; }
        catch (Exception ex) { ShowError(ex); }
    }
    public async Task RecoverAsync()
    {
        if (!CanChangeStealth) return;
        ViewModel.IsBusy = true; SyncControls();
        var recoveryRecorder = new Recorder(Tools);
        try
        {
            await StopIdlePreviewAsync();
            var recovered = await recoveryRecorder.RecoverUnfinishedAsync(root);
            host.Notify(recovered.Length == 0 ? "未找到可恢复的未完成素材。正在录制的目录会跳过。" : $"已生成 {recovered.Length} 份恢复副本。请在素材目录的 Recovery 文件夹检查音画。原素材保留。", "素材恢复");
        }
        catch (Exception ex) { host.Notify(ex.Message, "恢复未完成，原素材保留"); }
        finally
        {
            ViewModel.IsBusy = false;
            if (recoveryRecorder.CleanupPending)
            {
                recorder = recoveryRecorder; ViewModel.Phase = "素材需要检查";
                ViewModel.Detail = "恢复进程尚未退出，暂不可再次录制或恢复。可退出后重新打开。";
            }
            SyncControls(); _ = UpdateIdlePreviewAsync();
        }
    }
    async Task StopIdlePreviewAsync()
    {
        await idlePreviewGate.WaitAsync();
        try { await StopIdlePreviewCoreAsync(); }
        finally { idlePreviewGate.Release(); }
    }
    async Task StopIdlePreviewCoreAsync()
    {
        var current = idlePreview;
        ClearPreview(camera: true); ClearPreview(camera: false);
        if (current != null) { await current.StopAsync(); current.Dispose(); idlePreview = null; }
    }
    async Task UpdateIdlePreviewAsync()
    {
        if (LayoutOnly || disposed || !await idlePreviewGate.WaitAsync(0)) return;
        try
        {
            var screen = Screen.AllScreens.FirstOrDefault(x => x.DeviceName == options.ScreenId);
            bool wanted = PreviewWanted && options.IncludesDesktop && !settingsOpen && !IsBusy && recorder?.CleanupPending != true && screen != null;
            if (idlePreview != null && (!wanted || idleDesktopId != options.ScreenId || idlePreview.Bounds != screen!.Bounds || idlePreview.HasExited)) await StopIdlePreviewCoreAsync();
            // Start desktop independently of camera discovery, including the no-camera case.
            if (wanted && PreviewWanted && !IsBusy && idlePreview == null && DateTime.UtcNow >= nextDesktopPreviewAttempt)
            {
                nextDesktopPreviewAttempt = DateTime.UtcNow.AddSeconds(5);
                ClearPreview(camera: false);
                int generation = idlePreviewGeneration;
                string screenId = options.ScreenId;
                idleDesktopId = screenId;
                idlePreview = new IdlePreview(Tools, screen!.Bounds, bytes => QueueFrame(bytes, false,
                    () => !IsBusy && !settingsOpen && generation == idlePreviewGeneration && screenId == options.ScreenId && options.IncludesDesktop && PreviewWanted));
            }
        }
        catch (Exception ex) when (ex is IOException or System.ComponentModel.Win32Exception or InvalidOperationException or TimeoutException)
        {
            UpdatePreviewState();
            // Preview failure must not block a desktop-only recording.
        }
        finally { idlePreviewGate.Release(); }
    }
    void ClearPreview(bool camera)
    {
        if (camera)
        {
            ViewModel.CameraImage = null; ViewModel.MicLevel = 0;
            if (ViewModel.CameraAvailable) ViewModel.CameraMessage = IdleCameraMessage;
        }
        else { idlePreviewGeneration++; ViewModel.DesktopImage = null; }
        UpdatePreviewState();
    }
    void QueueFrame(byte[] bytes, bool camera, Func<bool> valid)
    {
        if (disposed) return;
        if (camera ? Interlocked.Exchange(ref pendingCameraPreview, 1) != 0 : Interlocked.Exchange(ref pendingPreview, 1) != 0) return;
        try
        {
            dispatcher.BeginInvoke(DispatcherPriority.Render, new Action(() =>
            {
                try
                {
                    if (disposed || !valid()) return;
                    var image = DecodeFrame(bytes);
                    if (camera) { ViewModel.CameraImage = image; ViewModel.CameraAvailable = true; ViewModel.CameraMessage = ""; }
                    else ViewModel.DesktopImage = image;
                    UpdatePreviewState();
                }
                catch (Exception ex) when (ex is ArgumentException or IOException or NotSupportedException or FormatException or System.Runtime.InteropServices.COMException) { }
                finally { ClearPending(camera); }
            }));
        }
        catch (InvalidOperationException) { ClearPending(camera); }
    }
    void ClearPending(bool camera) { if (camera) Interlocked.Exchange(ref pendingCameraPreview, 0); else Interlocked.Exchange(ref pendingPreview, 0); }
    internal static BitmapSource DecodeFrame(byte[] bytes)
    {
        using var input = new MemoryStream(bytes);
        var image = new BitmapImage(); image.BeginInit(); image.CacheOption = BitmapCacheOption.OnLoad; image.StreamSource = input; image.EndInit(); image.Freeze(); return image;
    }
    void UpdatePreviewState() => ViewModel.PreviewState =
        options.IncludesCamera && recorder?.CameraReleasedByUser == true && IsRecording ? (recorder.CameraTrackRecorder?.CameraReleasePending == true ? "正在释放摄像头" : "本次人像录制已停") :
        options.IncludesCamera && !ViewModel.CameraAvailable ? "摄像头不可用" :
        !IsBusy && Sharing ? "录制时显示预览" :
        !IsBusy && options.IncludesCamera ? (recorder?.CleanupPending == true ? "设备释放中" : "录制时开启摄像头") :
        options.Mode == "meeting" ? "摄像头留给会议软件" :
        (options.IncludesCamera ? ViewModel.CameraImage : ViewModel.DesktopImage) == null ? "等待预览" : "实时画面";
    public async Task StartRecordingAsync()
    {
        if (IsBusy || IsRecording || recorder?.CleanupPending == true || bridge?.Healthy == false) return;
        if (!StealthInCapture && !Automation && !host.ConfirmVisibleRecording()) return;
        LastError = null; ViewModel.IsDegraded = false; ViewModel.Timecode = "00:00:00"; ViewModel.HasTimecode = false; ViewModel.IsBusy = true; ViewModel.Phase = "正在准备…"; SyncControls();
        try
        {
            await StopIdlePreviewAsync();
            if (StealthInCapture && !excluded) throw new InvalidOperationException("小窗排除设置未成功，取消录制");
            RefreshDevices();
            string id = options.ScreenId;
            Screen screen = !options.IncludesDesktop || id.Length == 0 ? Screen.PrimaryScreen! : Screen.AllScreens.FirstOrDefault(x => x.DeviceName == id) ?? throw new InvalidOperationException("所选显示器已断开");
            var audioDevice = selectedAudio;
            if (options.IncludesDesktop && options.SystemAudio && audioDevice == null) throw new InvalidOperationException("请选择系统声音输出设备");
            SetThreadExecutionState(0x80000001);
            var current = new Recorder(Tools) { Bridge = bridge, PreviewEnabled = ViewModel.PreviewVisible };
            recorder = current;
            void ReceiveRecordingCamera(byte[] bytes) => QueueFrame(bytes, true, () => recorder == current && IsRecording && PreviewWanted && options.IncludesCamera && current.CameraTrackRecorder?.HasActiveVideo == true);
            current.CameraPreview = ReceiveRecordingCamera;
            current.Preview = bytes => { if (!options.IncludesDesktop) ReceiveRecordingCamera(bytes); else QueueFrame(bytes, false, () => recorder == current && IsBusy && PreviewWanted); };
            ViewModel.CameraImage = null; ViewModel.DesktopImage = null; ViewModel.CameraAvailable = true; ViewModel.CameraMessage = "等待画面";
            await current.StartAsync(root, screen.Bounds, audioDevice?.Id ?? "", options.Quality, options.SystemAudio, options.OutputProfile, StealthInCapture, options.Mode, options.CameraId, options.MicrophoneId);
            lastFolder = current.Folder; ViewModel.IsRecording = true; ViewModel.HasTimecode = true; host.ResetIdle();
            ViewModel.Phase = "正在录制"; UpdateCameraState(current.CameraTrackRecorder); SyncControls(); await TickAsync();
        }
        catch (Exception ex)
        {
            ViewModel.CanSkipCamera = false;
            lastFolder = recorder?.Folder; if (recorder?.CleanupPending != true) recorder = null; ViewModel.IsBusy = false;
            ClearPreview(camera: true); SetThreadExecutionState(0x80000000); ViewModel.Phase = "素材需要检查"; ShowError(ex); SyncControls();
            if (recorder?.CleanupPending == true) ViewModel.Detail = "后台资源尚未释放，暂不可再次录制。可退出后重新打开恢复原素材。";
        }
    }
    public async Task StopRecordingAsync(string? reason = null, bool background = false)
    {
        if (!IsRecording || recorder == null) return;
        ViewModel.IsRecording = false; ViewModel.IsDegraded = false; host.Reveal(false); ViewModel.Phase = "正在保存…"; ViewModel.Detail = "正在合成音画，请勿退出或拔盘"; SyncControls();
        var current = recorder;
        try
        {
            await current.StopAsync(reason);
            ViewModel.Phase = current.Failure == null ? "录制已保存" : "素材需要检查";
            ViewModel.Detail = current.Failure ?? (current.CameraReleasedByUser ? "人像已提前停止 · 话筒另存 WAV" : options.Mode == "camera" ? "camera.mp4" : options.Mode == "both" ? "camera.mp4 + desktop.mp4" : options.Mode == "meeting" ? "desktop.mp4 + microphone.wav" : "desktop.mp4") + " · 请检查音画后交付";
            if (current.Failure != null) LastError = new InvalidOperationException(current.Failure);
        }
        catch (Exception ex) { ViewModel.Phase = "素材需要检查"; ShowError(ex, modal: !background); }
        finally
        {
            ViewModel.CameraAvailable = true; ClearPreview(camera: true);
            ViewModel.IsBusy = false; if (!current.CleanupPending) recorder = null; SetThreadExecutionState(0x80000000); SyncControls(); UpdatePreviewState();
            if (current.CleanupPending) ViewModel.Detail = "素材需要检查；后台资源尚未释放，暂不可再次录制。可退出后重新打开恢复原素材。";
            _ = UpdateIdlePreviewAsync();
        }
    }
    void SyncControls()
    {
        ViewModel.HasWarning = ViewModel.IsDegraded || LastError != null || recorder?.CleanupPending == true || (StealthInCapture && !excluded);
        ViewModel.CanChange = CanChangeStealth; ViewModel.CanStart = CanStartRecording && (!options.IncludesCamera || ViewModel.CameraMessage != "未检测到摄像头");
        ControlsChanged?.Invoke();
    }
    public void SetStealthInCapture(bool value, bool persist = true)
    {
        if (!CanChangeStealth || value == StealthInCapture) return;
        bool previous = StealthInCapture; options.StealthInCapture = value;
        try { if (persist) options.Save(); }
        catch (Exception ex) { options.StealthInCapture = previous; ShowError(ex); return; }
        ApplyCaptureVisibility();
    }
    public void ApplyCaptureVisibility()
    {
        excluded = host.ApplyCaptureVisibility(StealthInCapture); ViewModel.Stealth = StealthInCapture; SyncControls();
        if (StealthInCapture && !excluded) { ViewModel.Phase = "素材需要检查"; ViewModel.Detail = "小窗未能隐藏，请关闭「在录屏里隐身」后重试，或反馈此问题"; }
        else if (ViewModel.Detail == "小窗未能隐藏，请关闭「在录屏里隐身」后重试，或反馈此问题") { ViewModel.Phase = "准备就绪"; ViewModel.Detail = ModeDetail(); }
    }
    public void HandleSystemMessage(int message, IntPtr parameter)
    {
        if (message == 0x218 && parameter.ToInt32() == 4)
        {
            if (IsRecording)
                dispatcher.BeginInvoke(new Action(async () => await StopRecordingAsync("系统即将进入睡眠，已保留并汇总当前录制素材", background: true)));
            if (bridge != null)
            {
                _ = bridge.StopAsync();
                if (!IsBusy) { ViewModel.Phase = "共享已停止"; ViewModel.Detail = "系统即将休眠，恢复后请重新开启共享"; }
                SyncSharing();
            }
        }
        else if (message == 0x7E && IsRecording)
            dispatcher.BeginInvoke(new Action(async () => await HandleDisplayChangeAsync()));
        if ((message == 0x219 || message == 0x7E) && !IsBusy) dispatcher.BeginInvoke(new Action(DetectDevices));
    }
    internal async Task HandleDisplayChangeAsync()
    {
        if (!IsRecording || recorder == null || !options.IncludesDesktop) return;
        var screens = Screen.AllScreens.Select(s => (s.DeviceName, s.Bounds));
        if (!Recorder.ShouldIsolateDesktopForDisplayChange(options.IncludesDesktop, options.ScreenId, recorder.CaptureBounds, screens))
            return;
        await recorder.IsolateDesktopVideoAsync("目标显示器已断开或分辨率变化，已暂停桌面画面，其余轨道继续");
    }
    public void OpenMaterialFolder()
    {
        try { string path = lastFolder ?? root; Directory.CreateDirectory(path); Process.Start(new ProcessStartInfo(path) { UseShellExecute = true }); }
        catch (Exception ex) { ShowError(ex); }
    }
    void ShowError(Exception ex, bool modal = true) { host.Reveal(false); LastError = ex; ViewModel.HasWarning = true; ViewModel.Detail = ex.Message; if (modal && !Automation && !IsRecording) host.ShowError(ex); }
    internal void SetRecordingLayoutForTest(bool value)
    {
        ViewModel.IsRecording = value; ViewModel.HasTimecode = value; ViewModel.Timecode = "00:12:34"; ViewModel.Phase = value ? "正在录制" : "准备就绪"; SyncControls();
    }
    internal void SetNoCameraLayoutForTest()
    {
        ViewModel.CameraAvailable = false; ViewModel.CameraImage = null; ViewModel.DesktopImage = null; ViewModel.MicLevel = 0; ViewModel.CameraMessage = "未检测到摄像头";
        ViewModel.Phase = "未检测到摄像头"; ViewModel.Detail = "连接摄像头后点「重新检测」，或切换到「桌面」"; SyncControls(); UpdatePreviewState();
    }
    public void Dispose()
    {
        disposed = true; timer.Stop(); _ = bridge?.StopAsync(); idlePreview?.Dispose(); idlePreview = null;
    }
    [DllImport("kernel32.dll")] static extern uint SetThreadExecutionState(uint flags);
}
