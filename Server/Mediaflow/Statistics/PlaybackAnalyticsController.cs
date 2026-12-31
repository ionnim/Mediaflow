using MediaBrowser.Controller.Entities;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Data.Sqlite;
using JUser = Jellyfin.Database.Implementations.Entities.User;

namespace Mediaflow.Plugin.Statistics;

// Shared by the paged history and every report. Keep the order explicit:
// validate observed time, reconnect player fragments, then aggregate views.
internal static class PlaybackQueries
{
    internal static readonly string Intervals = StatsSql.Read("PlaybackIntervals");
    internal static readonly string Sessions = Intervals + StatsSql.Read("PlaybackSessions");
    internal static bool Allows(BaseItem item) => item is Video and not MusicVideo;
}

public sealed partial class StatisticsController
{
    private static readonly string PlaybackStage = PlaybackQueries.Sessions + StatsSql.Read("PlaybackStage");
    private static readonly string PlaybackViews = StatsSql.Read("PlaybackViews");
    private static readonly string ActivityBuckets = StatsSql.Read("PlaybackActivity");
    private static readonly string Matrix = StatsSql.Read("PlaybackCompatibility");
    private static readonly string QualityDetails = StatsSql.Read("PlaybackQuality");
    private static readonly string Marathons = StatsSql.Read("PlaybackMarathons");
    private static readonly string Ranking = StatsSql.Read("PlaybackRanking");
    private static readonly string PlaybackCollectionSpans = StatsSql.Read("PlaybackCollectionSpans");
    private static readonly string PlaybackCollectionCoverage =
        PlaybackCollectionSpans + " SELECT coalesce(sum(b-a),0) covered FROM collection_spans";
    private const string DropPlaybackStage = """
        DROP TABLE IF EXISTS temp.mf_history_segments;
        DROP TABLE IF EXISTS temp.mf_pa_active; DROP TABLE IF EXISTS temp.mf_pa_sessions;
        DROP TABLE IF EXISTS temp.mf_pa_views; DROP TABLE IF EXISTS temp.mf_pa_names; DROP TABLE IF EXISTS temp.mf_pa_series;
        """;

    [HttpGet("admin/analytics/{report}"), Authorize(Policy = "RequiresElevation")]
    public IActionResult AdminPlaybackReport(string report, [FromQuery] PlaybackQuery query) =>
        PlaybackReport(true, report, query);

    [HttpGet("self/analytics/{report}")]
    public IActionResult PersonalPlaybackReport(string report, [FromQuery] PlaybackQuery query) =>
        PlaybackReport(false, report, query);

