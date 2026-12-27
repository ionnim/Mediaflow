using System.Threading.Channels;
using Jellyfin.Data.Enums;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Entities.Movies;
using MediaBrowser.Controller.Library;
using Microsoft.Data.Sqlite;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;
using static Mediaflow.Plugin.Index.LibraryIndexStore;

namespace Mediaflow.Plugin.Index;

public static class IndexServices
{
    public static void AddIndex(this IServiceCollection services)
    {
        services.AddSingleton<LibraryIndexStore>();
        services.AddHostedService<LibraryIndexTask>();
        services.AddSingleton<HarrierCuda>();
        services.AddHostedService(provider => provider.GetRequiredService<HarrierCuda>());
        services.AddSingleton<HarrierTask>();
        services.AddHostedService(provider => provider.GetRequiredService<HarrierTask>());
    }
}

internal sealed class LibraryIndexTask(ILibraryManager library, IUserDataManager userData, LibraryIndexStore store,
    ILogger<LibraryIndexTask> log) : BackgroundService
{
    private readonly Channel<Guid> _changes = Channel.CreateBounded<Guid>(2048);
    private int _rescan;

    private void Changed(object? sender, ItemChangeEventArgs e)
    {
        if (e.Item is Movie or Folder) store.InvalidateLibrary();
        if (e.Item is Movie && !_changes.Writer.TryWrite(e.Item.Id)) Interlocked.Exchange(ref _rescan, 1);
    }

    private void Saved(object? sender, UserDataSaveEventArgs e)
    {
        if (e.Item is Movie) store.InvalidateViewer(e.UserId);
    }

    protected override async Task ExecuteAsync(CancellationToken token)
    {
        await Task.Yield();
        library.ItemAdded += Changed;
        library.ItemUpdated += Changed;
        library.ItemRemoved += Changed;
        userData.UserDataSaved += Saved;
        store.TrackValidation(true);
        try
        {
            var nextScan = DateTime.MinValue;
            while (!token.IsCancellationRequested)
            {
                try
                {
                    if (DateTime.UtcNow >= nextScan || Interlocked.Exchange(ref _rescan, 0) != 0)
                    {
                        Reconcile(null, token);
                        nextScan = DateTime.UtcNow.AddHours(6);
                    }
                    var batch = new HashSet<Guid>();
                    while (batch.Count < 128 && _changes.Reader.TryRead(out var id)) batch.Add(id);
                    if (batch.Count > 0)
                    {
                        Reconcile(batch, token);
                        continue;
                    }
                    var delay = nextScan - DateTime.UtcNow;
                    if (delay <= TimeSpan.Zero) continue;
                    using var wake = CancellationTokenSource.CreateLinkedTokenSource(token);
                    wake.CancelAfter(delay);
                    try { await _changes.Reader.WaitToReadAsync(wake.Token); }
                    catch (OperationCanceledException) when (!token.IsCancellationRequested) { }
                }
                catch (Exception ex) when (!token.IsCancellationRequested)
                {
                    store.Report("retrying", store.Scan.Checked);
                    log.LogWarning("Library reconciliation failed ({Type}), retrying", ex.GetType().Name);
                    Interlocked.Exchange(ref _rescan, 1);
                    await Task.Delay(TimeSpan.FromSeconds(20), token);
                }
            }
        }
        finally
        {
            store.TrackValidation(false);
            userData.UserDataSaved -= Saved;
            library.ItemAdded -= Changed;
            library.ItemUpdated -= Changed;
            library.ItemRemoved -= Changed;
        }
    }

    private void Reconcile(HashSet<Guid>? changed, CancellationToken token)
    {
        using var c = store.Open();
        // Temp tables belong only to this connection. The old generation remains readable throughout a scan.
        using (var reset = Query(c, """
            DROP TABLE IF EXISTS temp.idx_seen; DROP TABLE IF EXISTS temp.idx_pending;
            CREATE TEMP TABLE idx_seen(id TEXT PRIMARY KEY);
            CREATE TEMP TABLE idx_pending(id TEXT PRIMARY KEY,stamp INTEGER,item TEXT,document TEXT,moods TEXT);
            """)) reset.ExecuteNonQuery();

        var offset = 0;
        var phase = changed == null ? "reconciling" : "updating";
        store.Report(phase, 0);
        while (true)
        {
            var query = new InternalItemsQuery
            {
                IncludeItemTypes = [BaseItemKind.Movie], Recursive = true,
                OrderBy = [(ItemSortBy.SortName, SortOrder.Ascending)], EnableTotalRecordCount = false,
                GroupByPresentationUniqueKey = false, StartIndex = offset, Limit = 128
            };
            if (changed != null) query.ItemIds = changed.ToArray();
            var items = library.GetItemList(query);
            foreach (var item in items)
            {
                token.ThrowIfCancellationRequested();
                if (item.IsVirtualItem) continue;
                string id = item.Id.ToString("N");
                using var seen = Query(c, "INSERT OR IGNORE INTO idx_seen VALUES($id)", null, ("$id", id));
                seen.ExecuteNonQuery();
                if (changed == null)
                {
                    using var known = Query(c, "SELECT 1 FROM idx_movie WHERE id=$id AND stamp=$s AND format=$f", null,
                        ("$id", id), ("$s", item.DateLastSaved.Ticks), ("$f", MovieDocument.Version));
                    if (known.ExecuteScalar() != null) continue;
                }
                var doc = MovieDocument.Create(item, library.GetPeople(item));
                using var stage = Query(c, "INSERT OR REPLACE INTO idx_pending VALUES($id,$s,$i,$d,$m)", null,
                    ("$id", id), ("$s", item.DateLastSaved.Ticks), ("$i", doc.Item), ("$d", doc.Text), ("$m", doc.Labels));
                stage.ExecuteNonQuery();
            }
            offset += items.Count;
            store.Report(phase, offset);
            if (items.Count < 128 || changed != null) break;
        }
        token.ThrowIfCancellationRequested();
        using var tx = c.BeginTransaction();
        // Avoid holding a main-database writer lock while calling Jellyfin or running inference.
        using var merge = Query(c, """
            INSERT INTO idx_movie(id,stamp,format,item,document,moods)
            SELECT id,stamp,$f,item,document,moods FROM idx_pending WHERE true
            ON CONFLICT(id) DO UPDATE SET stamp=excluded.stamp,format=excluded.format,item=excluded.item,
                document=excluded.document,moods=excluded.moods,
                vector=CASE WHEN idx_movie.document=excluded.document AND idx_movie.format=excluded.format THEN idx_movie.vector END
            WHERE (idx_movie.stamp,idx_movie.format,idx_movie.item,idx_movie.document,idx_movie.moods)
                IS NOT (excluded.stamp,excluded.format,excluded.item,excluded.document,excluded.moods)
            """, tx, ("$f", MovieDocument.Version));
        int count = merge.ExecuteNonQuery();
        if (changed == null)
        {
            using var remove = Query(c, "DELETE FROM idx_movie WHERE id NOT IN (SELECT id FROM idx_seen)", tx);
            count += remove.ExecuteNonQuery();
        }
        else
        {
            foreach (var id in changed)
            {
                using var remove = Query(c, "DELETE FROM idx_movie WHERE id=$id AND id NOT IN (SELECT id FROM idx_seen)", tx,
                    ("$id", id.ToString("N")));
                count += remove.ExecuteNonQuery();
            }
        }
        using var current = Query(c, "SELECT version FROM idx_state", tx);
        if (count != 0 || current.ExecuteScalar() as string == "") Bump(c, tx);
        tx.Commit();
        store.Report("idle", offset);
        store.NotifyPending();
    }
}
