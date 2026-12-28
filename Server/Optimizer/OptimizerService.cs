using Jellyfin.Data;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Library;
using MediaBrowser.Controller.MediaEncoding;
using MediaBrowser.Controller.Session;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;
using JUser = Jellyfin.Database.Implementations.Entities.User;

namespace Mediaflow.Optimizer;

// One scan or trailer operation across all administrators.
public sealed partial class OptimizerService : IHostedService
{
    private readonly Store store;
    private readonly ILibraryManager library;
    private readonly IUserManager users;
    private readonly IMediaEncoder encoder;
    private readonly ISessionManager sessions;
    private readonly ILogger<OptimizerService> log;
    private readonly IHostApplicationLifetime lifetime;
    private readonly OptimizerShutdown shutdown;
    private readonly object gate = new();
    private readonly Dictionary<string, (string Run, string Phase, string? Error)> lastAttempt = new();
    private Session? active;
    private Task worker = Task.CompletedTask;
    private bool stopping;

    public OptimizerService(Store store, ILibraryManager library, IUserManager users, IMediaEncoder encoder,
        ISessionManager sessions, ILogger<OptimizerService> log, IHostApplicationLifetime lifetime)
    {
        this.store = store;
        this.library = library;
        this.users = users;
        this.encoder = encoder;
        this.sessions = sessions;
        this.log = log;
        this.lifetime = lifetime;
        shutdown = new(CancelWork, ex => log.LogError("Optimizer cleanup failed after shutdown deadline ({Type})", ex.GetType().Name));
    }

    public Task StartAsync(CancellationToken token)
    {
        shutdown.Register(lifetime.ApplicationStopping);
        lock (gate)
        {
            if (!stopping) queueWorker = Task.Run(ProcessQueue);
        }
        return Task.CompletedTask;
    }

    public Task StopAsync(CancellationToken token) => shutdown.WaitAsync(token);

    private Task CancelWork()
    {
        lock (gate)
        {
            stopping = true;
            // Mark a server stop before interrupting an active clip so it goes back to waiting.
            queueStop.Cancel();
            active?.Cancellation.Cancel();
            operation?.Cancel();
            return Task.WhenAll(worker, queueWorker);
        }
    }

    internal static JUser? Admin(IUserManager users, Guid id) =>
        id != Guid.Empty && users.GetUserById(id) is { } user && !user.HasPermission(PermissionKind.IsDisabled)
            && user.HasPermission(PermissionKind.IsAdministrator) ? user : null;

    private static string Owner(JUser user) => user.Id.ToString("N");
    private sealed record Scope(string Owner, string Revision, LibrarySelection Selection, CollectionFolder[] Libraries)
    {
        public CollectionFolder[] Enabled => Libraries.Where(l => Selection.Ids.Contains(l.Id.ToString("N"))).ToArray();
    }

    private Scope Current(JUser user)
    {
        var owner = Owner(user);
        var config = store.Selection(owner);
        var roots = library.GetUserRootFolder().GetChildren(user, true).OfType<CollectionFolder>()
            .Where(l => MediaRoots(l).Length > 0 && (l.CollectionType?.ToString().ToLowerInvariant() is
                "movies" or "tvshows" or "mixed" or "homevideos" or null or ""))
            .OrderBy(l => l.Id).ToArray();
        var selected = roots.Where(l => config.Ids.Contains(l.Id.ToString("N")))
            .Select(l => new { l.Id, l.Name, l.PhysicalLocations });
        // Keep the 0.1.0 report visible until the user actually restricts the scan.
        object identity = config.Folders is not { Length: > 0 } && (config.StartAt ?? 1) == 1 && (config.Limit ?? 0) == 0
            ? new { config.Ids, config.KeepLanguages }
            : new { config.Ids, config.KeepLanguages, config.Folders, config.StartAt, config.Limit };
        // Preserve the exact old hash, including folder/range reports, for the default mode.
        if (config.TrailersOnly == true || config.TargetLanguage != config.DefaultLanguage)
            identity = new { selection = identity, trailersOnly = config.TrailersOnly == true, config.TargetLanguage };
        var revision = Store.Hash(new { owner, config = identity, selected, users.GetUserDto(user).Policy });
        return new(owner, revision, config, roots);
    }

