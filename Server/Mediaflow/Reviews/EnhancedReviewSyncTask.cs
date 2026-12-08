using System.Globalization;
using System.Text.Json;
using System.Xml;
using System.Xml.Linq;
using Jellyfin.Data.Enums;
#if !NET10_0_OR_GREATER
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Model.Entities;
#endif
using MediaBrowser.Common.Configuration;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Library;
using MediaBrowser.Model.Tasks;
using Microsoft.Extensions.Logging;

namespace Mediaflow.Plugin.Reviews;

internal sealed record EnhancedReview(string Key, string OriginalKey, string Kind, string TmdbId, Guid Author,
    string Content, double? Rating, string CreatedAt, string UpdatedAt, long UpdatedMs);

public sealed class EnhancedReviewSyncTask(IApplicationPaths paths, ILibraryManager library, IUserManager users,
    ReviewStore store, ILogger<EnhancedReviewSyncTask> log) : IScheduledTask
{
    private const string EnhancedName = "Jellyfin.Plugin.JellyfinEnhanced";
    private const int PageSize = 256;
    private const long MaxReviewFileSize = 64L * 1024 * 1024;
    private (FileStamp Reviews, FileStamp Config)? _lastSnapshot;
    private DateTimeOffset _nextReconcile;

    public string Name => "Mediaflow Enhanced reviews sync";
    public string Key => "MediaflowEnhancedReviewsV1";
    public string Description => "Import and update Mediaflow reviews from the server's Jellyfin Enhanced store.";
    public string Category => "Mediaflow";

    public IEnumerable<TaskTriggerInfo> GetDefaultTriggers() => [
        new() { Type = TaskTriggerInfoType.StartupTrigger },
        new() { Type = TaskTriggerInfoType.IntervalTrigger, IntervalTicks = TimeSpan.FromMinutes(1).Ticks }
    ];

    public async Task ExecuteAsync(IProgress<double> progress, CancellationToken token)
    {
        var configPath = Path.Combine(paths.PluginConfigurationsPath, EnhancedName + ".xml");
        var reviewsPath = Path.Combine(paths.PluginConfigurationsPath, EnhancedName, "reviews.json");
        if (!MediaflowPlugin.Instance.Configuration.EnableEnhancedReviewSync || !File.Exists(reviewsPath) || !File.Exists(configPath))
        {
            ResetVisibility();
            return;
        }

        try
        {
            var before = (Stamp(reviewsPath), Stamp(configPath));
            var now = DateTimeOffset.UtcNow;
            if (before == _lastSnapshot && now < _nextReconcile) return;
            var (shared, inFeed, authorVisibility) = ReadVisibility(configPath);
            var rows = await ReadReviews(reviewsPath, token).ConfigureAwait(false);
            var resolved = ResolveTitles(rows, token);
            var validAuthors = rows.Select(row => row.Author).Distinct().Where(id => users.GetUserById(id) != null).ToHashSet();
            var mapped = rows.Where(row => resolved.GetValueOrDefault((row.Kind, row.TmdbId)) != Guid.Empty && validAuthors.Contains(row.Author))
                .Select(row => (Id: resolved[(row.Kind, row.TmdbId)], Row: row)).ToList();
            if (before != (Stamp(reviewsPath), Stamp(configPath)))
            {
                ResetVisibility();
                return;
            }

            var changes = store.ApplyEnhancedSnapshot(rows.Select(row => row.Key).ToHashSet(StringComparer.Ordinal),
                mapped, shared, inFeed, token);
            store.SetEnhancedVisibility(authorVisibility);
            if (before != _lastSnapshot || changes.Added + changes.Updated + changes.Deleted > 0)
                log.LogInformation("Mediaflow Enhanced reviews: {Total} source, {Unmapped} unresolved, {Added} added, {Updated} updated, {Deleted} removed, {Local} local choices preserved",
                    rows.Count, rows.Count - mapped.Count, changes.Added, changes.Updated, changes.Deleted, changes.Preserved);
            _lastSnapshot = before;
            _nextReconcile = now.AddMinutes(5);
            progress.Report(100);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException or XmlException
                                   or FormatException or InvalidOperationException or Microsoft.Data.Sqlite.SqliteException)
        {
            ResetVisibility();
            // Report the failure without logging source paths or review payloads.
            throw new InvalidOperationException($"Mediaflow could not reconcile the Enhanced review snapshot ({ex.GetType().Name}).");
        }
    }

    private void ResetVisibility()
    {
        store.SetEnhancedVisibility(ReviewAuthorVisibility.Restricted);
        _lastSnapshot = null;
    }

    private readonly record struct FileStamp(long Length, DateTime WriteTimeUtc);

    private static FileStamp Stamp(string path)
    {
        var file = new FileInfo(path);
        return new(file.Length, file.LastWriteTimeUtc);
    }

    private static FileStream OpenSnapshot(string path) => new(path, FileMode.Open, FileAccess.Read,
        FileShare.ReadWrite | FileShare.Delete, 4096, FileOptions.Asynchronous | FileOptions.SequentialScan);

    private static (bool Shared, bool InFeed, ReviewAuthorVisibility Authors) ReadVisibility(string path)
    {
        using var stream = OpenSnapshot(path);
        using var reader = XmlReader.Create(stream, new XmlReaderSettings { DtdProcessing = DtdProcessing.Prohibit,
            XmlResolver = null, MaxCharactersInDocument = 1024 * 1024 });
        var root = XDocument.Load(reader).Root ?? throw new FormatException("Missing Enhanced configuration.");
        bool Read(string name, bool fallback = false)
        {
            var setting = root.Elements().SingleOrDefault(e => e.Name.LocalName == name);
            return setting == null ? fallback : bool.Parse(setting.Value);
        }

        bool shared = Read("ShowUserReviews");
        return (shared, shared && Read("ActivityFeedEnabled") && Read("ActivityFeedShowReviewed", true)
            && !Read("ActivityFeedOwnOnlyForNonAdmins"),
            new(Read("HideReviewsFromHiddenUsers", true), Read("HideReviewsFromDisabledUsers", true)));
    }

    private static async Task<List<EnhancedReview>> ReadReviews(string path, CancellationToken token)
    {
        await using var stream = OpenSnapshot(path);
        long length = stream.Length;
        if (length <= 0 || length > MaxReviewFileSize) throw new FormatException("Unsupported Enhanced review file length.");
        // Take an exact length snapshot. A concurrent truncation or growth is retried at the next invocation.
        var bytes = GC.AllocateUninitializedArray<byte>((int)length);
        await stream.ReadExactlyAsync(bytes, token).ConfigureAwait(false);
        if (stream.ReadByte() != -1) throw new IOException("Enhanced snapshot changed.");
        var memory = bytes.AsMemory();
        if (memory.Span.StartsWith("\ufeff"u8)) memory = memory[3..];
        using var json = JsonDocument.Parse(memory);
        var properties = json.RootElement.EnumerateObject().Where(p => p.NameEquals("Reviews")).ToList();
        if (properties.Count != 1) throw new FormatException("Missing or duplicate Enhanced review store.");
        var rows = new List<EnhancedReview>();
        var keys = new HashSet<string>(StringComparer.Ordinal);
        foreach (var entry in properties[0].Value.EnumerateObject())
        {
            token.ThrowIfCancellationRequested();
            var row = entry.Value;
            string Required(string name) => row.TryGetProperty(name, out var value) && value.GetString() is { } result
                ? result : throw new FormatException("Missing Enhanced review field.");
            var user = Required("UserId");
            var kind = Required("MediaType");
            var tmdb = Required("TmdbId");
            if (!Guid.TryParse(user, out var author) || author == Guid.Empty || entry.Name != $"{user}:{kind}:{tmdb}")
                throw new FormatException("Invalid Enhanced review identity.");
            var key = $"{author:N}:{kind}:{tmdb}";
            double? rating = null;
            if (!row.TryGetProperty("Rating", out var rawRating)) throw new FormatException("Missing Enhanced rating field.");
            if (rawRating.ValueKind != JsonValueKind.Null)
            {
                rating = rawRating.GetDouble();
                if (!(rating is >= 0.5 and <= 5 && rating.Value * 2 == Math.Truncate(rating.Value * 2)))
                    throw new FormatException("Invalid Enhanced rating.");
            }
            var text = Required("Content");
            var created = Required("CreatedAt");
            var updated = Required("UpdatedAt");
            _ = ParseDate(created);
            var updatedMs = ParseDate(updated).ToUnixTimeMilliseconds();
            if (!keys.Add(key)) throw new FormatException("Duplicate Enhanced review identity.");
            rows.Add(new(key, entry.Name, kind, tmdb, author, text, rating, created, updated, updatedMs));
        }
        return rows;
    }

    private static DateTimeOffset ParseDate(string value)
    {
        if ((value.EndsWith('Z') || (value.Length >= 6 && value[^6] is '+' or '-' && value[^3] == ':'))
            && DateTimeOffset.TryParse(value, CultureInfo.InvariantCulture, DateTimeStyles.None, out var result)) return result;
        throw new FormatException("Invalid Enhanced UTC timestamp.");
    }

    private Dictionary<(string Kind, string Tmdb), Guid> ResolveTitles(List<EnhancedReview> rows, CancellationToken token)
    {
        var wanted = rows.Where(row => (row.Kind is "movie" or "tv") && row.TmdbId.Length > 0 && row.TmdbId.All(char.IsAsciiDigit))
            .Select(row => (row.Kind, row.TmdbId)).ToHashSet();
        var matches = new Dictionary<(string, string), Guid>();
        foreach (var item in MatchingTitles(wanted.Select(key => key.TmdbId).Distinct(), token))
        {
            if (!item.ProviderIds.TryGetValue("Tmdb", out var id)) continue;
            var key = (item.GetBaseItemKind() == BaseItemKind.Movie ? "movie" : "tv", id);
            if (wanted.Contains(key) && !matches.TryAdd(key, item.Id) && matches[key] != item.Id)
                matches[key] = Guid.Empty;
        }
        return matches;
    }

    private IEnumerable<BaseItem> MatchingTitles(IEnumerable<string> tmdbIds, CancellationToken token)
    {
#if NET10_0_OR_GREATER
        // Jellyfin 12.4 can resolve a batch of TMDB IDs through its provider filter.
        foreach (var ids in tmdbIds.Chunk(PageSize))
        {
            token.ThrowIfCancellationRequested();
            foreach (var item in library.GetItemList(new InternalItemsQuery
            {
                IncludeItemTypes = [BaseItemKind.Movie, BaseItemKind.Series], Recursive = true, IsVirtualItem = false,
                GroupByPresentationUniqueKey = false, EnableTotalRecordCount = false,
                HasAnyProviderIds = new() { ["Tmdb"] = ids }
            }))
                yield return item;
        }
#else
        if (!tmdbIds.Any()) yield break;
        for (int offset = 0; ; offset += PageSize)
        {
            token.ThrowIfCancellationRequested();
            var items = library.GetItemList(new InternalItemsQuery
            {
                IncludeItemTypes = [BaseItemKind.Movie, BaseItemKind.Series], Recursive = true, IsVirtualItem = false,
                GroupByPresentationUniqueKey = false, EnableTotalRecordCount = false,
                OrderBy = [(ItemSortBy.SortName, SortOrder.Ascending)], StartIndex = offset, Limit = PageSize
            });
            foreach (var item in items) yield return item;
            if (items.Count < PageSize) yield break;
        }
#endif
    }
}
