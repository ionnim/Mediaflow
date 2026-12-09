using System.Net;
using System.Security.Claims;
using System.Text.Json.Serialization;
using Jellyfin.Data.Enums;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Entities.Movies;
using MediaBrowser.Controller.Entities.TV;
using MediaBrowser.Controller.Library;
using MediaBrowser.Controller.Session;
using MediaBrowser.Model.Entities;
using Mediaflow.Plugin.Reviews;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using JUser = Jellyfin.Database.Implementations.Entities.User;

namespace Mediaflow.Plugin.Imports;

[JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Disallow)]
public sealed record KinopoiskRequest(string Mode, string? ProfileId, byte[]? Csv);

public sealed class KinopoiskResult
{
    public int Rows { get; set; }
    public int Marked { get; set; }
    public int RatingsAdded { get; set; }
    public int RatingsPreserved { get; set; }
    public int AlreadyPlayed { get; set; }
    public int SeriesSkipped { get; set; }
    public int ProgressPreserved { get; set; }
    public int Unmatched { get; set; }
    public int Ambiguous { get; set; }
    public int Invalid { get; set; }
    public int Duplicates { get; set; }
    public int Errors { get; set; }
    public bool Interrupted { get; set; }
}

[ApiController, Authorize, Route("Mediaflow/v1/imports/kinopoisk")]
public sealed class KinopoiskController(ViewerAccess access, KinopoiskImport importer) : ControllerBase
{
    [HttpPost, RequestSizeLimit(3 * 1024 * 1024)]
    public async Task<IActionResult> Import([FromBody] KinopoiskRequest input, CancellationToken token)
    {
        var viewer = access.Current(User);
        if (viewer == null) return Forbid();
        if (input.Mode is not ("watched" or "watchedAndRatings") || (input.ProfileId == null) == (input.Csv == null))
            return BadRequest(new { error = "invalidRequest" });
        if (input.ProfileId != null && !KinopoiskSource.ValidId(input.ProfileId)) return BadRequest(new { error = "invalidId" });
        if (!importer.TryStart(viewer.Id, input.ProfileId != null)) return StatusCode(429, new { error = "busy" });
        try
        {
            return Ok(await importer.Run(User, viewer, input, token));
        }
        catch (ImportSourceException ex) { return UnprocessableEntity(new { error = ex.Message }); }
        finally { importer.Finish(viewer.Id); }
    }
}

