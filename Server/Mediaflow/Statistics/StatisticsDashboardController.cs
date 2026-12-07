using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Data.Sqlite;

namespace Mediaflow.Plugin.Statistics;

public sealed partial class StatisticsController
{
    private static readonly string DashboardSessionsStage = StatsSql.Read("DashboardSessions");
    private static readonly string DashboardTrafficStage = StatsSql.Read("DashboardTraffic");
    private const int DashboardPageSize = 100;
    private const string ImportedCandidates = """
        SELECT DISTINCT item FROM mf_import_history WHERE origin_server=$origin AND
          ((started_utc_ms >= $from AND started_utc_ms < $until) OR ($from=0 AND started_utc_ms IS NULL))
        """;
    private const string TracearrTrafficCandidates = """
        SELECT DISTINCT item FROM mf_import_history WHERE source='tracearr' AND origin_server=$origin AND
          ($personal IS NULL OR viewer=$personal) AND started_utc_ms >= $from AND started_utc_ms < $until
        """;
    private const string DashboardSessionMeasures = """
        count(*) FILTER(WHERE imported=0) observedSessions,
        count(*) FILTER(WHERE imported=1) importedSessions,
        count(reported_ms) importedWithDuration,
        sum(reported_ms) importedDurationMs,
        count(*) FILTER(WHERE imported=1 AND started IS NULL) undatedImportedSessions,
        count(*) FILTER(WHERE imported=0 AND method='DirectPlay') observedDirectPlay,
        count(*) FILTER(WHERE imported=0 AND method='Transcode') observedTranscode
        """;
    private const string DashboardTrafficVolumes = """
        sum(measured_bytes) measuredBytes,cast(sum(active_ms*bitrate/8000.0) AS INTEGER) estimatedBytes,
        cast(sum(tracearr_estimated_bytes) AS INTEGER) tracearrEstimatedBytes
        """;
    private const string DashboardTrafficMeasures = DashboardTrafficVolumes + """
        ,coalesce(sum(tracearr_session),0) tracearrSessions,count(tracearr_estimated_bytes) tracearrSessionsWithEstimate,
        coalesce(sum(active_ms),0) activeStreamMs,count(DISTINCT session) activeSessions,
        coalesce(sum(active_ms) FILTER(WHERE bitrate IS NOT NULL),0) bitrateCoveredMs,
        sum(active_ms*1.0*bitrate)/nullif(sum(active_ms) FILTER(WHERE bitrate IS NOT NULL),0) weightedAdvertisedBps,
        max(bitrate) peakAdvertisedBps,
        coalesce(sum(eligible),0) eligibleRequests,count(measured_bytes) measuredRequests
        """;
    private const string DashboardParticipants = """
        SELECT viewer FROM mf_dashboard_sessions UNION SELECT viewer FROM mf_dashboard_traffic
        """;

    [HttpGet("admin/dashboard/{report}"), Authorize(Policy = "RequiresElevation")]
    public IActionResult AdminDashboard(string report, long? from = null, long? until = null,
        bool includeUndated = false, Guid? afterUser = null)
        => Dashboard(true, report, from, until, includeUndated, afterUser);

    [HttpGet("self/dashboard/traffic")]
    public IActionResult PersonalTrafficDashboard(long? from = null, long? until = null)
        => Dashboard(false, "traffic", from, until, false, null);

