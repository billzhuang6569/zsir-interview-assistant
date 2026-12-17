using System.Buffers;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

namespace ZSirCapture;

internal sealed record AudioGap(long StartFrame, long EndFrame, double StartSeconds, double EndSeconds, string Reason);

// RF64 keeps the native mix format and supports recordings larger than 4 GB.
internal sealed class AudioFile : IDisposable
{
    readonly FileStream stream;
    readonly BinaryWriter writer;
    readonly int blockAlign;
    readonly long dataStart;
    readonly byte[] zeros = new byte[65536];
    public long Frames { get; private set; }
    public AudioFile(string path, byte[] format, int alignment)
    {
        blockAlign = alignment;
        stream = new(path, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.Read);
        writer = new(stream, Encoding.ASCII, leaveOpen: true);
        writer.Write("RF64"u8); writer.Write(uint.MaxValue); writer.Write("WAVEds64"u8); writer.Write(28u);
        writer.Write(0L); writer.Write(0L); writer.Write(0L); writer.Write(0u);
        writer.Write("fmt "u8); writer.Write((uint)format.Length); writer.Write(format);
        if (format.Length % 2 != 0) writer.Write((byte)0);
        writer.Write("data"u8); writer.Write(uint.MaxValue); dataStart = stream.Position;
        Checkpoint();
    }
    public void PadTo(long frame)
    {
        long bytes = Math.Max(0, frame - Frames) * blockAlign;
        while (bytes > 0) { int count = (int)Math.Min(bytes, zeros.Length); stream.Write(zeros, 0, count); bytes -= count; }
        Frames = Math.Max(Frames, frame);
    }
    public void AppendAt(long frame, byte[] data, int frames)
    {
        PadTo(Math.Max(0, frame));
        int skip = (int)Math.Min(frames, Math.Max(0, Frames - frame));
        stream.Write(data, skip * blockAlign, (frames - skip) * blockAlign);
        Frames += frames - skip;
    }
    public void Checkpoint()
    {
        long end = stream.Position;
        stream.Position = 20;
        writer.Write(end - 8); writer.Write(end - dataStart); writer.Write(Frames);
        stream.Position = end;
        stream.Flush(true);
    }
    public void Dispose() { try { Checkpoint(); } finally { writer.Dispose(); stream.Dispose(); } }
}

// Bounded async PCM sink: WASAPI capture thread copies bytes and releases the driver buffer immediately;
// peak metering, silence padding, disk writes, and RF64 checkpoints run on a dedicated writer thread.
// Overflow drops queued packets cleanly, records the exact lost frame interval, and preserves the QPC
// timeline so subsequent speech is padded to its real position rather than shifted earlier.
internal sealed class AsyncAudioSink : IDisposable
{
    internal const int MaxGapDetails = 64;

    struct Packet
    {
        public long TargetFrame;
        public byte[]? Data;
        public int LengthBytes;
        public int Frames;
        public bool Silent;
    }

    readonly AudioFile file;
    readonly int rate, alignment, bits;
    readonly bool floating;
    readonly long maxBufferedBytes;
    readonly int maxBufferedPackets;
    readonly Action? beforeWrite;
    readonly object gate = new();
    readonly Queue<Packet> queue = new();
    readonly AutoResetEvent signal = new(false);
    readonly List<AudioGap> gaps = [];
    readonly ManualResetEventSlim done = new(false);
    readonly TaskCompletionSource writerCompleted = new(TaskCreationOptions.RunContinuationsAsynchronously);
    readonly Thread writerThread;
    long bufferedBytes, highWaterBytes, droppedPackets, droppedFrames, writtenFrames, lastWriteQpc;
    long totalGapCount, lastGapStartFrame, lastGapEndFrame;
    string? lastGapReason;
    double maxGapSeconds;
    bool hasPendingPad;
    long pendingPadFrame;
    long? finalPadFrame;
    bool closing;
    volatile float peak;
    Exception? failure;

