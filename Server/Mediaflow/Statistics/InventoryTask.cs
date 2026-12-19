using System.Security.Cryptography;
using System.Text;
using Jellyfin.Data.Enums;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Entities.TV;
using MediaBrowser.Controller.Library;
using MediaBrowser.Model.Entities;
using MediaBrowser.Model.Tasks;
using Microsoft.Data.Sqlite;

namespace Mediaflow.Plugin.Statistics;

public sealed class InventoryTask(ILibraryManager library, PluginDatabase db, StatisticsStore store) : IScheduledTask
{
    internal static readonly string Schema = StatsSql.Read("LibraryInventory");
    public string Name => "Mediaflow library statistics";
    public string Key => "MediaflowInventoryV1";
    public string Description => "Capture a daily library and storage snapshot for Mediaflow.";
    public string Category => "Mediaflow";
    public IEnumerable<TaskTriggerInfo> GetDefaultTriggers() => [new()
        { Type = TaskTriggerInfoType.DailyTrigger, TimeOfDayTicks = TimeSpan.FromHours(4).Ticks }];

    public async Task ExecuteAsync(IProgress<double> progress, CancellationToken token)
    {
        _ = store;
        const int cap = 20_000, page = 100;
        using var c = db.Open();
        c.Execute(Schema);
        var id = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var roots = library.GetUserRootFolder().Children.OfType<CollectionFolder>()
            .OrderBy(x => x.Name, StringComparer.Ordinal).ThenBy(x => x.Id).ToArray();
        using (var setup = c.BeginTransaction())
        {
            setup.Execute("DELETE FROM mf_snapshots WHERE finished IS NULL");
            setup.Execute("INSERT INTO mf_snapshots(id) VALUES($id)", ("id", id));
            var (volume, capacity, available) = VolumeSample();
            setup.Execute("INSERT INTO mf_catalog_runs VALUES($id,$volume,$capacity,$available)",
                ("id", id), ("volume", volume), ("capacity", capacity), ("available", available));
            foreach (var root in roots)
                setup.Execute("INSERT INTO mf_catalog_roots VALUES($id,$root,$name,$type)", ("id", id),
                    ("root", root.Id.ToString("N")), ("name", root.Name), ("type", Convert.ToString(root.CollectionType)));
            setup.Commit();
        }
        int scanned = 0;
        bool capped = false;
        foreach (var root in roots)
        {
            int offset = 0;
            while (true)
            {
                token.ThrowIfCancellationRequested();
                int remaining = Math.Min(page, cap - scanned);
                var items = library.GetItemList(new InternalItemsQuery
                {
                    IsFolder = false, IsVirtualItem = false, Recursive = true,
                    IncludeItemTypes = [BaseItemKind.Movie, BaseItemKind.Episode, BaseItemKind.Audio, BaseItemKind.AudioBook,
                        BaseItemKind.Book, BaseItemKind.MusicVideo, BaseItemKind.Photo, BaseItemKind.Trailer, BaseItemKind.Video,
                        BaseItemKind.Recording],
                    GroupByPresentationUniqueKey = false, EnableTotalRecordCount = false,
                    OrderBy = [(ItemSortBy.SortName, SortOrder.Ascending)], StartIndex = offset, Limit = remaining + 1
                }, new List<BaseItem> { root });
                int count = Math.Min(remaining, items.Count);
                var rows = items.Take(count).Select(item => (Item: item, Sources: item is IHasMediaSources media
                    ? media.GetMediaSources(false) : [])).ToList();
                using (var batch = c.BeginTransaction())
                {
                    foreach (var (item, sources) in rows)
                    {
                        token.ThrowIfCancellationRequested();
                        string itemId = item.Id.ToString("N");
                        batch.Execute("INSERT OR IGNORE INTO mf_inventory VALUES($snapshot,$item)", ("snapshot", id), ("item", itemId));
                        var episode = item as Episode;
                        batch.Execute("""
                            INSERT OR IGNORE INTO mf_catalog_items VALUES($s,$id,$title,$kind,$added,$series,$season,$episode)
                            """, ("s", id), ("id", itemId), ("title", item.Name), ("kind", item.GetBaseItemKind().ToString()),
                            ("added", item.DateCreated == default ? null : new DateTimeOffset(item.DateCreated.ToUniversalTime()).ToUnixTimeMilliseconds()),
                            ("series", episode is { SeriesId: var series } && series != Guid.Empty ? series.ToString("N") : null),
                            ("season", episode?.ParentIndexNumber), ("episode", episode?.IndexNumber));
                        batch.Execute("INSERT OR IGNORE INTO mf_catalog_membership VALUES($s,$id,$root)",
                            ("s", id), ("id", itemId), ("root", root.Id.ToString("N")));
                        foreach (var genre in item.Genres.Where(g => !string.IsNullOrWhiteSpace(g)))
                            batch.Execute("INSERT OR IGNORE INTO mf_catalog_genres VALUES($s,$id,$g)", ("s", id), ("id", itemId), ("g", genre.Trim()));
                        foreach (var (provider, external) in item.ProviderIds.Where(p => !string.IsNullOrWhiteSpace(p.Value) &&
                                     p.Key.ToLowerInvariant() is "tmdb" or "imdb" or "tvdb"))
                            batch.Execute("INSERT OR IGNORE INTO mf_catalog_ids VALUES($s,$id,$p,$e)", ("s", id),
                                ("id", itemId), ("p", provider.ToLowerInvariant()), ("e", external.Trim()));
                        int index = 0;
                        foreach (var source in sources)
                        {
                            var key = !string.IsNullOrEmpty(source.Path) ? "path:" + source.Path : !string.IsNullOrEmpty(source.Id)
                                ? "source:" + source.Id : $"item:{itemId}:{index}";
                            var file = Hash(key);
                            var video = source.MediaStreams?.FirstOrDefault(s => s.Type == MediaStreamType.Video);
                            var audio = source.MediaStreams?.FirstOrDefault(s => s.Type == MediaStreamType.Audio && s.IsDefault)
                                ?? source.MediaStreams?.FirstOrDefault(s => s.Type == MediaStreamType.Audio);
                            batch.Execute("INSERT OR IGNORE INTO mf_files VALUES($s,$id,$key,$b,$v,$a)", ("s", id),
                                ("id", itemId), ("key", file), ("b", source.Size >= 0 ? source.Size : null),
                                ("v", video?.Codec), ("a", audio?.Codec));
                            batch.Execute("INSERT OR IGNORE INTO mf_catalog_quality VALUES($s,$id,$key,$w,$h,$ch)",
                                ("s", id), ("id", itemId), ("key", file), ("w", video?.Width), ("h", video?.Height), ("ch", audio?.Channels));
                            index++;
                        }
                    }
                    batch.Commit();
                }
                scanned += count;
                offset += count;
                if (items.Count <= remaining) break;
                if (scanned == cap) { capped = true; break; }
                progress.Report(100.0 * scanned / cap);
                await Task.Delay(20, token).ConfigureAwait(false);
            }
            if (capped) break;
        }
        token.ThrowIfCancellationRequested();
        c.Execute("UPDATE mf_snapshots SET finished=$at,capped=$capped WHERE id=$id",
            ("at", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()), ("capped", capped), ("id", id));
        progress.Report(100);
    }

    private static string Hash(string value) => Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(value)));

    private static (string? Volume, long? Capacity, long? Available) VolumeSample()
    {
        // Operator chooses an exact mount point on the server. No source path is sent to clients.
        var configured = Environment.GetEnvironmentVariable("MEDIAFLOW_STATS_STORAGE_MOUNT");
        if (string.IsNullOrWhiteSpace(configured) || !Path.IsPathFullyQualified(configured)) return default;
        try
        {
            var path = Path.TrimEndingDirectorySeparator(Path.GetFullPath(configured));
            var drive = DriveInfo.GetDrives().FirstOrDefault(d => Path.TrimEndingDirectorySeparator(d.Name) == path);
            return drive?.IsReady == true ? (Hash(path), drive.TotalSize, drive.AvailableFreeSpace) : default;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException) { return default; }
    }
}
