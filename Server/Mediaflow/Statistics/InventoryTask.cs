using System.Security.Cryptography;
using System.Text;
using Jellyfin.Data.Enums;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Library;
using MediaBrowser.Model.Entities;
using MediaBrowser.Model.Tasks;

namespace Mediaflow.Plugin.Statistics;

public sealed class InventoryTask(ILibraryManager library, PluginDatabase db, StatisticsStore store) : IScheduledTask
{
    public string Name => "Mediaflow library statistics";
    public string Key => "MediaflowInventoryV1";
    public string Description => "Record a daily, permission-filterable sample of library items and file sizes.";
    public string Category => "Mediaflow";
    public IEnumerable<TaskTriggerInfo> GetDefaultTriggers() => [new()
        { Type = TaskTriggerInfoType.DailyTrigger, TimeOfDayTicks = TimeSpan.FromHours(4).Ticks }];

    public async Task ExecuteAsync(IProgress<double> progress, CancellationToken token)
    {
        _ = store; // Initializes the schema before a first manual invocation.
        const int cap = 20_000, page = 100;
        using var c = db.Open();
        var id = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        c.Execute("DELETE FROM mf_snapshots WHERE finished IS NULL");
        c.Execute("INSERT INTO mf_snapshots(id) VALUES($id)", ("id", id));
        var roots = library.GetUserRootFolder().Children.OfType<CollectionFolder>().Cast<BaseItem>().ToList();
        int offset = 0;
        bool capped = false;
        while (true)
        {
            token.ThrowIfCancellationRequested();
            IReadOnlyList<BaseItem> items = roots.Count == 0 ? [] : library.GetItemList(new InternalItemsQuery
            {
                IsFolder = false, IsVirtualItem = false, Recursive = true,
                IncludeItemTypes = [BaseItemKind.Movie, BaseItemKind.Episode, BaseItemKind.Audio, BaseItemKind.AudioBook,
                    BaseItemKind.Book, BaseItemKind.MusicVideo, BaseItemKind.Photo, BaseItemKind.Trailer, BaseItemKind.Video,
                    BaseItemKind.Recording],
                OrderBy = [(ItemSortBy.SortName, SortOrder.Ascending)], StartIndex = offset,
                Limit = page + 1
            }, roots);
            var count = Math.Min(items.Count, page);
            // Fetch metadata outside the write transaction to keep playback ingestion responsive.
            var rows = items.Take(count).Select(item => (item.Id, Sources: item is IHasMediaSources media
                ? media.GetMediaSources(false) : [])).ToList();
            using (var batch = c.BeginTransaction())
            {
                foreach (var (item, sources) in rows)
                {
                    token.ThrowIfCancellationRequested();
                    var itemId = item.ToString("N");
                    batch.Execute("INSERT OR IGNORE INTO mf_inventory VALUES($snapshot,$item)", ("snapshot", id), ("item", itemId));
                    int index = 0;
                    foreach (var source in sources)
                    {
                        var key = source.Path != null ? "path:" + source.Path : source.Id != null ? "source:" + source.Id : $"item:{itemId}:{index}";
                        var file = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(key)));
                        var video = source.MediaStreams?.FirstOrDefault(s => s.Type == MediaStreamType.Video);
                        var audio = source.MediaStreams?.FirstOrDefault(s => s.Type == MediaStreamType.Audio && s.IsDefault)
                            ?? source.MediaStreams?.FirstOrDefault(s => s.Type == MediaStreamType.Audio);
                        batch.Execute("INSERT OR IGNORE INTO mf_files VALUES($snapshot,$item,$key,$bytes,$video,$audio)", ("snapshot", id),
                            ("item", itemId), ("key", file), ("bytes", source.Size >= 0 ? source.Size : null),
                            ("video", video?.Codec), ("audio", audio?.Codec));
                        index++;
                    }
                }
                batch.Commit();
            }
            offset += count;
            if (items.Count <= page) break;
            if (offset >= cap) { capped = true; break; }
            progress.Report(100.0 * offset / cap);
            await Task.Delay(20, token).ConfigureAwait(false);
        }
        c.Execute("UPDATE mf_snapshots SET finished=$at,capped=$capped WHERE id=$id",
            ("at", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()), ("capped", capped), ("id", id));
        progress.Report(100);
    }
}