    private IActionResult Dashboard(bool admin, string report, long? from, long? until, bool includeUndated, Guid? afterUser)
    {
        if (report is not ("activity" or "users" or "traffic")) return NotFound();
        if ((includeUndated && (report == "traffic" || from != 0)) ||
            (afterUser != null && report == "activity")) return BadRequest();
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var end = Math.Min(until ?? now, now);
        var candidates = report switch
        {
            "activity" => HistoryCandidates + " UNION " + ImportedCandidates,
            "users" => HistoryCandidates + " UNION " + ImportedCandidates + " UNION " + DeliveryCandidates,
            _ => HistoryCandidates + " UNION " + DeliveryCandidates + " UNION " + TracearrTrafficCandidates
        };
        return Scoped(admin, from, end, candidates, (c, viewer, start, stop, _) =>
        {
            using var transaction = c.BeginTransaction(deferred: true);
            var monthly = stop - start > 366L * 86_400_000;
            (string, object?)[] args = [("from", start), ("until", stop), ("undated", includeUndated),
                ("personal", admin ? null : viewer.Id.ToString("N")), ("origin", Path.GetFileName(db.DirectoryPath)),
                ("afterUser", afterUser?.ToString("N") ?? ""), ("pageLimit", DashboardPageSize + 1),
                ("datePattern", monthly ? "%Y-%m" : "%Y-%m-%d")];
            transaction.Execute(PlaybackStage, args);
            if (report != "traffic") transaction.Execute(DashboardSessionsStage, args);
            if (report != "activity") transaction.Execute(DashboardTrafficStage, args);
            var data = report switch
            {
                "activity" => DashboardActivity(transaction, args),
                "users" => DashboardUsers(transaction, args),
                _ => DashboardTraffic(transaction, args, admin)
            };
            var covered = DashboardRows(transaction, PlaybackCollectionCoverage, args).Single()["covered"];
            transaction.Execute("""
                DROP TABLE IF EXISTS temp.mf_pa_active; DROP TABLE IF EXISTS temp.mf_pa_sessions;
                DROP TABLE IF EXISTS temp.mf_pa_views; DROP TABLE IF EXISTS temp.mf_dashboard_sessions;
                DROP TABLE IF EXISTS temp.mf_dashboard_traffic;
                """);
            transaction.Commit();
            return Ok(new { fromUtcMs = start, untilUtcMs = stop, collectionCoveredMs = covered,
                timeZone = "UTC", bucket = monthly ? "month" : "day", data });
        }, allowLongWindow: true);
    }

    private object DashboardActivity(SqliteTransaction t, (string, object?)[] args)
    {
        t.Execute(PlaybackViews, args);
        var sessionTotals = DashboardRows(t, "SELECT " + DashboardSessionMeasures + " FROM mf_dashboard_sessions", args).Single();
        var starts = DashboardRows(t, """
            SELECT strftime($datePattern,started/1000,'unixepoch') key,
                count(*) FILTER(WHERE imported=0) observed, count(*) FILTER(WHERE imported=1) imported
            FROM mf_dashboard_sessions WHERE started IS NOT NULL GROUP BY key ORDER BY key
            """, args);
        var patterns = DashboardRows(t, """
            SELECT cast(strftime('%w',started/1000,'unixepoch') AS INTEGER) weekday,
                cast(strftime('%H',started/1000,'unixepoch') AS INTEGER) hour,
                count(*) FILTER(WHERE imported=0) observed, count(*) FILTER(WHERE imported=1) imported
            FROM mf_dashboard_sessions WHERE started IS NOT NULL GROUP BY weekday,hour ORDER BY weekday,hour
            """, args);
        var clients = DashboardRows(t, """
            SELECT nullif(trim(client),'') key,count(*) FILTER(WHERE imported=0) observed,
                count(*) FILTER(WHERE imported=1) imported
            FROM mf_dashboard_sessions GROUP BY key ORDER BY count(*) DESC,key LIMIT 30
            """, args);
        var methods = DashboardRows(t, """
            SELECT method key,count(*) FILTER(WHERE imported=0) observed,count(*) FILTER(WHERE imported=1) imported
            FROM mf_dashboard_sessions GROUP BY method ORDER BY count(*) DESC,method
            """, args);
        var decisions = DashboardRows(t, """
            SELECT video_decision key,count(*) imported FROM mf_dashboard_sessions WHERE video_decision IS NOT NULL
            GROUP BY video_decision ORDER BY count(*) DESC,video_decision LIMIT 20
            """, args);
        var titles = DashboardRows(t, """
            SELECT item itemId,count(*) FILTER(WHERE imported=0) observed,count(*) FILTER(WHERE imported=1) imported,
                count(DISTINCT viewer) viewers
            FROM mf_dashboard_sessions GROUP BY item ORDER BY count(*) DESC,item LIMIT 20
            """, args);
        foreach (var row in titles)
            row["name"] = libraryManager.GetItemById(Guid.Parse((string)row["itemId"]!))?.Name;
        var playback = DashboardRows(t, """
            WITH edges AS (SELECT a at,1 delta FROM mf_pa_active UNION ALL SELECT b,-1 FROM mf_pa_active),
            levels AS (SELECT sum(sum(delta)) OVER(ORDER BY at) n FROM edges GROUP BY at)
            SELECT (SELECT coalesce(sum(b-a),0) FROM mf_pa_active) activeStreamMs,
                (SELECT coalesce(max(n),0) FROM levels) peakConcurrentStreams,
                count(*) observedViews,count(*) FILTER(WHERE outcome='partial') partialViews,
                count(*) FILTER(WHERE outcome='completed') completedViews
            FROM mf_pa_views
            """, args).Single();
        return new { sessionTotals, starts, patterns, clients, methods, videoDecisions = decisions, titles, playback };
    }

