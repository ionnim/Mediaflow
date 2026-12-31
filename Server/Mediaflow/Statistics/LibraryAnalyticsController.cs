using Jellyfin.Data;
using Jellyfin.Data.Enums;
using MediaBrowser.Model.Entities;
using Jellyfin.Database.Implementations.Enums;
using Jellyfin.Database.Implementations.Entities;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Library;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Data.Sqlite;
using static Mediaflow.Plugin.Statistics.StatisticsController;

namespace Mediaflow.Plugin.Statistics;

[ApiController, Authorize, Route("Mediaflow/v1/statistics")]
[ResponseCache(NoStore = true, Location = ResponseCacheLocation.None)]
public sealed class LibraryAnalyticsController(PluginDatabase db, ViewerAccess access, StatisticsStore store,
    LibraryAnalyticsWorker worker, IUserManager users) : ControllerBase
{
    internal const long Day = 86_400_000;
    private static readonly string History = StatsSql.Read("LibraryHistory");

    [HttpGet("admin/library/analytics"), Authorize(Policy = "RequiresElevation")]
    public IActionResult Report(long? from = null, long? until = null, int staleDays = 30, bool summaryOnly = false,
        bool background = false)
        => Read(admin: true, from, until, staleDays, background, summaryOnly: summaryOnly);

    [HttpGet("admin/library/history"), Authorize(Policy = "RequiresElevation")]
    public IActionResult HistoricalSnapshots()
    {
        _ = store;
        var user = access.Current(User);
        if (user == null || !ViewerAccess.IsAdmin(user)) return Forbid();
        // Historical aggregate snapshots cannot apply per-item filters retroactively.
        if (user.MaxParentalRatingScore.HasValue || user.GetPreference(PreferenceKind.BlockedTags).Length > 0
            || user.GetPreference(PreferenceKind.AllowedTags).Length > 0 || user.GetPreference(PreferenceKind.BlockUnratedItems).Length > 0)
            return Ok(new { points = Array.Empty<object>() });
        var policy = System.Text.Json.JsonSerializer.Serialize(users.GetUserDto(user).Policy);
        var roots = access.AvailableRoots(user);
        using var c = db.Open();
        using (var exists = c.Command("SELECT 1 FROM sqlite_master WHERE type='table' AND name='mf_catalog_runs'"))
            if (exists.ExecuteScalar() == null) c.Execute(InventoryTask.Schema);
        using var t = c.BeginTransaction(deferred: true);
        t.Execute("DROP TABLE IF EXISTS temp.mf_history_roots; CREATE TEMP TABLE mf_history_roots(library TEXT PRIMARY KEY,name TEXT)");
        foreach (var root in roots)
            t.Execute("INSERT INTO mf_history_roots VALUES($id,$name)", ("id", root.Id.ToString("N")), ("name", root.Name ?? string.Empty));
        var points = Rows(t, History, ("origin", Path.GetFileName(db.DirectoryPath)), ("until", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()));
        var current = access.Current(User);
        if (current == null || !ViewerAccess.IsAdmin(current)) return Forbid();
        if (policy != System.Text.Json.JsonSerializer.Serialize(users.GetUserDto(current).Policy)) return Conflict();
        return Ok(new { points });
    }

    [HttpGet("admin/library/coverage"), Authorize(Policy = "RequiresElevation")]
    public IActionResult ServerCoverage(bool background = false)
        => Read(true, null, null, 30, background, allProfileCoverage: true);

    [HttpGet("self/library/coverage")]
    public IActionResult Personal(long? from = null, bool coverageOnly = false, bool background = false)
        => Read(admin: false, from, null, 30, background, coverageOnly: coverageOnly);

    private IActionResult Read(bool admin, long? from, long? until, int staleDays, bool background, bool allProfileCoverage = false,
        bool summaryOnly = false, bool coverageOnly = false)
    {
        _ = store;
        var user = access.Current(User);
        if (user == null || (admin && !ViewerAccess.IsAdmin(user))) return Forbid();
        var policy = users.GetUserDto(user).Policy;
        var expectedPolicy = System.Text.Json.JsonSerializer.Serialize(policy);
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        long end = until ?? now, start = from ?? 0;
        if (start < 0 || end > now + 60_000 || end <= start || staleDays is < 1 or > 90)
            return BadRequest();
        object reply;
        if (background)
        {
            // Fixed shapes only. Arbitrary periods must never share a job or a cache entry.
            if (from != null || until != null || !(summaryOnly || allProfileCoverage || coverageOnly))
                return BadRequest();
            var kind = summaryOnly ? LibraryReport.Summary : allProfileCoverage ? LibraryReport.Server : LibraryReport.Personal;
            var state = worker.Request(user, kind);
            if (state.Failed) return StatusCode(503);
            if (state.Value == null)
            {
                Response.Headers["Retry-After"] = "3";
                return Accepted(new { status = "pending", retryAfterSeconds = 3 });
            }
            reply = state.Value;
        }
        else
        {
            reply = worker.Calculate(user, now, start, end, staleDays, admin, allProfileCoverage,
                summaryOnly, coverageOnly, HttpContext.RequestAborted);
        }
        var fresh = access.Current(User);
        if (fresh == null || fresh.Id != user.Id || (admin && !ViewerAccess.IsAdmin(fresh))) return Forbid();
        if (System.Text.Json.JsonSerializer.Serialize(users.GetUserDto(fresh).Policy) != expectedPolicy) return Conflict();
        return Ok(reply);
    }
}

