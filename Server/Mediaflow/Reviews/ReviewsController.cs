using Jellyfin.Data;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller.Entities.Movies;
using MediaBrowser.Controller.Entities.TV;
using MediaBrowser.Controller.Library;
using MediaBrowser.Model.Entities;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using JUser = Jellyfin.Database.Implementations.Entities.User;

namespace Mediaflow.Plugin.Reviews;

public sealed record ReviewInput(string? Content, double? Rating, string? ExpectedRevision, bool? IsSpoiler = null);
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
        sync.RequestRefresh();
        return Ok(new { success = true });
    }

    [HttpGet("items/{id:guid}")]
    public IActionResult Item(Guid id, [FromQuery] int limit = 100, [FromQuery] string? cursor = null)
    {
        var viewer = access.Current(User);
        if (viewer == null) return Forbid();
        if (!VisibleTitle(viewer, id)) return NotFound();
        if (limit is < 1 or > 200 || !ParseCursor(cursor, out var ms, out var ordinal)) return BadRequest();
        var reviews = new List<object>();
        string? nextCursor = null;
        while (reviews.Count < limit)
        {
            HttpContext.RequestAborted.ThrowIfCancellationRequested();
            var page = store.Recent(id, null, ms, ordinal, 100);
            foreach (var row in page)
            {
                ms = row.UpdatedMs;
                ordinal = row.Ordinal;
                if (!VisibleAuthor(viewer, row.AuthorId, row.Shared, row.Source)) continue;
                reviews.Add(new { userId = row.AuthorId.ToString("N"), userName = Author(row.AuthorId)?.Username ?? "",
                    row.Content, row.Rating, row.CreatedAt, row.UpdatedAt, row.Revision, row.Source, row.IsSpoiler });
                if (reviews.Count == limit)
                {
                    nextCursor = $"{ms}.{ordinal}";
                    break;
                }
            }
            if (page.Count < 100) break;
        }
        return Snapshot(new { reviews, nextCursor });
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

    [HttpGet("activity")]
    public IActionResult Activity([FromQuery] int limit = 200) => Feed(false, limit, null);

    [HttpGet("personal")]
    public IActionResult Personal([FromQuery] int limit = 200, [FromQuery] string? cursor = null) =>
        Feed(true, limit, cursor);

    private IActionResult Feed(bool personal, int limit, string? cursor)
    {
        var viewer = access.Current(User);
        if (viewer == null) return Forbid();
        if (limit is < 1 or > 200 || !ParseCursor(cursor, out var ms, out var ordinal)) return BadRequest();

        var items = new List<object>();
        string? nextCursor = null;
        while (items.Count < limit)
        {
            HttpContext.RequestAborted.ThrowIfCancellationRequested();
            var page = store.Recent(null, personal ? viewer.Id : null, ms, ordinal, 100);
            if (page.Count == 0) break;
            var visible = access.VisibleIds(viewer, page.Select(r => r.ItemId));
            foreach (var row in page)
            {
                ms = row.UpdatedMs;
                ordinal = row.Ordinal;
                if (!visible.Contains(row.ItemId) || (!personal && row.Source == ReviewStore.EnhancedSource && !EnhancedVisibility.InFeed)
                    || !VisibleAuthor(viewer, row.AuthorId, row.Shared, row.Source)) continue;
                var item = library.GetItemById(row.ItemId);
                if (item is not (Movie or Series)) continue;
                var id = row.ItemId.ToString("N");
                if (personal)
                {
                    item.ProviderIds.TryGetValue("Tmdb", out var tmdbId);
                    items.Add(new { id, key = new { mediaType = item is Movie ? "movie" : "tv", tmdbID = tmdbId ?? "", itemID = id },
                        name = item.Name, score = row.Rating * 2 });
                }
                else
                {
                    var title = new { id, name = item.Name, type = item is Movie ? "Movie" : "Series",
                        hasPrimaryImage = item.HasImage(ImageType.Primary, 0), hasThumbImage = item.HasImage(ImageType.Thumb, 0) };
                    items.Add(new { item = title, userId = row.AuthorId.ToString("N"), userName = Author(row.AuthorId)?.Username ?? "",
                        activityType = "reviewed", timestamp = row.UpdatedMs, row.Content, row.Rating, row.IsSpoiler, row.Revision });
                }
                if (items.Count == limit)
                {
                    nextCursor = $"{ms}.{ordinal}";
                    break;
                }
            }
            if (page.Count < 100) break;
        }
        return Snapshot(new { items, nextCursor });
    }

    private static bool ParseCursor(string? cursor, out long ms, out long ordinal)
    {
        ms = ordinal = long.MaxValue;
        return cursor == null || (cursor.Split('.') is [var time, var sequence] &&
            long.TryParse(time, out ms) && long.TryParse(sequence, out ordinal));
    }
}
