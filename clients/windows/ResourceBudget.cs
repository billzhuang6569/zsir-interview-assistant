using System.Runtime.InteropServices;

namespace ZSirCapture;

internal enum MemoryPressureLevel { Normal, Elevated, Critical }

internal sealed record MemoryPressureSnapshot(ulong AvailablePageFile, ulong AvailablePhysical, uint MemoryLoad, MemoryPressureLevel Level);

internal static class ResourceBudget
{
    // System commit includes page-file backing; physical free RAM alone is not an allocation budget.
    // Pooled BGRA frames and the one-frame pipe queue; SDK/driver allocations remain part of the admission heuristic.
    internal const long CameraInputBuffer = 4L * 1920 * 1080 * 4;
    internal const long SafetyFloor = 512L * 1024 * 1024;
    internal const long CriticalFloor = 256L * 1024 * 1024;
    internal static Func<MemoryPressureSnapshot>? SamplerOverrideForTest;

    // Admission heuristic: three full BGRA input packets plus capture/filter surfaces,
    // and 10 lookahead frames + per-worker working surfaces at output resolution.
    // Codec/device/driver allocations are not measured; this is not a peak-memory guarantee.
    internal static long EstimateStartup(int sourceWidth, int sourceHeight, int width, int height, int threads)
        => checked(SafetyFloor + (long)sourceWidth * sourceHeight * 4 * 6
            + (long)width * height * 4 * (10 + 4 * threads));

    internal static MemoryPressureSnapshot Evaluate(ulong availablePageFile, ulong availablePhysical, uint memoryLoad)
    {
        var level = availablePageFile < (ulong)CriticalFloor ? MemoryPressureLevel.Critical
            : availablePageFile < (ulong)SafetyFloor ? MemoryPressureLevel.Elevated
            : MemoryPressureLevel.Normal;
        return new(availablePageFile, availablePhysical, memoryLoad, level);
    }

    internal static MemoryPressureSnapshot Sample()
    {
        if (SamplerOverrideForTest != null) return SamplerOverrideForTest();
        var status = new MemoryStatus { Length = (uint)Marshal.SizeOf<MemoryStatus>() };
        if (!GlobalMemoryStatusEx(ref status))
            return new((ulong)SafetyFloor, 0, 0, MemoryPressureLevel.Normal);
        return Evaluate(status.AvailablePageFile, status.AvailablePhysical, status.MemoryLoad);
    }

    internal static void Check(long minimum = SafetyFloor)
    {
        var status = new MemoryStatus { Length = (uint)Marshal.SizeOf<MemoryStatus>() };
        if (!GlobalMemoryStatusEx(ref status)) throw new IOException("无法读取系统内存预算");
        if (status.AvailablePageFile < (ulong)minimum)
            throw new IOException($"系统提交内存余量不足预算 {minimum / (1024 * 1024)} MB，已取消启动");
    }
    [StructLayout(LayoutKind.Sequential)]
    struct MemoryStatus
    {
        public uint Length, MemoryLoad;
        public ulong TotalPhysical, AvailablePhysical, TotalPageFile, AvailablePageFile,
            TotalVirtual, AvailableVirtual, AvailableExtendedVirtual;
    }
    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool GlobalMemoryStatusEx(ref MemoryStatus status);
}
