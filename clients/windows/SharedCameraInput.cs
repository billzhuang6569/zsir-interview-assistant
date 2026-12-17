using System.Buffers;
using System.Diagnostics;
using System.Runtime.InteropServices.WindowsRuntime;
using Windows.Graphics.Imaging;
using Windows.Media.Capture;
using Windows.Media.Capture.Frames;
using Windows.Media.MediaProperties;

namespace ZSirCapture;

internal sealed class SharedCameraInput
{
    readonly MediaCapture capture = new();
    readonly CameraDevice device;
    CameraFramePipe? pipe;
    readonly HdCameraBridge? bridge;
    MediaFrameSource? source;
    public uint SourceWidth { get; private set; }
    public uint SourceHeight { get; private set; }
    public CameraFormat Format { get; private set; } = null!;
    readonly CancellationTokenSource cancellation = new();
    readonly object gate = new();
    MediaFrameReader? reader;
    Task? startup, stop;
    volatile Exception? failure;
    int reading;
    long capturedFrames, lastFrameQpc;
    public string PipePath => pipe?.Path ?? throw new InvalidOperationException("摄像头未启动");
    public Task? StopCompletion { get { lock (gate) return stop; } }
    public Exception? Failure => failure ?? pipe?.Failure;
    public long CapturedFrames => Interlocked.Read(ref capturedFrames);
    public long DroppedFrames => pipe?.DroppedFrames ?? 0;
    public double SourceIdleSeconds { get { long last = Interlocked.Read(ref lastFrameQpc); return last == 0 ? 0 : Stopwatch.GetElapsedTime(last).TotalSeconds; } }

    public SharedCameraInput(CameraDevice device, HdCameraBridge? bridge = null) { this.device = device; this.bridge = bridge; }

    static MediaCaptureInitializationSettings Settings(CameraDevice device, bool owner = false) => new() {
        VideoDeviceId = device.Id, StreamingCaptureMode = StreamingCaptureMode.Video,
        SharingMode = owner ? MediaCaptureSharingMode.ExclusiveControl : MediaCaptureSharingMode.SharedReadOnly, MemoryPreference = MediaCaptureMemoryPreference.Cpu
    };

    static IEnumerable<MediaFrameSource> VideoSources(MediaCapture capture) => capture.FrameSources.Values
        .Where(s => s.Info.SourceKind == MediaFrameSourceKind.Color &&
            s.Info.MediaStreamType is MediaStreamType.VideoRecord or MediaStreamType.VideoPreview);

    static MediaFrameSource Source(MediaCapture capture) => VideoSources(capture)
        .Where(s => s.CurrentFormat?.VideoFormat != null)
        .OrderByDescending(s => (long)s.CurrentFormat.VideoFormat.Width * s.CurrentFormat.VideoFormat.Height)
        .ThenByDescending(s => s.Info.MediaStreamType == MediaStreamType.VideoRecord).FirstOrDefault()
        ?? throw new IOException("此摄像头未提供可共享的彩色画面，请检查驱动或选择其他摄像头");

    // Only an explicit sharing session may negotiate the physical format.
    static async Task<MediaFrameSource> SelectHdAsync(MediaCapture capture, CancellationToken token)
    {
        var candidates = from stream in VideoSources(capture)
                         from format in stream.SupportedFormats
                         where format.VideoFormat is { Width: 1920, Height: 1080 } && format.FrameRate.Denominator != 0
                         let rate = (double)format.FrameRate.Numerator / format.FrameRate.Denominator
                         where rate >= 20 && rate <= 60
                         let preferred = format.Subtype.ToUpperInvariant() is "NV12" or "YUY2" or "MJPG" or "RGB32" or "ARGB32"
                         orderby preferred descending, Math.Abs(rate - 30), stream.Info.MediaStreamType == MediaStreamType.VideoRecord descending
                         select (stream, format);
        Exception? error = null;
        foreach (var (stream, format) in candidates)
        {
            token.ThrowIfCancellationRequested();
            try { await stream.SetFormatAsync(format); return stream; }
            catch (Exception ex) when (ex is not OutOfMemoryException) { error = ex; }
        }
        throw new IOException("摄像头无法开启 1920×1080 高清视频，请检查设备规格，先关闭飞书中的实体摄像头。", error);
    }

    internal static async Task<CameraFormat> ReadFormatAsync(CameraDevice device)
    {
        using var capture = new MediaCapture();
        await capture.InitializeAsync(Settings(device));
        return CurrentFormat(Source(capture));
    }

    internal static (int Width, int Height) ReaderSize(int width, int height)
    {
        var size = RecordingOptions.OutputSize("balanced", width, height);
        int shortEdge = Math.Min(size.Width, size.Height);
        if (shortEdge <= 1080) return size;
        return (size.Width * 1080 / shortEdge & ~1, size.Height * 1080 / shortEdge & ~1);
    }

    static CameraFormat CurrentFormat(MediaFrameSource source)
    {
        var current = source.CurrentFormat;
        var size = ReaderSize(checked((int)current.VideoFormat.Width), checked((int)current.VideoFormat.Height));
        return new(null, "bgra", size.Width, size.Height,
            current.FrameRate.Denominator == 0 ? 30 : (double)current.FrameRate.Numerator / current.FrameRate.Denominator);
    }

