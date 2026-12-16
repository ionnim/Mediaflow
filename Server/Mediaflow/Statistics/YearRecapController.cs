using MediaBrowser.Controller;
using MediaBrowser.Controller.Drawing;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Entities.Movies;
using MediaBrowser.Controller.Entities.TV;
using MediaBrowser.Model.Drawing;
using MediaBrowser.Model.Entities;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Data.Sqlite;
using JUser = Jellyfin.Database.Implementations.Entities.User;

namespace Mediaflow.Plugin.Statistics;

public sealed partial class StatisticsController
{
    private static readonly string YearTimeline = StatsSql.Read("YearRecapTimeline");
    private static readonly string YearFacts = StatsSql.Read("YearRecapFacts");
    private static readonly string YearRewatch = StatsSql.Read("YearRecapRewatch");
    private static readonly string YearTracearr = StatsSql.Read("YearRecapTracearr");
    private const string YearMediaCandidates = """
        SELECT DISTINCT item FROM mf_sessions WHERE viewer=$personal AND last_seen >= $from AND started < $until
        UNION
        SELECT DISTINCT item FROM mf_import_history WHERE source='tracearr' AND origin_server=$origin AND viewer=$personal
            AND started_utc_ms >= $from AND started_utc_ms < $until
        """;
    private static string YearMarathon => $"""
        WITH candidates AS ({Marathons.Trim().TrimEnd(';')})
        SELECT seriesId,episodes FROM candidates m
        WHERE EXISTS(SELECT 1 FROM mf_year_collection WHERE a<=m.startedUtcMs AND b>=m.endedUtcMs)
        ORDER BY episodes DESC,endedUtcMs DESC,seriesId LIMIT 1
        """;
    private const string DropYearStage = "DROP TABLE IF EXISTS temp.mf_year_media; DROP TABLE IF EXISTS temp.mf_year_collection;";

    [HttpGet("self/analytics/year")]
    public IActionResult PersonalYearRecap([FromServices] IServerApplicationHost host, [FromQuery] int? year = null,
        [FromQuery] bool includeHighlights = false)
    {
        var now = DateTimeOffset.UtcNow;
        var requested = year ?? now.Year;
        if (requested < 1970 || requested > now.Year) return BadRequest();
        var yearStart = new DateTimeOffset(requested, 1, 1, 0, 0, 0, TimeSpan.Zero);
        var until = Math.Min(now.ToUnixTimeMilliseconds() + 1, yearStart.AddYears(1).ToUnixTimeMilliseconds());

        var media = new Dictionary<string, BaseItem>(StringComparer.Ordinal);
        return Scoped(false, yearStart.ToUnixTimeMilliseconds(), until, YearMediaCandidates, (c, viewer, start, end, _) =>
        {
            using var transaction = c.BeginTransaction(deferred: true);
            using var retention = transaction.Command("SELECT deleted_before FROM mf_retention WHERE id=1");
            var retained = (long?)retention.ExecuteScalar();
            (string, object?)[] args = [("from", Math.Min(end, Math.Max(start, retained ?? 0))), ("until", end),
                ("yearStart", start), ("personal", viewer.Id.ToString("N")), ("limit", -1), ("offset", 0)];
            transaction.Execute(DropYearStage);
            transaction.Execute("CREATE TEMP TABLE mf_year_media(item TEXT PRIMARY KEY,kind TEXT)");
            transaction.Execute("CREATE TEMP TABLE mf_year_collection AS " + PlaybackCollectionSpans + " SELECT * FROM collection_spans", args);
            StageYearMedia(transaction, media);
            transaction.Execute(PlaybackStage, args);
            transaction.Execute(PlaybackViews, args);
            var months = ReadYearRows(transaction, YearTimeline, args);
            var facts = ReadYearRows(transaction, YearFacts, args).Single();
            var coverage = Rows(transaction, "SELECT min(a) coveredFromUtcMs,max(b) coveredUntilUtcMs FROM mf_year_collection").Single();
            (string, object?)[] period = [("yearStart", start), ("until", end),
                ("personal", viewer.Id.ToString("N")), ("origin", Path.GetFileName(db.DirectoryPath))];
            var tracearr = ReadYearRows(transaction, YearTracearr, period).SingleOrDefault();
            var genres = YearGenres(transaction, viewer, media);
            var rewatch = ReadYearRows(transaction, YearRewatch, args).SingleOrDefault();
            var movie = rewatch is null ? null : media.GetValueOrDefault((string)rewatch["item"]!);
            ScopeSeries(transaction, viewer);
            var marathon = ReadYearRows(transaction, YearMarathon, args).SingleOrDefault();
            var series = marathon is not null && Guid.TryParse((string?)marathon["seriesId"], out var seriesId)
                ? libraryManager.GetItemById(seriesId) as Series : null;

            var result = new Dictionary<string, object?>
            {
                ["serverId"] = host.SystemId, ["year"] = requested, ["timeZone"] = "UTC", ["rulesVersion"] = 1,
                ["fromUtcMs"] = start, ["untilUtcMs"] = end, ["coverage"] = coverage, ["facts"] = facts,
                ["months"] = months, ["genres"] = genres, ["tracearr"] = tracearr,
                ["rewatch"] = RecapTitle(movie, (long?)rewatch?["viewings"]),
                ["marathon"] = RecapTitle(series, (long?)marathon?["episodes"])
            };
            if (includeHighlights)
                result["highlights"] = YearHighlights(transaction, viewer, media, period, facts, (long?)tracearr?["sessions"] ?? 0);
            transaction.Execute(DropPlaybackStage + DropYearStage);
            transaction.Commit();
            return Ok(result);
        }, onVisible: item =>
        {
            if (item is Movie or Episode) media[item.Id.ToString("N")] = item;
        });
    }

