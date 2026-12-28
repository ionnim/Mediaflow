using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Entities.Movies;
using MediaBrowser.Controller.Entities.TV;
using Microsoft.AspNetCore.Mvc;

namespace Mediaflow.Plugin.Statistics;

public sealed partial class StatisticsController
{
    public sealed record YearRequest(int TmdbId, string Type, int[]? Seasons, long CreatedUtcMs);
    public sealed record YearRequests(YearRequest[] Requests);

    // The Seerr client verifies the author before sending just the title, season
    // and request time. These transient fields are neither persisted nor logged.
    [HttpPost("self/analytics/year/requests"), RequestSizeLimit(512 * 1024)]
    public IActionResult PersonalYearRequests([FromBody] YearRequests input,
        [FromQuery] int? year = null, [FromQuery] string? timeZone = null)
    {
        var calendar = YearRecapCalendar.Resolve(year, timeZone);
        if (calendar == null || input.Requests is not { Length: > 0 and <= 1200 }) return BadRequest();
        foreach (var request in input.Requests)
        {
            if (request == null || request.TmdbId <= 0 || request.CreatedUtcMs < calendar.From ||
                request.CreatedUtcMs >= calendar.Until || request.Type is not ("movie" or "tv") ||
                request.Type == "movie" && request.Seasons is { Length: > 0 } ||
                request.Type == "tv" && (request.Seasons is not { Length: > 0 and <= 256 } ||
                    request.Seasons.Any(n => n < 0))) return BadRequest();
        }

        var earliest = input.Requests.Min(r => r.CreatedUtcMs);
        var media = new Dictionary<string, BaseItem>(StringComparer.Ordinal);
        return Scoped(false, earliest, calendar.Until, """
            SELECT DISTINCT item FROM mf_sessions WHERE viewer=$personal AND started >= $from AND started < $until
            """, (c, viewer, start, end, _) =>
        {
            var parents = YearParents(viewer, media.Values);
            var latest = new Dictionary<(int Id, int? Season), long>();
            using var transaction = c.BeginTransaction(deferred: true);
            using var query = transaction.Command("""
                SELECT s.item,max(s.started) FROM mf_sessions s JOIN mf_visible v ON v.item=s.item
                WHERE s.viewer=$personal AND s.started >= $from AND s.started < $until
                  AND EXISTS (SELECT 1 FROM mf_intervals i WHERE i.session=s.id AND i.start<$until
                      AND i.finish>i.start AND i.kind='active' AND i.position_start IS NOT NULL AND i.position_end IS NOT NULL)
                GROUP BY s.item
                """, ("personal", viewer.Id.ToString("N")), ("from", start), ("until", end));
            using var abort = HttpContext.RequestAborted.Register(query.Cancel);
            using (var rows = query.ExecuteReader())
            {
                while (rows.Read())
                {
                    HttpContext.RequestAborted.ThrowIfCancellationRequested();
                    if (!media.TryGetValue(rows.GetString(0), out var item)) continue;
                    int? season = null;
                    if (item is Episode episode)
                    {
                        if (episode.ParentIndexNumber is not int number ||
                            !parents.TryGetValue(episode.SeriesId, out var show)) continue;
                        item = show;
                        season = number;
                    }
                    if (!item.ProviderIds.TryGetValue("Tmdb", out var value) ||
                        !int.TryParse(value, out var id) || id <= 0) continue;
                    var key = (id, season);
                    latest[key] = Math.Max(latest.GetValueOrDefault(key, long.MinValue), rows.GetInt64(1));
                }
            }

            var count = input.Requests.Count(request => request.Type == "movie"
                ? After(request, null) : request.Seasons!.Any(season => After(request, season)));
            bool After(YearRequest request, int? season) =>
                latest.TryGetValue((request.TmdbId, season), out var stamp) && stamp >= request.CreatedUtcMs;
            // Avoid reporting a known zero when the collector never saw that period.
            using var coverage = transaction.Command(PlaybackCollectionSpans + """
                 SELECT EXISTS(SELECT 1 FROM collection_spans WHERE a <= $from AND b >= $until)
                """, ("from", start), ("until", end));
            int? watched = count > 0 || (long)coverage.ExecuteScalar()! == 1 ? count : null;
            transaction.Commit();
            return Ok(new { watched });
        }, onVisible: item =>
        {
            if (item is Movie or Episode) media[item.Id.ToString("N")] = item;
        }, minimumStart: calendar.From);
    }
}