    private static string? Tool(string? value) =>
        !string.IsNullOrWhiteSpace(value) && Path.IsPathFullyQualified(value) && File.Exists(value) ? value : null;

    private (string? Encoder, string? Probe) Tools()
    {
        var probe = Tool(encoder.ProbePath);
        var ffmpeg = Tool(encoder.EncoderPath);
        // On Windows Jellyfin can expose the bare command "ffmpeg". Only use the
        // server installation itself for that fallback, never PATH or the working directory.
        if (OperatingSystem.IsWindows() && ffmpeg == null &&
            string.Equals(Path.GetDirectoryName(typeof(IMediaEncoder).Assembly.Location),
                Path.TrimEndingDirectorySeparator(AppContext.BaseDirectory), StringComparison.OrdinalIgnoreCase))
            ffmpeg = Tool(Path.Combine(AppContext.BaseDirectory, "ffmpeg.exe"));
        var suffix = OperatingSystem.IsWindows() ? ".exe" : "";
        if (probe == null && ffmpeg != null &&
            string.Equals(Path.GetFileName(ffmpeg), "ffmpeg" + suffix, StringComparison.OrdinalIgnoreCase))
        {
            var adjacent = Tool(Path.Combine(Path.GetDirectoryName(ffmpeg)!, "ffprobe" + suffix));
            try
            {
                if (adjacent != null && Regular(ffmpeg) && Regular(adjacent)) probe = adjacent;
            }
            catch (Exception ex) when (PathError(ex)) { /* Keep metadata-only scanning available. */ }
        }
        return (ffmpeg, probe);
    }

    private static string[] MediaRoots(CollectionFolder library)
    {
        // Jellyfin can append the virtual collection directory containing its own
        // .mblink files. It remains in the legacy revision hash, never in the browser or scanner.
        var comparer = OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal;
        var system = string.IsNullOrEmpty(library.Path) ? null : Path.TrimEndingDirectorySeparator(library.Path);
        return library.PhysicalLocations.Where(Path.IsPathFullyQualified)
            .Select(Path.TrimEndingDirectorySeparator)
            .Where(p => !comparer.Equals(p, system)).Distinct(comparer).ToArray();
    }

    private static string RootId(CollectionFolder library, string root) =>
        Store.Hash(new { library.Id, root = Path.TrimEndingDirectorySeparator(root) });

    private static string RootName(string root, int index)
    {
        var name = Path.GetFileName(Path.TrimEndingDirectorySeparator(root));
        var drive = OperatingSystem.IsWindows() && root.Length >= 2 && root[1] == ':' ? $" · {root[0]}:" : "";
        return $"{index + 1}{drive} · {(name.Length == 0 ? "Корень" : name)}";
    }