    private object DashboardUsers(SqliteTransaction t, (string, object?)[] args)
    {
        var totals = DashboardRows(t, "SELECT " + DashboardSessionMeasures + " FROM mf_dashboard_sessions", args).Single();
        var rows = DashboardRows(t, """
            WITH page AS (
              SELECT viewer FROM (
            """ + DashboardParticipants + """
              ) WHERE viewer>$afterUser ORDER BY viewer LIMIT $pageLimit
            ), sessions AS (
              SELECT s.viewer,
            """ + " " + DashboardSessionMeasures + """
                 ,max(last_activity) last_activity
              FROM mf_dashboard_sessions s JOIN page ON page.viewer=s.viewer GROUP BY s.viewer
            ), spans AS (
              SELECT a.viewer,a.a,a.b,max(a.b) OVER(PARTITION BY a.viewer ORDER BY a.a,a.b,event
                ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) prev
              FROM mf_pa_active a JOIN page ON page.viewer=a.viewer
            ), profile AS (
              SELECT viewer,sum(max(0,b-max(a,coalesce(prev,a)))) elapsed FROM spans GROUP BY viewer
            ), traffic AS (
              SELECT a.viewer,
            """ + " " + DashboardTrafficVolumes + """

              FROM mf_dashboard_traffic a JOIN page ON page.viewer=a.viewer GROUP BY a.viewer
            )
            SELECT page.viewer userId,s.last_activity lastActivityUtcMs,
              coalesce(s.observedSessions,0) observedSessions,coalesce(s.importedSessions,0) importedSessions,
              coalesce(s.importedWithDuration,0) importedWithDuration,s.importedDurationMs,
              coalesce(s.undatedImportedSessions,0) undatedImportedSessions,
              coalesce(s.observedDirectPlay,0) observedDirectPlay,coalesce(s.observedTranscode,0) observedTranscode,
              coalesce(profile.elapsed,0) activeProfileMs,traffic.measuredBytes,traffic.estimatedBytes,traffic.tracearrEstimatedBytes
            FROM page LEFT JOIN sessions s ON page.viewer=s.viewer LEFT JOIN profile ON page.viewer=profile.viewer
            LEFT JOIN traffic ON page.viewer=traffic.viewer
            ORDER BY page.viewer
            """, args);
        var nextUser = AddDashboardUserNames(rows);
        return new { sessionTotals = totals, rows, nextUser };
    }

    private object DashboardTraffic(SqliteTransaction t, (string, object?)[] args, bool admin)
    {
        var totals = DashboardRows(t, "SELECT " + DashboardTrafficMeasures + " FROM mf_dashboard_traffic", args).Single();
        var days = DashboardRows(t, "SELECT strftime($datePattern,stamp/1000,'unixepoch') key, " + DashboardTrafficMeasures +
            " FROM mf_dashboard_traffic GROUP BY key ORDER BY key", args);
        var users = admin ? DashboardRows(t, "SELECT viewer userId, " + DashboardTrafficMeasures +
            " FROM mf_dashboard_traffic WHERE viewer>$afterUser GROUP BY viewer ORDER BY viewer LIMIT $pageLimit", args) : null;
        var nextUser = users == null ? null : AddDashboardUserNames(users);
        return new { meterEnabled = DeliveryServices.Enabled, totals, days, users, nextUser };
    }

    private string? AddDashboardUserNames(List<Dictionary<string, object?>> rows)
    {
        var hasMore = rows.Count > DashboardPageSize;
        if (hasMore) rows.RemoveAt(DashboardPageSize);
        foreach (var row in rows)
        {
            var id = Guid.Parse((string)row["userId"]!);
            row["name"] = userManager.GetUserById(id)?.Username;
        }
        return hasMore ? (string)rows[^1]["userId"]! : null;
    }

    private List<Dictionary<string, object?>> DashboardRows(SqliteTransaction t, string sql, (string, object?)[] args)
    {
        HttpContext.RequestAborted.ThrowIfCancellationRequested();
        using var command = t.Command(sql, args);
        using var cancel = HttpContext.RequestAborted.Register(command.Cancel);
        return ReadRows(command);
    }
}