    public float Peak => peak;
    public long WrittenFrames => Interlocked.Read(ref writtenFrames);
    public long LastWriteQpc => Interlocked.Read(ref lastWriteQpc);
    public long DroppedPackets { get { lock (gate) return droppedPackets; } }
    public long DroppedFrames { get { lock (gate) return droppedFrames; } }
    public long HighWaterBytes { get { lock (gate) return highWaterBytes; } }
    public long MaxBufferedBytes => maxBufferedBytes;
    public int MaxBufferedPackets => maxBufferedPackets;
    public int BufferedPackets { get { lock (gate) return queue.Count; } }
    public long TotalGapCount { get { lock (gate) return totalGapCount; } }
    public bool GapsTruncated { get { lock (gate) return totalGapCount > gaps.Count; } }
    public Exception? Failure { get { lock (gate) return failure; } }
    public double TotalDroppedSeconds => rate > 0 ? DroppedFrames / (double)rate : 0;
    public double MaxGapSeconds { get { lock (gate) return maxGapSeconds; } }
    internal bool IsRunning => !writerCompleted.Task.IsCompleted;
    internal Task Completion => writerCompleted.Task;
    public IReadOnlyList<AudioGap> SnapshotGaps() { lock (gate) return gaps.ToArray(); }

    public AsyncAudioSink(AudioFile file, int rate, int alignment, bool floating, int bits, long maxBufferedBytes = 0, Action? beforeWrite = null, int maxBufferedPackets = 0)
    {
        this.file = file;
        this.rate = rate;
        this.alignment = alignment;
        this.floating = floating;
        this.bits = bits;
        this.maxBufferedBytes = maxBufferedBytes > 0 ? maxBufferedBytes : checked((long)rate * alignment * 10);
        // Bound total queued packets (including silent packets) so silent bursts under slow disk cannot grow unbounded.
        int derivedPacketCap = (int)Math.Clamp(
            Math.Ceiling(this.maxBufferedBytes / (double)Math.Max(1L, (long)alignment * Math.Max(1, rate / 200))),
            32, 4096);
        this.maxBufferedPackets = maxBufferedPackets > 0 ? maxBufferedPackets : derivedPacketCap;
        this.beforeWrite = beforeWrite;
        writerThread = new Thread(WriterLoop) { IsBackground = true, Name = "WASAPI async writer" };
        writerThread.Start();
    }

    void SignalLocked() => signal.Set();

    public bool TryEnqueue(long targetFrame, byte[]? rentedBuffer, int lengthBytes, int frames, bool silent)
    {
        int queuedBytes = silent ? 0 : Math.Max(0, lengthBytes);
        long clampedTarget = Math.Max(0, targetFrame);
        lock (gate)
        {
            if (closing || failure != null)
            {
                if (rentedBuffer != null) ArrayPool<byte>.Shared.Return(rentedBuffer);
                return false;
            }
            if ((queuedBytes > 0 && bufferedBytes + queuedBytes > maxBufferedBytes) || queue.Count >= maxBufferedPackets)
            {
                if (rentedBuffer != null) ArrayPool<byte>.Shared.Return(rentedBuffer);
                droppedPackets++;
                droppedFrames += frames;
                RecordGapLocked(clampedTarget, clampedTarget + frames, "buffer_overflow");
                return false;
            }
            queue.Enqueue(new Packet {
                TargetFrame = clampedTarget, Data = rentedBuffer,
                LengthBytes = lengthBytes, Frames = frames, Silent = silent
            });
            bufferedBytes += queuedBytes;
            if (bufferedBytes > highWaterBytes) highWaterBytes = bufferedBytes;
            SignalLocked();
            return true;
        }
    }

    // Coalesce pad requests into a single monotonic target frame so silence under slow disk never queues unbounded PadOnly packets.
    public void RequestPad(long targetFrame)
    {
        long clamped = Math.Max(0, targetFrame);
        lock (gate)
        {
            if (closing || failure != null) return;
            if (hasPendingPad && clamped <= pendingPadFrame) return;
            pendingPadFrame = clamped;
            hasPendingPad = true;
            SignalLocked();
        }
    }

    public void RecordDiscontinuity(long startFrame, long endFrame, string reason)
    {
        lock (gate) RecordGapLocked(Math.Max(0, startFrame), Math.Max(startFrame, endFrame), reason);
    }