    internal object Status(JUser admin)
    {
        var scope = Current(admin);
        var tools = Tools();
        lock (gate)
        {
            var last = store.Last(scope.Owner, scope.Revision);
            var attempt = lastAttempt.GetValueOrDefault(scope.Owner);
            var job = active?.Owner == scope.Owner ? active : null;
            var libs = scope.Libraries.Select(l =>
            {
                var roots = MediaRoots(l).Select((root, index) => new { id = RootId(l, root), name = RootName(root, index) }).ToArray();
                return new { id = l.Id.ToString("N"), name = l.Name, roots,
                    enabled = scope.Selection.Ids.Contains(l.Id.ToString("N")), rootCount = roots.Length };
            }).ToArray();
            return new
            {
                version = typeof(OptimizerPlugin).Assembly.GetName().Version!.ToString(),
                // The v1 scan contract used by older apps remains read-only.
                apiVersion = 1, readOnly = true, trailerOptimization = true, revision = scope.Revision,
                running = job != null, busy = active != null || operation != null, trailerBusy = operation != null,
                phase = job == null ? attempt.Phase ?? (last.UpdatedUtc == null ? "idle" : "completed")
                    : job.Cancellation.IsCancellationRequested ? "stopping" : job.Paused ? "paused" : job.Phase,
                currentLibrary = job?.CurrentLibrary, currentTitle = job?.CurrentTitle,
                startedUtc = job == null ? last.StartedUtc : job.StartedUtc,
                indexedTitles = job?.IndexedTitles ?? 0,
                processedTitles = job?.ProcessedTitles ?? last.ProcessedTitles ?? 0,
                totalTitles = job?.TotalTitles ?? last.ProcessedTitles ?? 0,
                paused = job?.Paused ?? false, canResume = !stopping && job?.CanResume == true,
                reducedLoad = job?.ReducedLoad ?? false, runId = job?.RunId ?? attempt.Run ?? last.RunId,
                scanned = job?.Scanned ?? last.Scanned, total = job == null ? last.Scanned : 0,
                reused = job?.Reused ?? last.Reused, skipped = job?.Skipped ?? last.Skipped,
                last.UpdatedUtc, probeAvailable = tools.Probe != null,
                ffmpegAvailable = tools.Encoder != null, issueCount = job?.IssueCount ?? last.IssueCount,
                folders = (scope.Selection.Folders ?? []).Where(f => scope.Enabled.Any(l => l.Id.ToString("N") == f.LibraryId)).ToArray(),
                startAt = scope.Selection.StartAt ?? 1, limit = scope.Selection.Limit ?? 0,
                skipChecked = scope.Selection.SkipChecked ?? true,
                trailersOnly = scope.Selection.TrailersOnly == true, dubLanguage = scope.Selection.TargetLanguage,
                libraryCount = libs.Length, libraries = libs, scope.Selection.KeepLanguages, error = attempt.Error
            };
        }
    }

    internal object History(JUser user)
    {
        var scope = Current(user);
        return new { rows = store.History(scope.Owner, scope.Revision)
            .Select(s => new { s.RunId, s.UpdatedUtc, s.Scanned, s.Reused, s.Skipped, s.IssueCount, s.StartedUtc,
                processedTitles = s.ProcessedTitles ?? 0 }) };
    }

    internal int Configure(JUser user, LibrarySelection selection)
    {
        var scope = Current(user);
        if (selection.Ids.Any(id => !scope.Libraries.Any(l => l.Id.ToString("N") == id))) return 400;
        var next = selection with
        {
            Folders = selection.Folders ?? scope.Selection.Folders ?? [],
            StartAt = selection.StartAt ?? scope.Selection.StartAt ?? 1,
            Limit = selection.Limit ?? scope.Selection.Limit ?? 0,
            // A scan strategy does not change file identities, report scope or queued authorizations.
            SkipChecked = selection.SkipChecked ?? scope.Selection.SkipChecked ?? true,
            TrailersOnly = selection.TrailersOnly ?? scope.Selection.TrailersOnly ?? false,
            DubLanguage = selection.DubLanguage ?? (selection.KeepLanguages.Contains(scope.Selection.TargetLanguage)
                ? scope.Selection.TargetLanguage : selection.DefaultLanguage)
        };
        if (selection.Folders != null && selection.Folders.Any(f => !selection.Ids.Contains(f.LibraryId))) return 400;
        // File-system and network-share checks must never run under the scan gate.
        try
        {
            var paths = new List<string>();
            foreach (var f in next.Folders.Where(f => next.Ids.Contains(f.LibraryId)))
            {
                var location = Resolve(scope.Libraries, f);
                if (location == null || paths.Any(path => UnderRoot(location.Path, path, true)
                    || UnderRoot(path, location.Path, true)) || !Ready(location.Path)) return 400;
                paths.Add(location.Path);
            }
        }
        catch (Exception ex) when (PathError(ex)) { return 400; }
        lock (gate)
        {
            if (active != null || operation != null || stopping) return 409;
            if (Admin(users, user.Id) is not { } current || scope.Revision != Current(current).Revision) return 409;
            store.Configure(scope.Owner, next);
            lastAttempt.Remove(scope.Owner);
            return 204;
        }
    }

    private bool Visible(string id, JUser user, Location[] locations)
    {
        if (!Guid.TryParse(id, out var guid) || library.GetItemById(guid) is not { } item ||
            !item.IsVisible(user) || item.GetParents().Any(p => !p.IsVisible(user, true))) return false;
        return item.Path != null && locations.Any(l => UnderRoot(item.Path, l.Path, true));
    }

