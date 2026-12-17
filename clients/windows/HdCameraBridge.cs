using System.Buffers;
using System.Diagnostics;
using System.IO.MemoryMappedFiles;
using System.Runtime.InteropServices;

namespace ZSirCapture;

// One physical reader per explicit sharing session. A take owns only its own pipe.
// Native consumers never hold a lock or signal the camera thread.
internal sealed class HdCameraBridge(CameraDevice device)
{
    const int Bytes = 1920 * 1080 * 4;
    const int Capacity = 64 + 2 * Bytes;
    readonly object gate = new();
    readonly TaskCompletionSource first = new(TaskCreationOptions.RunContinuationsAsynchronously);
    EventWaitHandle? writer;
    MemoryMappedFile? mapping;
    MemoryMappedViewAccessor? view;
    SharedCameraInput? input;
    CameraFramePipe? sink;
    int sequence;
    long last;
    Task? stop;
    bool closing;
    public CameraDevice Device => device;
    public CameraFormat Format => input?.Format ?? new(null, "bgra", 1920, 1080, 30);
    public Exception? Failure => input?.Failure;
    public double IdleSeconds { get { long tick = Interlocked.Read(ref last); return tick == 0 ? 0 : Stopwatch.GetElapsedTime(tick).TotalSeconds; } }
    public bool StopCompleted => stop?.IsCompleted == true;
    public bool Healthy => !closing && first.Task.IsCompletedSuccessfully && Failure == null && IdleSeconds < 2;
    public bool Stopping => closing;
    [DllImport("kernel32.dll")] static extern uint GetTickCount();

    public async Task StartAsync()
    {
        try
        {
            // A paused graph can retain a read handle across sessions. Only a new
            // writer lease may reuse that section, never overwrite a live publisher.
            writer = new EventWaitHandle(false, EventResetMode.ManualReset, @"Local\ZSir.Camera.HD.v1.Writer", out bool created);
            if (!created) throw new IOException("已有其他高清共享会话");
            mapping = MemoryMappedFile.CreateOrOpen(@"Local\ZSir.Camera.HD.v1", Capacity, MemoryMappedFileAccess.ReadWrite);
            view = mapping.CreateViewAccessor(0, Capacity, MemoryMappedFileAccess.ReadWrite);
            view.Write(0, 0);
            sequence = view.ReadInt32(8);
        }
        catch (IOException ex) { throw new IOException("共享通道暂不可用，请关闭其他助手或重开飞书视频后重试。", ex); }
        if (CameraDevices.Fake && device.Id == "test-hd") return;
        input = new SharedCameraInput(device, this);
        await input.StartAsync().WaitAsync(TimeSpan.FromSeconds(12));
        await first.Task.WaitAsync(TimeSpan.FromSeconds(5));
        if (!Healthy) throw new IOException("未收到稳定的 1080p 摄像头画面");
    }

    public CameraFramePipe Attach()
    {
        lock (gate)
        {
            if (view == null || !Healthy || sink != null)
                throw new IOException("高清共享未就绪，请先检查飞书画面再重试");
            return sink = new CameraFramePipe(1920, 1080);
        }
    }

    public Task Detach(CameraFramePipe pipe)
    {
        lock (gate)
        {
            if (sink == pipe) sink = null;
            pipe.RequestStop();
            return pipe.Completion;
        }
    }

    // Takes ownership, including on shutdown. Publish a complete slot before switching index.
    public void Publish(byte[] pixels)
    {
        try
        {
            lock (gate)
            {
                if (view == null) return;
                int next = unchecked(sequence + 1);
                if (next == 0) next = 1;
                view.Write(8, next);
                Thread.MemoryBarrier();
                view.WriteArray(64 + (next & 1) * Bytes, pixels, 0, Bytes);
                view.Write(4, GetTickCount());
                Thread.MemoryBarrier();
                view.Write(0, sequence = next);
                Interlocked.Exchange(ref last, Stopwatch.GetTimestamp());
                first.TrySetResult();
                if (sink == null) return;
                var owned = pixels;
                pixels = null!;
                sink.Offer(owned);
            }
        }
        finally { if (pixels != null) ArrayPool<byte>.Shared.Return(pixels); }
    }

    public Task StopAsync()
    {
        // Stop is initiated on the controller thread. Release the producer lock
        // before invoking the driver, which can wait for a final callback.
        if (stop != null) return stop;
        lock (gate)
        {
            closing = true;
            view?.Write(0, 0);
            view?.Dispose();
            view = null;
            mapping?.Dispose();
            writer?.Dispose();
            sink?.RequestStop();
            first.TrySetCanceled();
        }
        return stop = input?.StopAsync() ?? Task.CompletedTask;
    }
}
