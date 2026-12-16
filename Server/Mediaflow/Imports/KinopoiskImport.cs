using System.Globalization;
using System.Net;
using System.Security.Claims;
using System.Text.Json.Serialization;
using Jellyfin.Data.Enums;
using Jellyfin.Database.Implementations.Enums;
using Jellyfin.Extensions.Json;
using MediaBrowser.Controller.Dto;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Entities.Movies;
using MediaBrowser.Controller.Entities.TV;
using MediaBrowser.Controller.Library;
using MediaBrowser.Controller.Session;
using MediaBrowser.Model.Entities;
using Mediaflow.Plugin.Reviews;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Extensions.Caching.Memory;
using JUser = Jellyfin.Database.Implementations.Entities.User;

namespace Mediaflow.Plugin.Imports;

[JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Disallow)]
public sealed record KinopoiskRequest(string Mode, string? ProfileId, byte[]? Csv);

[JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Disallow)]
public sealed record KinopoiskItemsRequest(Guid[] ItemIds);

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
    public int Excluded { get; set; }
    public int CatalogMatched { get; set; }
    public int PreviewChanged { get; set; }
    public int Errors { get; set; }
    public bool Interrupted { get; set; }
    public List<string> AppliedItemIds { get; } = [];
    public Dictionary<string, string> Issues { get; } = [];
    public KinopoiskUndoReceipt? Undo { get; set; }
}

[ApiController, Authorize, Route("Mediaflow/v1/imports/kinopoisk")]
[ResponseCache(NoStore = true, Location = ResponseCacheLocation.None)]
public sealed class KinopoiskController(ViewerAccess access, KinopoiskImport importer) : ControllerBase
{
    [HttpPost, RequestSizeLimit(3 * 1024 * 1024)]
    public Task<IActionResult> Import(KinopoiskRequest input, CancellationToken token) => ReadSource(input, preview: false, token);

    [HttpPost("preview"), RequestSizeLimit(3 * 1024 * 1024)]
    public Task<IActionResult> Preview(KinopoiskRequest input, CancellationToken token) => ReadSource(input, preview: true, token);

    private async Task<IActionResult> ReadSource(KinopoiskRequest input, bool preview, CancellationToken token)
    {
        var viewer = access.Current(User);
        if (viewer == null) return Forbid();
        if (!KinopoiskMode.Valid(input.Mode) || (input.ProfileId == null) == (input.Csv == null))
            return BadRequest(new { error = "invalidRequest" });
        if (input.ProfileId != null && !KinopoiskSource.ValidId(input.ProfileId)) return BadRequest(new { error = "invalidId" });
        if (!importer.TryStart(viewer.Id, input.ProfileId != null)) return StatusCode(429, new { error = "busy" });
        try
        {
            var votes = await importer.ReadVotes(input, token);
            if (preview) return Ok(await importer.Prepare(viewer, input.Mode, votes, token));
            return Ok(await importer.Run(User, viewer, input.Mode, votes, token));
        }
        catch (ImportSourceException ex) { return UnprocessableEntity(new { error = ex.Message }); }
        finally { importer.Finish(viewer.Id); }
    }

    [HttpPost("apply"), RequestSizeLimit(1024 * 1024)]
    public async Task<IActionResult> Apply(KinopoiskSelection selection)
    {
        var viewer = access.Current(User);
        if (viewer == null) return Forbid();
        if (!importer.TryStart(viewer.Id)) return StatusCode(429, new { error = "busy" });
        try
        {
            var result = await importer.Apply(User, viewer, selection);
            return result == null ? StatusCode(410, new { error = "previewExpired" }) : Ok(result);
        }
        catch (ArgumentException) { return BadRequest(new { error = "invalidSelection" }); }
        finally { importer.Finish(viewer.Id); }
    }