// The same projection runs for legacy requests and for the bounded background queue.
// It never reads a controller, a principal or an HTTP cancellation token implicitly.
public sealed partial class LibraryAnalyticsWorker
{
    private const long Day = LibraryAnalyticsController.Day;
    private static readonly string Latest = StatsSql.Read("LibraryLatest");
    private static readonly string Stage = StatsSql.Read("LibraryScope");
    private static readonly string CoverageScope = StatsSql.Read("LibraryCoverageScope");
    private static readonly string SummaryScope = StatsSql.Read("LibrarySummaryScope");
    private static readonly string SummaryLibraries = StatsSql.Read("LibrarySummary");
    private static readonly string Trend = StatsSql.Read("LibraryTrend");
    private static readonly string Coverage = StatsSql.Read("LibraryCoverage");
    private static readonly string Genres = StatsSql.Read("LibraryGenres");
    private static readonly string Duplicates = StatsSql.Read("LibraryDuplicates");

    internal object Calculate(User user, long now, long start, long end, int staleDays, bool admin,
        bool allProfileCoverage, bool summaryOnly, bool coverageOnly, CancellationToken token, Visibility? scope = null)
    {
        using var c = db.Open();
        // Existing 0.1/0.2 databases have base snapshots without these dimensions.
        using (var exists = c.Command("SELECT 1 FROM sqlite_master WHERE type='table' AND name='mf_catalog_runs'"))
            if (exists.ExecuteScalar() == null) c.Execute(InventoryTask.Schema);
        using var t = c.BeginTransaction(deferred: true);
        using var last = t.Command(Latest, ("until", end));
        long snapshot;
        bool capped;
        using (var reader = last.ExecuteReader())
        {
            if (!reader.Read()) return new { status = "noDetailedSnapshot" };
            snapshot = reader.GetInt64(0);
            capped = reader.GetBoolean(1);
        }
        var roots = access.AvailableRoots(user);
        bool fullReport = admin && !allProfileCoverage && !summaryOnly;
        StageVisible(t, user, roots, fullReport ? Math.Min(start, snapshot) : snapshot, snapshot, token, scope);
        if (summaryOnly) t.Execute(SummaryScope, ("snapshot", snapshot));
        t.Execute(fullReport || summaryOnly ? Stage : CoverageScope, ("snapshot", snapshot));
        var genreRows = allProfileCoverage || coverageOnly || summaryOnly ? [] : Rows(t, Genres, ("snapshot", snapshot), ("from", start),
            ("until", end), ("viewer", admin ? null : user.Id.ToString("N")));
        bool moreGenres = genreRows.Count > 100;
        if (moreGenres) genreRows.RemoveAt(100);
        var genres = genreRows;
        object reply;
        if (summaryOnly)
        {
            reply = Summary(t, snapshot, capped);
        }
        else if (allProfileCoverage)
        {
            reply = new { status = "available", capturedUtcMs = snapshot, capped, userDataAsOfUtcMs = now,
                progressSource = "jellyfinEnabledProfiles", coverage = CoverageAcrossProfiles(t, capped, token) };
        }
        else if (!admin)
        {
            StageProgress(t, user, roots, token);
            reply = new { status = "available", capturedUtcMs = snapshot, capped, userDataAsOfUtcMs = now,
                progressSource = "jellyfinCurrentUserData", genres, moreGenres,
                coverage = Rows(t, Coverage, ("capped", capped)),
                episodesWithoutSeries = Scalar(t, "SELECT count(*) FROM mf_cat_current WHERE kind='Episode' AND series_id IS NULL") };
        }
        else
        {
            var days = Rows(t, Trend, ("snapshot", snapshot), ("from", start));
            if (!users.GetUserDto(user).Policy.EnableAllFolders)
                foreach (var day in days) day["volume"] = day["capacityBytes"] = day["availableBytes"] = null;
            var forecast = StorageProjection.From(days);
            // Mount identities are opaque internal change detectors and have no place in the response.
            foreach (var day in days) day.Remove("volume");
            var duplicates = Rows(t, Duplicates, ("snapshot", snapshot));
            bool moreDuplicates = duplicates.Count > 50;
            if (moreDuplicates) duplicates.RemoveAt(50);
            foreach (var group in duplicates)
                group["itemIds"] = ((string?)group["itemIds"])?.Split(',') ?? [];
            var totals = Rows(t, """
                SELECT (SELECT count(*) FROM mf_cat_current) items,count(*) fileVersions,count(bytes) knownSizes,
                  CASE WHEN NOT EXISTS(SELECT 1 FROM mf_cat_current) THEN 0 ELSE sum(bytes) END knownBytes,
                  (SELECT count(*) FROM mf_cat_current i WHERE NOT EXISTS(
                    SELECT 1 FROM mf_files f WHERE f.snapshot=$s AND f.item=i.item)) itemsWithoutSources
                FROM mf_cat_files
                """, ("s", snapshot)).Single();
            var libraries = Rows(t, """
                WITH counts AS (SELECT library,count(*) items FROM mf_cat_current GROUP BY library),
                  sizes AS (SELECT library,count(*) versions,count(bytes) known,sum(bytes) total FROM mf_cat_files GROUP BY library),
                  denominator AS (SELECT sum(bytes) n FROM mf_cat_files)
                SELECT r.library libraryId,r.name,r.type,coalesce(c.items,0) items,coalesce(z.versions,0) fileVersions,
                  coalesce(z.known,0) knownSizes,CASE WHEN coalesce(c.items,0)=0 THEN 0 ELSE z.total END knownBytes,
                  1.0*CASE WHEN coalesce(c.items,0)=0 THEN 0 ELSE z.total END/nullif(d.n,0) knownStorageShare
                FROM mf_catalog_roots r JOIN mf_cat_roots a USING(library) CROSS JOIN denominator d
                LEFT JOIN counts c USING(library) LEFT JOIN sizes z USING(library)
                WHERE r.snapshot=$s ORDER BY r.name,r.library
                """, ("s", snapshot));
            var quality = Rows(t, """
                SELECT width,height,video sourceVideoCodec,audio defaultAudioCodec,channels defaultAudioChannels,
                       count(*) fileVersions FROM mf_cat_files
                GROUP BY width,height,video,audio,channels ORDER BY fileVersions DESC,width,height,video,audio,channels LIMIT 101
                """);
            bool moreQuality = quality.Count > 100;
            if (moreQuality) quality.RemoveAt(100);
            var recent = Rows(t, """
                SELECT item itemId,title,kind,added addedUtcMs,library libraryId FROM mf_cat_current
                WHERE added IS NOT NULL AND added<$until AND added>=$from ORDER BY added DESC,item LIMIT 51
                """, ("from", start), ("until", end));
            bool moreRecent = recent.Count > 50;
            if (moreRecent) recent.RemoveAt(50);
            StageProgress(t, user, roots, token);
            reply = new { status = "available", capturedUtcMs = snapshot, capped, fromUtcMs = start, untilUtcMs = end,
                totals, libraries, genres, moreGenres, quality, moreQuality, recent, moreRecent, duplicates, moreDuplicates, days, forecast,
                scope = "currentlyVisibleItemsAndLibraries", coverageProfile = "requestingViewer", userDataAsOfUtcMs = now,
                coverage = Rows(t, Coverage, ("capped", capped)), stale = Stale(t, snapshot, staleDays, capped) };
        }
        return reply;
    }