    void RecordGapLocked(long startFrame, long endFrame, string reason)
    {
        // Count only contiguous losses as one gap. Even a short interval may contain real speech.
        if (totalGapCount > 0 && lastGapReason == reason && startFrame >= lastGapStartFrame && startFrame <= lastGapEndFrame)
        {
            lastGapEndFrame = Math.Max(lastGapEndFrame, endFrame);
            double mergedSeconds = (lastGapEndFrame - lastGapStartFrame) / (double)Math.Max(1, rate);
            if (mergedSeconds > maxGapSeconds) maxGapSeconds = mergedSeconds;
            if (gaps.Count > 0 && gaps[^1].StartFrame == lastGapStartFrame && gaps[^1].Reason == reason)
                gaps[^1] = gaps[^1] with { EndFrame = lastGapEndFrame, EndSeconds = lastGapEndFrame / (double)Math.Max(1, rate) };
            return;
        }
        totalGapCount++;
        lastGapStartFrame = startFrame;
        lastGapEndFrame = endFrame;
        lastGapReason = reason;
        double seconds = (endFrame - startFrame) / (double)Math.Max(1, rate);
        if (seconds > maxGapSeconds) maxGapSeconds = seconds;
        if (gaps.Count < MaxGapDetails)
            gaps.Add(new AudioGap(startFrame, endFrame, startFrame / (double)Math.Max(1, rate), endFrame / (double)Math.Max(1, rate), reason));
    }

    public void Complete(long padToFrame, TimeSpan timeout)
    {
        lock (gate)
        {
            if (!closing) { finalPadFrame = Math.Max(0, padToFrame); closing = true; SignalLocked(); }
        }
        if (!done.Wait(timeout))
            throw new TimeoutException($"音频异步写盘未在 {timeout.TotalSeconds:0.#} 秒内完成，已保留当前音频文件");
        if (Failure is Exception ex) throw ex;
    }

    public void Dispose()
    {
        bool alreadyClosing;
        lock (gate)
        {
            alreadyClosing = closing;
            if (!closing) { closing = true; SignalLocked(); }
        }
        if (done.Wait(alreadyClosing ? TimeSpan.Zero : TimeSpan.FromSeconds(5)))
        {
            done.Dispose();
            signal.Dispose();
        }
        else
        {
            // Keep synchronization primitives alive until the stalled writer actually exits.
            _ = writerCompleted.Task.ContinueWith(_ =>
            {
                try { done.Dispose(); } catch { }
                try { signal.Dispose(); } catch { }
            }, TaskScheduler.Default);
        }
    }

    void WriterLoop()
    {
        var flush = Stopwatch.StartNew();
        try
        {
            while (true)
            {
                Packet packet = default;
                bool hasPacket = false;
                bool doPad = false;
                long padTarget = 0;
                bool finish = false;
                lock (gate)
                {
                    if (queue.Count > 0)
                    {
                        packet = queue.Dequeue();
                        if (!packet.Silent) bufferedBytes = Math.Max(0, bufferedBytes - Math.Max(0, packet.LengthBytes));
                        hasPacket = true;
                    }
                    else if (hasPendingPad)
                    {
                        padTarget = pendingPadFrame;
                        hasPendingPad = false;
                        doPad = true;
                    }
                    else
                    {
                        finish = closing;
                    }
                }

                if (!hasPacket && !doPad)
                {
                    if (finish)
                    {
                        long? pad;
                        lock (gate) pad = finalPadFrame;
                        if (pad is long target) { file.PadTo(target); Interlocked.Exchange(ref writtenFrames, file.Frames); }
                        file.Checkpoint();
                        peak = 0;
                        break;
                    }
                    if (flush.Elapsed.TotalSeconds >= 5) { file.Checkpoint(); flush.Restart(); }
                    signal.WaitOne(200);
                    continue;
                }

                try
                {
                    beforeWrite?.Invoke();
                    if (doPad)
                    {
                        file.PadTo(padTarget);
                        peak = 0;
                    }
                    else if (packet.Silent || packet.Data == null || packet.LengthBytes <= 0)
                    {
                        file.PadTo(packet.TargetFrame + packet.Frames);
                        peak = 0;
                    }
                    else
                    {
                        peak = ComputePeak(packet.Data, packet.LengthBytes);
                        file.AppendAt(packet.TargetFrame, packet.Data, packet.Frames);
                    }
                    Interlocked.Exchange(ref writtenFrames, file.Frames);
                    Interlocked.Exchange(ref lastWriteQpc, Stopwatch.GetTimestamp());
                }
                finally
                {
                    if (packet.Data != null) ArrayPool<byte>.Shared.Return(packet.Data);
                }

                if (flush.Elapsed.TotalSeconds >= 5) { file.Checkpoint(); flush.Restart(); }
            }
        }
        catch (Exception ex)
        {
            lock (gate)
            {
                failure ??= ex;
                while (queue.Count > 0)
                {
                    var dropped = queue.Dequeue();
                    if (dropped.Data != null) ArrayPool<byte>.Shared.Return(dropped.Data);
                }
                bufferedBytes = 0;
                hasPendingPad = false;
            }
        }
        finally
        {
            try { file.Dispose(); }
            catch (Exception ex) { lock (gate) failure ??= ex; }
            done.Set();
            writerCompleted.TrySetResult();
        }
    }