    [HttpPost("preview/{id:guid}/catalog"), RequestSizeLimit(2048)]
    public async Task<IActionResult> Catalog(Guid id, KinopoiskCatalogRequest request, CancellationToken token)
    {
        var viewer = access.Current(User);
        if (viewer == null) return Forbid();
        if (!importer.TryStart(viewer.Id)) return StatusCode(429, new { error = "busy" });
        try
        {
            var candidates = await importer.FindCatalogMatches(viewer, id, request, token);
            return candidates == null ? StatusCode(410, new { error = "previewExpired" }) : Ok(candidates);
        }
        catch (ArgumentException) { return BadRequest(new { error = "invalidSelection" }); }
        catch (ImportSourceException ex) { return UnprocessableEntity(new { error = ex.Message }); }
        finally { importer.Finish(viewer.Id); }
    }

    [HttpDelete("preview/{id:guid}")]
    public IActionResult Discard(Guid id)
    {
        var viewer = access.Current(User);
        if (viewer == null) return Forbid();
        if (!importer.TryStart(viewer.Id)) return StatusCode(429, new { error = "busy" });
        try { importer.Discard(viewer.Id, id); return NoContent(); }
        finally { importer.Finish(viewer.Id); }
    }

    [HttpPost("undo"), RequestSizeLimit(512)]
    public async Task<IActionResult> Undo(KinopoiskUndoRequest request)
    {
        var viewer = access.Current(User);
        if (viewer == null) return Forbid();
        if (!importer.TryStart(viewer.Id)) return StatusCode(429, new { error = "busy" });
        try
        {
            var result = await importer.Undo(User, viewer, request.ReceiptId);
            return result == null ? StatusCode(410, new { error = "undoExpired" }) : Ok(result);
        }
        finally { importer.Finish(viewer.Id); }
    }

    [HttpPost("items"), RequestSizeLimit(8192)]
    public IActionResult Items(KinopoiskItemsRequest input, [FromServices] IDtoService dto)
    {
        var viewer = access.Current(User);
        if (viewer == null) return Forbid();
        if (input.ItemIds is not { Length: > 0 and <= 100 }) return BadRequest();
        var visible = access.VisibleItems(viewer, input.ItemIds)
            .Where(item => item.LocationType != LocationType.Virtual && item is (Movie or Series))
            .DistinctBy(item => item.Id)
            .ToArray();
        var options = new DtoOptions(false) { ImageTypes = [ImageType.Primary], ImageTypeLimit = 1 };
        return new JsonResult(dto.GetBaseItemDtos(visible, options, viewer), JsonDefaults.PascalCaseOptions);
    }
}

