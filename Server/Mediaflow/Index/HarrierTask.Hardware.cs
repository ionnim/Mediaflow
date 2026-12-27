using Microsoft.Extensions.Logging;
using static Mediaflow.Plugin.Index.LibraryIndexStore;

namespace Mediaflow.Plugin.Index;

public sealed partial class HarrierTask
{
    private volatile HarrierSession? _session;
    private volatile HarrierDevice? _lastDevice;
    private volatile string? _fallback;
    private volatile string _cleanup = "waiting";
    private volatile string _probe = "idle";
    private int _probeRequested;
    private double _lastRate;
    private bool _tested;
    private HarrierPlan? _plan;
    private readonly HashSet<string> _failed = [];

    internal object HardwareStatus(long pending)
    {
        var config = store.Hardware;
        var session = _session;
        var rate = session?.Rate ?? Volatile.Read(ref _lastRate);
        return new {
            config.Mode, config.Threads, automaticThreads = HarrierPlan.AutomaticThreads,
            maximumThreads = HarrierPlan.MaximumThreads, running = session != null,
            device = session?.Device ?? _lastDevice, load = session?.Usage, fallback = _fallback,
            probe = _probe, cleanup = _cleanup, filmsPerMinute = Math.Round(rate * 60, 2),
            remainingSeconds = session != null && pending > 0 && rate > 0 ? (long?)Math.Ceiling(pending / rate) : null
        };
    }

    internal bool RequestProbe()
    {
        lock (_gate)
        {
            if (_runtime == null || State != "ready" || _request != null ||
                Interlocked.CompareExchange(ref _probeRequested, 1, 0) != 0) return false;
            _probe = "testing";
        }
        store.NotifyPending();
        return true;
    }

    private void CloseSession()
    {
        var session = _session;
        _session = null;
        if (session == null) return;
        if (_probe != "testing") Volatile.Write(ref _lastRate, session.Rate);
        session.Dispose();
    }

    private void EndQueue()
    {
        CloseSession();
        _failed.Clear();
        _plan = null;
    }

    private static IEnumerable<string> Providers(HarrierPlan plan)
    {
        if (plan.Mode != "cpu" && (OperatingSystem.IsWindows() || plan.Mode == "gpu"))
        {
            if (plan.Cuda != null) yield return "cuda";
            yield return plan.Mode == "gpu" ? "vulkan" : "discrete";
        }
        yield return "cpu";
    }

    private async Task<byte[][]> RunBatch(HarrierRuntime runtime, string[] texts, CancellationToken token)
    {
        var plan = store.Hardware with { Cuda = cuda.DirectoryPath };
        if (plan != _plan)
        {
            EndQueue();
            _plan = plan;
            if (_probe != "testing") _probe = "idle";
            _fallback = null;
            _lastDevice = null;
            if (_probe != "testing") Volatile.Write(ref _lastRate, 0);
        }
        foreach (var provider in Providers(plan))
        {
            if (_failed.Contains(provider)) continue;
            try
            {
                _session ??= await HarrierSession.Open(runtime, plan, provider, token);
                var vectors = await _session.Run(texts, token);
                _lastDevice = _session.Device;
                return vectors;
            }
            catch (Exception ex) when (!token.IsCancellationRequested &&
                (provider != "cpu" || HarrierRuntime.CustomWorker != null || runtime.Model == HarrierRuntime.Legacy))
            {
                // Retry the same uncommitted documents. Don't rediscover a failed
                // driver for every batch in this pass.
                CloseSession();
                _failed.Add(provider);
                _fallback = provider == "cpu" ? "legacy" : string.Join(",", _failed);
                log.LogInformation("Harrier {Provider} unavailable ({Type}), trying fallback", provider, ex.GetType().Name);
            }
        }
        // External helpers built before the persistent protocol accept only stdin + EOF.
        var result = await Encode(runtime, texts, token);
        _lastDevice = new("CPU", 2, 0, "Legacy");
        return result;
    }

    private async Task Probe(HarrierRuntime runtime, CancellationToken token)
    {
        EndQueue();
        try
        {
            var vector = await RunBatch(runtime, ["Путешествие к звёздам"], token);
            if (vector[0].Length == 0) throw new InvalidDataException();
            _tested = true;
            EndQueue();
            _probe = "passed";
        }
        catch (Exception ex) when (!token.IsCancellationRequested)
        {
            EndQueue();
            _lastDevice = null;
            _probe = "failed";
            log.LogWarning("Harrier test failed ({Type})", ex.GetType().Name);
        }
        finally { Volatile.Write(ref _probeRequested, 0); }
    }

    // Only retire known 270M weights, never a custom path, worker, backup, or directory.
    private async Task RetireLegacy(HarrierRuntime runtime, CancellationToken token)
    {
        if (_cleanup != "waiting" || runtime.Model != HarrierRuntime.Current || store.Scan.Phase != "idle") return;
        if (HarrierRuntime.CustomModel != null)
        {
            _cleanup = "custom";
            return;
        }
        if (Volatile.Read(ref _queryBusy) != 0) return;
        try
        {
            var old = HarrierRuntime.Legacy;
            var files = HarrierRuntime.Locations(store.DirectoryPath, mirror, old)
                .Where(path => HarrierRuntime.CustomWorker == null || path == mirror.PathFor(old))
                .Where(File.Exists).ToArray();
            if (files.Length == 0) { _cleanup = "none"; return; }
            bool Complete()
            {
                using var db = store.Open();
                using var check = Query(db, """
                    SELECT count(*)>0 AND count(*)=count(*) FILTER(WHERE length(vector)=$size)
                    FROM idx_movie
                    """, null, ("$size", 4 * HarrierRuntime.Dimensions(runtime.Model)));
                return store.Scan.Phase == "idle" && Encoder(db) == runtime.Model && (long)check.ExecuteScalar()! == 1;
            }
            if (!Complete()) return;
            if (!_tested)
            {
                var probe = await Encode(runtime, ["Путешествие к звёздам"], token);
                if (probe[0].Length == 0) return;
                _tested = true;
            }
            var result = "removed";
            foreach (var file in files)
            {
                token.ThrowIfCancellationRequested();
                try
                {
                    if (File.GetAttributes(file).HasFlag(FileAttributes.ReparsePoint) ||
                        File.GetAttributes(Path.GetDirectoryName(file)!).HasFlag(FileAttributes.ReparsePoint) ||
                        !await HarrierRuntime.Verified(file, old, token))
                    {
                        result = "retained";
                        continue;
                    }
                    if (!Complete() || !File.Exists(runtime.Weights)) return;
                    File.Delete(file);
                }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { result = "permissions"; }
            }
            _cleanup = result;
        }
        catch (Exception ex) when (!token.IsCancellationRequested)
        {
            _cleanup = "retained";
            log.LogWarning("Harrier 270M cleanup deferred ({Type})", ex.GetType().Name);
        }
    }
}