    float ComputePeak(byte[] bytes, int lengthBytes)
    {
        float value = 0;
        int step = Math.Max(1, bits / 8);
        for (int i = 0; i + step <= lengthBytes; i += step)
        {
            float sample = floating ? BitConverter.ToSingle(bytes, i) : BitConverter.ToInt16(bytes, i) / 32768f;
            if (float.IsFinite(sample)) value = Math.Max(value, Math.Abs(sample));
        }
        return value;
    }
}

internal sealed class Loopback
{
    volatile bool stopping;
    bool requested;
    double stopQpc;
    AsyncAudioSink? sink;
    Task writerCleanup = Task.CompletedTask;
    readonly TaskCompletionSource started = new(TaskCreationOptions.RunContinuationsAsynchronously);
    readonly TaskCompletionSource completed = new(TaskCreationOptions.RunContinuationsAsynchronously);
    internal bool IsActive => requested && !completed.Task.IsCompleted;
    internal Task Cleanup => requested ? completed.Task : Task.CompletedTask;
    public double OriginQpc { get; private set; }
    public double OriginUnix { get; private set; }
    public string DeviceName { get; private set; } = "";
    public int Rate { get; private set; }
    public int Channels { get; private set; }
    public int Discontinuities { get; private set; }
    public long Packets { get; private set; }
    public float Peak => sink?.Peak ?? 0;
    public long WrittenFrames => sink?.WrittenFrames ?? 0;
    public long DroppedPackets => sink?.DroppedPackets ?? 0;
    public long DroppedFrames => sink?.DroppedFrames ?? 0;
    public long HighWaterBytes => sink?.HighWaterBytes ?? 0;
    public long MaxBufferedBytes => sink?.MaxBufferedBytes ?? 0;
    public double TotalDroppedSeconds => sink?.TotalDroppedSeconds ?? 0;
    public double MaxGapSeconds => sink?.MaxGapSeconds ?? 0;
    public long TotalGapCount => sink?.TotalGapCount ?? 0;
    public bool GapsTruncated => sink?.GapsTruncated ?? false;
    public IReadOnlyList<AudioGap> SnapshotGaps() => sink?.SnapshotGaps() ?? Array.Empty<AudioGap>();
    public Exception? Failure { get; private set; }
    public Task StartAsync(string path, string deviceId, bool microphone = false, bool synthetic = false)
    {
        requested = true;
        var thread = new Thread(() => Capture(path, deviceId, microphone, synthetic)) { IsBackground = true, Name = "WASAPI loopback" };
        thread.SetApartmentState(ApartmentState.MTA);
        thread.Start();
        return started.Task;
    }
    internal void RequestStop(double boundaryQpc)
    {
        if (!stopping) { stopQpc = boundaryQpc; stopping = true; }
    }
    public async Task StopAsync()
    {
        if (!requested) return;
        RequestStop(Clock.Qpc);
        try { await completed.Task.WaitAsync(TimeSpan.FromSeconds(15)); }
        catch (TimeoutException)
        {
            Failure ??= new IOException("音频未在 15 秒内结束，原始音频文件已保留");
            throw Failure;
        }
    }
    void CaptureSynthetic(string path)
    {
        Rate = 48000; Channels = 1; DeviceName = "测试麦克风（合成）";
        byte[] format;
        using (var memory = new MemoryStream())
        {
            using var writer = new BinaryWriter(memory);
            writer.Write((ushort)1); writer.Write((ushort)1); writer.Write(Rate);
            writer.Write(Rate * 2); writer.Write((ushort)2); writer.Write((ushort)16); writer.Write((ushort)0);
            format = memory.ToArray();
        }
        var file = new AudioFile(path, format, 2);
        using var asyncSink = new AsyncAudioSink(file, Rate, 2, floating: false, bits: 16);
        sink = asyncSink;
        writerCleanup = asyncSink.Completion;
        double before = Clock.Qpc; OriginUnix = Clock.Unix; OriginQpc = (before + Clock.Qpc) / 2;
        started.TrySetResult();
        long generatedFrames = 0;
        while (!stopping)
        {
            if (asyncSink.Failure is Exception writeFailure) throw writeFailure;
            long target = (long)((Clock.Qpc - OriginQpc) * Rate);
            while (generatedFrames + 480 <= target && !stopping)
            {
                byte[] samples = ArrayPool<byte>.Shared.Rent(960);
                for (int i = 0; i < 480; i++)
                {
                    short value = (short)(Math.Sin((generatedFrames + i) * 2 * Math.PI * 440 / Rate) * 3276);
                    samples[i * 2] = (byte)value; samples[i * 2 + 1] = (byte)(value >> 8);
                }
                asyncSink.TryEnqueue(generatedFrames, samples, 960, 480, silent: false);
                generatedFrames += 480;
                Packets++;
            }
            Thread.Sleep(5);
        }
        asyncSink.Complete((long)Math.Ceiling((stopQpc - OriginQpc) * Rate), TimeSpan.FromSeconds(10));
    }

