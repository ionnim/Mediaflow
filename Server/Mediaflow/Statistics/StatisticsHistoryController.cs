using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using Jellyfin.Database.Implementations.Entities;
using MediaBrowser.Controller;
using MediaBrowser.Controller.Library;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Data.Sqlite;

namespace Mediaflow.Plugin.Statistics;

[ApiController, Authorize, Route("Mediaflow/v1/statistics")]
[ResponseCache(NoStore = true, Location = ResponseCacheLocation.None)]
public sealed class StatisticsHistoryController(
    PluginDatabase db, ViewerAccess access, StatisticsStore store, IServerApplicationHost host,
    IUserManager users, GeoDatabase geo) : ControllerBase
{
    private static readonly JsonSerializerOptions WireFormat = new(JsonSerializerDefaults.Web);
    private static readonly string StageHistory = StatsSql.Read("HistoryScope") + PlaybackQueries.Sessions + StatsSql.Read("StageHistory");
    private static readonly string AggregateHistory = StatsSql.Read("AggregateHistory");
    private const int PageMaximum = 100;
    private const int GapMaximum = 256;
    private string Origin => Path.GetFileName(db.DirectoryPath);

    [HttpGet("capabilities")]
    public IActionResult Capabilities([FromQuery] bool featuresOnly = false)
    {
        _ = store; // Ensure the statistics schema has been initialized before reading it.
        var viewer = access.Current(User);
        if (viewer == null) return Forbid();
        using var c = db.Open();
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        using var transaction = c.BeginTransaction(deferred: true);
        var admin = ViewerAccess.IsAdmin(viewer);
        var policy = JsonSerializer.Serialize(users.GetUserDto(viewer).Policy);
        List<string> features = ["history", "summary", "leaderboard", "activity", "patterns", "outcomes", "compatibility", "quality",
            "titles", "marathons", "libraryCoverage", "delivery", "dashboardTraffic", "yearRecap", "yearRecapHighlights",
            "yearRecapSpotlight", "combinedHistory", "completedDownloads", "statisticsTimeZone", "sessionRewatches", "libraryBackground"];
        if (admin) features.AddRange(["live", "liveMap", "liveMapTargets", "libraryAnalytics", "serverLibraryCoverage", "users", "downloadRequests", "dashboardHistory",
            "downloadHistory", "libraryHistory", "librarySummary"]);
        // Navigation only needs a server clock and feature flags. Full coverage stays
        // viewer-scoped on the default route and is always included with history.
        if (!featuresOnly) ScopeItems(transaction, viewer, admin);
        var coverage = featuresOnly ? new Coverage(null, null, null, [], Instant(now), false, null)
            : ReadCoverage(transaction, now, admin ? null : viewer.Id.ToString("N"));
        var current = access.Current(User);
        if (current == null || current.Id != viewer.Id || (admin && !ViewerAccess.IsAdmin(current))) return Forbid();
        if (policy != JsonSerializer.Serialize(users.GetUserDto(current).Policy)) return Conflict();
        return Reply(new { apiVersion = 1, serverId = host.SystemId,
            statisticsVersion = 4, features, leaderboardPeriods = new[] { "7d", "30d", "365d", "all" },
            deliveryMeterEnabled = DeliveryServices.Enabled, localGeoConfigured = admin && geo.Available,
            coverage });
    }

    [HttpGet("self/history/page")]
    public IActionResult PersonalPage([FromQuery] PageQuery query) => Page(query, admin: false);

    [HttpGet("admin/history/page"), Authorize(Policy = "RequiresElevation")]
    public IActionResult AdministrativePage([FromQuery] PageQuery query) => Page(query, admin: true);

    private IActionResult Page(PageQuery query, bool admin)
    {
        var viewer = access.Current(User);
        if (viewer == null || (admin && !ViewerAccess.IsAdmin(viewer))) return Forbid();
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var from = query.From?.ToUnixTimeMilliseconds() ?? 0;
        var until = Math.Min(query.To?.ToUnixTimeMilliseconds() ?? now, now);
        var limit = query.Limit ?? PageMaximum;
        var undated = query.Combined && query.From == null;
        var sort = query.Sort ?? "newest";
        var method = query.Method?.ToLowerInvariant();
        if (from < 0 || from >= until || limit < 1 || limit > PageMaximum
            || query.Search?.Length > 200 || query.Client?.Length > 200
            || method is not (null or "directplay" or "directstream" or "transcode" or "unknown")
            || sort is not ("newest" or "oldest" or "duration" or "title")
            || (query.UserId != null && !admin))
            return BadRequest();
        var cursor = 0L;
        if (query.Cursor != null
            && (!long.TryParse(query.Cursor, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out cursor)
                || cursor == 0 || !query.Combined && cursor < 0))
            return BadRequest();

        using var c = db.Open();
        c.CreateFunction<string?, string>("mf_stats_fold", value => value?.ToUpperInvariant() ?? string.Empty, isDeterministic: true);
        using var transaction = c.BeginTransaction(deferred: true);
        var personal = admin ? null : viewer.Id.ToString("N");
        var policy = JsonSerializer.Serialize(users.GetUserDto(viewer).Policy);
        ScopeItems(transaction, viewer, admin, query.Combined);
        ScopeUserNames(transaction, admin, query.Combined);
        var coverage = ReadCoverage(transaction, now, personal, query.Combined);
        transaction.Execute("DROP TABLE IF EXISTS temp.mf_history_page");
        transaction.Execute(StageHistory, ("from", from), ("until", until), ("personal", personal),
            ("filterViewer", query.UserId?.ToString("N")), ("filterClient", query.Client?.ToUpperInvariant()),
            ("filterMethod", method), ("search", query.Search?.Trim().ToUpperInvariant() ?? string.Empty),
            ("origin", Origin), ("combined", query.Combined), ("undated", undated));
        var rows = ReadPage(transaction, sort, cursor, limit, admin);
        var hasMore = rows.Count > limit;
        if (hasMore) rows.RemoveAt(limit);
        // Count distinct, already reconciled sessions over the entire authorized selection.
        // No catalog play counts, zero-time fragments, elapsed time or inferred intervals.
        List<object>? rewatches = null;
        if (!admin && cursor == 0)
        {
            rewatches = [];
            using var repeats = transaction.Command("""
                SELECT item,count(*) FROM mf_history_page
                WHERE item_type IN ('Movie','Episode') AND (active_ms>=1000 OR reported_ms>=1000)
                GROUP BY item HAVING count(*)>1 ORDER BY count(*) DESC,item LIMIT 12
                """);
            using var reader = repeats.ExecuteReader();
            while (reader.Read()) rewatches.Add(new { itemId = reader.GetString(0), sessions = reader.GetInt64(1) });
        }
        using var total = transaction.Command(AggregateHistory, ("from", from), ("until", until));
        using var totals = total.ExecuteReader();
        totals.Read();
        var current = access.Current(User);
        if (current == null || current.Id != viewer.Id || (admin && !ViewerAccess.IsAdmin(current))) return Forbid();
        if (policy != JsonSerializer.Serialize(users.GetUserDto(current).Policy)) return Conflict();
        var activeMs = totals.GetInt64(1);
        var reportedMs = IntOrNull(totals, 2);
        return Reply(new { rows, rewatches, nextCursor = hasMore ? rows[^1].Id : null,
            totalSessions = totals.GetInt64(0), activeSeconds = activeMs / 1000,
            historicalSeconds = query.Combined ? reportedMs / 1000 : null,
            nativeSessions = query.Combined ? totals.GetInt64(3) : (long?)null, coverage });
    }

    private void ScopeItems(SqliteTransaction t, User viewer, bool admin, bool combined = false)
    {
        // SQLite TEMP tables are per connection. Clear them on reuse so access changes cannot
        // reuse a previous user's visible item IDs or metadata.
        t.Execute("""
            DROP TABLE IF EXISTS temp.mf_history_items;
            CREATE TEMP TABLE mf_history_items(item TEXT PRIMARY KEY, title TEXT NOT NULL, item_type TEXT NOT NULL);
            """);
        using var select = t.Command("""
            SELECT item FROM mf_sessions WHERE $viewer IS NULL OR viewer=$viewer
            UNION SELECT item FROM mf_import_history WHERE $combined AND origin_server=$origin
                AND ($viewer IS NULL OR viewer=$viewer)
            """, ("viewer", admin ? null : viewer.Id.ToString("N")), ("combined", combined), ("origin", Origin));
        using var r = select.ExecuteReader();
        var roots = access.AvailableRoots(viewer);
        using var insert = t.Command("INSERT OR IGNORE INTO mf_history_items VALUES($id,$title,$type)",
            ("id", ""), ("title", ""), ("type", ""));
        var batch = new List<Guid>(256);
        do
        {
            batch.Clear();
            while (batch.Count < 256 && r.Read())
                if (Guid.TryParse(r.GetString(0), out var id)) batch.Add(id);
            HttpContext.RequestAborted.ThrowIfCancellationRequested();
            foreach (var item in access.VisibleItems(viewer, batch, roots))
            {
                if (!PlaybackQueries.Allows(item)) continue;
                insert.Parameters["$id"].Value = item.Id.ToString("N");
                insert.Parameters["$title"].Value = item.Name ?? string.Empty;
                insert.Parameters["$type"].Value = item.GetType().Name;
                insert.ExecuteNonQuery();
            }
        } while (batch.Count == 256);
    }

    private void ScopeUserNames(SqliteTransaction t, bool admin, bool combined)
    {
        t.Execute("""
            DROP TABLE IF EXISTS temp.mf_history_users;
            CREATE TEMP TABLE mf_history_users(viewer TEXT PRIMARY KEY, name TEXT);
            """);
        if (!admin) return;
        using var select = t.Command("""
            SELECT viewer FROM mf_sessions s JOIN mf_history_items items ON items.item=s.item
            UNION SELECT viewer FROM mf_import_history h JOIN mf_history_items items ON items.item=h.item
                WHERE $combined AND h.origin_server=$origin
            """, ("combined", combined), ("origin", Origin));
        using var r = select.ExecuteReader();
        while (r.Read())
        {
            HttpContext.RequestAborted.ThrowIfCancellationRequested();
            var id = r.GetString(0);
            var name = Guid.TryParse(id, out var guid) ? users.GetUserById(guid)?.Username : null;
            t.Execute("INSERT INTO mf_history_users VALUES($id,$name)", ("id", id), ("name", name));
        }
    }

    private List<HistoryRow> ReadPage(SqliteTransaction t, string sort, long cursor, int limit, bool admin)
    {
        var (key, descending) = sort switch
        {
            "oldest" => ("coalesce(started,9223372036854775807)", false),
            "duration" => ("coalesce(reported_ms,active_ms+coalesce(extra_ms,0),-1)", true),
            "title" => ("title_sort", false),
            _ => ("coalesce(started,-1)", true)
        };
        var comparison = descending ? "<" : ">";
        var direction = descending ? "DESC" : "ASC";
        using var select = t.Command($"""
            SELECT id,viewer,user_name,item,title,item_type,client,device,method,started,ended,active_ms,
                   position_ms,runtime_ms,incomplete,started_raw,stopped_raw,reported_ms,bitrate,paused_ms,
                   platform,watched,quality,video,audio,active_ms+extra_ms,observed_ms,last_paused
            FROM mf_history_page
            WHERE $cursor=0 OR ({key},id) {comparison} (SELECT {key},id FROM mf_history_page WHERE id=$cursor)
            ORDER BY {key} {direction},id {direction} LIMIT $limit
            """, ("cursor", cursor), ("limit", limit + 1));
        using var r = select.ExecuteReader();
        var rows = new List<HistoryRow>();
        while (r.Read())
        {
            HttpContext.RequestAborted.ThrowIfCancellationRequested();
            rows.Add(new HistoryRow(r.GetInt64(0).ToString(CultureInfo.InvariantCulture),
                admin ? r.GetString(1) : null, admin ? StringOrNull(r, 2) : null, r.GetString(3),
                r.GetString(4), r.GetString(5), StringOrNull(r, 6), StringOrNull(r, 7), StringOrNull(r, 8),
                Instant(IntOrNull(r, 9)), Instant(IntOrNull(r, 10)) ?? ImportedStop(r, 16, IntOrNull(r, 9)),
                IntOrNull(r, 11) / 1000, ToTicks(IntOrNull(r, 12)), ToTicks(IntOrNull(r, 13)), r.GetBoolean(14),
                StringOrNull(r, 15), IntOrNull(r, 17) / 1000, IntOrNull(r, 18), IntOrNull(r, 19) / 1000,
                StringOrNull(r, 20), r.IsDBNull(21) ? null : r.GetBoolean(21), StringOrNull(r, 22),
                StringOrNull(r, 23), StringOrNull(r, 24), IntOrNull(r, 25) / 1000,
                IntOrNull(r, 26) / 1000, r.IsDBNull(27) ? null : r.GetBoolean(27)));
        }
        return rows;
    }

    private Coverage ReadCoverage(SqliteTransaction t, long now, string? personal, bool combined = false)
    {
        using var limits = t.Command("""
            WITH records AS (
              SELECT s.started a,s.last_seen b FROM mf_sessions s JOIN mf_history_items items ON items.item=s.item
              WHERE $personal IS NULL OR viewer=$personal
              UNION ALL
              SELECT h.started_utc_ms,h.last_seen_utc_ms FROM mf_import_playback h JOIN mf_history_items items ON items.item=h.item
              WHERE $combined AND h.origin_server=$origin AND ($personal IS NULL OR h.viewer=$personal)
            )
            SELECT (SELECT min(started) FROM mf_collection_windows),
                   (SELECT max(observed_until) FROM mf_collection_windows), min(a), max(b),
                   (SELECT deleted_before FROM mf_retention WHERE id=1)
            FROM records
            """, ("personal", personal), ("combined", combined), ("origin", Origin));
        long? first, checkedIn, earliest, latest, retained;
        using (var r = limits.ExecuteReader())
        {
            r.Read();
            first = IntOrNull(r, 0);
            checkedIn = IntOrNull(r, 1);
            earliest = IntOrNull(r, 2);
            latest = IntOrNull(r, 3);
            retained = IntOrNull(r, 4);
        }
        var gaps = new List<CoverageGap>();
        using var select = t.Command("""
            WITH windows AS (
              SELECT started,lag(observed_until) OVER(ORDER BY started) previous_end FROM mf_collection_windows
            )
            SELECT previous_end,started FROM windows WHERE previous_end<started
            ORDER BY started DESC LIMIT $limit
            """, ("limit", GapMaximum + 1));
        using (var r = select.ExecuteReader())
            while (r.Read()) gaps.Add(new CoverageGap(Instant(r.GetInt64(0)), Instant(r.GetInt64(1))));
        if (checkedIn is long lastCheckIn && lastCheckIn < now - 45_000)
            gaps.Insert(0, new CoverageGap(Instant(lastCheckIn), null));
        var truncated = gaps.Count > GapMaximum;
        if (truncated) gaps.RemoveRange(GapMaximum, gaps.Count - GapMaximum);
        gaps.Reverse();
        return new Coverage(Instant(first), Instant(earliest), Instant(latest), gaps, Instant(now), truncated, Instant(retained));
    }

    private static JsonResult Reply(object value) => new(value, WireFormat);
    private static long? IntOrNull(SqliteDataReader reader, int column) => reader.IsDBNull(column) ? null : reader.GetInt64(column);
    private static string? StringOrNull(SqliteDataReader reader, int column) => reader.IsDBNull(column) ? null : reader.GetString(column);
    private static DateTime Instant(long value) => DateTimeOffset.FromUnixTimeMilliseconds(value).UtcDateTime;
    private static DateTime? Instant(long? value) => value.HasValue ? Instant(value.Value) : null;
    private static long? ToTicks(long? milliseconds) =>
        milliseconds is >= 0 and <= long.MaxValue / TimeSpan.TicksPerMillisecond
            ? milliseconds * TimeSpan.TicksPerMillisecond : null;

    private static DateTime? ImportedStop(SqliteDataReader reader, int column, long? start)
    {
        var raw = StringOrNull(reader, column);
        return raw != null && start is long lower && DateTimeOffset.TryParse(raw, CultureInfo.InvariantCulture,
            DateTimeStyles.None, out var end) && end.ToUnixTimeMilliseconds() >= lower ? end.UtcDateTime : null;
    }

    public sealed class PageQuery
    {
        public DateTimeOffset? From { get; set; }
        public DateTimeOffset? To { get; set; }
        public int? Limit { get; set; }
        public string? Cursor { get; set; }
        public string? Search { get; set; }
        public Guid? UserId { get; set; }
        public string? Client { get; set; }
        public string? Method { get; set; }
        public string? Sort { get; set; }
        public bool Combined { get; set; }
    }

    private sealed record HistoryRow(string Id,
        [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? UserId,
        [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? UserName,
        string ItemId, string Title, string ItemType, string? Client, string? Device, string? PlayMethod,
        DateTime? StartedAt, DateTime? EndedAt, long? ActiveSeconds, long? PositionTicks, long? RuntimeTicks,
        bool IsIncomplete, string? OriginalDate, long? ReportedSeconds, long? Bitrate, long? PausedSeconds,
        string? Platform, bool? ReportedComplete, string? Quality, string? VideoCodec, string? AudioCodec,
        [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] long? EstimatedSeconds,
        [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] long? ObservedSeconds,
        [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? LastReportPaused);

    private sealed record CoverageGap(DateTime Start, DateTime? End);
    private sealed record Coverage(DateTime? CollectionStartedAt, DateTime? EarliestRecordedAt,
        DateTime? LatestRecordedAt, List<CoverageGap> Gaps, DateTime AsOf, bool GapsTruncated, DateTime? RetainedSince);
}
