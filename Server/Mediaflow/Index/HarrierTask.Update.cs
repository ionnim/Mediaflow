using System.Diagnostics;
using Mediaflow.Plugin.Models;
using Microsoft.Extensions.Logging;

namespace Mediaflow.Plugin.Index;

public sealed partial class HarrierTask
{
    private readonly object _gate = new();
    private CancellationTokenSource? _request;
    private string _phase = "idle";
    private long _received;
    private readonly Stopwatch _elapsed = new();

    private static bool Supported => HarrierRuntime.CustomModel == null &&
        (HarrierRuntime.CustomWorker == null && HarrierRuntime.Bundled ||
         HarrierRuntime.ExistingWorker(HarrierRuntime.Current) is { } exe &&
         Path.IsPathFullyQualified(exe) && File.Exists(exe));

    internal object UpdateStatus()
    {
        var target = HarrierRuntime.Current;
        lock (_gate)
        {
            long received = Interlocked.Read(ref _received);
            return new {
                supported = Supported, custom = HarrierRuntime.CustomModel != null,
                active = _runtime != null, current = _runtime?.Model == target,
                model = target.Name, format = target.Format, bytes = target.Bytes,
                phase = _phase, busy = _request != null, received,
                bytesPerSecond = _phase == "downloading" ? (long)(received / Math.Max(0.1, _elapsed.Elapsed.TotalSeconds)) : 0
            };
        }
    }

    internal bool RequestUpdate()
    {
        lock (_gate)
        {
            if (!Supported || State == "checking" || _request != null || _runtime?.Model == HarrierRuntime.Current ||
                Volatile.Read(ref _probeRequested) != 0)
                return false;
            _request = new();
            _phase = "queued";
            Interlocked.Exchange(ref _received, 0);
        }
        store.NotifyPending();
        return true;
    }

    internal bool CancelUpdate()
    {
        lock (_gate)
        {
            if (_request == null || _phase == "activating") return false;
            _request.Cancel();
            return true;
        }
    }

    private CancellationTokenSource? PendingUpdate() { lock (_gate) return _request; }

    private void TryRemovePartial()
    {
        try { RemovePartial(); }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            log.LogWarning("Could not remove Harrier staging file");
        }
    }

    private void RemovePartial()
    {
        var path = HarrierRuntime.Managed(store.DirectoryPath) + ".candidate";
        if (!Directory.Exists(Path.GetDirectoryName(path))) return;
        File.Delete(path + ".partial");
        File.Delete(path);
    }

    private async Task Install(CancellationTokenSource request, CancellationToken stopping)
    {
        using var cancel = CancellationTokenSource.CreateLinkedTokenSource(request.Token, stopping);
        var token = cancel.Token;
        var result = "runtime";
        try
        {
            token.ThrowIfCancellationRequested();
            lock (_gate) _phase = "checking";
            var target = HarrierRuntime.Current;
            var exe = HarrierRuntime.PrepareWorker(store.DirectoryPath);
            if (HarrierRuntime.CustomWorker == null && HarrierRuntime.Bundled)
            {
                // Check the CPU backend and system libraries before a large download.
                using var process = Process.Start(new ProcessStartInfo(exe) {
                    UseShellExecute = false, CreateNoWindow = true,
                    WorkingDirectory = Path.GetDirectoryName(exe)!, ArgumentList = { "--check" }
                }) ?? throw new InvalidOperationException();
                using var check = CancellationTokenSource.CreateLinkedTokenSource(token);
                check.CancelAfter(TimeSpan.FromSeconds(30));
                try
                {
                    await process.WaitForExitAsync(check.Token);
                    if (process.ExitCode != 0) return;
                }
                finally
                {
                    if (!process.HasExited) process.Kill(entireProcessTree: true);
                }
            }
            var path = HarrierRuntime.Managed(store.DirectoryPath);
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            RemovePartial();
            string? verified = null;
            foreach (var file in HarrierRuntime.Locations(store.DirectoryPath, mirror, target))
            {
                if (await HarrierRuntime.Verified(file, target, token)) { verified = file; break; }
            }
            if (verified == null)
            {
                if (new DriveInfo(Path.GetPathRoot(path)!).AvailableFreeSpace < target.Bytes + 128_000_000)
                {
                    result = "storage";
                    return;
                }
                lock (_gate) { _elapsed.Restart(); _phase = "downloading"; }
                using var client = new HttpClient(new SocketsHttpHandler
                {
                    UseCookies = false, ConnectTimeout = TimeSpan.FromSeconds(30)
                });
                var code = await ModelMirror.DownloadVerified(target, client, path + ".candidate",
                    bytes => Interlocked.Exchange(ref _received, bytes), token);
                if (code != 204)
                {
                    result = code is 413 or 422 ? "integrity" : "network";
                    return;
                }
                verified = path + ".candidate";
            }

            // Prove both modes work before touching the previous encoder or its vectors.
            lock (_gate) _phase = "testing";
            var next = new HarrierRuntime(exe, verified, target);
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
            timeout.CancelAfter(TimeSpan.FromMinutes(2));
            var movie = await Encode(next, ["Путешествие к звёздам"], timeout.Token);
            var query = await Encode(next, ["Фильм о космосе"], timeout.Token, query: true);
            if (movie[0].Length == 0 || query[0].Length == 0) return;
            lock (_gate)
            {
                token.ThrowIfCancellationRequested();
                _phase = "activating";
            }
            if (verified == path + ".candidate")
            {
                File.Move(verified, path, true);
                next = next with { Weights = path };
            }
            using (var c = store.Open())
                if (LibraryIndexStore.Encoder(c) != target) store.SwitchEncoder(target);
            _tested = true;
            _lastDevice = null;
            _probe = "idle";
            _runtime = next;
            State = "encoding";
            result = "installed";
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { result = "cancelled"; }
        catch (Exception ex)
        {
            result = ex switch {
                UnauthorizedAccessException => "storage",
                IOException when _phase != "testing" => "storage",
                HttpRequestException => "network",
                OperationCanceledException when _phase == "downloading" => "network",
                _ => "runtime"
            };
            log.LogWarning("Harrier upgrade failed during {Phase} ({Type})", _phase, ex.GetType().Name);
        }
        finally
        {
            TryRemovePartial();
            lock (_gate)
            {
                _phase = result;
                _request = null;
                request.Dispose();
            }
        }
    }
}
