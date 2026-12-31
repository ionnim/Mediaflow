using System.Security.Cryptography;
using System.Text.Json;
using Jellyfin.Data;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Library;
using MediaBrowser.Controller.Session;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Data.Sqlite;
using Microsoft.Extensions.Caching.Memory;
using JUser = Jellyfin.Database.Implementations.Entities.User;

namespace Mediaflow.Plugin.Statistics;

[ApiController, Authorize, Route("Mediaflow/v1/statistics")]
[ResponseCache(NoStore = true, Location = ResponseCacheLocation.None)]
public sealed partial class StatisticsController(PluginDatabase db, ViewerAccess access, StatisticsStore store, IMemoryCache cache,
    ILibraryManager libraryManager, IUserManager userManager, ISessionManager sessionManager, PlaybackLocations locations,
    StatisticsCollector collector, LiveStreamProbe streamProbe) : ControllerBase
{
    private static readonly string Board = StatsSql.Read("Leaderboard");
    private static readonly string CombinedBoard = StatsSql.Read("CombinedLeaderboard");
    private static readonly string BoardCandidates = StatsSql.Read("LeaderboardCandidates");
    private static readonly object LeaderboardBudgetLock = new();
    private const string HistoryCandidates = "SELECT DISTINCT item FROM mf_sessions WHERE last_seen >= $from AND started < $until AND ($personal IS NULL OR viewer=$personal)";

    [HttpGet("self/history")]
    public IActionResult PersonalHistory(long? from = null, long? until = null, long? before = null) => History(false, false, from, until, before);

    [HttpGet("admin/history"), Authorize(Policy = "RequiresElevation")]
    public IActionResult ServerHistory(long? from = null, long? until = null, long? before = null) => History(true, false, from, until, before);

    [HttpGet("admin/live"), Authorize(Policy = "RequiresElevation")]
    public IActionResult Live(long? before = null) =>
        History(true, true, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() - 30000, null, before);

    private IActionResult History(bool admin, bool live, long? from, long? until, long? before)
    {
        return Scoped(admin, from, until, HistoryCandidates, (c, user, start, end, _) =>
        {
            c.Execute(PlaybackQueries.Intervals, ("from", start), ("until", end), ("personal", admin ? null : user.Id.ToString("N")));
            var rows = Rows(c, """
                SELECT s.id sessionId,viewer userId,s.item itemId,source,started startedUtcMs,last_seen lastObservedUtcMs,state,client,device_type platform,
                  (SELECT coalesce(sum(min(finish,$until)-max(start,$from)),0) FROM mf_confirmed_intervals i
                   WHERE i.session=s.id AND finish>$from AND start<$until) activeMs,
                  (SELECT coalesce(sum(min(finish,$until)-max(start,$from)),0) FROM mf_intervals i
                   WHERE i.session=s.id AND finish>$from AND start<$until AND
                     (kind='unknown' OR (kind='active' AND (position_start IS NULL OR position_end IS NULL)))) unknownMs,
                  e.position_ms positionMs,e.runtime_ms runtimeMs,e.method playbackMethod,e.source_id mediaSourceId,
                  e.bitrate advertisedBitrate,e.bitrate_source bitrateSource,e.video sourceVideoCodec,e.audio selectedAudioCodec,
                  e.audio_index selectedAudioIndex,e.transcode_reasons transcodeReasons,reported_complete serverPlayedToCompletion,
                  CASE WHEN $live=1 THEN s.transport END transport
                FROM mf_sessions s JOIN mf_visible v ON v.item=s.item
                LEFT JOIN mf_events e ON e.id=(SELECT max(id) FROM mf_events WHERE session=s.id)
                WHERE ($personal IS NULL OR viewer=$personal) AND last_seen >= $from AND started < $until AND s.id < $before
                  AND ($live=0 OR state IN ('playing','paused','observed'))
                ORDER BY s.id DESC LIMIT 101
                """, ("personal", admin ? null : user.Id.ToString("N")), ("from", start), ("until", end),
                ("before", before ?? long.MaxValue), ("live", live));
            var hasMore = rows.Count == 101;
            if (hasMore) rows.RemoveAt(100);
            var devices = live ? sessionManager.Sessions.ToLookup(session => (session.Id, session.UserId, session.NowPlayingItem?.Id),
                session => session.DeviceName) : null;
            foreach (var row in rows)
            {
                row.Remove("transport", out var transport);
                if (!live) continue;
                var viewerId = Guid.Parse((string)row["userId"]!);
                var itemId = Guid.Parse((string)row["itemId"]!);
                row["userName"] = userManager.GetUserById(viewerId)?.Username;
                row["title"] = libraryManager.GetItemById(itemId)?.Name;
                row["deviceName"] = devices![(Convert.ToString(transport)!, viewerId, itemId)].FirstOrDefault();
            }
            return Ok(new { rows, nextBefore = hasMore ? rows[^1]["sessionId"] : null });
        });
    }

    [HttpGet("self/history/{sessionId:long}/coverage")]
    public IActionResult Coverage(long sessionId) => SessionCoverage(false, sessionId);

    [HttpGet("admin/history/{sessionId:long}/coverage"), Authorize(Policy = "RequiresElevation")]
    public IActionResult ServerCoverage(long sessionId) => SessionCoverage(true, sessionId);

    private IActionResult SessionCoverage(bool admin, long id)
    {
        var viewer = access.Current(User);
        if (viewer == null || (admin && !ViewerAccess.IsAdmin(viewer))) return Forbid();
        using var c = db.Open();
        var session = Rows(c, """
            SELECT item FROM mf_sessions WHERE id=$id AND ($viewer IS NULL OR viewer=$viewer)
            """, ("id", id), ("viewer", admin ? null : viewer.Id.ToString("N"))).SingleOrDefault();
        if (session == null || !access.VisibleItems(viewer, [Guid.Parse((string)session["item"]!)]).Any(PlaybackQueries.Allows)) return NotFound();
        c.Execute(PlaybackQueries.Intervals, ("from", 0), ("until", long.MaxValue),
            ("personal", admin ? null : viewer.Id.ToString("N")));
        var coverage = Rows(c, """
            WITH ranges AS (
                SELECT e.source_id mediaSourceId,e.runtime_ms runtimeMs,i.position_start a,i.position_end b
                FROM mf_confirmed_intervals i JOIN mf_events e ON i.event=e.id
                WHERE i.session=$id AND e.runtime_ms>0
            ), overlapping AS (
                SELECT *,max(b) OVER (PARTITION BY mediaSourceId,runtimeMs ORDER BY a,b
                    ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) prev FROM ranges
            ), totals AS (
                SELECT mediaSourceId,runtimeMs,sum(max(0,b-max(a,coalesce(prev,a)))) observedPositionMs
                FROM overlapping GROUP BY mediaSourceId,runtimeMs
            ) SELECT mediaSourceId,runtimeMs,observedPositionMs,observedPositionMs*1.0/runtimeMs observedFraction
              FROM totals
            """, ("id", id));
        return Ok(new { coverage, rule = "consistentPositionRate-v2", threshold = 0.9, playbackRate = (double?)null });
    }

    [HttpGet("self/leaderboard")]
    public IActionResult Leaderboard(string period = "7d", bool combined = false, [FromQuery] string? timeZone = null)
    {
        var user = access.Current(User);
        if (user == null) return Forbid();
        // Only predefined windows are public. Custom cutoffs allow individual viewing events
        // to be inferred by differencing adjacent anonymous rankings.
        if (Request.Query.Keys.Any(key => !key.Equals("period", StringComparison.OrdinalIgnoreCase) &&
                !key.Equals("combined", StringComparison.OrdinalIgnoreCase) && !key.Equals("timeZone", StringComparison.OrdinalIgnoreCase))
            || Request.Query["period"].Count > 1 || Request.Query["combined"].Count > 1 || period is not ("7d" or "30d" or "365d" or "all"))
            return BadRequest();
        if (DashboardZone(timeZone) is not { } zone) return BadRequest();
        lock (LeaderboardBudgetLock)
        {
            var budget = cache.GetOrCreate(("stats-rate", user.Id), entry =>
            {
                entry.AbsoluteExpirationRelativeToNow = TimeSpan.FromMinutes(1);
                return new int[1];
            })!;
            if (++budget[0] > 12) return StatusCode(429);
        }
        // The server chooses today. Resolve each midnight independently across DST changes.
        var tomorrow = TimeZoneInfo.ConvertTime(DateTimeOffset.UtcNow, zone).Date.AddDays(1);
        var until = YearRecapCalendar.Boundary(tomorrow, zone);
        var days = period switch { "7d" => 7, "30d" => 30, "365d" => 365, _ => 0 };
        var from = days == 0 ? 0 : YearRecapCalendar.Boundary(tomorrow.AddDays(-days), zone);
        return Scoped(false, from, until, BoardCandidates, (c, viewer, start, end, visibility) =>
        {
            var key = ("stats-board", viewer.Id, start, end, visibility, combined, timeZone);
            var result = cache.GetOrCreate(key, e =>
            {
                e.AbsoluteExpirationRelativeToNow = TimeSpan.FromSeconds(15);
                if (combined)
                {
                    c.Execute("DROP TABLE IF EXISTS temp.mf_rank_users; CREATE TEMP TABLE mf_rank_users(viewer TEXT PRIMARY KEY)");
                    foreach (var profile in userManager.GetUsers().Where(u => !u.HasPermission(PermissionKind.IsDisabled)))
                        c.Execute("INSERT INTO mf_rank_users VALUES($id)", ("id", profile.Id.ToString("N")));
                }
                using var transaction = c.BeginTransaction(deferred: true);
                transaction.Execute(PlaybackQueries.Intervals, ("from", start), ("until", end), ("personal", null));
                var rows = Rows(transaction, combined ? CombinedBoard : Board, ("from", start), ("until", end),
                    ("viewer", viewer.Id.ToString("N")), ("origin", Path.GetFileName(db.DirectoryPath)));
                foreach (var row in rows)
                {
                    if (Convert.ToInt32(row["own"]) == 1) row["isYou"] = true;
                    row.Remove("own");
                }
                transaction.Commit();
                var collection = Rows(c, """
                    SELECT min(started) firstWindowUtcMs, max(observed_until) lastCheckUtcMs,
                        (SELECT deleted_before FROM mf_retention WHERE id=1) deletedBeforeUtcMs
                    FROM mf_collection_windows
                    """).Single();
                return new { period, timeZone = timeZone ?? "UTC", fromUtcMs = start, untilUtcMs = end,
                    coverage = combined ? "recordedViewingTime" : "observedActiveIntervals", collection, rows };
            });
            return Ok(result);
        }, allParticipants: true, includeImported: combined);
    }

    [HttpGet("admin/summary"), Authorize(Policy = "RequiresElevation")]
    public IActionResult Summary(long? from = null, long? until = null) => Totals(true, from, until);

    [HttpGet("self/summary")]
    public IActionResult PersonalSummary(long? from = null, long? until = null) => Totals(false, from, until);

    private IActionResult Totals(bool admin, long? from, long? until)
    {
        return Scoped(admin, from, until, HistoryCandidates + " UNION " + DeliveryCandidates, (c, viewer, start, end, _) =>
        {
            (string, object?)[] args = [("from", start), ("until", end), ("personal", admin ? null : viewer.Id.ToString("N"))];
            c.Execute(PlaybackQueries.Sessions, args);
            const string segments = """
                WITH segments AS (
                  SELECT max(i.start,$from) a,min(i.finish,$until) b, s.client,s.device_type,e.method,
                         e.video,e.audio,e.bitrate,g.root session,
                         CASE WHEN i.kind='active' AND (i.position_start IS NULL OR i.position_end IS NULL OR i.event IN mf_invalid_intervals)
                              THEN 'unknown' ELSE i.kind END kind
                  FROM mf_history_segments g JOIN mf_intervals i ON i.session=g.session JOIN mf_sessions s ON s.id=g.session
                  JOIN mf_events e ON e.id=i.event
                  WHERE i.finish>$from AND i.start<$until AND ($personal IS NULL OR s.viewer=$personal)
                )
                """;
            var stream = Rows(c, segments + """
                SELECT coalesce(sum(b-a) FILTER(WHERE kind='active'),0) activeStreamMs,
                   coalesce(sum(b-a) FILTER(WHERE kind='unknown'),0) unknownGapMs,
                   coalesce(sum(b-a) FILTER(WHERE kind='active' AND bitrate IS NOT NULL),0) bitrateCoveredMs,
                   cast(sum((b-a)*bitrate/8000.0) FILTER(WHERE kind='active') AS INTEGER) estimatedBytes,
                   sum((b-a)*1.0*bitrate) FILTER(WHERE kind='active') /
                      sum(b-a) FILTER(WHERE kind='active' AND bitrate IS NOT NULL) weightedAdvertisedBps,
                   max(bitrate) FILTER(WHERE kind='active') peakAdvertisedBps,NULL measuredBytes FROM segments
                """, args).Single();
            AddMeasuredDelivery(c, stream, start, end, admin ? null : viewer.Id.ToString("N"));
            var concurrency = Rows(c, segments + """
                , edges AS (SELECT a at,1 delta FROM segments WHERE kind='active' UNION ALL
                            SELECT b,-1 FROM segments WHERE kind='active'),
                  counts AS (SELECT at,sum(sum(delta)) OVER(ORDER BY at) n FROM edges GROUP BY at)
                SELECT coalesce(max(n),0) peakConcurrentStreams FROM counts
                """, args).Single();
            var quality = Rows(c, segments + """
                SELECT client,device_type platform,method,video sourceVideoCodec,audio selectedAudioCodec,
                       count(DISTINCT session) sessions,sum(b-a) activeMs
                FROM segments WHERE kind='active' GROUP BY client,device_type,method,video,audio
                ORDER BY activeMs DESC LIMIT 100
                """, args);
            var activity = Rows(c, """
                SELECT strftime('%Y-%m-%d',started / 1000,'unixepoch') utcDay,count(*) sessionStarts
                FROM mf_sessions s JOIN mf_history_segments g ON g.session=s.id AND g.root=s.id
                WHERE started>=$from AND started<$until AND ($personal IS NULL OR viewer=$personal) GROUP BY utcDay ORDER BY utcDay
                """, args);
            return Ok(new { fromUtcMs = start, untilUtcMs = end, stream, concurrency, quality, activity, coverage = "observedIntervals" });
        });
    }

    [HttpGet("admin/imported"), Authorize(Policy = "RequiresElevation")]
    public IActionResult Imported(long? from = null, long? until = null, long? before = null, bool includeUndated = false)
        => ImportedRows(true, from, until, before, includeUndated);

    [HttpGet("self/imported")]
    public IActionResult MyImported(long? from = null, long? until = null, long? before = null, bool includeUndated = false)
        => ImportedRows(false, from, until, before, includeUndated);

    private IActionResult ImportedRows(bool admin, long? from, long? until, long? before, bool includeUndated)
    {
        var period = includeUndated ? "(started_utc_ms IS NULL OR (started_utc_ms>=$from AND started_utc_ms<$until))"
            : "(started_utc_ms>=$from AND started_utc_ms<$until)";
        var predicate = period + " AND origin_server=$origin" + (admin ? "" : " AND viewer=$personal");
        return WithViewer(admin, from, until, (c, viewer, start, end) =>
        {
            // Check only candidates near this cursor. Hidden rows may span several full
            // batches. A short page must still mean the end of the visible history.
            var roots = access.AvailableRoots(viewer);
            var rows = new List<Dictionary<string, object?>>(100);
            var checkedIds = new HashSet<Guid>();
            var allowed = new HashSet<string>(StringComparer.Ordinal);
            var cursor = before ?? long.MaxValue;
            using var transaction = c.BeginTransaction(deferred: true);
            using var query = transaction.Command("""
                SELECT h.rowid cursor,h.item itemId,viewer userId,source,started_raw sourceStart,stopped_raw sourceStop,
                       started_utc_ms startedUtcMs,duration_ms reportedDurationMs,client,method
                FROM mf_import_history h
                """ + " WHERE " + predicate + " AND h.rowid<$before ORDER BY h.rowid DESC LIMIT 100",
                ("personal", viewer.Id.ToString("N")), ("from", start), ("until", end), ("before", cursor),
                ("origin", Path.GetFileName(db.DirectoryPath)));
            using var abort = HttpContext.RequestAborted.Register(query.Cancel);
            while (roots.Count > 0 && rows.Count < 100)
            {
                HttpContext.RequestAborted.ThrowIfCancellationRequested();
                query.Parameters["$before"].Value = cursor;
                var batch = ReadRows(query);
                var ids = batch.Select(row => Guid.Parse((string)row["itemId"]!)).Where(checkedIds.Add);
                foreach (var item in access.VisibleItems(viewer, ids, roots).Where(PlaybackQueries.Allows)) allowed.Add(item.Id.ToString("N"));
                foreach (var row in batch)
                {
                    if (allowed.Contains((string)row["itemId"]!)) rows.Add(row);
                    if (rows.Count == 100) break;
                }
                if (batch.Count < 100) break;
                cursor = (long)batch[^1]["cursor"]!;
            }
            transaction.Commit();
            return Ok(new { rows });
        });
    }

    [HttpGet("admin/downloads"), Authorize(Policy = "RequiresElevation")]
    public IActionResult Downloads(long? from = null, long? until = null, long? before = null)
    {
        return Scoped(true, from, until, "SELECT DISTINCT item FROM mf_downloads WHERE stamp >= $from AND stamp < $until",
            (c, _, start, end, _) => Ok(new { rows = Rows(c, """
                SELECT id,stamp observedUtcMs,viewer userId,d.item itemId,'request' stage,'UserDownloadingContent' source,
                  NULL transferredBytes,NULL confirmedCompleted FROM mf_downloads d JOIN mf_visible v ON v.item=d.item
                WHERE stamp >= $from AND stamp < $until AND id<$before ORDER BY id DESC LIMIT 100
                """, ("from", start), ("until", end), ("before", before ?? long.MaxValue)) }));
    }

    [HttpGet("admin/library"), Authorize(Policy = "RequiresElevation")]
    public IActionResult Library(long? from = null, long? until = null)
    {
        return Scoped(true, from, until, "SELECT DISTINCT item FROM mf_inventory WHERE snapshot >= $from AND snapshot < $until",
            (c, _, start, end, _) => Ok(new { rows = Rows(c, """
                WITH files AS (SELECT snapshot,file_key,max(bytes) bytes FROM mf_files f JOIN mf_visible v ON v.item=f.item
                  WHERE snapshot >= $from AND snapshot < $until GROUP BY snapshot,file_key),
                  totals AS (SELECT snapshot,count(*) versions,count(bytes) knownSizes,sum(bytes) knownBytes FROM files GROUP BY snapshot),
                  counts AS (SELECT snapshot,count(*) n FROM mf_inventory i JOIN mf_visible v ON v.item=i.item
                    WHERE snapshot >= $from AND snapshot < $until GROUP BY snapshot)
                SELECT s.id capturedUtcMs,finished finishedUtcMs,capped,coalesce(n,0) items,coalesce(versions,0) fileVersions,
                    coalesce(knownSizes,0) knownSizes,knownBytes FROM mf_snapshots s
                LEFT JOIN counts c ON c.snapshot=s.id LEFT JOIN totals t ON t.snapshot=s.id
                WHERE finished IS NOT NULL AND s.id >= $from AND s.id < $until ORDER BY s.id DESC LIMIT 100
                """, ("from", start), ("until", end)) }), playbackOnly: false);
    }

    private IActionResult WithViewer(bool admin, long? from, long? until,
        Func<SqliteConnection, JUser, long, long, IActionResult> action, long minimumStart = 0)
    {
        _ = store;
        var viewer = access.Current(User);
        if (viewer == null || (admin && !ViewerAccess.IsAdmin(viewer))) return Forbid();
        var end = until ?? (DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() + 1);
        var start = from ?? end - (long)TimeSpan.FromDays(7).TotalMilliseconds;
        if (start < minimumStart || start >= end) return BadRequest();
        var originalPolicy = JsonSerializer.Serialize(userManager.GetUserDto(viewer).Policy);
        using var c = db.Open();
        var result = action(c, viewer, start, end);
        var current = access.Current(User);
        if (current == null || current.Id != viewer.Id || (admin && !ViewerAccess.IsAdmin(current))) return Forbid();
        return JsonSerializer.Serialize(userManager.GetUserDto(current).Policy) == originalPolicy ? result : Conflict();
    }

    private IActionResult Scoped(bool admin, long? from, long? until, string candidates,
        Func<SqliteConnection, JUser, long, long, string, IActionResult> action, bool allParticipants = false,
        Action<BaseItem>? onVisible = null, long minimumStart = 0, bool includeImported = false, bool playbackOnly = true)
        => WithViewer(admin, from, until, (c, viewer, start, end) =>
    {
        // A temporary table is connection-local. Pooled connections must discard their previous viewer.
        c.Execute("DROP TABLE IF EXISTS temp.mf_visible; CREATE TEMP TABLE mf_visible(item TEXT PRIMARY KEY)");
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        using var insert = c.Command("INSERT OR IGNORE INTO mf_visible VALUES($item)", ("item", ""));
        var roots = access.AvailableRoots(viewer);
        using var query = c.Command(candidates + " ORDER BY item", ("from", start), ("until", end),
            ("personal", admin || allParticipants ? null : viewer.Id.ToString("N")), ("origin", Path.GetFileName(db.DirectoryPath)),
            ("includeImported", includeImported));
        using (var items = query.ExecuteReader())
        {
            // Match ViewerAccess.VisibleItems' query size, including for large dashboard windows.
            const int batchSize = 256;
            var batch = new List<Guid>(batchSize);
            do
            {
                batch.Clear();
                while (batch.Count < batchSize && items.Read()) batch.Add(Guid.Parse(items.GetString(0)));
                HttpContext.RequestAborted.ThrowIfCancellationRequested();
                foreach (var item in access.VisibleItems(viewer, batch, roots).DistinctBy(x => x.Id).OrderBy(x => x.Id))
                {
                    if (playbackOnly && !PlaybackQueries.Allows(item)) continue;
                    insert.Parameters["$item"].Value = item.Id.ToString("N");
                    insert.ExecuteNonQuery();
                    hash.AppendData(item.Id.ToByteArray());
                    onVisible?.Invoke(item);
                }
            } while (batch.Count == batchSize);
        }
        return action(c, viewer, start, end, Convert.ToHexString(hash.GetHashAndReset()));
    }, minimumStart);

    internal static List<Dictionary<string, object?>> Rows(SqliteConnection c, string sql, params (string, object?)[] args)
    {
        using var command = c.Command(sql, args);
        return ReadRows(command);
    }

    internal static List<Dictionary<string, object?>> Rows(SqliteTransaction t, string sql, params (string, object?)[] args)
    {
        using var command = t.Command(sql, args);
        return ReadRows(command);
    }

    private static List<Dictionary<string, object?>> ReadRows(SqliteCommand command)
    {
        using var reader = command.ExecuteReader();
        var rows = new List<Dictionary<string, object?>>();
        while (reader.Read())
        {
            var row = new Dictionary<string, object?>();
            for (int i = 0; i < reader.FieldCount; i++)
            {
                var name = reader.GetName(i);
                var value = reader.IsDBNull(i) ? null : reader.GetValue(i);
                if (value is long number && (name == "capped" || name == "serverPlayedToCompletion")) value = number != 0;
                row.Add(name, value);
            }
            rows.Add(row);
        }
        return rows;
    }
}
