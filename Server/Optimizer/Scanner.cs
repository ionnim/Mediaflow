using Jellyfin.Data.Enums;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Entities.Movies;
using MediaBrowser.Controller.Entities.TV;
using MediaBrowser.Model.Dto;
using MediaBrowser.Model.Entities;
using Microsoft.Data.Sqlite;
using JUser = Jellyfin.Database.Implementations.Entities.User;

namespace Mediaflow.Optimizer;

public sealed partial class OptimizerService
{
    // The only paths we accept come from the selected collection's Jellyfin sources.
    // Normalize by path segment. Reject junctions and links from the volume root down.
    private static bool UnderRoot(string file, string root)
    {
        if (!Path.IsPathFullyQualified(file) || !Path.IsPathFullyQualified(root)) return false;
        if (OperatingSystem.IsWindows() && (file.StartsWith(@"\\?\") || file.StartsWith(@"\\.\")
            || file.AsSpan(Path.GetPathRoot(file)!.Length).Contains(':'))) return false;
        string rel = Path.GetRelativePath(root, file);
        return rel is not ("." or "..") && !Path.IsPathRooted(rel)
            && !rel.StartsWith(".." + Path.DirectorySeparatorChar, StringComparison.Ordinal);
    }

    private static bool Regular(string path)
    {
        for (string? p = Path.GetFullPath(path); p != null; p = Path.GetDirectoryName(p))
            if ((File.GetAttributes(p) & FileAttributes.ReparsePoint) != 0) return false;
        return true;
    }

    private static bool Ready(string path) => Path.IsPathFullyQualified(path) && Directory.Exists(path) && Regular(path);

    private async Task WaitForIdle(Session job, CancellationToken token)
    {
        while (sessions.Sessions.Any(s => s.NowPlayingItem != null && s.PlayState?.IsPaused != true &&
            s.LastPlaybackCheckIn >= DateTime.UtcNow.AddSeconds(-45)))
        {
            job.Paused = true;
            await Task.Delay(TimeSpan.FromSeconds(10), token).ConfigureAwait(false);
        }
        job.Paused = false;
        token.ThrowIfCancellationRequested();
    }

    private async Task ScanAsync(SqliteConnection c, Session job, Scope scope, CancellationToken token)
    {
        const int pageSize = 100;
        var seen = new HashSet<string>();
        var probe = Tool(encoder.ProbePath);
        var probeVersion = probe == null ? 0 : File.GetLastWriteTimeUtc(probe).Ticks;
        foreach (var root in scope.Enabled)
        {
            if (!root.PhysicalLocations.All(Ready)) throw new IOException("Library unavailable");
            for (int offset = 0; ; offset += pageSize)
            {
                await WaitForIdle(job, token).ConfigureAwait(false);
                var user = Validate(scope);
                var items = library.GetItemList(new InternalItemsQuery(user)
                {
                    IsVirtualItem = false, IsFolder = false, Recursive = true,
                    IncludeItemTypes = [BaseItemKind.Movie, BaseItemKind.Episode],
                    GroupByPresentationUniqueKey = false, EnableTotalRecordCount = false,
                    OrderBy = [(ItemSortBy.SortName, SortOrder.Ascending)], StartIndex = offset, Limit = pageSize
                }, new List<BaseItem> { root });
                foreach (var item in items)
                {
                    token.ThrowIfCancellationRequested();
                    if (item is not (Movie or Episode) || !item.IsVisible(user)
                        || item.GetParents().Any(p => !p.IsVisible(user, true))) continue;
                    try
                    {
                        var trailers = item is Movie ? Trailers(item, user) : [];
                        await Inspect(item, item, item is Movie ? "movie" : "episode",
                            item is Movie ? trailers.Length > 0 : null).ConfigureAwait(false);
                        foreach (var trailer in trailers)
                            await Inspect(trailer, item, "trailer", null).ConfigureAwait(false);
                    }
                    catch (Exception ex) when (ex is UnauthorizedAccessException or IOException or ArgumentException or NotSupportedException)
                    {
                        // A file can disappear during indexing. Never label a failed read as corruption.
                        job.Skipped++;
                    }
                }
                if (items.Count < pageSize) break;
                await Task.Delay(50, token).ConfigureAwait(false);
            }
            if (!root.PhysicalLocations.All(Ready)) throw new IOException("Library disconnected");

            async Task Inspect(BaseItem item, BaseItem parent, string kind, bool? hasTrailer)
            {
                if (item is not IHasMediaSources media) { job.Skipped++; return; }
                var sources = media.GetMediaSources(false);
                if (sources.Count == 0) job.Skipped++;
                foreach (var source in sources)
                {
                    await WaitForIdle(job, token).ConfigureAwait(false);
                    if (Admin(users, Guid.Parse(job.Owner)) == null) throw new OperationCanceledException();
                    if (source.Protocol.ToString() != "File" || string.IsNullOrEmpty(source.Path) ||
                        root.PhysicalLocations.FirstOrDefault(r => UnderRoot(source.Path, r)) is not { } location ||
                        !Regular(source.Path)) { job.Skipped++; continue; }

                    var path = Path.GetFullPath(source.Path);
                    var directory = Directory.Exists(path);
                    var disc = Path.GetExtension(path).Equals(".iso", StringComparison.OrdinalIgnoreCase) ||
                        source.VideoType is VideoType.BluRay or VideoType.Dvd ||
                        (directory && (Directory.Exists(Path.Combine(path, "BDMV")) ||
                          Directory.Exists(Path.Combine(path, "VIDEO_TS")) ||
                          Path.GetFileName(path).ToUpperInvariant() is "BDMV" or "VIDEO_TS"));
                    if (directory && !disc) { job.Skipped++; continue; }
                    var key = Store.Hash(new { root.Id, item = item.Id, path, parent = parent.Id });
                    if (!seen.Add(key)) continue;
                    FileSystemInfo file = directory ? new DirectoryInfo(path) : new FileInfo(path);
                    var mtime = file.LastWriteTimeUtc.Ticks;
                    var asset = Describe(item, parent, root, source, disc ? "disc" : kind, path, location,
                        file is FileInfo info ? info.Length : null, hasTrailer);
                    string? folder = Path.GetDirectoryName(path);
                    var stamp = Store.Hash(new
                    {
                        schema = 1, asset, mtime, source.Id, probeVersion, scope.Selection.KeepLanguages,
                        nfo = kind == "movie" && !disc && folder != null
                            ? new[] { File.Exists(Path.ChangeExtension(path, ".nfo")), File.Exists(Path.Combine(folder, "movie.nfo")) } : null
                    });
                    var result = Store.Cached(c, job.Owner, stamp);
                    if (result != null) job.Reused++;
                    else result = await Analyzer.InspectAsync(asset, probe, scope.Selection.KeepLanguages, token).ConfigureAwait(false);
                    token.ThrowIfCancellationRequested();
                    file.Refresh();
                    if (!file.Exists || !Regular(path) || file.LastWriteTimeUtc.Ticks != mtime ||
                        (file is FileInfo final && final.Length != asset.SizeBytes)) { job.Skipped++; continue; }
                    Store.Add(c, job, stamp, parent.Id.ToString("N"), asset, result);
                    job.Scanned++;
                }
            }
        }
    }

    private static BaseItem[] Trailers(BaseItem item, JUser user)
    {
#if JELLYFIN_12
        var extras = item.GetExtras([ExtraType.Trailer], user);
#else
        var extras = ((Movie)item).LocalTrailers;
#endif
        return extras.Where(t => !t.IsVirtualItem && t.IsVisible(user)).DistinctBy(t => t.Id).ToArray();
    }

    private static Asset Describe(BaseItem item, BaseItem parent, CollectionFolder root,
        MediaSourceInfo source, string kind, string path, string location, long? bytes, bool? hasTrailer)
    {
        var video = source.MediaStreams?.FirstOrDefault(s => s.Type == MediaStreamType.Video);
        string? original = null;
#if JELLYFIN_12
        original = parent.OriginalLanguage;
#endif
        var hdr = video?.DvProfile is not null ? "Dolby Vision" :
            video?.Hdr10PlusPresentFlag == true ? "HDR10+" : video?.VideoRangeType.ToString();
        return new(item.Id.ToString("N"), parent.Name ?? "", root.Id.ToString("N"), root.Name ?? "",
            kind, path, bytes, source.Container, video?.Codec, video?.Width, video?.Height, source.Bitrate,
            source.RunTimeTicks / (double)TimeSpan.TicksPerSecond, hasTrailer, original, hdr,
            source.MediaStreams?.Count(s => s.Type == MediaStreamType.Subtitle && s.IsExternal), location);
    }
}
