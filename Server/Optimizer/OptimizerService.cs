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

// Only a manually started scan can launch probes. One scan across all administrators.
public sealed partial class OptimizerService : IHostedService
{
    private readonly Store store;
    private readonly ILibraryManager library;
    private readonly IUserManager users;
    private readonly IMediaEncoder encoder;
    private readonly ISessionManager sessions;
    private readonly ILogger<OptimizerService> log;
    private readonly object gate = new();
    private readonly Dictionary<string, (string Run, string? Error)> lastAttempt = new();
    private Session? active;
    private Task worker = Task.CompletedTask;
    private bool stopping;

    public OptimizerService(Store store, ILibraryManager library, IUserManager users, IMediaEncoder encoder,
        ISessionManager sessions, ILogger<OptimizerService> log)
    {
        this.store = store;
        this.library = library;
        this.users = users;
        this.encoder = encoder;
        this.sessions = sessions;
        this.log = log;
    }

    public Task StartAsync(CancellationToken token) => Task.CompletedTask;
    public async Task StopAsync(CancellationToken token)
    {
        lock (gate) { stopping = true; active?.Cancellation.Cancel(); }
        await worker.WaitAsync(token).ConfigureAwait(false);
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
            .Where(l => l.PhysicalLocations.Length > 0 && (l.CollectionType?.ToString().ToLowerInvariant() is
                "movies" or "tvshows" or "mixed" or "homevideos" or null or ""))
            .OrderBy(l => l.Id).ToArray();
        var selected = roots.Where(l => config.Ids.Contains(l.Id.ToString("N")))
            .Select(l => new { l.Id, l.Name, l.PhysicalLocations });
        var revision = Store.Hash(new { owner, config, selected, users.GetUserDto(user).Policy });
        return new(owner, revision, config, roots);
    }

    private static string? Tool(string? value) =>
        !string.IsNullOrWhiteSpace(value) && Path.IsPathFullyQualified(value) && File.Exists(value) ? value : null;

    internal object Status(JUser admin)
    {
        var scope = Current(admin);
        lock (gate)
        {
            var last = store.Last(scope.Owner, scope.Revision);
            var attempt = lastAttempt.GetValueOrDefault(scope.Owner);
            var job = active?.Owner == scope.Owner ? active : null;
            var libs = scope.Libraries.Select(l => new { id = l.Id.ToString("N"), name = l.Name,
                enabled = scope.Selection.Ids.Contains(l.Id.ToString("N")), rootCount = l.PhysicalLocations.Length }).ToArray();
            return new
            {
                version = typeof(OptimizerPlugin).Assembly.GetName().Version!.ToString(),
                apiVersion = 1, readOnly = true, running = job != null, busy = active != null,
                paused = job?.Paused ?? false, runId = job?.RunId ?? attempt.Run ?? last.RunId,
                scanned = job?.Scanned ?? last.Scanned, total = job == null ? last.Scanned : 0,
                reused = job?.Reused ?? last.Reused, skipped = job?.Skipped ?? last.Skipped,
                last.UpdatedUtc, probeAvailable = Tool(encoder.ProbePath) != null,
                ffmpegAvailable = Tool(encoder.EncoderPath) != null, last.IssueCount,
                libraryCount = libs.Length, libraries = libs, scope.Selection.KeepLanguages, error = attempt.Error
            };
        }
    }

    internal object History(JUser user)
    {
        var scope = Current(user);
        return new { rows = store.History(scope.Owner, scope.Revision)
            .Select(s => new { s.RunId, s.UpdatedUtc, s.Scanned, s.Reused, s.Skipped, s.IssueCount }) };
    }

    internal int Configure(JUser user, LibrarySelection selection)
    {
        lock (gate)
        {
            if (active != null || stopping) return 409;
            var scope = Current(user);
            if (selection.Ids.Any(id => !scope.Libraries.Any(l => l.Id.ToString("N") == id))) return 400;
            store.Configure(scope.Owner, selection);
            lastAttempt.Remove(scope.Owner);
            return 204;
        }
    }

    private bool Visible(string id, JUser user, CollectionFolder[] roots)
    {
        if (!Guid.TryParse(id, out var guid) || library.GetItemById(guid) is not { } item ||
            !item.IsVisible(user) || item.GetParents().Any(p => !p.IsVisible(user, true))) return false;
        return item.Path != null && roots.Any(l => l.PhysicalLocations.Any(r => UnderRoot(item.Path, r)));
    }

    internal object Page(JUser user, string? id, bool inventory, bool dismissed, int offset, int limit)
    {
        var scope = Current(user);
        var snapshot = store.Last(scope.Owner, scope.Revision);
        var page = store.Page(scope.Owner, snapshot.RunId, id, inventory, dismissed, offset, limit);
        var roots = scope.Enabled;
        var allowed = page.Rows.Select(p => p.Subject).Distinct().Where(s => Visible(s, user, roots)).ToHashSet();
        var rows = page.Rows.Where(p => allowed.Contains(p.Subject)).Select(p => p.Row).ToArray();
        return new { page.Total, rows, snapshot.RunId };
    }

    internal int Decide(JUser user, string id, bool dismiss)
    {
        lock (gate)
        {
            var scope = Current(user);
            var snapshot = store.Last(scope.Owner, scope.Revision);
            var page = store.Page(scope.Owner, snapshot.RunId, id, false, false, 0, 1);
            if (page.Rows.Count == 0 || !Visible(page.Rows[0].Subject, user, scope.Enabled)) return 404;
            return store.Decide(scope.Owner, snapshot.RunId, id, dismiss) ? 204 : 404;
        }
    }

    internal int Start(JUser user)
    {
        lock (gate)
        {
            if (active != null || stopping) return 409;
            var scope = Current(user);
            if (scope.Enabled.Length == 0 || scope.Enabled.Length != scope.Selection.Ids.Length) return 400;
            var job = new Session(Guid.NewGuid().ToString("N"), scope.Owner, new CancellationTokenSource());
            active = job;
            lastAttempt[scope.Owner] = (job.RunId, null);
            worker = Task.Run(() => ExecuteAsync(job, scope));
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
        catch (OperationCanceledException) { error = "Проверка отменена. Сохранён предыдущий отчёт."; }
        catch (Exception ex)
        {
            log.LogWarning("Optimizer scan stopped ({Type})", ex.GetType().Name);
            error = "Проверка остановлена. Проверьте доступ к библиотекам и папкам. Сохранён предыдущий отчёт.";
        }
        finally
        {
            lock (gate)
            {
                lastAttempt[scope.Owner] = (job.RunId, error);
                active = null;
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