public sealed class KinopoiskImport(ILibraryManager library, ViewerAccess access, IUserDataManager userData,
    ReviewStore reviews, EnhancedReviewSync enhanced, ImportItemLocks itemLocks, ISessionManager sessions, KinopoiskUndo undo) : IDisposable
{
    private sealed record CatalogOffer(KinopoiskCandidate Candidate, Dictionary<string, string> Providers);

    private sealed class Plan(string mode, KinopoiskVotes votes, KinopoiskPreview preview)
    {
        internal Guid Id { get; } = preview.Id;
        internal string Mode { get; } = mode;
        internal KinopoiskVotes? Votes { get; set; } = votes;
        internal KinopoiskPreview? Preview { get; set; } = preview;
        internal KinopoiskResult? Result { get; set; }
        internal Dictionary<(string Key, Guid Item), CatalogOffer> CatalogOffers { get; } = [];
    }

    private readonly HashSet<Guid> _active = [];
    private readonly MemoryCache _plans = new(new MemoryCacheOptions { SizeLimit = 24 });
    private DateTimeOffset _nextDownload;
    private readonly HttpClient _http = new(new HttpClientHandler { AllowAutoRedirect = false, UseCookies = false,
        AutomaticDecompression = DecompressionMethods.All }) { Timeout = TimeSpan.FromSeconds(15), DefaultRequestHeaders =
        { UserAgent = { new System.Net.Http.Headers.ProductInfoHeaderValue("Mediaflow", "1.0") } } };

    public void Dispose() { _http.Dispose(); _plans.Dispose(); }

    internal bool TryStart(Guid viewer, bool remote = false)
    {
        lock (_active)
        {
            if (_active.Count >= 2 || (remote && DateTimeOffset.UtcNow < _nextDownload) || !_active.Add(viewer)) return false;
            if (remote) _nextDownload = DateTimeOffset.UtcNow.AddMinutes(2);
            return true;
        }
    }

    internal void Finish(Guid viewer) { lock (_active) _active.Remove(viewer); }

    internal async Task<KinopoiskVotes> ReadVotes(KinopoiskRequest input, CancellationToken token)
    {
        using var sourceDeadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        sourceDeadline.CancelAfter(TimeSpan.FromSeconds(85));
        try
        {
            return input.Csv != null ? KinopoiskSource.ReadCsv(input.Csv) :
                await KinopoiskSource.Download(_http, input.ProfileId!, sourceDeadline.Token);
        }
        catch (Exception ex) when (!token.IsCancellationRequested && ex is HttpRequestException or IOException or OperationCanceledException)
        { throw new ImportSourceException("sourceUnavailable"); }
        catch (ImportSourceException) { throw; }
        catch (Exception ex) when (ex is not OperationCanceledException and not OutOfMemoryException) { throw new ImportSourceException("sourceChanged"); }
    }

    internal async Task<KinopoiskPreview> Prepare(JUser viewer, string mode, KinopoiskVotes votes, CancellationToken token)
    {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromMinutes(2));
        var ct = deadline.Token;
        var matches = MatchVisible(viewer, votes, ct);
        var ratingCheck = await RatingCheck(viewer, KinopoiskMode.Rates(mode), ct);
        var titles = new List<KinopoiskPreviewTitle>(votes.Ratings.Count);
        var visibleLibraries = access.AvailableRoots(viewer).OfType<Folder>().ToArray();
        var visibleLibraryIds = visibleLibraries.Select(folder => folder.Id).ToHashSet();
        foreach (var (title, rating) in votes.Ratings)
        {
            ct.ThrowIfCancellationRequested();
            var info = votes.Details[title];
            var candidates = new List<KinopoiskCandidate>();
            if (rating != 0 && matches.TryGetValue(title, out var ids))
            {
                foreach (var id in ids)
                {
                    var item = library.GetItemById(id);
                    if (item != null && Key(item) == title && item.IsVisible(viewer) && item.GetParents().All(p => p.IsVisible(viewer, true)))
                    {
                        var libraries = ids.Count > 1 ? library.GetCollectionFolders(item, visibleLibraries)
                            .Where(folder => visibleLibraryIds.Contains(folder.Id)).Select(folder => folder.Name).Distinct().ToArray() : [];
                        candidates.Add(Evaluate(viewer, item, mode, ratingCheck).Candidate with
                        { Name = item.Name, Year = item.ProductionYear, Libraries = libraries });
                    }
                }
            }
            var note = rating == 0 ? "conflictingRatings" : candidates.Count switch { 0 => "unmatched", 1 => null, _ => "ambiguous" };
            titles.Add(new(SourceKey(title), info.Title, info.OriginalTitle, info.Year, rating == 0 ? null : rating, note, candidates.ToArray()));
        }
        var preview = new KinopoiskPreview(Guid.NewGuid(), votes.Rows, votes.Invalid, votes.Duplicates, titles.ToArray());
        _plans.Set(viewer.Id, new Plan(mode, votes, preview), new MemoryCacheEntryOptions().SetSize(1)
            .SetAbsoluteExpiration(TimeSpan.FromMinutes(30)));
        // If the cache is full, return an explicit retry state instead of presenting an unusable plan.
        if (!_plans.TryGetValue(viewer.Id, out _)) throw new ImportSourceException("busy");
        return preview;
    }

    internal void Discard(Guid viewer, Guid id)
    {
        if (_plans.TryGetValue<Plan>(viewer, out var plan) && plan?.Id == id && plan.Result == null) _plans.Remove(viewer);
    }

    internal async Task<KinopoiskCandidate[]?> FindCatalogMatches(JUser viewer, Guid id, KinopoiskCatalogRequest input, CancellationToken token)
    {
        if (!_plans.TryGetValue<Plan>(viewer.Id, out var plan) || plan?.Id != id || plan.Preview == null) return null;
        string prefix = input.Series ? "series/" : "film/";
        if (input.Key == null || !input.Key.StartsWith(prefix, StringComparison.Ordinal) ||
            plan.Preview.Titles.FirstOrDefault(title => title.Key == input.Key)?.MatchNote != "unmatched")
            throw new ArgumentException("Only unmatched preview titles can use catalog matches.");
        var source = new KinopoiskTitle(input.Key[prefix.Length..], input.Series);
        var providers = CatalogProviderIds(input);
        var roots = access.AvailableRoots(viewer);
        if (roots.Count == 0) return [];
        var query = new InternalItemsQuery(viewer)
        {
            IncludeItemTypes = [source.Series ? BaseItemKind.Series : BaseItemKind.Movie], Recursive = true,
            IsVirtualItem = false, GroupByPresentationUniqueKey = false, EnableTotalRecordCount = false,
            OrderBy = [(ItemSortBy.SortName, SortOrder.Ascending)], HasAnyProviderId = providers, Limit = 101
        };
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromSeconds(30));
        var ct = deadline.Token;
        var candidates = library.GetItemList(query, roots).DistinctBy(item => item.Id)
            .Where(item => item.IsVisible(viewer) && item.GetParents().All(parent => parent.IsVisible(viewer, true)))
            .Select(item => library.GetItemById(item.Id))
            .OfType<BaseItem>().Where(item => MatchesCatalog(item, source, providers)).ToArray();
        if (candidates.Length > 100 || plan.CatalogOffers.Count + candidates.Length > 10_000) throw new ImportSourceException("tooLarge");
        if (candidates.Length == 0) return [];
        var ratingCheck = await RatingCheck(viewer, KinopoiskMode.Rates(plan.Mode), ct);
        var folders = roots.OfType<Folder>().ToArray();
        var folderIds = folders.Select(folder => folder.Id).ToHashSet();
        var offered = new List<KinopoiskCandidate>(candidates.Length);
        foreach (var item in candidates)
        {
            ct.ThrowIfCancellationRequested();
            var candidate = Evaluate(viewer, item, plan.Mode, ratingCheck).Candidate with
            {
                Name = item.Name, Year = item.ProductionYear, Libraries = library.GetCollectionFolders(item, folders)
                    .Where(folder => folderIds.Contains(folder.Id)).Select(folder => folder.Name).Distinct().ToArray()
            };
            var offerKey = (input.Key, item.Id);
            plan.CatalogOffers.TryAdd(offerKey, new(candidate, providers));
            offered.Add(plan.CatalogOffers[offerKey].Candidate);
        }
        return offered.ToArray();
    }

    private static Dictionary<string, string> CatalogProviderIds(KinopoiskCatalogRequest input)
    {
        if (input.TmdbId <= 0 || input.TvdbId is <= 0 || input.ImdbId is { } imdb &&
            (imdb.Length is < 9 or > 14 || !imdb.StartsWith("tt", StringComparison.Ordinal) || !imdb[2..].All(char.IsAsciiDigit)))
            throw new ArgumentException("Invalid catalog provider IDs.");
        var providers = new Dictionary<string, string> { ["Tmdb"] = input.TmdbId.ToString(CultureInfo.InvariantCulture) };
        if (input.Series && input.TvdbId.HasValue) providers["Tvdb"] = input.TvdbId.Value.ToString(CultureInfo.InvariantCulture);
        if (input.ImdbId != null) providers["Imdb"] = input.ImdbId;
        return providers;
    }

    private static bool MatchesCatalog(BaseItem item, KinopoiskTitle source, Dictionary<string, string> providers)
    {
        if (item.LocationType == LocationType.Virtual || (source.Series ? item is not Series : item is not Movie) ||
            Key(item) is { } direct && direct != source) return false;
        // A shared provider identifies the candidate. A disagreement on a provider they both have invalidates it.
        bool matches = false;
        foreach (var (provider, id) in providers)
        {
            if (!item.ProviderIds.TryGetValue(provider, out var value) || string.IsNullOrWhiteSpace(value)) continue;
            if (!id.Equals(value, StringComparison.OrdinalIgnoreCase)) return false;
            matches = true;
        }
        return matches;
    }

    internal async Task<KinopoiskResult?> Apply(ClaimsPrincipal principal, JUser viewer, KinopoiskSelection selection)
    {
        if (!_plans.TryGetValue<Plan>(viewer.Id, out var plan) || plan == null || plan.Id != selection.PreviewId) return null;
        if (plan.Result != null) return plan.Result;
        var titles = plan.Preview!.Titles.ToDictionary(title => title.Key, StringComparer.Ordinal);
        var excluded = new HashSet<string>(selection.Excluded ?? [], StringComparer.Ordinal);
        var choices = selection.Choices ?? [];
        var catalogChoices = new Dictionary<string, CatalogOffer>(StringComparer.Ordinal);
        var chosenItems = new HashSet<Guid>();
        if (excluded.Any(key => key == null || !titles.ContainsKey(key)))
            throw new ArgumentException("Invalid preview selection.");
        foreach (var (key, item) in choices)
        {
            if (!titles.TryGetValue(key, out var title) || (!excluded.Contains(key) && !chosenItems.Add(item)))
                throw new ArgumentException("Invalid preview selection.");
            if (title.MatchNote == "unmatched" && plan.CatalogOffers.TryGetValue((key, item), out var offer))
                catalogChoices.Add(key, offer);
            else if (title.MatchNote != "ambiguous" || !title.Candidates.Any(candidate => candidate.ItemId == item))
                throw new ArgumentException("Invalid preview selection.");
        }

        // The confirmation is the write request. Retrying it can read the original result after a lost response.
        var result = await Execute(principal, viewer, plan.Mode, plan.Votes!, titles, excluded, choices, catalogChoices, CancellationToken.None);
        plan.Votes = null;
        plan.Preview = null;
        plan.CatalogOffers.Clear();
        plan.Result = result;
        return result;
    }

    internal Task<KinopoiskResult> Run(ClaimsPrincipal principal, JUser viewer, string mode, KinopoiskVotes votes, CancellationToken token) =>
        Execute(principal, viewer, mode, votes, null, [], [], [], token);

    internal async Task<KinopoiskUndoResult?> Undo(ClaimsPrincipal principal, JUser viewer, Guid receiptId)
    {
        using var deadline = new CancellationTokenSource(TimeSpan.FromMinutes(2));
        var ct = deadline.Token;
        var ratingCheck = await RatingCheck(viewer, true, ct);
        return await undo.Restore(principal, viewer, receiptId, access, library, sessions, itemLocks,
            item => RatingNote(viewer, item, ratingCheck) == null, ct);
    }

    private async Task<KinopoiskResult> Execute(ClaimsPrincipal principal, JUser viewer, string mode, KinopoiskVotes votes,
        Dictionary<string, KinopoiskPreviewTitle>? plan, HashSet<string> excluded, Dictionary<string, Guid> choices,
        Dictionary<string, CatalogOffer> catalogChoices, CancellationToken token)
    {
        var result = new KinopoiskResult { Rows = votes.Rows, Invalid = votes.Invalid, Duplicates = votes.Duplicates };
        if (votes.Ratings.Count == 0) return result;
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromMinutes(2));
        var ct = deadline.Token;
        var batch = undo.Begin(viewer.Id);
        int processed = 0;
        try
        {
            var matches = MatchVisible(viewer, votes, ct);
            var ratingCheck = await RatingCheck(viewer, KinopoiskMode.Rates(mode), ct);
            foreach (var (title, rating) in votes.Ratings)
            {
                ct.ThrowIfCancellationRequested();
                if (access.Current(principal) is not { } current || current.Id != viewer.Id) break;
                var key = SourceKey(title);
                var manual = choices.GetValueOrDefault(key);
                var ids = matches.GetValueOrDefault(title);
                var catalog = catalogChoices.GetValueOrDefault(key);
                if (excluded.Contains(key)) result.Excluded++;
                else if (rating == 0) Skip(result, key, "conflictingRatings");
                else if ((catalog == null && ids == null) || (manual != Guid.Empty && ids != null && !ids.Contains(manual)))
                    Skip(result, key, "unmatched");
                else if (manual == Guid.Empty && (ids!.Count != 1 || plan?.GetValueOrDefault(key)?.MatchNote == "ambiguous"))
                    Skip(result, key, "ambiguous");
                else
                {
                    var itemId = manual == Guid.Empty ? ids![0] : manual;
                    var offered = catalog?.Candidate ?? plan?.GetValueOrDefault(key)?.Candidates.FirstOrDefault(candidate => candidate.ItemId == itemId);
                    if (plan != null && offered == null) result.PreviewChanged++;
                    else
                    {
                        var gate = itemLocks.For(itemId);
                        await gate.WaitAsync(ct);
                        try
                        {
                            // Save through Jellyfin's current item instance, not the ACL query projection.
                            var item = access.VisibleIds(current, [itemId]).Contains(itemId) ? library.GetItemById(itemId) : null;
                            if (item == null || (catalog == null ? Key(item) != title : !MatchesCatalog(item, title, catalog.Providers)))
                                Skip(result, key, "unmatched");
                            else
                            {
                                if (catalog != null) result.CatalogMatched++;
                                Save(current, item, rating, mode, offered, ratingCheck, result, batch, ct);
                            }
                        }
                        catch (Exception e) when (e is not OperationCanceledException and not OutOfMemoryException) { result.Errors++; }
                        finally { gate.Release(); }
                    }
                }
                processed++;
            }
        }
        catch (OperationCanceledException) when (!token.IsCancellationRequested) { }
        catch (Exception e) when (e is not OperationCanceledException and not OutOfMemoryException) { /* Report outstanding titles without logging user data. */ }
        finally { result.Undo = undo.Finish(batch); }
        if (processed < votes.Ratings.Count)
        {
            result.Interrupted = true;
            result.Errors += votes.Ratings.Count - processed;
        }
        return result;
    }

    private static string SourceKey(KinopoiskTitle title) => $"{(title.Series ? "series" : "film")}/{title.Id}";

    private static void Skip(KinopoiskResult result, string key, string reason)
    {
        if (reason == "unmatched") result.Unmatched++;
        else result.Ambiguous++;
        result.Issues[key] = reason;
    }

    private static KinopoiskTitle? Key(BaseItem item) => item.LocationType != LocationType.Virtual && item is (Movie or Series) &&
        item.ProviderIds.TryGetValue("kinopoisk", out var id) && KinopoiskSource.ValidId(id) ? new(id, item is Series) : null;

    private Dictionary<KinopoiskTitle, List<Guid>> MatchVisible(JUser viewer, KinopoiskVotes votes, CancellationToken ct)
    {
        var matches = new Dictionary<KinopoiskTitle, List<Guid>>();
        var roots = access.AvailableRoots(viewer);
        if (roots.Count == 0 || votes.Ratings.Count == 0) return matches;
        const int pageSize = 256;
        var query = new InternalItemsQuery(viewer) { IncludeItemTypes = [BaseItemKind.Movie, BaseItemKind.Series],
            Recursive = true, IsVirtualItem = false, EnableTotalRecordCount = false, GroupByPresentationUniqueKey = false,
            OrderBy = [(ItemSortBy.SortName, SortOrder.Ascending)], Limit = pageSize };
        var seen = new HashSet<Guid>();
        for (int offset = 0; ; offset += pageSize)
        {
            ct.ThrowIfCancellationRequested();
            query.StartIndex = offset;
            var page = library.GetItemList(query, roots);
            foreach (var item in page)
            {
                if (Key(item) is not { } key || !votes.Ratings.ContainsKey(key) || !item.IsVisible(viewer) ||
                    !item.GetParents().All(p => p.IsVisible(viewer, true)) || !seen.Add(item.Id)) continue;
                if (!matches.TryGetValue(key, out var ids)) matches[key] = ids = [];
                ids.Add(item.Id);
            }
            if (page.Count < pageSize) return matches;
        }
    }

    private async Task<Func<BaseItem, bool>?> RatingCheck(JUser viewer, bool enabled, CancellationToken ct)
    {
        if (!enabled) return null;
        try { return await enhanced.PersonalRatingCheck(viewer.Id, ct); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or FormatException or InvalidOperationException or System.Text.Json.JsonException) { return null; }
    }

    private string? RatingNote(JUser viewer, BaseItem item, Func<BaseItem, bool>? compatibleRating)
    {
        try
        {
            if (reviews.HasPersonalRating(item.Id, viewer.Id) || compatibleRating?.Invoke(item) == true) return "existing";
            return compatibleRating == null ? "checkFailed" : null;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return "checkFailed"; }
    }

    private (KinopoiskCandidate Candidate, UserItemData Data) Evaluate(JUser viewer, BaseItem item, string mode,
        Func<BaseItem, bool>? compatibleRating)
    {
        var dto = userData.GetUserDataDto(item, viewer) ?? throw new InvalidOperationException();
        var data = userData.GetUserData(viewer, item) ?? throw new InvalidOperationException();
        var watched = KinopoiskMode.Watches(mode);
        var rated = KinopoiskMode.Rates(mode);
        int? tmdbId = item.ProviderIds.TryGetValue("Tmdb", out var provider) &&
            int.TryParse(provider, NumberStyles.None, CultureInfo.InvariantCulture, out var id) && id > 0 ? id : null;
        var playing = KinopoiskUndo.IsPlaying(sessions, viewer, item);
        var watchNote = !watched ? null : playing ? "progress" : dto.Played || data.Played ? "alreadyPlayed" :
            item is Series ? "series" : KinopoiskUndo.HasPlayback(data) || dto.PlaybackPositionTicks != 0 ? "progress" : null;
        var ratingNote = !rated ? null : playing ? "progress" : data.Rating.HasValue ? "existing" : RatingNote(viewer, item, compatibleRating);
        return (new(item.Id, tmdbId, watched && watchNote == null, rated && ratingNote == null, watchNote, ratingNote), data);
    }

    private void Save(JUser viewer, BaseItem item, int rating, string mode, KinopoiskCandidate? offered,
        Func<BaseItem, bool>? compatibleRating, KinopoiskResult result, KinopoiskUndo.Batch batch, CancellationToken ct)
    {
        var (candidate, data) = Evaluate(viewer, item, mode, compatibleRating);
        if (candidate.WatchNote == "alreadyPlayed") result.AlreadyPlayed++;
        if (candidate.WatchNote == "series") result.SeriesSkipped++;
        if (candidate.WatchNote == "progress" || candidate.RatingNote == "progress") result.ProgressPreserved++;
        if (candidate.RatingNote == "existing") result.RatingsPreserved++;
        if (candidate.RatingNote == "checkFailed") result.Errors++;
        if (offered != null && (candidate.Mark != offered.Mark || candidate.Rate != offered.Rate)) result.PreviewChanged++;
        var mark = candidate.Mark && (offered?.Mark ?? true);
        var rate = candidate.Rate && (offered?.Rate ?? true);
        if (!mark && !rate) return;

        var updated = KinopoiskUndo.Copy(data, mark || data.Played, rate ? rating : data.Rating);
        undo.Arm(batch, item.Id, data, updated);
        try { userData.SaveUserData(viewer, item, updated, UserDataSaveReason.Import, ct); }
        catch { undo.Disarm(batch, item.Id); throw; }
        result.AppliedItemIds.Add(item.Id.ToString("D"));
        if (mark) result.Marked++;
        if (rate) result.RatingsAdded++;
    }
}
