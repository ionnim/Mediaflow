using System.Globalization;
using System.Text.Json;
using System.Threading.Channels;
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
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc.Controllers;
using Microsoft.AspNetCore.Mvc.Filters;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;

namespace Mediaflow.Plugin.Reviews;

internal sealed record EnhancedReview(string Key, string OriginalKey, string Kind, string TmdbId, Guid Author,
    string Content, double? Rating, string CreatedAt, string UpdatedAt, long UpdatedMs);

internal sealed class EnhancedReviewWriteFilter(EnhancedReviewSync sync) : IResultFilter
{
    public void OnResultExecuting(ResultExecutingContext context) { }

    public void OnResultExecuted(ResultExecutedContext context)
    {
        var http = context.HttpContext;
        if (context.Canceled || context.Exception != null || http.Response.StatusCode is < 200 or >= 300
            || http.User.Identity?.IsAuthenticated != true
            || context.ActionDescriptor is not ControllerActionDescriptor action
            || action.ControllerTypeInfo.FullName != "Jellyfin.Plugin.JellyfinEnhanced.Controllers.JellyfinEnhancedController"
            || action.ControllerTypeInfo.Assembly.GetName().Name != "Jellyfin.Plugin.JellyfinEnhanced") return;

        var name = action.MethodInfo.Name;
        if ((HttpMethods.IsPost(http.Request.Method) && name is "UpsertReview" or "AdminUpsertReview")
            || (HttpMethods.IsDelete(http.Request.Method) && name is "DeleteReview" or "AdminDeleteReview"))
            sync.RequestRefresh();
    }
}

