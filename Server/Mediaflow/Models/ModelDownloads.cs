using System.Threading.Channels;
using Microsoft.Extensions.Hosting;

namespace Mediaflow.Plugin.Models;

// A single server-owned queue survives navigation away from the dashboard. Harrier belongs
// to the index worker and is never a download or delete target on the Models tab.
public sealed class ModelDownloads(ModelMirror mirror) : BackgroundService
{
    private static readonly Dictionary<string, ModelAsset> Choices =
        ModelMirror.Catalog.Values.Where(m => m.Id is "qwen" or "bonsai" or "gemmaLite" or "ministral")
            .ToDictionary(m => m.Id);
    // A previous mirror file still occupies the administrator's quota. Expose it
    // for explicit removal only. It must never be leased as the current Gemma.
    private static readonly ModelAsset PreviousGemma = Choices["gemmaLite"] with
    {
        Id = "gemmaLiteLegacy", Name = "Gemma 4 E2B-it · 2.59 GB",
        Version = "2e12bfd869b2962984f97a1f2a26807316d534cc", Bytes = 2588147712,
        Sha256 = "181938105e0eefd105961417e8da75903eacda102c4fce9ce90f50b97139a63c"
    };
    private sealed class Job(ModelAsset model)
    {
        public readonly ModelAsset Model = model;
        public readonly CancellationTokenSource Cancel = new();
        public long Received;
    }

    private readonly object gate = new();
    private readonly List<Job> waiting = [];
    private readonly Dictionary<string, string> errors = [];
    private readonly Channel<bool> wake = Channel.CreateBounded<bool>(1);
    private Job? active;
    private static Configuration Settings => MediaflowPlugin.Instance.Configuration;

    internal object Status()
    {
        lock (gate)
        {
            var entries = Choices.Values.AsEnumerable();
            if (mirror.Available(PreviousGemma)) entries = entries.Append(PreviousGemma);
            var models = entries.Select(m =>
            {
                var job = active?.Model == m ? active : null;
                var state = job != null ? (job.Cancel.IsCancellationRequested ? "stopping" : "downloading")
                    : waiting.Any(q => q.Model == m) ? "queued"
                    : mirror.Available(m) ? "installed"
                    : errors.GetValueOrDefault(m.Id, "available");
                return new { m.Id, m.Name, m.Format, m.Bytes, state, retired = m == PreviousGemma,
                    received = job == null ? 0 : Interlocked.Read(ref job.Received) };
            }).ToArray();
            return new { enabled = Settings.EnableModelMirror, quotaBytes = Settings.ModelQuotaBytes,
                         usedBytes = mirror.UsedBytes, models };
        }
    }

    internal int Configure(bool enabled, long quotaBytes)
    {
        lock (gate)
        {
            if (quotaBytes <= 0) return 400;
            if (enabled && quotaBytes < ReservedBytes()) return 507;
            MediaflowPlugin.Instance.ConfigureMirror(enabled, quotaBytes);
            if (!enabled)
            {
                active?.Cancel.Cancel();
                foreach (var job in waiting) job.Cancel.Dispose();
                waiting.Clear();
            }
            return 204;
        }
    }

    private long ReservedBytes() => mirror.UsedBytes + (active?.Model.Bytes ?? 0) + waiting.Sum(q => q.Model.Bytes);

    internal int Change(string id, string action)
    {
        lock (gate)
        {
            if (id == PreviousGemma.Id && action == "remove") return mirror.Remove(PreviousGemma);
            if (!Choices.TryGetValue(id, out var model)) return 404;
            var queued = waiting.Find(job => job.Model == model);
            if (action == "cancel")
            {
                if (active?.Model == model) active.Cancel.Cancel();
                else if (queued != null)
                {
                    waiting.Remove(queued);
                    queued.Cancel.Dispose();
                }
                return 204;
            }
            if (active?.Model == model || queued != null) return 409;
            if (action == "remove")
            {
                errors.Remove(id);
                return mirror.Remove(model);
            }
            if (action != "download" || !Settings.EnableModelMirror) return 404;
            if (mirror.Available(model)) return 204;
            if (ReservedBytes() + model.Bytes > Settings.ModelQuotaBytes) return 507;
            errors.Remove(id);
            waiting.Add(new Job(model));
            wake.Writer.TryWrite(true);
            return 202;
        }
    }

    private Job? Take()
    {
        lock (gate)
        {
            if (waiting.Count == 0) return null;
            active = waiting[0];
            waiting.RemoveAt(0);
            return active;
        }
    }

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        using var client = new HttpClient(new SocketsHttpHandler
        {
            UseCookies = false, ConnectTimeout = TimeSpan.FromSeconds(30)
        });
        await foreach (var _ in wake.Reader.ReadAllAsync(stoppingToken))
        {
            while (!stoppingToken.IsCancellationRequested && Take() is { } job)
            {
                string? error = null;
                try
                {
                    using var cancel = CancellationTokenSource.CreateLinkedTokenSource(stoppingToken, job.Cancel.Token);
                    if (Settings.EnableModelMirror)
                    {
                        var status = await mirror.Download(job.Model, client,
                            bytes => Interlocked.Exchange(ref job.Received, bytes), cancel.Token);
                        error = status switch
                        {
                            204 => null, 413 or 422 => "integrity", 507 => "storage",
                            409 => "busy", _ => "network"
                        };
                    }
                }
                catch (UnauthorizedAccessException) { error = "storage"; }
                catch (IOException) { error = "storage"; }
                catch (Exception) { error = "network"; }
                finally
                {
                    lock (gate)
                    {
                        if (error != null && !job.Cancel.IsCancellationRequested) errors[job.Model.Id] = error;
                        active = null;
                        job.Cancel.Dispose();
                    }
                }
            }
        }
    }
}