    private static object Summary(SqliteTransaction t, long snapshot, bool capped)
    {
        var totals = Rows(t, """
            SELECT count(*) items,count(*) FILTER(WHERE kind='Movie') movies,count(*) FILTER(WHERE kind='Episode') episodes,
               count(DISTINCT series_id) FILTER(WHERE kind='Episode') series,
               (SELECT count(*) FROM mf_cat_files) fileVersions,(SELECT count(bytes) FROM mf_cat_files) knownSizes,
               CASE WHEN count(*)=0 THEN 0 ELSE (SELECT sum(bytes) FROM mf_cat_files) END knownBytes,
               count(*) FILTER(WHERE NOT EXISTS(SELECT 1 FROM mf_files f WHERE f.snapshot=$s AND f.item=i.item)) itemsWithoutSources
            FROM mf_cat_current i
            """, ("s", snapshot)).Single();
        var libraries = Rows(t, SummaryLibraries, ("snapshot", snapshot));
        var genres = Rows(t, """
            SELECT g.genre,count(*) catalogItems FROM mf_catalog_genres g JOIN mf_cat_current i USING(item)
            WHERE g.snapshot=$s GROUP BY g.genre ORDER BY catalogItems DESC,g.genre
            """, ("s", snapshot));
        var quality = Rows(t, """
            SELECT width,height,video sourceVideoCodec,audio defaultAudioCodec,channels defaultAudioChannels,
                   count(*) fileVersions FROM mf_cat_files
            GROUP BY width,height,video,audio,channels ORDER BY fileVersions DESC,width,height,video,audio,channels
            """);
        return new { status = "available", capturedUtcMs = snapshot, capped, totals, libraries, genres, quality };
    }

