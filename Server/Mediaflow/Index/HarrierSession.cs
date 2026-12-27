using System.Buffers.Binary;
using System.Diagnostics;
using System.Globalization;
using System.Text;

namespace Mediaflow.Plugin.Index;

internal sealed record HarrierPlan(string Mode, int Threads, string? Cuda)
{
    internal static int MaximumThreads => Math.Clamp(Environment.ProcessorCount, 1, 32);
    // Leave room for playback and avoid scaling a memory-bound CPU model across
    // both sockets by default. Some older hosts expose many logical processors.
    internal static int AutomaticThreads => Math.Clamp(Environment.ProcessorCount / 2, 1, 8);
    internal int CpuThreads => Threads == 0 ? AutomaticThreads : Threads;
}

internal sealed record HarrierDevice(string Backend, int Threads, int Layers, string Name);

// A single writer owns this pipe until the last batch commits. The query endpoint
// has its own one-shot pipe, so it cannot consume a frame from an index pass.
internal sealed class HarrierSession : IDisposable
{
    private readonly Process _worker;
    private readonly int _dimensions;
    private readonly Stopwatch _clock = Stopwatch.StartNew();
    private readonly CancellationTokenSource _stop = new();
    private readonly Task _sampler;
    private volatile Load? _load;
    internal sealed record Load(double? Cpu, double? Gpu);
    internal Load? Usage => _load;
    internal HarrierDevice Device { get; }
    internal HarrierPlan Plan { get; }
    internal string Provider { get; }
    private int _processed;
    internal double Rate => Volatile.Read(ref _processed) / Math.Max(0.01, _clock.Elapsed.TotalSeconds);

    private HarrierSession(Process worker, int dimensions, HarrierPlan plan, string provider, HarrierDevice device)
    {
        _worker = worker;
        _dimensions = dimensions;
        Plan = plan;
        Device = device;
        Provider = provider;
        _sampler = Task.Run(Sample);
    }

    private async Task Sample()
    {
        try
        {
            using var gpu = Device.Layers > 0 ? HarrierGpuMeter.Start(_worker.Id) : null;
            var cpu = _worker.TotalProcessorTime;
            var elapsed = _clock.Elapsed;
            using var timer = new PeriodicTimer(TimeSpan.FromSeconds(1));
            while (await timer.WaitForNextTickAsync(_stop.Token))
            {
                _worker.Refresh();
                var now = _clock.Elapsed;
                var next = _worker.TotalProcessorTime;
                var usage = (next - cpu).TotalSeconds / (now - elapsed).TotalSeconds / Environment.ProcessorCount;
                _load = new(Math.Clamp(usage * 100, 0, 100), gpu?.Read());
                cpu = next;
                elapsed = now;
            }
        }
        catch (Exception) { /* Optional OS metrics must never interrupt encoding. */ }
    }

    internal static Process StartProcess(HarrierRuntime runtime, bool query = false,
        string? provider = null, int threads = 0, string? cuda = null)
    {
        var start = new ProcessStartInfo(runtime.Worker) {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true,
            StandardInputEncoding = new UTF8Encoding(false), RedirectStandardOutput = true,
            WorkingDirectory = Path.GetDirectoryName(runtime.Worker)!
        };
        start.ArgumentList.Add(runtime.Weights);
        if (query) start.ArgumentList.Add("--query");
        if (provider != null)
        {
            start.ArgumentList.Add("--index");
            start.ArgumentList.Add(provider);
            start.ArgumentList.Add(threads.ToString(CultureInfo.InvariantCulture));
            if (provider == "cuda") start.Environment["MEDIAFLOW_CUDA_PATH"] = cuda;
        }
        var process = Process.Start(start) ?? throw new IOException("Worker startup failed");
        process.StandardInput.NewLine = "\n";
        return process;
    }

    internal static async Task<HarrierSession> Open(HarrierRuntime runtime, HarrierPlan plan, string provider,
        CancellationToken token)
    {
        int threads = provider == "cpu" ? plan.CpuThreads : Math.Min(2, HarrierPlan.MaximumThreads);
        var worker = StartProcess(runtime, provider: provider, threads: threads, cuda: plan.Cuda);
        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
            timeout.CancelAfter(TimeSpan.FromSeconds(60));
            using var kill = timeout.Token.Register(() => StopProcess(worker));
            // Read only the header. A buffered text reader could consume binary data.
            var header = new byte[512];
            for (int i = 0; i < header.Length; i++)
            {
                await worker.StandardOutput.BaseStream.ReadExactlyAsync(header.AsMemory(i, 1), timeout.Token);
                if (header[i] != '\n') continue;
                var f = Encoding.UTF8.GetString(header, 0, i).Split('\t');
                var backend = provider switch { "cpu" => "CPU", "cuda" => "CUDA", _ => "Vulkan" };
                if (f.Length != 5 || f[0] != "MF1" || f[1] != backend ||
                    !int.TryParse(f[2], out var actual) || actual != threads ||
                    !int.TryParse(f[3], out var layers) || (provider == "cpu" ? layers != 0 : layers <= 0))
                    break;
                return new(worker, HarrierRuntime.Dimensions(runtime.Model), plan, provider,
                    new(backend, actual, layers, f[4]));
            }
            throw new InvalidDataException("Invalid worker header");
        }
        catch
        {
            StopProcess(worker);
            worker.Dispose();
            throw;
        }
    }

    internal static async Task<byte[]> ReadVector(Stream source, int dimensions, CancellationToken token)
    {
        var bytes = new byte[4 * dimensions];
        await source.ReadExactlyAsync(bytes, token);
        double sum = 0;
        for (int i = 0; i < bytes.Length; i += 4)
        {
            var f = BinaryPrimitives.ReadSingleLittleEndian(bytes.AsSpan(i, 4));
            sum += (double)f * f;
        }
        // A zero frame means the document exceeded the pinned model's context.
        if (sum == 0) return [];
        if (!(sum is >= 0.995 and <= 1.005)) throw new InvalidDataException("Invalid embedding");
        return bytes;
    }

    internal async Task<byte[][]> Run(string[] documents, CancellationToken token)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
        using var kill = timeout.Token.Register(() => StopProcess(_worker));
        var vectors = new byte[documents.Length][];
        for (int i = 0; i < documents.Length; i++)
        {
            timeout.CancelAfter(TimeSpan.FromSeconds(90));
            await _worker.StandardInput.WriteLineAsync(documents[i].AsMemory(), timeout.Token);
            await _worker.StandardInput.FlushAsync(timeout.Token);
            vectors[i] = await ReadVector(_worker.StandardOutput.BaseStream, _dimensions, timeout.Token);
            Interlocked.Increment(ref _processed);
        }
        return vectors;
    }

    internal static void StopProcess(Process process)
    {
        try { if (!process.HasExited) process.Kill(entireProcessTree: true); }
        catch (Exception ex) when (ex is InvalidOperationException or System.ComponentModel.Win32Exception) { }
    }

    public void Dispose()
    {
        _stop.Cancel();
        _sampler.Wait(500);
        try { _worker.StandardInput.Close(); }
        catch (Exception ex) when (ex is IOException or ObjectDisposedException) { }
        if (!_worker.WaitForExit(1000)) StopProcess(_worker);
        _worker.Dispose();
        _stop.Dispose();
    }
}
