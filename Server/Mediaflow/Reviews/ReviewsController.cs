using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Serialization;
using Jellyfin.Data;
using Jellyfin.Data.Enums;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Entities.Movies;
using MediaBrowser.Controller.Entities.TV;
using MediaBrowser.Controller.Library;
using MediaBrowser.Model.Entities;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using JUser = Jellyfin.Database.Implementations.Entities.User;

namespace Mediaflow.Plugin.Reviews;

public sealed record ReviewInput(string? Content, double? Rating, string? ExpectedRevision, bool? IsSpoiler = null);
public sealed record ReactionInput(int? Value, string? ExpectedRevision);
public sealed record RatingEntry(double Average, int Count, double? Personal);

[ApiController, Authorize, Route("Mediaflow/v1/reviews")]
[ResponseCache(NoStore = true, Location = ResponseCacheLocation.None)]
public sealed class ReviewsController(ReviewStore store, ViewerAccess access, ILibraryManager library,
    IUserManager users, EnhancedReviewSync sync) : ControllerBase
{
    private readonly Dictionary<Guid, JUser?> _authors = new();
    private EnhancedReviewVisibility? _enhancedVisibility;
    private EnhancedReviewVisibility EnhancedVisibility => _enhancedVisibility ??= sync.VisibilityForRead();

    private JUser? Author(Guid id)
    {
        if (!_authors.TryGetValue(id, out var author)) _authors[id] = author = users.GetUserById(id);
        return author;
    }

    private bool VisibleAuthor(JUser viewer, Guid id, bool shared, string source)
    {
        if (viewer.Id == id || ViewerAccess.IsAdmin(viewer)) return true;
        if (!shared || Author(id) is not { } author) return false;
        // Invited accounts are hidden on Jellyfin's sign-in screen. Their published
        // reviews still belong to the community. Imports retain their source policy.
        if (source == "mediaflow") return !author.HasPermission(PermissionKind.IsDisabled);
        bool enhanced = source == ReviewStore.EnhancedSource;
        if (enhanced && !EnhancedVisibility.Shared) return false;
        var rules = enhanced ? EnhancedVisibility.Authors : ReviewAuthorVisibility.Restricted;
        return (!rules.HideHidden || !author.HasPermission(PermissionKind.IsHidden))
            && (!rules.HideDisabled || !author.HasPermission(PermissionKind.IsDisabled));
    }

    private bool VisibleTitle(JUser viewer, Guid id) =>
        access.VisibleIds(viewer, [id]).Contains(id) && library.GetItemById(id) is Movie or Series;

    private IActionResult Snapshot(object data)
    {
        Response.OnCompleted(() =>
        {
            sync.RequestRefresh();
            return Task.CompletedTask;
        });
        return Ok(data);
    }

    private IActionResult Mutate(Guid id, Guid author, ReviewInput? input, string? revision)
    {
        if (!store.Mutate(id, author, input, revision)) return Conflict();
        ReviewUpdatesController.Changed(id);
        sync.RequestRefresh();
        return Ok(new { success = true });
    }

    [HttpGet("items/{id:guid}")]
    public IActionResult Item(Guid id, [FromQuery] int limit = 100, [FromQuery] string? cursor = null, [FromQuery] bool includeOwn = false)
    {
        var viewer = access.Current(User);
        if (viewer == null) return Forbid();
        if (!VisibleTitle(viewer, id)) return NotFound();
        if (limit is < 0 or > 200 || (limit == 0 && !includeOwn) ||
            !ParseCursor(cursor, out var ms, out var ordinal)) return BadRequest();
        var reviews = new List<ReviewRow>();
        string? nextCursor = null;
        while (reviews.Count < limit)
        {
            HttpContext.RequestAborted.ThrowIfCancellationRequested();
            int take = Math.Clamp(limit * 2, 8, 100);
            var page = store.Recent(id, null, ms, ordinal, take);
            foreach (var row in page)
            {
                ms = row.UpdatedMs;
                ordinal = row.Ordinal;
                if (!VisibleAuthor(viewer, row.AuthorId, row.Shared, row.Source)) continue;
                reviews.Add(row);
                if (reviews.Count == limit)
                {
                    nextCursor = $"{ms}.{ordinal}";
                    break;
                }
            }
            if (page.Count < take) break;
        }
        var own = includeOwn ? reviews.Find(r => r.AuthorId == viewer.Id) ?? store.Find(id, viewer.Id) : null;
        var reactions = store.Reactions(own == null ? reviews : reviews.Append(own), viewer.Id);
        object Entry(ReviewRow row) => new
        {
            userId = row.AuthorId.ToString("N"), userName = Author(row.AuthorId)?.Username ?? "",
            row.Content, row.Rating, row.CreatedAt, row.UpdatedAt, row.Revision, row.Source, row.IsSpoiler,
            reactions = reactions.GetValueOrDefault(row.Ordinal, ReactionCounts.Empty)
        };
        return Snapshot(new { reviews = reviews.Select(Entry).ToArray(), nextCursor, ownReview = own == null ? null : Entry(own) });
    }

    [HttpPut("items/{id:guid}/authors/{author:guid}/reaction"), RequestSizeLimit(1024)]
    public IActionResult Reaction(Guid id, Guid author, [FromBody] ReactionInput input)
    {
        var viewer = access.Current(User);
        if (viewer == null || viewer.Id == author) return Forbid();
        if (input.Value is not int value || value is < -1 or > 1 || string.IsNullOrEmpty(input.ExpectedRevision))
            return BadRequest();
        if (!VisibleTitle(viewer, id) || store.Find(id, author) is not { } target ||
            !VisibleAuthor(viewer, author, target.Shared, target.Source)) return NotFound();
        if (target.Revision != input.ExpectedRevision || store.React(target, viewer.Id, value) is not { } counts)
            return Conflict();
        ReviewUpdatesController.Changed(id);
        return Ok(counts);
    }

    [HttpGet("items/{id:guid}/last-available")]
    public IActionResult LastAvailable(Guid id, [FromQuery] Guid episodeId)
    {
        var viewer = access.Current(User);
        if (viewer == null) return Forbid();
        if (episodeId == Guid.Empty) return BadRequest();
        var roots = access.AvailableRoots(viewer);
        if (!access.VisibleItems(viewer, [id], roots).OfType<Series>().Any()) return NotFound();
        var query = new InternalItemsQuery(viewer)
        {
            IncludeItemTypes = [BaseItemKind.Episode], Recursive = true, IsVirtualItem = false,
            GroupByPresentationUniqueKey = false, EnableTotalRecordCount = false, AncestorIds = [id]
        };
        var episodes = library.GetItemList(query, roots).OfType<Episode>()
            .Where(e => e.SeriesId == id && !e.IsVirtualItem && e.IsVisible(viewer) &&
                e.GetParents().All(p => p.IsVisible(viewer, true))).ToArray();
        var current = episodes.FirstOrDefault(e => e.Id == episodeId);
        if (current == null) return NotFound();
        // Same conservative treatment of specials and unnumbered files as EpisodeSuccession.
        bool isLastAvailable = current.ParentIndexNumber is int season && season > 0 &&
            current.IndexNumber is int number && number > 0 && episodes.All(e =>
                e.ParentIndexNumber == 0 || (e.ParentIndexNumber is int s && s > 0 &&
                e.IndexNumber is int n && (s < season || (s == season && n <= number))));
        return Ok(new { isLastAvailable });
    }

    [HttpGet("ratings")]
    public IActionResult Ratings([FromQuery] string ids)
    {
        var viewer = access.Current(User);
        if (viewer == null) return Forbid();
        var parts = ids.Split(',');
        if (parts.Length is < 1 or > 100 || parts.Any(x => !Guid.TryParse(x, out _))) return BadRequest();
        var visible = access.VisibleIds(viewer, parts.Select(Guid.Parse));
        var ratings = visible.ToDictionary(id => id.ToString("N"), _ => (RatingEntry?)null);
        var totals = new Dictionary<Guid, (double Sum, int Count, double? Own)>();
        foreach (var row in store.Rated(visible))
        {
            if (!VisibleAuthor(viewer, row.Author, row.Shared, row.Source)) continue;
            var old = totals.GetValueOrDefault(row.Item);
            totals[row.Item] = (old.Sum + row.Rating, old.Count + 1, row.Author == viewer.Id ? row.Rating : old.Own);
        }
        foreach (var (id, total) in totals)
            ratings[id.ToString("N")] = new(total.Sum / total.Count, total.Count, total.Own);
        return Snapshot(new { ratings, source = "serverReviews", scale = 5 });
    }

    [HttpPut("items/{id:guid}"), RequestSizeLimit(24576)]
    public IActionResult Save(Guid id, [FromBody] ReviewInput input)
    {
        var viewer = access.Current(User);
        if (viewer == null) return Forbid();
        if (!VisibleTitle(viewer, id)) return NotFound();
        if ((input.Content?.Trim().Length ?? 0) > 2000 ||
            ((input.Rating == null || input.IsSpoiler == true) && string.IsNullOrWhiteSpace(input.Content)) ||
            (input.Rating is double stars && (!(stars >= 0.5 && stars <= 5) || stars * 2 != Math.Truncate(stars * 2))))
            return BadRequest();
        return Mutate(id, viewer.Id, input, input.ExpectedRevision);
    }

    [HttpDelete("items/{id:guid}")]
    public IActionResult Delete(Guid id, [FromQuery] string expectedRevision)
    {
        var viewer = access.Current(User);
        if (viewer == null) return Forbid();
        if (!VisibleTitle(viewer, id)) return NotFound();
        return Mutate(id, viewer.Id, null, expectedRevision);
    }

    [HttpDelete("items/{id:guid}/authors/{author:guid}"), Authorize(Policy = "RequiresElevation")]
    public IActionResult Moderate(Guid id, Guid author, [FromQuery] string expectedRevision)
    {
        var viewer = access.Current(User);
        if (viewer == null || !ViewerAccess.IsAdmin(viewer)) return Forbid();
        if (!VisibleTitle(viewer, id)) return NotFound();
        return Mutate(id, author, null, expectedRevision);
    }

    private sealed record ActivityEntry(object Item, string UserId, string UserName, string ActivityType, long Timestamp,
        string Content, double? Rating, bool IsSpoiler, string Revision, ReactionCounts Reactions,
        [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Stamp = null);

    [HttpGet("activity")]
    public IActionResult Activity([FromQuery] int limit = 200, [FromQuery] string? cursor = null, [FromQuery] bool mine = false,
        [FromQuery] bool withText = false, [FromQuery] string? type = null, [FromQuery] string order = "recent",
        [FromQuery] string? q = null, [FromQuery] bool delta = false, [FromQuery] string? known = null) =>
        Feed(false, limit, cursor, mine, withText, type, order, q?.Trim(), delta, known);

    [HttpGet("personal")]
    public IActionResult Personal([FromQuery] int limit = 200, [FromQuery] string? cursor = null) =>
        Feed(true, limit, cursor);

    private IActionResult Feed(bool personal, int limit, string? cursor, bool mine = false, bool withText = false,
        string? type = null, string order = "recent", string? q = null, bool delta = false, string? known = null)
    {
        var viewer = access.Current(User);
        if (viewer == null) return Forbid();
        if (limit is < 1 or > 200 || type is not (null or "movie" or "tv") ||
            order is not ("recent" or "high" or "low") || q?.Length > 120) return BadRequest();

        var retained = new HashSet<string>(StringComparer.Ordinal);
        if (!string.IsNullOrEmpty(known))
        {
            if (!delta || known.Length > 999) return BadRequest();
            foreach (var stamp in known.Split(','))
                if (stamp.Length != 24 || !stamp.All(Uri.IsHexDigit) || !retained.Add(stamp)) return BadRequest();
        }

        int rank = 11;
        if (order != "recent" && cursor != null)
        {
            if (cursor.Split('.', 2) is not [var score, var rest] || !int.TryParse(score, out rank) ||
                rank is < -11 or > 10) return BadRequest();
            cursor = rest;
        }
        if (!ParseCursor(cursor, out var ms, out var ordinal)) return BadRequest();

        var rows = new List<(ReviewRow Row, BaseItem Item)>();
        var roots = access.AvailableRoots(viewer);
        string? nextCursor = null;
        int take = Math.Clamp(limit * 2, 16, 100);
        while (rows.Count < limit && roots.Count > 0)
        {
            HttpContext.RequestAborted.ThrowIfCancellationRequested();
            var page = store.Recent(null, personal || mine ? viewer.Id : null, ms, ordinal, take,
                !personal, withText, order, rank);
            if (page.Count == 0) break;
            var visible = access.VisibleItems(viewer, page.Select(r => r.ItemId), roots)
                .DistinctBy(item => item.Id).ToDictionary(item => item.Id);
            foreach (var row in page)
            {
                ms = row.UpdatedMs;
                ordinal = row.Ordinal;
                int score = (int)(2 * (row.Rating ?? 0));
                rank = order == "low" ? score == 0 ? -11 : -score : score;
                if (!visible.TryGetValue(row.ItemId, out var item) || item is not (Movie or Series) ||
                    (type == "movie" && item is not Movie) || (type == "tv" && item is not Series) ||
                    (withText && string.IsNullOrWhiteSpace(row.Content)) ||
                    (!personal && row.Source == ReviewStore.EnhancedSource && !EnhancedVisibility.InFeed) ||
                    !VisibleAuthor(viewer, row.AuthorId, row.Shared, row.Source)) continue;
                if (!string.IsNullOrEmpty(q) && !item.Name.Contains(q, StringComparison.OrdinalIgnoreCase) &&
                    Author(row.AuthorId)?.Username.Contains(q, StringComparison.OrdinalIgnoreCase) != true) continue;

                rows.Add((row, item));
                if (rows.Count == limit)
                {
                    nextCursor = order == "recent" ? $"{ms}.{ordinal}" : $"{rank}.{ms}.{ordinal}";
                    break;
                }
            }
            if (page.Count < take) break;
        }

        if (personal)
        {
            var ratings = rows.Select(pair =>
            {
                var item = pair.Item;
                string id = pair.Row.ItemId.ToString("N");
                item.ProviderIds.TryGetValue("Tmdb", out var tmdbId);
                return new { id, key = new { mediaType = item is Movie ? "movie" : "tv", tmdbID = tmdbId ?? "", itemID = id },
                    name = item.Name, score = pair.Row.Rating * 2 };
            }).ToArray();
            return Snapshot(new { items = ratings, nextCursor });
        }

        var reactions = store.Reactions(rows.Select(pair => pair.Row), viewer.Id);
        var items = new List<ActivityEntry>();
        var stamps = new List<string>();
        foreach (var (row, item) in rows)
        {
            var title = new { id = row.ItemId.ToString("N"), name = item.Name, type = item is Movie ? "Movie" : "Series",
                hasPrimaryImage = item.HasImage(ImageType.Primary, 0), hasThumbImage = item.HasImage(ImageType.Thumb, 0) };
            var entry = new ActivityEntry(title, row.AuthorId.ToString("N"), Author(row.AuthorId)?.Username ?? "",
                "reviewed", row.UpdatedMs, row.Content, row.Rating, row.IsSpoiler, row.Revision,
                reactions.GetValueOrDefault(row.Ordinal, ReactionCounts.Empty));
            if (delta)
            {
                // Rebuild the visible page each time, including identity changes and current reactions.
                // Missing stamps must be discarded by the client, even if the review still exists.
                var digest = SHA256.HashData(JsonSerializer.SerializeToUtf8Bytes(entry));
                var stamp = Convert.ToHexStringLower(digest.AsSpan(0, 12));
                stamps.Add(stamp);
                if (retained.Contains(stamp)) continue;
                entry = entry with { Stamp = stamp };
            }
            items.Add(entry);
        }
        return delta ? Snapshot(new { items, nextCursor, order = stamps }) : Snapshot(new { items, nextCursor });
    }

    private static bool ParseCursor(string? cursor, out long ms, out long ordinal)
    {
        ms = ordinal = long.MaxValue;
        return cursor == null || (cursor.Split('.') is [var time, var sequence] &&
            long.TryParse(time, out ms) && long.TryParse(sequence, out ordinal));
    }
}