    private void StageVisible(SqliteTransaction t, User user, List<BaseItem> roots, long from, long snapshot,
        CancellationToken token, Visibility? scope)
    {
        t.Execute("""
            DROP TABLE IF EXISTS temp.mf_cat_visible;
            CREATE TEMP TABLE mf_cat_visible(item TEXT PRIMARY KEY);
            DROP TABLE IF EXISTS temp.mf_cat_roots;
            CREATE TEMP TABLE mf_cat_roots(library TEXT PRIMARY KEY);
            """);
        foreach (var root in roots) t.Execute("INSERT OR IGNORE INTO mf_cat_roots VALUES($r)", ("r", root.Id.ToString("N")));
        if (roots.Count == 0) return;
        using var insert = t.Command("INSERT OR IGNORE INTO mf_cat_visible VALUES($id)", ("id", ""));
        void Add(Guid id)
        {
            insert.Parameters["$id"].Value = id.ToString("N");
            insert.ExecuteNonQuery();
        }
        // The three current-snapshot reports share visibility, never user progress.
        if (scope != null && scope.Snapshot == snapshot && _visible.TryGetValue(scope, out var saved) && saved is Guid[] ids)
        {
            foreach (var id in ids) Add(id);
            return;
        }
        var visible = scope?.Snapshot == snapshot ? new List<Guid>() : null;
        using var select = t.Command("""
            SELECT DISTINCT m.item FROM mf_catalog_membership m JOIN mf_cat_roots r USING(library)
            JOIN mf_snapshots s ON s.id=m.snapshot WHERE s.finished IS NOT NULL AND s.id BETWEEN $from AND $until
            """, ("from", from), ("until", snapshot));
        using var reader = select.ExecuteReader();
        var batch = new List<Guid>(256);
        do
        {
            batch.Clear();
            while (batch.Count < 256 && reader.Read()) batch.Add(Guid.Parse(reader.GetString(0)));
            token.ThrowIfCancellationRequested();
            foreach (var item in access.VisibleItems(user, batch, roots))
            {
                Add(item.Id);
                visible?.Add(item.Id);
            }
        } while (batch.Count == 256);
        if (scope != null && visible != null) RememberVisible(scope, visible);
    }