    private IActionResult PlaybackReport(bool admin, string report, PlaybackQuery query)
    {
        if (report is not ("activity" or "patterns" or "outcomes" or "compatibility" or "quality" or "titles" or "users" or "marathons")
            || (report == "users" && !admin)) return NotFound();
        if (query.Limit is < 1 or > 168 || query.Offset < 0 || query.Search?.Length > 200) return BadRequest();
        if (report is not ("titles" or "users") && (query.Sort != null || query.Search != null)) return BadRequest();
        string? sort = query.Sort switch
        {
            null or "hours" => report == "users" ? "activeProfileMs" : "activeStreamMs",
            "views" => "observedViews", "lastActive" => "lastObservedUtcMs", "traffic" => "estimatedBytes",
            "directPlay" => "directPlayFraction", "transcode" => "transcodeFraction",
            "completion" => "completionFractionAmongMeasured", "viewers" when report == "titles" => "uniqueViewers",
            _ => null
        };
        if (sort == null) return BadRequest();
        return Scoped(admin, query.From, query.Until, HistoryCandidates, (c, viewer, start, end, _) =>
        {
            // The TEMP scope already contains only items visible to this token. Keep the report
            // on a single SQLite snapshot while events/edition details continue arriving.
            using var transaction = c.BeginTransaction(deferred: true);
            (string, object?)[] args = [("from", start), ("until", end), ("personal", admin ? null : viewer.Id.ToString("N")),
                ("limit", query.Limit + 1), ("offset", query.Offset), ("byUser", report == "users"),
                ("search", query.Search?.Trim().ToUpperInvariant() ?? string.Empty)];
            transaction.Execute(PlaybackStage, args);
            if (report is "titles" or "users" or "marathons" or "outcomes") transaction.Execute(PlaybackViews, args);
            var sql = report switch
            {
                "activity" => ActivityBuckets + " SELECT * FROM buckets ORDER BY hourUtcMs LIMIT $limit OFFSET $offset",
                "patterns" => ActivityBuckets + """
                     SELECT weekdayUtc,hourOfDayUtc,sum(sessionStarts) sessionStarts,sum(activeStreamMs) activeStreamMs,
                            max(peakConcurrentStreams) peakConcurrentStreams,count(*) observedHourBuckets
                     FROM buckets GROUP BY weekdayUtc,hourOfDayUtc ORDER BY weekdayUtc,hourOfDayUtc LIMIT $limit OFFSET $offset
                    """,
                "compatibility" => Matrix,
                "quality" => QualityDetails,
                "outcomes" => """
                    SELECT count(*) observedViews,coalesce(sum(sessions),0) sessions,coalesce(sum(starts),0) sessionStarts,
                           count(*) FILTER(WHERE outcome='startObserved') startOnly,count(*) FILTER(WHERE outcome='unknown') unknown,
                           count(*) FILTER(WHERE outcome='partial') partial,count(*) FILTER(WHERE outcome='completed') completed,
                           count(*) FILTER(WHERE outcome='completed')*1.0/
                             nullif(count(*) FILTER(WHERE outcome IN ('partial','completed')),0) completionFractionAmongMeasured
                    FROM mf_pa_views LIMIT $limit OFFSET $offset
                    """,
                "marathons" => Marathons,
                _ => Ranking + $" ORDER BY {sort} DESC,s.subject LIMIT $limit OFFSET $offset"
            };
            if (report is "titles" or "users")
            {
                c.CreateFunction<string?, string>("mf_analytics_fold", s => s?.ToUpperInvariant() ?? string.Empty, isDeterministic: true);
                SetSubjectNames(transaction, report == "users");
            }
            if (report == "marathons") ScopeSeries(transaction, viewer);
            using var command = transaction.Command(sql, args);
            using var abort = HttpContext.RequestAborted.Register(command.Cancel);
            var rows = new List<Dictionary<string, object?>>();
            using (var reader = command.ExecuteReader())
                while (reader.Read())
                {
                    var row = new Dictionary<string, object?>();
                    for (int i = 0; i < reader.FieldCount; i++)
                        row[reader.GetName(i)] = reader.IsDBNull(i) ? null : reader.GetValue(i);
                    if (report == "users" || report == "titles")
                    {
                        row[report == "users" ? "userId" : "itemId"] = row["subject"];
                        row.Remove("subject");
                    }
                    if (!admin) row.Remove("userId");
                    rows.Add(row);
                }
            var more = rows.Count > query.Limit;
            if (more) rows.RemoveAt(query.Limit);
            // Return enough provenance to distinguish an empty observed period from missing
            // collection time. Detailed restart/write gaps are available via statistics/capabilities.
            using var coverageQuery = transaction.Command(PlaybackCollectionCoverage, ("from", start), ("until", end));
            var collectionMs = (long)coverageQuery.ExecuteScalar()!;
            transaction.Execute(DropPlaybackStage);
            transaction.Commit();
            return Ok(new { fromUtcMs = start, untilUtcMs = end, rows,
                nextOffset = more ? (long?)query.Offset + query.Limit : null,
                source = "jellyfin.playbackReports", timeZone = "UTC", coverageThreshold = 0.9,
                collectionCoveredMs = collectionMs, collectionUnobservedMs = end - start - collectionMs, rulesVersion = 1 });
        });
    }

    private void SetSubjectNames(SqliteTransaction t, bool byUser)
    {
        t.Execute("DROP TABLE IF EXISTS temp.mf_pa_names; CREATE TEMP TABLE mf_pa_names(id TEXT PRIMARY KEY,name TEXT)");
        using var select = t.Command(byUser ? "SELECT DISTINCT viewer FROM mf_pa_sessions" : "SELECT DISTINCT item FROM mf_pa_sessions");
        using var r = select.ExecuteReader();
        while (r.Read())
        {
            HttpContext.RequestAborted.ThrowIfCancellationRequested();
            var raw = r.GetString(0);
            if (!Guid.TryParse(raw, out var id)) continue;
            var name = byUser ? userManager.GetUserById(id)?.Username : libraryManager.GetItemById(id)?.Name;
            t.Execute("INSERT INTO mf_pa_names VALUES($id,$name)", ("id", raw), ("name", name));
        }
    }

    private void ScopeSeries(SqliteTransaction t, JUser viewer)
    {
        t.Execute("DROP TABLE IF EXISTS temp.mf_pa_series; CREATE TEMP TABLE mf_pa_series(id TEXT PRIMARY KEY)");
        using var select = t.Command("SELECT DISTINCT series_id FROM mf_pa_sessions WHERE series_id IS NOT NULL");
        using var reader = select.ExecuteReader();
        var ids = new List<Guid>(128);
        while (reader.Read())
        {
            if (Guid.TryParse(reader.GetString(0), out var id)) ids.Add(id);
            if (ids.Count < 128) continue;
            AddVisible();
        }
        AddVisible();
        void AddVisible()
        {
            HttpContext.RequestAborted.ThrowIfCancellationRequested();
            foreach (var id in access.VisibleIds(viewer, ids))
                t.Execute("INSERT INTO mf_pa_series VALUES($id)", ("id", id.ToString("N")));
            ids.Clear();
        }
    }

    public sealed class PlaybackQuery
    {
        public long? From { get; set; }
        public long? Until { get; set; }
        public int Limit { get; set; } = 100;
        public int Offset { get; set; }
        public string? Search { get; set; }
        public string? Sort { get; set; }
    }
}
