using System.Runtime.InteropServices;

namespace Mediaflow.Plugin.Index;

// Optional Windows performance counters for this child only. Simultaneous GPU
// engines can overlap. Report the busiest one, never their sum or system-wide load.
internal sealed class HarrierGpuMeter : IDisposable
{
    private nint _query;
    private nint _counter;
    private readonly string _prefix;
    private HarrierGpuMeter(int pid) => _prefix = $"pid_{pid}_";

    internal static HarrierGpuMeter? Start(int pid)
    {
        if (!OperatingSystem.IsWindows() || !Environment.Is64BitProcess) return null;
        var meter = new HarrierGpuMeter(pid);
        try
        {
            if (PdhOpenQueryW(null, 0, out meter._query) == 0 &&
                PdhAddEnglishCounterW(meter._query, @"\GPU Engine(*)\Utilization Percentage", 0, out meter._counter) == 0 &&
                PdhCollectQueryData(meter._query) == 0) return meter;
        }
        catch (Exception ex) when (ex is DllNotFoundException or EntryPointNotFoundException) { }
        meter.Dispose();
        return null;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Item { public nint Name; public uint Status; public double Value; }

    internal double? Read()
    {
        const uint format = 0x200, moreData = 0x800007d2;
        uint size = 0;
        if (PdhCollectQueryData(_query) != 0 ||
            PdhGetFormattedCounterArrayW(_counter, format, ref size, out _, 0) != moreData ||
            size == 0 || size > 16 * 1024 * 1024) return null;
        int stride = Marshal.SizeOf<Item>();
        var memory = Marshal.AllocHGlobal((int)size);
        try
        {
            if (PdhGetFormattedCounterArrayW(_counter, format, ref size, out uint count, memory) != 0 ||
                count > size / stride) return null;
            double? maximum = null;
            for (int i = 0; i < count; i++)
            {
                var item = Marshal.PtrToStructure<Item>(memory + i * stride);
                if (item.Status > 1 || !double.IsFinite(item.Value) ||
                    Marshal.PtrToStringUni(item.Name)?.StartsWith(_prefix, StringComparison.OrdinalIgnoreCase) != true) continue;
                maximum = Math.Clamp(Math.Max(maximum ?? 0, item.Value), 0, 100);
            }
            return maximum;
        }
        finally { Marshal.FreeHGlobal(memory); }
    }

    public void Dispose() { if (_query != 0) PdhCloseQuery(_query); _query = 0; }

    [DllImport("pdh.dll", CharSet = CharSet.Unicode, ExactSpelling = true), DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern uint PdhOpenQueryW(string? path, nint data, out nint query);
    [DllImport("pdh.dll", CharSet = CharSet.Unicode, ExactSpelling = true), DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern uint PdhAddEnglishCounterW(nint query, string path, nint data, out nint counter);
    [DllImport("pdh.dll"), DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern uint PdhCollectQueryData(nint query);
    [DllImport("pdh.dll", ExactSpelling = true), DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern uint PdhGetFormattedCounterArrayW(nint counter, uint format, ref uint bytes, out uint count, nint array);
    [DllImport("pdh.dll"), DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern uint PdhCloseQuery(nint query);
}