    private void StageProgress(SqliteTransaction t, User user, List<BaseItem> roots, CancellationToken token)
    {
        t.Execute("""
            DROP TABLE IF EXISTS temp.mf_cat_progress;
            CREATE TEMP TABLE mf_cat_progress(item TEXT PRIMARY KEY,state TEXT NOT NULL);
            INSERT INTO mf_cat_progress SELECT item,'new' FROM mf_cat_current WHERE kind IN ('Movie','Episode');
            """);
        if (roots.Count == 0) return;
        using var update = t.Command("UPDATE mf_cat_progress SET state=$state WHERE item=$id", ("state", ""), ("id", ""));
        // Only rows with a played mark or a resume point need a write to the snapshot's visible IDs.
        // Querying Jellyfin by UserData avoids a lookup per unplayed title for every profile.
        foreach (var played in new[] { false, true })
        {
            update.Parameters["$state"].Value = played ? "played" : "started";
            int offset = 0;
            while (true)
            {
                token.ThrowIfCancellationRequested();
                var query = new InternalItemsQuery(user) { Recursive = true, GroupByPresentationUniqueKey = false,
                    IncludeItemTypes = [BaseItemKind.Movie, BaseItemKind.Episode],
                    EnableTotalRecordCount = false, IsVirtualItem = false, StartIndex = offset, Limit = 256,
                    OrderBy = [(ItemSortBy.SortName, SortOrder.Ascending)],
                    IsPlayed = played ? true : null, IsResumable = played ? null : true };
                var matches = library.GetItemList(query, roots);
                foreach (var item in matches.Where(i => i.IsVisible(user) && i.GetParents().All(p => p.IsVisible(user, true))))
                {
                    update.Parameters["$id"].Value = item.Id.ToString("N");
                    update.ExecuteNonQuery();
                }
                if (matches.Count < 256) break;
                offset += matches.Count;
            }
        }
    }

