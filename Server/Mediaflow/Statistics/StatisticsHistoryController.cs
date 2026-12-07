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
    IUserManager users, ILibraryManager library) : ControllerBase
{
    private static readonly JsonSerializerOptions WireFormat = new(JsonSerializerDefaults.Web);
    private static readonly string StageHistory = StatsSql.Read("StageHistory");
    private static readonly string AggregateHistory = StatsSql.Read("AggregateHistory");
    private const int PageMaximum = 100;
    private const int GapMaximum = 256;

    [HttpGet("capabilities")]
    public IActionResult Capabilities()
    {
        _ = store; // Ensure the statistics schema has been initialized before reading it.
        var viewer = access.Current(User);
        if (viewer == null) return Forbid();
        using var c = db.Open();
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        using var transaction = c.BeginTransaction(deferred: true);
        var admin = ViewerAccess.IsAdmin(viewer);
        ScopeItems(transaction, viewer, admin);
        List<string> features = ["history", "summary", "leaderboard", "activity", "patterns", "outcomes", "compatibility", "quality",
            "titles", "marathons", "libraryCoverage", "delivery", "dashboardTraffic"];
        if (admin) features.AddRange(["live", "liveMap", "libraryAnalytics", "serverLibraryCoverage", "users", "downloadRequests", "dashboardHistory"]);
        return Reply(new { apiVersion = 1, serverId = host.SystemId,
            statisticsVersion = 4, features, leaderboardPeriods = new[] { "7d", "30d", "365d", "all" },
            deliveryMeterEnabled = DeliveryServices.Enabled, localGeoConfigured = admin && GeoDirectory.Configured,
            coverage = ReadCoverage(transaction, now, admin ? null : viewer.Id.ToString("N")) });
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
            && (!long.TryParse(query.Cursor, NumberStyles.None, CultureInfo.InvariantCulture, out cursor) || cursor <= 0))
            return BadRequest();

        using var c = db.Open();
        c.CreateFunction<string?, string>("mf_stats_fold", value => value?.ToUpperInvariant() ?? string.Empty, isDeterministic: true);
        using var transaction = c.BeginTransaction(deferred: true);
        var personal = admin ? null : viewer.Id.ToString("N");
        ScopeItems(transaction, viewer, admin);
        ScopeUserNames(transaction, personal, admin);
        var coverage = ReadCoverage(transaction, now, personal);
        transaction.Execute("DROP TABLE IF EXISTS temp.mf_history_page");
        transaction.Execute(StageHistory, ("from", from), ("until", until), ("personal", personal),
            ("filterViewer", query.UserId?.ToString("N")), ("filterClient", query.Client?.ToUpperInvariant()),
            ("filterMethod", method), ("search", query.Search?.Trim().ToUpperInvariant() ?? string.Empty));
        var rows = ReadPage(transaction, sort, cursor, limit, admin);
        var hasMore = rows.Count > limit;
        if (hasMore) rows.RemoveAt(limit);
        using var total = transaction.Command(AggregateHistory, ("from", from), ("until", until));
        using var totals = total.ExecuteReader();
        totals.Read();
        return Reply(new { rows, nextCursor = hasMore ? rows[^1].Id : null,
            totalSessions = totals.GetInt64(0), activeSeconds = totals.GetInt64(1) / 1000, coverage });
    }

    private void ScopeItems(SqliteTransaction t, User viewer, bool admin)
    {
        // SQLite TEMP tables are per connection. Clear them on reuse so access changes cannot
        // reuse a previous user's visible item IDs or metadata.
        t.Execute("""
            DROP TABLE IF EXISTS temp.mf_history_items;
            CREATE TEMP TABLE mf_history_items(item TEXT PRIMARY KEY, title TEXT NOT NULL, item_type TEXT NOT NULL);
            """);
        using var select = t.Command("SELECT DISTINCT item FROM mf_sessions WHERE $viewer IS NULL OR viewer=$viewer",
            ("viewer", admin ? null : viewer.Id.ToString("N")));
        using var r = select.ExecuteReader();
        var batch = new List<Guid>(128);
        do
        {
            batch.Clear();
            while (batch.Count < 128 && r.Read())
                if (Guid.TryParse(r.GetString(0), out var id)) batch.Add(id);
            HttpContext.RequestAborted.ThrowIfCancellationRequested();
            foreach (var id in access.VisibleIds(viewer, batch))
            {
                var item = library.GetItemById(id);
                if (item != null)
                    t.Execute("INSERT INTO mf_history_items VALUES($id,$title,$type)",
                        ("id", id.ToString("N")), ("title", item.Name ?? string.Empty), ("type", item.GetType().Name));
            }
        } while (batch.Count == 128);
    }

    private void ScopeUserNames(SqliteTransaction t, string? personal, bool admin)
    {
        t.Execute("""
            DROP TABLE IF EXISTS temp.mf_history_users;
            CREATE TEMP TABLE mf_history_users(viewer TEXT PRIMARY KEY, name TEXT);
            """);
        if (!admin) return;
        using var select = t.Command("""
            SELECT DISTINCT viewer FROM mf_sessions s JOIN mf_history_items items ON items.item=s.item
            WHERE $personal IS NULL OR viewer=$personal
            """, ("personal", personal));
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
            "oldest" => ("started", false),
            "duration" => ("active_ms", true),
            "title" => ("title_sort", false),
            _ => ("started", true)
        };
        var comparison = descending ? "<" : ">";
        var direction = descending ? "DESC" : "ASC";
        using var select = t.Command($"""
            SELECT id,viewer,user_name,item,title,item_type,client,device,method,started,ended,active_ms,
                   position_ms,runtime_ms,incomplete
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
                Instant(r.GetInt64(9)), Instant(IntOrNull(r, 10)), r.GetInt64(11) / 1000,
                ToTicks(IntOrNull(r, 12)), ToTicks(IntOrNull(r, 13)), r.GetBoolean(14)));
        }
        return rows;
    }

    private static Coverage ReadCoverage(SqliteTransaction t, long now, string? personal)
    {
        using var limits = t.Command("""
            SELECT (SELECT min(started) FROM mf_collection_windows),
                   (SELECT max(observed_until) FROM mf_collection_windows), min(s.started), max(s.last_seen),
                   (SELECT deleted_before FROM mf_retention WHERE id=1)
            FROM mf_sessions s JOIN mf_history_items items ON items.item=s.item
            WHERE $personal IS NULL OR viewer=$personal
            """, ("personal", personal));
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
    private static long? ToTicks(long? milliseconds) => milliseconds * TimeSpan.TicksPerMillisecond;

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
    }

    private sealed record HistoryRow(string Id,
        [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? UserId,
        [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? UserName,
        string ItemId, string Title, string ItemType, string? Client, string? Device, string? PlayMethod,
        DateTime StartedAt, DateTime? EndedAt, long ActiveSeconds, long? PositionTicks, long? RuntimeTicks,
        bool IsIncomplete);

    private sealed record CoverageGap(DateTime Start, DateTime? End);
    private sealed record Coverage(DateTime? CollectionStartedAt, DateTime? EarliestRecordedAt,
        DateTime? LatestRecordedAt, List<CoverageGap> Gaps, DateTime AsOf, bool GapsTruncated, DateTime? RetainedSince);
}