    private void StageYearMedia(SqliteTransaction transaction, Dictionary<string, BaseItem> media)
    {
        using var insert = transaction.Command("INSERT INTO mf_year_media VALUES($id,$kind)", ("id", ""), ("kind", ""));
        foreach (var (id, item) in media)
        {
            HttpContext.RequestAborted.ThrowIfCancellationRequested();
            insert.Parameters["$id"].Value = id;
            insert.Parameters["$kind"].Value = item is Movie ? "movie" : "episode";
            insert.ExecuteNonQuery();
        }
    }

    private object YearGenres(SqliteTransaction transaction, JUser viewer, Dictionary<string, BaseItem> media)
    {
        var watched = ReadYearRows(transaction, """
            SELECT DISTINCT v.item FROM mf_pa_views v JOIN mf_year_media m USING(item)
            WHERE active_ms>0 ORDER BY v.item
            """, []).Select(row => media[(string)row["item"]!]).ToArray();
        var seriesIds = watched.OfType<Episode>().Select(episode => episode.SeriesId).Where(id => id != Guid.Empty);
        var subjects = watched.OfType<Movie>().Cast<BaseItem>()
            .Concat(access.VisibleItems(viewer, seriesIds).OfType<Series>()).DistinctBy(item => item.Id);
        return subjects.SelectMany(item => item.Genres.Where(genre => !string.IsNullOrWhiteSpace(genre))
                .Select(genre => genre.Trim()).Distinct(StringComparer.OrdinalIgnoreCase))
            .GroupBy(genre => genre, StringComparer.OrdinalIgnoreCase)
            .OrderByDescending(group => group.Count()).ThenBy(group => group.Key, StringComparer.OrdinalIgnoreCase)
            .Take(3).Select(group => new { name = group.Key, titles = group.Count() }).ToArray();
    }

    private List<Dictionary<string, object?>> ReadYearRows(SqliteTransaction transaction, string sql, (string, object?)[] args)
    {
        using var command = transaction.Command(sql, args);
        using var abort = HttpContext.RequestAborted.Register(command.Cancel);
        return ReadRows(command);
    }

    private static object? RecapTitle(BaseItem? item, long? count) =>
        item is not null && !string.IsNullOrWhiteSpace(item.Name) && count is long value
            ? new { itemId = item.Id.ToString("N"), name = item.Name, count = value, hasPoster = item.HasImage(ImageType.Primary, 0) }
            : null;

    // Use Jellyfin's resizer behind the same visibility check as the report. The regular image
    // URLs can be public and may be stored in shared caches.
    [HttpGet("self/analytics/year/poster/{itemId:guid}")]
    public async Task<IActionResult> YearRecapPoster(Guid itemId, [FromServices] IImageProcessor images)
    {
        var viewer = access.Current(User);
        if (viewer == null) return Forbid();
        var item = access.VisibleItems(viewer, [itemId]).FirstOrDefault();
        if (item is not (Movie or Series) || item.GetImageInfo(ImageType.Primary, 0) is not { } poster) return NotFound();
        var result = await images.ProcessImage(new ImageProcessingOptions
        {
            ItemId = itemId, Item = item, Image = poster, ImageIndex = 0, MaxWidth = 640, MaxHeight = 960,
            Quality = 88, SupportedOutputFormats = [ImageFormat.Jpg, ImageFormat.Png]
        });
        HttpContext.RequestAborted.ThrowIfCancellationRequested();
        var current = access.Current(User);
        if (current == null) return Forbid();
        if (!access.VisibleIds(current, [itemId]).Contains(itemId) || !System.IO.File.Exists(result.Path)) return NotFound();
        return PhysicalFile(result.Path, result.MimeType ?? "application/octet-stream");
    }
}