    public Task StartAsync() { lock (gate) return startup ??= StartCoreAsync(); }

    async Task StartCoreAsync()
    {
        try
        {
            cancellation.Token.ThrowIfCancellationRequested();
            capture.Failed += CaptureFailed;
            await capture.InitializeAsync(Settings(device, bridge != null));
            cancellation.Token.ThrowIfCancellationRequested();
            source = bridge == null ? Source(capture) : await SelectHdAsync(capture, cancellation.Token);
            cancellation.Token.ThrowIfCancellationRequested();
            var original = source.CurrentFormat.VideoFormat;
            SourceWidth = original.Width;
            SourceHeight = original.Height;
            if (bridge != null && (SourceWidth != 1920 || SourceHeight != 1080))
                throw new IOException("摄像头未提供真实 1080p 画面");
            Format = CameraDevices.ChooseFormat([CurrentFormat(source)]);
            if (bridge == null) pipe = new CameraFramePipe(Format.Width, Format.Height);
            cancellation.Token.ThrowIfCancellationRequested();
            // Conversion affects this reader only. Never call SetFormatAsync on the shared device.
            reader = bridge != null
                ? await capture.CreateFrameReaderAsync(source, MediaEncodingSubtypes.Argb32)
                : await capture.CreateFrameReaderAsync(source, MediaEncodingSubtypes.Argb32,
                    new BitmapSize { Width = (uint)Format.Width, Height = (uint)Format.Height });
            cancellation.Token.ThrowIfCancellationRequested();
            reader.AcquisitionMode = MediaFrameReaderAcquisitionMode.Realtime;
            reader.FrameArrived += FrameArrived;
            var status = await reader.StartAsync();
            if (status != MediaFrameReaderStartStatus.Success) throw new IOException("无法读取共享摄像头画面：" + status);
        }
        catch (Exception ex) { failure = ex; pipe?.RequestStop(); throw; }
    }

    void CaptureFailed(MediaCapture sender, MediaCaptureFailedEventArgs args)
    {
        failure = new IOException($"共享摄像头中断：{args.Message} (0x{args.Code:X8})");
        pipe?.RequestStop();
    }

    void FrameArrived(MediaFrameReader sender, MediaFrameArrivedEventArgs args)
    {
        if (cancellation.IsCancellationRequested || Interlocked.Exchange(ref reading, 1) != 0) return;
        byte[]? buffer = null;
        try
        {
            long now = Stopwatch.GetTimestamp();
            if (failure != null || cancellation.IsCancellationRequested) return;
            // A 50/60 Hz-only mode need not copy twice the recording frame rate.
            if (bridge != null && lastFrameQpc != 0 && Stopwatch.GetElapsedTime(lastFrameQpc, now).TotalMilliseconds < 25) return;
            using var frame = sender.TryAcquireLatestFrame();
            using var bitmap = frame?.VideoMediaFrame?.SoftwareBitmap;
            if (bitmap == null) return;
            if (source?.CurrentFormat?.VideoFormat is not { } current)
                throw new IOException("摄像头已断开或不再提供视频");
            if (current.Width < Format.Width || current.Height < Format.Height ||
                (bridge != null && (current.Width != 1920 || current.Height != 1080)))
                throw new IOException("摄像头源分辨率已变化，已停止人像采集以避免放大低清画面");
            if (bitmap.PixelWidth != Format.Width || bitmap.PixelHeight != Format.Height || bitmap.BitmapPixelFormat != BitmapPixelFormat.Bgra8)
                throw new IOException("共享摄像头转换后的画面格式发生变化，已保留原始素材");
            int bytes = checked(Format.Width * Format.Height * 4);
            buffer = ArrayPool<byte>.Shared.Rent(bytes);
            bitmap.CopyToBuffer(buffer.AsBuffer(0, bytes));
            Interlocked.Increment(ref capturedFrames);
            Interlocked.Exchange(ref lastFrameQpc, now);
            var owned = buffer; buffer = null;
            if (bridge != null) bridge.Publish(owned);
            else pipe!.Offer(owned);
        }
        catch (Exception ex) { failure = ex; pipe?.RequestStop(); }
        finally { if (buffer != null) ArrayPool<byte>.Shared.Return(buffer); Volatile.Write(ref reading, 0); }
    }

    public Task StopAsync()
    {
        lock (gate)
        {
            cancellation.Cancel(); pipe?.RequestStop();
            return stop ??= StopCoreAsync();
        }
    }

    async Task StopCoreAsync()
    {
        try
        {
            // A late initialization must settle before disposal, so it cannot reopen the camera.
            if (startup != null) try { await startup; } catch { }
            if (reader != null) { reader.FrameArrived -= FrameArrived; await reader.StopAsync(); }
        }
        finally
        {
            while (Volatile.Read(ref reading) != 0) await Task.Delay(1);
            try { reader?.Dispose(); }
            finally
            {
                capture.Failed -= CaptureFailed;
                try { capture.Dispose(); }
                finally { if (pipe != null) { pipe.RequestStop(); await pipe.Completion; } }
            }
        }
    }
}