    void Capture(string path, string deviceId, bool microphone, bool synthetic)
    {
        IMMDeviceEnumerator? enumerator = null; IMMDevice? device = null;
        IAudioClient? client = null; IAudioCaptureClient? capture = null;
        IntPtr formatPtr = IntPtr.Zero;
        bool running = false;
        try
        {
            if (synthetic) { CaptureSynthetic(path); return; }
            enumerator = CoreAudio.Enumerator();
            CoreAudio.Check(deviceId.Length == 0 ? enumerator.GetDefaultAudioEndpoint(microphone ? 1 : 0, 0, out device) : enumerator.GetDevice(deviceId, out device));
            DeviceName = CoreAudio.Name(device);
            var iid = CoreAudio.AudioClientId;
            CoreAudio.Check(device.Activate(ref iid, 23, IntPtr.Zero, out var obj)); client = (IAudioClient)obj;
            CoreAudio.Check(client.GetMixFormat(out formatPtr));
            int length = 18 + (ushort)Marshal.ReadInt16(formatPtr, 16);
            if (length > 4096) throw new InvalidOperationException("无效的系统音频格式");
            byte[] format = new byte[length]; Marshal.Copy(formatPtr, format, 0, length);
            int tag = BitConverter.ToUInt16(format, 0), bits = BitConverter.ToUInt16(format, 14);
            Rate = BitConverter.ToInt32(format, 4); Channels = BitConverter.ToUInt16(format, 2);
            int alignment = BitConverter.ToUInt16(format, 12);
            bool floating = tag == 3 || (tag == 65534 && length >= 40 && BitConverter.ToInt32(format, 24) == 3);
            bool pcm = tag == 1 || (tag == 65534 && length >= 40 && BitConverter.ToInt32(format, 24) == 1);
            if (Rate <= 0 || Rate > 384000 || Channels < 1 || alignment < 1 || !(floating && bits == 32 || pcm && bits == 16))
                throw new InvalidOperationException("当前音频格式尚不支持，请在系统中使用 16 位 PCM 或 32 位浮点输出");
            CoreAudio.Check(client.Initialize(0, microphone ? 0u : 0x20000u, 1_000_000, 0, formatPtr, IntPtr.Zero));
            iid = CoreAudio.CaptureClientId; CoreAudio.Check(client.GetService(ref iid, out var service)); capture = (IAudioCaptureClient)service;
            var file = new AudioFile(path, format, alignment);
            using var asyncSink = new AsyncAudioSink(file, Rate, alignment, floating, bits);
            sink = asyncSink;
            writerCleanup = asyncSink.Completion;
            double before = Clock.Qpc;
            OriginUnix = Clock.Unix;
            OriginQpc = (before + Clock.Qpc) / 2;
            CoreAudio.Check(client.Start()); running = true;
            started.TrySetResult();
            int maxPacketBytes = checked(Rate * alignment);
            while (true)
            {
                if (asyncSink.Failure is Exception writeFailure) throw writeFailure;
                CoreAudio.Check(capture.GetNextPacketSize(out uint available));
                while (available > 0 && !stopping)
                {
                    CoreAudio.Check(capture.GetBuffer(out var data, out var frames, out var flags, out _, out var qpc));
                    byte[]? rented = null;
                    bool silent = (flags & 2) != 0;
                    int lengthBytes = 0;
                    try
                    {
                        lengthBytes = checked((int)frames * alignment);
                        if (lengthBytes > maxPacketBytes) throw new IOException("音频单包超过 1 秒缓冲预算");
                        if (!silent && lengthBytes > 0)
                        {
                            rented = ArrayPool<byte>.Shared.Rent(lengthBytes);
                            Marshal.Copy(data, rented, 0, lengthBytes);
                        }
                    }
                    finally { CoreAudio.Check(capture.ReleaseBuffer(frames)); }

                    // All timeline/metering/disk work happens strictly after ReleaseBuffer.
                    if ((flags & 1) != 0 && Packets > 0) Discontinuities++;
                    double nowElapsed = Math.Max(0, Clock.Qpc - OriginQpc);
                    long monotonicTarget = (long)Math.Round(nowElapsed * Rate);
                    long target = (long)Math.Round((qpc / 10_000_000.0 - OriginQpc) * Rate);
                    if ((flags & 4) != 0 || Math.Abs(target / (double)Rate - nowElapsed) > 5)
                    {
                        Discontinuities++;
                        asyncSink.RecordDiscontinuity(asyncSink.WrittenFrames, monotonicTarget, (flags & 4) != 0 ? "timestamp_error" : "clock_drift");
                        target = monotonicTarget;
                    }
                    asyncSink.TryEnqueue(target, rented, lengthBytes, (int)frames, silent);
                    Packets++;
                    CoreAudio.Check(capture.GetNextPacketSize(out available));
                }
                if (stopping) break;
                // Leave room for delayed packets; silent periods must not collapse the timeline.
                if ((Clock.Qpc - OriginQpc) - asyncSink.WrittenFrames / (double)Rate > 2.5)
                    asyncSink.RequestPad((long)((Clock.Qpc - OriginQpc - 2) * Rate));
                Thread.Sleep(5);
            }
            CoreAudio.Check(client.Stop()); running = false;
            asyncSink.Complete((long)Math.Ceiling(((stopping ? stopQpc : Clock.Qpc) - OriginQpc) * Rate), TimeSpan.FromSeconds(10));
        }
        catch (Exception ex) { Failure = ex; started.TrySetException(ex); }
        finally
        {
            if (running) client?.Stop();
            if (formatPtr != IntPtr.Zero) Marshal.FreeCoTaskMem(formatPtr);
            CoreAudio.Release(capture); CoreAudio.Release(client); CoreAudio.Release(device); CoreAudio.Release(enumerator);
            // Never mark cleanup completed while the async writer is still touching the original WAV file.
            if (writerCleanup.IsCompleted) completed.TrySetResult();
            else _ = writerCleanup.ContinueWith(_ => completed.TrySetResult(), TaskScheduler.Default);
        }
    }
}

internal static class Clock
{
    public static double Qpc => Stopwatch.GetTimestamp() / (double)Stopwatch.Frequency;
    public static double Unix { get { GetSystemTimePreciseAsFileTime(out long value); return (value - 116444736000000000L) / 10_000_000.0; } }
    [DllImport("kernel32.dll")] static extern void GetSystemTimePreciseAsFileTime(out long value);
}
