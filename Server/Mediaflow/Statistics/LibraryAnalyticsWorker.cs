using System.Text.Json;
using System.Threading.Channels;
using Jellyfin.Data;
using Jellyfin.Database.Implementations.Entities;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller.Library;
using Microsoft.Extensions.Caching.Memory;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;

namespace Mediaflow.Plugin.Statistics;

internal enum LibraryReport { Summary, Server, Personal }

// One queue per server, not one scan per device or HTTP poll. The worker outlives the
// requesting screen, holds no token or HttpContext and stops with the Jellyfin host.
public sealed partial class LibraryAnalyticsWorker : BackgroundService
{
    private readonly PluginDatabase db;
    private readonly ViewerAccess access;
    private readonly ILibraryManager library;
    private readonly IUserManager users;
    private readonly ILogger<LibraryAnalyticsWorker> _log;
    private readonly Channel<Job> _queue = Channel.CreateBounded<Job>(12);
    private readonly HashSet<Job> _pending = [];
    private readonly MemoryCache _results = new(new MemoryCacheOptions { SizeLimit = 32 });
    private readonly MemoryCache _visible = new(new MemoryCacheOptions { SizeLimit = 4 });
    private long _revision;

    private readonly record struct Job(Guid Viewer, LibraryReport Kind);
    internal sealed record Visibility(Guid Viewer, long Snapshot, long Revision, string Policy, string Roots);
    private sealed record Scope(Visibility Viewer, string? Profiles);
    private sealed record Result(Scope? Scope, object? Value);

    public LibraryAnalyticsWorker(PluginDatabase db, ViewerAccess access, ILibraryManager library,
        IUserManager users, ILogger<LibraryAnalyticsWorker> log)
    {
        this.db = db;
        this.access = access;
        this.library = library;
        this.users = users;
        _log = log;
    }

    internal (object? Value, bool Failed) Request(User viewer, LibraryReport kind)
    {
        var job = new Job(viewer.Id, kind);
        lock (_pending)
            if (_pending.Contains(job)) return (null, false);
        if (_results.TryGetValue<Result>(job, out var result) && result != null)
        {
            if (result.Scope == null) return (null, true);
            // Never authorize from a cached role. Folder, parental and tag restrictions
            // as well as a new inventory invalidate the projection on the next read.
            if (result.Scope == CurrentScope(viewer, kind) && result.Scope.Viewer.Revision == Interlocked.Read(ref _revision))
                return (result.Value, false);
        }
        lock (_pending)
        {
            // A concurrent request may have finished while checking permissions.
            if (_results.TryGetValue<Result>(job, out var current) && !ReferenceEquals(current, result)) return (null, false);
            if (_pending.Add(job) && !_queue.Writer.TryWrite(job))
            {
                _pending.Remove(job);
                return (null, true);
            }
        }
        return (null, false);
    }

    private Scope CurrentScope(User viewer, LibraryReport kind)
    {
        var revision = Interlocked.Read(ref _revision);
        using var c = db.Open();
        using (var exists = c.Command("SELECT 1 FROM sqlite_master WHERE type='table' AND name='mf_catalog_runs'"))
            if (exists.ExecuteScalar() == null) c.Execute(InventoryTask.Schema);
        using var latest = c.Command(Latest, ("until", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()));
        var snapshot = Convert.ToInt64(latest.ExecuteScalar());
        var scope = new Visibility(viewer.Id, snapshot, revision,
            JsonSerializer.Serialize(users.GetUserDto(viewer).Policy),
            string.Join(",", access.AvailableRoots(viewer).Select(x => x.Id).Order()));
        // Server coverage must also drop a disabled viewer's contribution and reflect
        // changes to the folders or item filters of any contributing profile.
        var profiles = kind == LibraryReport.Server
            ? JsonSerializer.Serialize(EnabledProfiles().OrderBy(x => x.Id).Select(u => new { u.Id, Policy = users.GetUserDto(u).Policy }))
            : null;
        return new Scope(scope, profiles);
    }

    private IEnumerable<User> EnabledProfiles() => users.GetUsers().Where(u => !u.HasPermission(PermissionKind.IsDisabled));

    private void RememberVisible(Visibility key, List<Guid> ids)
    {
        if (ids.Count <= 20_000)
            _visible.Set(key, ids.ToArray(), new MemoryCacheEntryOptions().SetSize(1)
                .SetAbsoluteExpiration(TimeSpan.FromMinutes(10)));
    }

    private void Changed(object? sender, ItemChangeEventArgs e) => Interlocked.Increment(ref _revision);

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        library.ItemAdded += Changed;
        library.ItemUpdated += Changed;
        library.ItemRemoved += Changed;
        try
        {
            await foreach (var job in _queue.Reader.ReadAllAsync(stoppingToken))
            {
                try
                {
                    using var timeout = CancellationTokenSource.CreateLinkedTokenSource(stoppingToken);
                    timeout.CancelAfter(TimeSpan.FromMinutes(15));
                    Run(job, timeout.Token);
                }
                catch (Exception ex) when (!stoppingToken.IsCancellationRequested)
                {
                    _log.LogWarning("Library report {Report} failed ({Type})", job.Kind, ex.GetType().Name);
                    _results.Set(job, new Result(null, null), new MemoryCacheEntryOptions().SetSize(1)
                        .SetAbsoluteExpiration(TimeSpan.FromSeconds(10)));
                }
                finally
                {
                    lock (_pending) _pending.Remove(job);
                }
            }
        }
        finally
        {
            library.ItemAdded -= Changed;
            library.ItemUpdated -= Changed;
            library.ItemRemoved -= Changed;
        }
    }

    private void Run(Job job, CancellationToken token)
    {
        var admin = job.Kind != LibraryReport.Personal;
        var viewer = users.GetUserById(job.Viewer);
        if (viewer == null || viewer.HasPermission(PermissionKind.IsDisabled) || (admin && !ViewerAccess.IsAdmin(viewer))) return;
        var scope = CurrentScope(viewer, job.Kind);
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var value = Calculate(viewer, now, 0, now, 30, admin, job.Kind == LibraryReport.Server,
            job.Kind == LibraryReport.Summary, job.Kind == LibraryReport.Personal, token, scope.Viewer);
        token.ThrowIfCancellationRequested();
        var fresh = users.GetUserById(job.Viewer);
        if (fresh == null || fresh.HasPermission(PermissionKind.IsDisabled) || (admin && !ViewerAccess.IsAdmin(fresh))
            || scope != CurrentScope(fresh, job.Kind)) return;
        _results.Set(job, new Result(scope, value), new MemoryCacheEntryOptions().SetSize(1)
            .SetAbsoluteExpiration(TimeSpan.FromMinutes(job.Kind == LibraryReport.Summary ? 10 : 5)));
    }

    public override void Dispose()
    {
        base.Dispose();
        _visible.Dispose();
        _results.Dispose();
    }
}