    internal object Page(JUser user, string? id, bool inventory, bool dismissed, int offset, int limit,
        string? category, string? dubbing, bool trailersOnly)
    {
        var scope = Current(user);
        var snapshot = store.Last(scope.Owner, scope.Revision);
        var page = store.Page(scope.Owner, snapshot.RunId, id, inventory, dismissed, offset, limit, category, dubbing, trailersOnly);
        var locations = page.Rows.Count == 0 ? [] : scope.Enabled.SelectMany(l => Locations(l, scope.Selection)).ToArray();
        var allowed = page.Rows.Select(p => p.Subject).Distinct().Where(s => Visible(s, user, locations)).ToHashSet();
        var rows = page.Rows.Where(p => allowed.Contains(p.Subject)).Select(p => p.Row).ToArray();
        return new { page.Total, page.Counts, rows, snapshot.RunId };
    }

    internal int Decide(JUser user, string id, bool dismiss)
    {
        lock (gate)
        {
            var scope = Current(user);
            var snapshot = store.Last(scope.Owner, scope.Revision);
            var page = store.Page(scope.Owner, snapshot.RunId, id, false, false, 0, 1);
            if (page.Rows.Count == 0 || !Visible(page.Rows[0].Subject, user,
                scope.Enabled.SelectMany(l => Locations(l, scope.Selection)).ToArray())) return 404;
            return store.Decide(scope.Owner, snapshot.RunId, id, dismiss) ? 204 : 404;
        }
    }

    internal int Start(JUser user, string? revision)
    {
        lock (gate)
        {
            if (active != null || operation != null || stopping) return 409;
            var scope = Current(user);
            if (!string.IsNullOrEmpty(revision) && revision != scope.Revision) return 409;
            if (scope.Enabled.Length == 0 || scope.Enabled.Length != scope.Selection.Ids.Length) return 400;
            var job = new Session(Guid.NewGuid().ToString("N"), scope.Owner, new CancellationTokenSource());
            active = job;
            lastAttempt[scope.Owner] = (job.RunId, "preparing", null);
            worker = Task.Run(() => ExecuteAsync(job, scope));
            return 204;
        }
    }

    internal int Resume(JUser user, string runId)
    {
        lock (gate)
        {
            if (stopping || active is not { } job || job.Owner != Owner(user) ||
                job.RunId != runId || !job.CanResume) return 409;
            job.ReducedLoad = true;
            job.Paused = false;
            job.Wake.Release();
            return 204;
        }
    }

    internal int Cancel(JUser user)
    {
        lock (gate)
        {
            if (active == null || active.Owner != Owner(user)) return 409;
            active.Cancellation.Cancel();
            return 204;
        }
    }

    private async Task ExecuteAsync(Session job, Scope scope)
    {
        string? error = null;
        try
        {
            using var c = store.Open();
            Store.Begin(c, job, scope.Revision);
            try
            {
                await ScanAsync(c, job, scope, job.Cancellation.Token).ConfigureAwait(false);
                lock (gate)
                {
                    job.Cancellation.Token.ThrowIfCancellationRequested();
                    Validate(scope);
                    Store.Finish(c, job);
                }
            }
            catch { Store.Abort(c, job); throw; }
        }
        catch (OperationCanceledException) { error = "Проверка отменена. Неполные результаты не записаны в отчёт."; }
        catch (Exception ex)
        {
            log.LogWarning("Optimizer scan stopped ({Type})", ex.GetType().Name);
            error = "Проверьте доступ Jellyfin к выбранным медиатекам и папкам. Неполные результаты не записаны в отчёт.";
        }
        finally
        {
            lock (gate)
            {
                lastAttempt[scope.Owner] = (job.RunId, error == null ? "completed" :
                    job.Cancellation.IsCancellationRequested ? "cancelled" : "failed", error);
                active = null;
                job.Wake.Dispose();
                job.Cancellation.Dispose();
            }
        }
    }

    private JUser Validate(Scope scope)
    {
        var admin = Admin(users, Guid.Parse(scope.Owner));
        if (admin == null || Current(admin).Revision != scope.Revision) throw new UnauthorizedAccessException();
        return admin;
    }
}