    private List<Dictionary<string, object?>> CoverageAcrossProfiles(SqliteTransaction t, bool capped, CancellationToken token)
    {
        t.Execute("""
            DROP TABLE IF EXISTS temp.mf_cat_profile_status;
            CREATE TEMP TABLE mf_cat_profile_status(kind TEXT,id TEXT,state INTEGER NOT NULL,PRIMARY KEY(kind,id));
            INSERT INTO mf_cat_profile_status SELECT 'Movie',item,0 FROM mf_cat_current WHERE kind='Movie';
            INSERT INTO mf_cat_profile_status SELECT DISTINCT 'Series',series_id,0 FROM mf_cat_current
              WHERE kind='Episode' AND series_id IS NOT NULL;
            """);
        foreach (var profile in EnabledProfiles())
        {
            token.ThrowIfCancellationRequested();
            var roots = access.AvailableRoots(profile);
            StageProgress(t, profile, roots, token);
            t.Execute("""
                WITH individual(kind,id,state) AS (
                  SELECT 'Movie',i.item,CASE p.state WHEN 'played' THEN 2 WHEN 'started' THEN 1 ELSE 0 END
                  FROM mf_cat_current i JOIN mf_cat_progress p USING(item) WHERE i.kind='Movie'
                  UNION ALL
                  SELECT 'Series',i.series_id,CASE WHEN min(p.state='played') THEN 2 WHEN max(p.state!='new') THEN 1 ELSE 0 END
                  FROM mf_cat_current i JOIN mf_cat_progress p USING(item)
                  WHERE i.kind='Episode' AND i.series_id IS NOT NULL GROUP BY i.series_id
                )
                INSERT INTO mf_cat_profile_status(kind,id,state) SELECT kind,id,state FROM individual WHERE state>0
                ON CONFLICT(kind,id) DO UPDATE SET state=max(state,excluded.state);
                """);
        }
        return Rows(t, """
            WITH kinds(kind) AS (VALUES ('Movie'),('Series'))
            SELECT k.kind,count(p.id) denominator,
               count(*) FILTER(WHERE p.state=2 AND ($capped=0 OR k.kind='Movie')) completed,
               count(*) FILTER(WHERE p.state=1 AND ($capped=0 OR k.kind='Movie')) inProgress,
               count(*) FILTER(WHERE p.state=0 AND ($capped=0 OR k.kind='Movie')) notStarted,
               count(*) FILTER(WHERE p.id IS NOT NULL AND k.kind='Series' AND $capped=1) unknown
            FROM kinds k LEFT JOIN mf_cat_profile_status p USING(kind) GROUP BY k.kind ORDER BY k.kind
            """, ("capped", capped));
    }

    private static object Stale(SqliteTransaction t, long until, int days, bool capped)
    {
        long requestedUntil = until;
        using var windows = t.Command("""
            SELECT started,observed_until FROM mf_collection_windows
            WHERE started <= $end AND observed_until >= $minimum ORDER BY started
            """, ("end", until), ("minimum", until - days * Day - 30_000));
        long first = -1, last = -1;
        using (var spans = windows.ExecuteReader())
        {
            while (spans.Read())
            {
                long start = spans.GetInt64(0), stop = spans.GetInt64(1);
                if (start > last) first = start;
                last = Math.Max(last, stop);
            }
        }
        if (last >= 0 && last < until && until - last <= 30_000) until = last;
        long from = until - days * Day;
        using var retained = t.Command("SELECT coalesce(max(deleted_before),0) FROM mf_retention");
        bool reliable = !capped && first >= 0 && first <= from && last >= until
            && Convert.ToInt64(retained.ExecuteScalar()) <= from;
        var rows = reliable ? Rows(t, """
            SELECT i.item itemId,i.title,i.kind,i.added addedUtcMs,max(s.last_seen) lastObservationUtcMs
            FROM mf_cat_current i LEFT JOIN mf_sessions s ON s.item=i.item AND s.started<$until
            WHERE i.kind IN ('Movie','Episode') AND i.added IS NOT NULL AND i.added<=$from
            GROUP BY i.item HAVING max(s.last_seen) IS NULL OR max(s.last_seen)<$from
            ORDER BY lastObservationUtcMs,i.item LIMIT 51
            """, ("from", from), ("until", until)) : [];
        bool hasMore = rows.Count > 50;
        if (hasMore) rows.RemoveAt(50);
        return new { status = reliable ? "available" : "insufficientCoverage", fromUtcMs = from, untilUtcMs = until, unconfirmedTailMs = requestedUntil - until, rows, hasMore };
    }

    private static long Scalar(SqliteTransaction t, string sql)
    {
        using var q = t.Command(sql);
        return Convert.ToInt64(q.ExecuteScalar());
    }
}