public sealed class KinopoiskImport(ILibraryManager library, ViewerAccess access, IUserDataManager userData,
    ReviewStore reviews, EnhancedReviewSync enhanced, ImportItemLocks itemLocks, ISessionManager sessions) : IDisposable
{
    private readonly HashSet<Guid> _active = [];
    private DateTimeOffset _nextDownload;
    private readonly HttpClient _http = new(new HttpClientHandler { AllowAutoRedirect = false, UseCookies = false,
        AutomaticDecompression = DecompressionMethods.All }) { Timeout = TimeSpan.FromSeconds(15), DefaultRequestHeaders =
        { UserAgent = { new System.Net.Http.Headers.ProductInfoHeaderValue("Mediaflow", "1.0") } } };
    public void Dispose() => _http.Dispose();

    internal bool TryStart(Guid viewer, bool remote)
    {
        lock (_active)
        {
            if (_active.Count >= 2 || (remote && DateTimeOffset.UtcNow < _nextDownload) || !_active.Add(viewer)) return false;
            if (remote) _nextDownload = DateTimeOffset.UtcNow.AddMinutes(2);
            return true;
        }
    }

    internal void Finish(Guid viewer) { lock (_active) _active.Remove(viewer); }

    internal async Task<KinopoiskResult> Run(ClaimsPrincipal principal, JUser viewer, KinopoiskRequest input, CancellationToken token)
    {
        using var sourceDeadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        sourceDeadline.CancelAfter(TimeSpan.FromSeconds(85));
        KinopoiskVotes votes;
        try
        {
            votes = input.Csv != null ? KinopoiskSource.ReadCsv(input.Csv) :
                await KinopoiskSource.Download(_http, input.ProfileId!, sourceDeadline.Token);
        }
        catch (Exception ex) when (!token.IsCancellationRequested && ex is HttpRequestException or IOException or OperationCanceledException)
        { throw new ImportSourceException("sourceUnavailable"); }
        catch (ImportSourceException) { throw; }
        catch (Exception ex) when (ex is not OperationCanceledException and not OutOfMemoryException) { throw new ImportSourceException("sourceChanged"); }

        var result = new KinopoiskResult { Rows = votes.Rows, Invalid = votes.Invalid, Duplicates = votes.Duplicates };
        if (votes.Ratings.Count == 0) return result;
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromMinutes(2));
        var ct = deadline.Token;
        int processed = 0;
        try
        {
            var matches = MatchVisible(viewer, votes, ct);
            var withRatings = input.Mode == "watchedAndRatings";
            Func<BaseItem, bool>? compatibleRating = null;
            if (withRatings)
            {
                try { compatibleRating = await enhanced.PersonalRatingCheck(viewer.Id, ct); }
                catch (Exception e) when (e is IOException or UnauthorizedAccessException or FormatException or InvalidOperationException or System.Text.Json.JsonException) { }
            }
            foreach (var (title, rating) in votes.Ratings)
            {
                ct.ThrowIfCancellationRequested();
                if (access.Current(principal) is not { } current || current.Id != viewer.Id) break;
                if (rating == 0) result.Ambiguous++;
                else if (!matches.TryGetValue(title, out var itemId)) result.Unmatched++;
                else if (itemId == Guid.Empty) result.Ambiguous++;
                else
                {
                    var gate = itemLocks.For(itemId);
                    await gate.WaitAsync(ct);
                    try
                    {
                        // 12.4 reads individual DTOs from the cached library item. The ACL query
                        // returns a separate projection, so save through the normal item instance.
                        var item = access.VisibleIds(current, [itemId]).Contains(itemId) ? library.GetItemById(itemId) : null;
                        if (item == null || Key(item) != title) result.Unmatched++;
                        else Apply(current, item, rating, withRatings, compatibleRating, result, ct);
                    }
                    catch (Exception e) when (e is not OperationCanceledException) { result.Errors++; }
                    finally { gate.Release(); }
                }
                processed++;
            }
        }
        catch (OperationCanceledException) when (!token.IsCancellationRequested) { }
        catch (Exception e) when (e is not OperationCanceledException) { /* Report outstanding titles without logging user data. */ }
        if (processed < votes.Ratings.Count)
        {
            result.Interrupted = true;
            result.Errors += votes.Ratings.Count - processed;
        }
        return result;
    }

    private static KinopoiskTitle? Key(BaseItem item) => item is Movie or Series &&
        item.ProviderIds.TryGetValue("kinopoisk", out var id) && KinopoiskSource.ValidId(id) ? new(id, item is Series) : null;

    private Dictionary<KinopoiskTitle, Guid> MatchVisible(JUser viewer, KinopoiskVotes votes, CancellationToken ct)
    {
        var matches = new Dictionary<KinopoiskTitle, Guid>();
        var roots = access.AvailableRoots(viewer);
        if (roots.Count == 0) return matches;
        const int pageSize = 256;
        var query = new InternalItemsQuery(viewer) { IncludeItemTypes = [BaseItemKind.Movie, BaseItemKind.Series],
            Recursive = true, IsVirtualItem = false, EnableTotalRecordCount = false, GroupByPresentationUniqueKey = false,
            OrderBy = [(ItemSortBy.SortName, SortOrder.Ascending)], Limit = pageSize };
        for (int offset = 0; ; offset += pageSize)
        {
            ct.ThrowIfCancellationRequested();
            query.StartIndex = offset;
            var page = library.GetItemList(query, roots);
            foreach (var item in page)
            {
                if (Key(item) is not { } key || !votes.Ratings.ContainsKey(key) || !item.IsVisible(viewer) ||
                    !item.GetParents().All(p => p.IsVisible(viewer, true))) continue;
                if (!matches.TryAdd(key, item.Id) && matches[key] != item.Id) matches[key] = Guid.Empty;
            }
            if (page.Count < pageSize) return matches;
        }
    }

    private void Apply(JUser viewer, BaseItem item, int rating, bool withRatings, Func<BaseItem, bool>? compatibleRating,
        KinopoiskResult result, CancellationToken ct)
    {
        // Cards use the author's server review first, then Jellyfin UserData.Rating (0–10).
        bool ratingAllowed = false;
        var dto = userData.GetUserDataDto(item, viewer) ?? throw new InvalidOperationException();
        var data = userData.GetUserData(viewer, item) ?? throw new InvalidOperationException();
        if (sessions.Sessions.Any(s => s.UserId == viewer.Id && s.NowPlayingItem?.Id == item.Id))
        {
            // A live player's next progress write owns this snapshot, including its rating.
            result.ProgressPreserved++;
            return;
        }
        if (withRatings)
        {
            if (data.Rating.HasValue || reviews.HasPersonalRating(item.Id, viewer.Id)) result.RatingsPreserved++;
            else if (compatibleRating == null) result.Errors++;
            else
            {
                try
                {
                    if (compatibleRating(item)) result.RatingsPreserved++;
                    else ratingAllowed = true;
                }
                catch (Exception e) when (e is IOException or UnauthorizedAccessException) { result.Errors++; }
            }
        }
        // Get the current values inside the same critical section as normal Jellyfin rating actions.
        data = userData.GetUserData(viewer, item) ?? throw new InvalidOperationException();
        if (ratingAllowed && data.Rating.HasValue) { ratingAllowed = false; result.RatingsPreserved++; }
        bool mark = false;
        if (dto.Played || data.Played) result.AlreadyPlayed++;
        else if (item is Series) result.SeriesSkipped++; // Folder.Played is derived from its episodes.
        else if (data.PlaybackPositionTicks != 0 || dto.PlaybackPositionTicks != 0 || data.PlayCount != 0 || data.LastPlayedDate.HasValue)
            result.ProgressPreserved++;
        else mark = true;
        if (!mark && !ratingAllowed) return;

        // The manager caches its mutable object. Stage a copy so a failed save cannot change the cache.
        var updated = new UserItemData { Key = data.Key, Played = mark || data.Played, Rating = ratingAllowed ? rating : data.Rating,
            PlaybackPositionTicks = data.PlaybackPositionTicks, PlayCount = data.PlayCount, LastPlayedDate = data.LastPlayedDate,
            IsFavorite = data.IsFavorite, AudioStreamIndex = data.AudioStreamIndex, SubtitleStreamIndex = data.SubtitleStreamIndex };
        userData.SaveUserData(viewer, item, updated, UserDataSaveReason.Import, ct);
        if (mark) result.Marked++;
        if (ratingAllowed) result.RatingsAdded++;
    }
}
