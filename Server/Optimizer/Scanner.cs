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
    private sealed record Location(string Root, string Path);
    private sealed record Plan(CollectionFolder Library, Location[] Locations, Guid Id);

    private static bool PathError(Exception error) =>
        error is UnauthorizedAccessException or IOException or ArgumentException or NotSupportedException;

    private static bool AllowedSegment(string name)
    {
        if (name.Length is 0 or > 255 || name is "." or ".." || name.EndsWith('.') || name.EndsWith(' ')
            || name.IndexOfAny(['/', '\\', ':', '\0']) >= 0 || name.Any(char.IsControl)) return false;
        var key = name.ToUpperInvariant();
        if (key is "$RECYCLE.BIN" or "RECYCLEBIN" or "RECYCLER" or "SYSTEM VOLUME INFORMATION" or "@EADIR" or "#RECYCLE"
            or ".SNAPSHOT" or ".SPOTLIGHT-V100" or ".FSEVENTSD" or ".TEMPORARYITEMS" ||
            key.StartsWith(".TRASH", StringComparison.Ordinal)) return false;
        if (!OperatingSystem.IsWindows()) return true;
        var stem = key.Split('.')[0].TrimEnd();
        return stem is not ("CON" or "PRN" or "AUX" or "NUL" or "CONIN$" or "CONOUT$") &&
            !(stem.Length == 4 && (stem.StartsWith("COM", StringComparison.Ordinal) ||
                stem.StartsWith("LPT", StringComparison.Ordinal)) && "0123456789¹²³".Contains(stem[3]));
    }

    private static bool UnderRoot(string file, string root, bool includeRoot = false)
    {
        if (!Path.IsPathFullyQualified(file) || !Path.IsPathFullyQualified(root)) return false;
        if (OperatingSystem.IsWindows() && (file.StartsWith(@"\\?\") || file.StartsWith(@"\\.\")
            || file.AsSpan(Path.GetPathRoot(file)!.Length).Contains(':'))) return false;
        var rel = Path.TrimEndingDirectorySeparator(Path.GetRelativePath(root, file));
        return rel == "." ? includeRoot : !Path.IsPathRooted(rel) && rel.Split(Path.DirectorySeparatorChar).All(AllowedSegment);
    }

    private static bool Regular(string path)
    {
        // Check ancestors before touching any child of a symlink or junction.
        var parents = new Stack<string>();
        for (string? p = Path.GetFullPath(path); p != null; p = Path.GetDirectoryName(p))
            parents.Push(p);
        return parents.All(p => (File.GetAttributes(p) & FileAttributes.ReparsePoint) == 0);
    }

    private static bool Ready(string path) => Path.IsPathFullyQualified(path) && Regular(path) && Directory.Exists(path);

    private static Location? Resolve(CollectionFolder[] libraries, FolderSelection choice)
    {
        var library = libraries.FirstOrDefault(l => l.Id.ToString("N") == choice.LibraryId);
        if (library == null || choice.Relative is not { Length: <= 1024 }) return null;
        var root = MediaRoots(library).FirstOrDefault(r => RootId(library, r) == choice.RootId);
        if (root == null || !Path.IsPathFullyQualified(root)) return null;
        if (choice.Relative == "") return new(root, root);
        var parts = choice.Relative.Split('/');
        if (!parts.All(AllowedSegment)) return null;
        var path = Path.GetFullPath(Path.Combine(root, Path.Combine(parts)));
        return UnderRoot(path, root) ? new(root, path) : null;
    }

    internal (int Status, object? Page) Folders(JUser admin, FolderSelection parent, int offset, int limit,
        string? search, CancellationToken token)
    {
        try
        {
            var scope = Current(admin);
            if (Resolve(scope.Libraries, parent) is not { } target || !Ready(target.Path)) return (400, null);
            var options = new EnumerationOptions
            {
                IgnoreInaccessible = true, RecurseSubdirectories = false,
                AttributesToSkip = FileAttributes.ReparsePoint | FileAttributes.System | FileAttributes.Hidden
            };
            var names = new List<string>();
            foreach (var folder in new DirectoryInfo(target.Path).EnumerateDirectories("*", options))
            {
                token.ThrowIfCancellationRequested();
                if ((string.IsNullOrEmpty(search) || folder.Name.Contains(search, StringComparison.OrdinalIgnoreCase)) &&
                    AllowedSegment(folder.Name) &&
                    folder.Name.Length + (parent.Relative.Length == 0 ? 0 : parent.Relative.Length + 1) <= 1024)
                    names.Add(folder.Name);
            }
            if (!Ready(target.Path) || Current(admin).Revision != scope.Revision) return (409, null);
            var rows = names.Order(StringComparer.OrdinalIgnoreCase).ThenBy(n => n, StringComparer.Ordinal)
                .Skip(offset).Take(limit).Select(name => new
                {
                    name, relative = parent.Relative.Length == 0 ? name : parent.Relative + "/" + name
                }).ToArray();
            return (200, new { rows, hasMore = names.Count > offset + limit });
        }
        catch (Exception ex) when (PathError(ex)) { return (400, null); }
    }

    private static Location[] Locations(CollectionFolder library, LibrarySelection selection)
    {
        var id = library.Id.ToString("N");
        var filters = (selection.Folders ?? []).Where(f => f.LibraryId == id).ToArray();
        // An unavailable or removed selection must never silently widen to the whole library.
        return filters.Length == 0 ? MediaRoots(library).Select(path => new Location(path, path)).ToArray()
            : filters.Select(f => Resolve([library], f) ?? throw new IOException("Unknown folder")).ToArray();
    }

    private async Task WaitForIdle(Session job, Scope scope, Location[] locations, CancellationToken token)
    {
        bool waited = false;
        while (!job.ReducedLoad)
        {
            token.ThrowIfCancellationRequested();
            var playing = Playing();
            if (!playing && !waited) return;
            lock (gate)
            {
                if (job.ReducedLoad) break;
                job.Paused = playing;
                if (!playing) break;
            }
            waited = true;
            // Resume wakes this wait immediately. Normal playback checks retain their cadence.
            await job.Wake.WaitAsync(TimeSpan.FromSeconds(10), token).ConfigureAwait(false);
        }
        token.ThrowIfCancellationRequested();
        if (waited)
        {
            // Neither manual nor automatic resumption may bypass the post-pause checks.
            Validate(scope);
            if (!locations.All(l => Ready(l.Path))) throw new IOException("Library unavailable after pause");
        }
    }

    private static bool InScope(BaseItem item, Location[] locations, JUser user) =>
        item is Video && !item.IsVirtualItem && item.ExtraType == null && !item.IsThemeMedia &&
        item.Path != null && locations.Any(l => UnderRoot(item.Path, l.Path, true)) &&
        item.IsVisible(user) && item.GetParents().All(p => p.IsVisible(user, true));

    // Count using Jellyfin's index, retaining only IDs and sort keys, not streams or full DTOs.
    // The requested interval is global across libraries. Equal names use the ID as a stable tie breaker.
    private async Task<List<Plan>> PlanAsync(Session job, Scope scope, CancellationToken token)
    {
        const int pageSize = 100;
        var plan = new List<Plan>();
        var seen = new HashSet<Guid>();
        var skip = (scope.Selection.StartAt ?? 1) - 1;
        var limit = scope.Selection.Limit ?? 0;
        var trailersOnly = scope.Selection.TrailersOnly == true;
        job.Phase = "counting";
        foreach (var root in scope.Enabled)
        {
            job.CurrentLibrary = root.Name;
            var locations = Locations(root, scope.Selection);
            if (!locations.All(l => Ready(l.Path))) throw new IOException("Library unavailable");
            var candidates = new List<(Guid Id, string SortName)>();
            for (int offset = 0; ; offset += pageSize)
            {
                await WaitForIdle(job, scope, locations, token).ConfigureAwait(false);
                if (job.ReducedLoad) await Task.Delay(250, token).ConfigureAwait(false);
                var user = Validate(scope);
                var items = library.GetItemList(new InternalItemsQuery(user)
                {
                    IsVirtualItem = false, IsFolder = false, Recursive = true,
                    IncludeItemTypes = trailersOnly ? [BaseItemKind.Movie] :
                        [BaseItemKind.Movie, BaseItemKind.Episode, BaseItemKind.Video],
                    GroupByPresentationUniqueKey = false, EnableTotalRecordCount = false,
                    OrderBy = [(ItemSortBy.SortName, SortOrder.Ascending)], StartIndex = offset, Limit = pageSize
                }, new List<BaseItem> { root });
                foreach (var item in items)
                {
                    token.ThrowIfCancellationRequested();
                    job.IndexedTitles++;
                    if (!InScope(item, locations, user) || !seen.Add(item.Id)) continue;
                    // Range positions in trailer mode count only movies with a linked local trailer.
                    if (trailersOnly && (item is not Movie || !Trailers(item, user).Any(t => InLocation(t, locations))))
                        continue;
                    candidates.Add((item.Id, item.SortName ?? item.Name ?? ""));
                }
                if (items.Count < pageSize) break;
                await Task.Yield();
            }
            foreach (var candidate in candidates.OrderBy(t => t.SortName, StringComparer.OrdinalIgnoreCase).ThenBy(t => t.Id))
            {
                if (skip > 0) { skip--; continue; }
                plan.Add(new(root, locations, candidate.Id));
                if (limit > 0 && plan.Count == limit) return plan;
            }
        }
        return plan;
    }

    private async Task ScanAsync(SqliteConnection c, Session job, Scope scope, CancellationToken token)
    {
        var seen = new HashSet<string>();
        var probe = Tools().Probe;
        var probeVersion = probe == null ? 0 : File.GetLastWriteTimeUtc(probe).Ticks;
        var plan = await PlanAsync(job, scope, token).ConfigureAwait(false);
        job.TotalTitles = plan.Count;
        job.Phase = "scanning";
        var user = Validate(scope);
        foreach (var (root, locations, id) in plan)
        {
            await WaitForIdle(job, scope, locations, token).ConfigureAwait(false);
            if (job.ProcessedTitles % 50 == 0) user = Validate(scope);
            job.CurrentLibrary = root.Name;
            try
            {
                if (library.GetItemById(id) is not { } item || !InScope(item, locations, user)) { job.Skipped++; continue; }
                job.CurrentTitle = item.Name;
                var all = item is Movie ? Trailers(item, user) : [];
                var trailers = all.Where(t => InLocation(t, locations)).ToArray();
                if (scope.Selection.TrailersOnly != true)
                    await Inspect(item, item, item is Movie ? "movie" : item is Episode ? "episode" : "video",
                        item is Movie && all.Length == trailers.Length ? trailers.Length > 0 : null).ConfigureAwait(false);
                else if (trailers.Length == 0) job.Skipped++;
                foreach (var trailer in trailers)
                    await Inspect(trailer, item, "trailer", null).ConfigureAwait(false);
            }
            catch (Exception ex) when (PathError(ex)) { job.Skipped++; }
            finally
            {
                job.CurrentTitle = null;
                job.ProcessedTitles++;
            }

            async Task Inspect(BaseItem item, BaseItem parent, string kind, bool? hasTrailer)
            {
                if (item is not IHasMediaSources media) { job.Skipped++; return; }
                var sources = media.GetMediaSources(false);
                if (sources.Count == 0) job.Skipped++;
                foreach (var source in sources)
                {
                    await WaitForIdle(job, scope, locations, token).ConfigureAwait(false);
                    if (source.Protocol.ToString() != "File" || string.IsNullOrEmpty(source.Path) ||
                        locations.FirstOrDefault(l => UnderRoot(source.Path, l.Path, true)) is not { } selected)
                        continue;
                    // Yield the disk between sources, including cache hits, versions and trailers.
                    if (job.ReducedLoad) await Task.Delay(750, token).ConfigureAwait(false);
                    if (Admin(users, Guid.Parse(job.Owner)) == null) throw new OperationCanceledException();
                    if (!Regular(source.Path)) { job.Skipped++; continue; }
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
                    var asset = Describe(item, parent, root, source, disc ? "disc" : kind, path, selected.Root,
                        file is FileInfo info ? info.Length : null, hasTrailer);
                    string? folder = Path.GetDirectoryName(path);
                    var stamp = SourceStamp(asset, mtime, source, probeVersion, scope.Selection,
                        kind == "movie" && !disc && folder != null
                            ? [File.Exists(Path.ChangeExtension(path, ".nfo")), File.Exists(Path.Combine(folder, "movie.nfo"))] : null);
                    // Keep the file identity used for dismissals. A legacy summary cannot
                    // answer structured track queries, so refresh its probe once.
                    var cacheKey = Store.Hash(new { schema = 2, stamp, scope.Selection.TargetLanguage });
                    // Reuse only a matching successful analysis. Keep the complete inventory available to the queue.
                    var result = scope.Selection.SkipChecked == false ? null : Store.Cached(c, job.Owner, cacheKey);
                    bool reused = result != null;
                    result ??= await Analyzer.InspectAsync(asset, probe, scope.Selection.KeepLanguages, token,
                        job.ReducedLoad, scope.Selection.TargetLanguage).ConfigureAwait(false);
                    token.ThrowIfCancellationRequested();
                    file.Refresh();
                    if (!file.Exists || !Regular(path) || file.LastWriteTimeUtc.Ticks != mtime ||
                        (file is FileInfo final && final.Length != asset.SizeBytes)) { job.Skipped++; continue; }
                    Store.Add(c, job, stamp, cacheKey, parent.Id.ToString("N"), asset, result);
                    job.Scanned++;
                    if (reused) job.Reused++;
                }
            }
        }
        foreach (var root in scope.Enabled)
            if (!Locations(root, scope.Selection).All(l => Ready(l.Path))) throw new IOException("Library disconnected");
    }

    private bool Playing() => sessions.Sessions.Any(s => s.NowPlayingItem != null && s.PlayState?.IsPaused != true &&
        s.LastPlaybackCheckIn >= DateTime.UtcNow.AddSeconds(-45));

    private static string SourceStamp(Asset asset, long mtime, MediaSourceInfo source, long probeVersion,
        LibrarySelection selection, bool[]? nfo) =>
        Store.Hash(new { schema = 1, asset, mtime, source.Id, probeVersion, selection.KeepLanguages, nfo });

    private static bool InLocation(BaseItem item, Location[] locations) =>
        item.Path != null && locations.Any(l => UnderRoot(item.Path, l.Path));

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