public sealed class EnhancedReviewSync(IApplicationPaths paths, ILibraryManager library, IUserManager users,
    ReviewStore store, ILogger<EnhancedReviewSync> log) : BackgroundService
{
    private const string EnhancedName = "Jellyfin.Plugin.JellyfinEnhanced";
    private const int PageSize = 256;
    private const long MaxReviewFileSize = 64L * 1024 * 1024;
    private readonly string _configPath = Path.Combine(paths.PluginConfigurationsPath, EnhancedName + ".xml");
    private readonly string _reviewsDirectory = Path.Combine(paths.PluginConfigurationsPath, EnhancedName);
    private readonly Channel<byte> _requests = Channel.CreateBounded<byte>(new BoundedChannelOptions(1) { SingleReader = true });
    private (EnhancedFileStamp Reviews, EnhancedFileStamp Config)? _lastSnapshot;
    private DateTimeOffset _nextUnresolvedCheck;

    private static bool Enabled => MediaflowPlugin.Instance.Configuration.EnableEnhancedReviewSync;

    internal void RequestRefresh()
    {
        if (Enabled) _requests.Writer.TryWrite(0);
    }

    internal EnhancedReviewVisibility VisibilityForRead()
    {
        if (!Enabled) return EnhancedReviewVisibility.Offline;
        var policy = store.EnhancedPolicy;
        try
        {
            if (policy != null && EnhancedFileStamp.Read(_configPath) == policy.Stamp) return policy.Visibility;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { }
        return EnhancedReviewVisibility.Restricted;
    }

    protected override async Task ExecuteAsync(CancellationToken token)
    {
        try
        {
            await foreach (var _ in _requests.Reader.ReadAllAsync(token))
                if (Enabled) await Reconcile(token).ConfigureAwait(false);
        }
        finally
        {
            _requests.Writer.TryComplete();
        }
    }

    private async Task Reconcile(CancellationToken token)
    {
        var reviewsPath = Path.Combine(_reviewsDirectory, "reviews.json");
        if (!File.Exists(reviewsPath) || !File.Exists(_configPath))
        {
            _lastSnapshot = null;
            return;
        }
        try
        {
            var before = (Reviews: EnhancedFileStamp.Read(reviewsPath), Config: EnhancedFileStamp.Read(_configPath));
            var now = DateTimeOffset.UtcNow;
            if (before == _lastSnapshot && now < _nextUnresolvedCheck) return;
            var visibility = ReadVisibility(_configPath);
            var rows = await ReadReviews(reviewsPath, token).ConfigureAwait(false);
            var supported = rows.Where(row => (row.Kind is "movie" or "tv") && row.TmdbId.Length > 0 && row.TmdbId.All(char.IsAsciiDigit)).ToArray();
            var resolved = ResolveTitles(supported, token);
            var validAuthors = supported.Select(row => row.Author).Distinct().Where(id => users.GetUserById(id) != null).ToHashSet();
            var mapped = supported.Where(row => resolved.GetValueOrDefault((row.Kind, row.TmdbId)) != Guid.Empty && validAuthors.Contains(row.Author))
                .Select(row => (Id: resolved[(row.Kind, row.TmdbId)], Row: row)).ToList();
            if (before != (EnhancedFileStamp.Read(reviewsPath), EnhancedFileStamp.Read(_configPath))) return;

            var changes = store.ApplyEnhancedSnapshot(rows.Select(row => row.Key).ToHashSet(StringComparer.Ordinal),
                mapped, new(before.Config, visibility), token);
            if (before != _lastSnapshot || changes.Added + changes.Updated + changes.Deleted > 0)
                log.LogInformation("Mediaflow Enhanced reviews: {Total} source, {Unmapped} unresolved, {Added} added, {Updated} updated, {Deleted} removed, {Local} local choices preserved",
                    rows.Count, rows.Count - mapped.Count, changes.Added, changes.Updated, changes.Deleted, changes.Preserved);
            _lastSnapshot = before;
            _nextUnresolvedCheck = mapped.Count == supported.Length ? DateTimeOffset.MaxValue : now.AddMinutes(5);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException or XmlException
                                   or FormatException or InvalidOperationException or Microsoft.Data.Sqlite.SqliteException)
        {
            _lastSnapshot = null;
            log.LogWarning("Mediaflow could not reconcile the Enhanced review snapshot ({Type})", ex.GetType().Name);
        }
    }

    private static FileStream OpenSnapshot(string path) => new(path, FileMode.Open, FileAccess.Read,
        FileShare.ReadWrite | FileShare.Delete, 4096, FileOptions.Asynchronous | FileOptions.SequentialScan);

    // The local review mirror may still be catching up with a write made in Jellyfin Enhanced.
    // Only the current viewer's rated keys live in this request, and only while the file is unchanged.
    internal async Task<Func<BaseItem, bool>> PersonalRatingCheck(Guid viewer, CancellationToken token)
    {
        var path = Path.Combine(_reviewsDirectory, "reviews.json");
        EnhancedFileStamp? Stamp()
        {
            try { return EnhancedFileStamp.Read(path); }
            catch (FileNotFoundException) { return null; }
            catch (DirectoryNotFoundException) { return null; }
        }
        var stamp = Stamp();
        var rated = new HashSet<(string, string)>();
        if (stamp.HasValue)
            foreach (var row in await ReadReviews(path, token))
                if (row.Author == viewer && row.Rating.HasValue) rated.Add((row.Kind, row.TmdbId));
        return item =>
        {
            if (stamp != Stamp()) throw new IOException("Enhanced snapshot changed");
            return item.ProviderIds.TryGetValue("Tmdb", out var tmdb) &&
                rated.Contains((item.GetBaseItemKind() == BaseItemKind.Movie ? "movie" : "tv", tmdb));
        };
    }

    private static EnhancedReviewVisibility ReadVisibility(string path)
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
        return new(shared, shared && Read("ActivityFeedEnabled") && Read("ActivityFeedShowReviewed", true)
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

    private Dictionary<(string Kind, string Tmdb), Guid> ResolveTitles(EnhancedReview[] rows, CancellationToken token)
    {
        var wanted = rows.Select(row => (row.Kind, row.TmdbId)).ToHashSet();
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
