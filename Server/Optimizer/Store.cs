using System.Security.Cryptography;
using System.Text.Json;
using MediaBrowser.Common.Configuration;
using MediaBrowser.Controller;
using Microsoft.Data.Sqlite;

namespace Mediaflow.Optimizer;

// Administrators have independent selections, dismissals and reports. Readers only see
// the last committed scan. A cancelled (or interrupted) generation is never published.
public sealed partial class Store
{
    private readonly string connection;
    internal string WorkDirectory { get; }
    public Store(IApplicationPaths paths, IServerApplicationHost host)
    {
        var dir = Path.Combine(paths.DataPath, "mediaflow-optimizer", Guid.Parse(host.SystemId).ToString("N"));
        WorkDirectory = dir;
        Directory.CreateDirectory(dir);
        connection = new SqliteConnectionStringBuilder
        {
            DataSource = Path.Combine(dir, "optimizer.db"), DefaultTimeout = 5, ForeignKeys = true
        }.ToString();
        using var c = Open();
        using var setup = Command(c, """
            PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS settings(owner TEXT PRIMARY KEY, selection TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS scans(owner TEXT NOT NULL, run TEXT PRIMARY KEY, scope TEXT NOT NULL,
                finished TEXT, scanned INTEGER NOT NULL DEFAULT 0, reused INTEGER NOT NULL DEFAULT 0,
                skipped INTEGER NOT NULL DEFAULT 0, issues INTEGER NOT NULL DEFAULT 0);
            CREATE INDEX IF NOT EXISTS scans_owner ON scans(owner,finished);
            CREATE TABLE IF NOT EXISTS run_details(run TEXT PRIMARY KEY REFERENCES scans(run) ON DELETE CASCADE,
                started TEXT NOT NULL, titles INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS rows(run TEXT NOT NULL REFERENCES scans(run) ON DELETE CASCADE,
                id TEXT NOT NULL, item TEXT NOT NULL, inventory INTEGER NOT NULL, payload TEXT NOT NULL,
                PRIMARY KEY(run,id));
            CREATE INDEX IF NOT EXISTS rows_page ON rows(run,inventory);
            CREATE TABLE IF NOT EXISTS decisions(owner TEXT NOT NULL, id TEXT NOT NULL, PRIMARY KEY(owner,id));
            CREATE TABLE IF NOT EXISTS probes(owner TEXT NOT NULL, stamp TEXT NOT NULL, run TEXT NOT NULL,
                result TEXT NOT NULL, PRIMARY KEY(owner,stamp));
            CREATE TABLE IF NOT EXISTS trailer_storage(id INTEGER PRIMARY KEY CHECK(id=1), settings TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS trailer_defaults(id INTEGER PRIMARY KEY CHECK(id=1), profile TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS trailer_jobs(id TEXT PRIMARY KEY, owner TEXT NOT NULL, target TEXT NOT NULL,
                state TEXT NOT NULL, data TEXT NOT NULL);
            DROP INDEX IF EXISTS trailer_target;
            CREATE INDEX IF NOT EXISTS trailer_skipped ON trailer_jobs(owner) WHERE state='skipped';
            CREATE UNIQUE INDEX IF NOT EXISTS trailer_target_v2 ON trailer_jobs(target)
                WHERE state NOT IN ('failed','cancelled','skipped','restored','discarded','finished');
            UPDATE trailer_jobs SET state='interrupted' WHERE state='encoding';
            CREATE TABLE IF NOT EXISTS trailer_batches(id TEXT PRIMARY KEY, owner TEXT NOT NULL, scope TEXT NOT NULL,
                rules TEXT NOT NULL, created TEXT NOT NULL, paused INTEGER NOT NULL DEFAULT 0, note TEXT);
            CREATE TABLE IF NOT EXISTS trailer_queue(id TEXT PRIMARY KEY, batch TEXT NOT NULL REFERENCES trailer_batches(id),
                item TEXT NOT NULL, state TEXT NOT NULL, data TEXT NOT NULL, note TEXT);
            CREATE UNIQUE INDEX IF NOT EXISTS trailer_pending ON trailer_queue(item) WHERE state IN ('waiting','running');
            CREATE INDEX IF NOT EXISTS trailer_progress ON trailer_queue(batch,state);
            UPDATE trailer_batches SET rules=json_remove(rules,'$.AllowPlayback')
                WHERE json_extract(rules,'$.AllowPlayback')=1;
            UPDATE trailer_queue SET state=CASE
                WHEN EXISTS(SELECT 1 FROM trailer_jobs j WHERE j.id=trailer_queue.id AND j.state='review') THEN 'review'
                WHEN EXISTS(SELECT 1 FROM trailer_jobs j WHERE j.id=trailer_queue.id AND j.state='skipped') THEN 'skipped'
                WHEN EXISTS(SELECT 1 FROM trailer_jobs j WHERE j.id=trailer_queue.id AND j.state IN ('ready','applied','finished','restored','discarded')) THEN 'done'
                WHEN EXISTS(SELECT 1 FROM trailer_jobs j WHERE j.id=trailer_queue.id AND j.state='interrupted') THEN 'failed'
                ELSE 'waiting' END WHERE state='running';
            DELETE FROM scans WHERE finished IS NULL;
            """);
        setup.ExecuteNonQuery();
    }

    internal static string Hash(object value) =>
        Convert.ToHexString(SHA256.HashData(JsonSerializer.SerializeToUtf8Bytes(value))).ToLowerInvariant();

    internal SqliteConnection Open()
    {
        var c = new SqliteConnection(connection);
        c.Open();
        return c;
    }

    private static SqliteCommand Command(SqliteConnection c, string sql,
        SqliteTransaction? tx = null, params (string Key, object Value)[] values)
    {
        var cmd = c.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = sql;
        foreach (var (key, value) in values) cmd.Parameters.AddWithValue("$" + key, value);
        return cmd;
    }

    internal LibrarySelection Selection(string owner)
    {
        using var c = Open();
        using var cmd = Command(c, "SELECT selection FROM settings WHERE owner=$owner", null, ("owner", owner));
        return cmd.ExecuteScalar() is string json
            ? JsonSerializer.Deserialize<LibrarySelection>(json)!
            : new([], ["rus", "eng"]);
    }

    internal void Configure(string owner, LibrarySelection selection)
    {
        using var c = Open();
        using var cmd = Command(c, """
            INSERT OR REPLACE INTO settings VALUES($owner,$settings);
            """, null, ("owner", owner), ("settings", JsonSerializer.Serialize(selection)));
        cmd.ExecuteNonQuery();
    }

    internal Snapshot Last(string owner, string scope)
    {
        using var c = Open();
        using var cmd = Command(c, """
            SELECT run,finished,scanned,reused,skipped,issues,titles,started FROM scans LEFT JOIN run_details USING(run)
            WHERE owner=$owner AND scope=$scope AND finished IS NOT NULL ORDER BY finished DESC LIMIT 1
            """, null, ("owner", owner), ("scope", scope));
        using var r = cmd.ExecuteReader();
        return r.Read() ? SnapshotAt(r, scope) : new("", scope, null, 0, 0, 0, 0);
    }

    private static Snapshot SnapshotAt(SqliteDataReader r, string scope) =>
        new(r.GetString(0), scope, DateTimeOffset.Parse(r.GetString(1), System.Globalization.CultureInfo.InvariantCulture),
            r.GetInt32(2), r.GetInt32(3), r.GetInt32(4), r.GetInt32(5),
            r.IsDBNull(6) ? null : r.GetInt32(6),
            r.IsDBNull(7) ? null : DateTimeOffset.Parse(r.GetString(7), System.Globalization.CultureInfo.InvariantCulture));

    internal List<Snapshot> History(string owner, string scope)
    {
        using var c = Open();
        using var cmd = Command(c, """
            SELECT run,finished,scanned,reused,skipped,issues,titles,started FROM scans LEFT JOIN run_details USING(run)
            WHERE owner=$owner AND scope=$scope AND finished IS NOT NULL ORDER BY finished DESC LIMIT 20
            """, null, ("owner", owner), ("scope", scope));
        using var r = cmd.ExecuteReader();
        var rows = new List<Snapshot>();
        while (r.Read()) rows.Add(SnapshotAt(r, scope));
        return rows;
    }

    internal static void Begin(SqliteConnection c, Session job, string scope)
    {
        using var cmd = Command(c, "INSERT INTO scans(owner,run,scope) VALUES($o,$r,$s)", null,
            ("o", job.Owner), ("r", job.RunId), ("s", scope));
        cmd.ExecuteNonQuery();
    }

    internal static AnalysisResult? Cached(SqliteConnection c, string owner, string stamp)
    {
        using var cmd = Command(c, "SELECT result FROM probes WHERE owner=$o AND stamp=$s", null,
            ("o", owner), ("s", stamp));
        return cmd.ExecuteScalar() is string json ? JsonSerializer.Deserialize<AnalysisResult>(json) : null;
    }

    internal static void Add(SqliteConnection c, Session job, string stamp, string cacheKey, string subject, Asset a, AnalysisResult report)
    {
        using var tx = c.BeginTransaction();
        if (report.Findings.All(f => f.Category != "probe"))
        {
            using var cache = Command(c, """
                INSERT INTO probes VALUES($o,$s,$r,$j)
                ON CONFLICT(owner,stamp) DO UPDATE SET run=excluded.run, result=excluded.result
                """, tx, ("o", job.Owner), ("s", cacheKey), ("r", job.RunId), ("j", JsonSerializer.Serialize(report)));
            cache.ExecuteNonQuery();
        }
        else
        {
            // A failed fresh probe invalidates a previous success for the same fingerprint.
            using var remove = Command(c, "DELETE FROM probes WHERE owner=$o AND stamp=$s", tx,
                ("o", job.Owner), ("s", cacheKey));
            remove.ExecuteNonQuery();
        }

        string name = Path.GetFileName(Path.TrimEndingDirectorySeparator(a.Path));
        var inventory = new Advice("inventory", a.Kind == "trailer" ? "Локальный трейлер" : "Сведения о файле",
            report.Summary ?? "Информация о потоках недоступна.", "high");
        var added = 0;
        foreach (var advice in report.Findings.Prepend(inventory))
        {
            string id = Hash(new { stamp, advice.Category, advice.Message });
            var row = new Finding(id, a.ItemId, a.Title, a.Library, a.Kind, name, a.SizeBytes, report.Container,
                report.VideoCodec, report.Width, report.Height, advice.Category, advice.Message, advice.Detail, advice.Confidence,
                Media: advice.Category == "inventory" ? report.Media : null,
                Dubbing: advice.Category is "inventory" or "tracks" ? report.Dubbing : null);
            using var insert = Command(c, "INSERT OR IGNORE INTO rows VALUES($run,$id,$item,$inv,$payload)", tx,
                ("run", job.RunId), ("id", id), ("item", subject), ("inv", advice.Category == "inventory"),
                ("payload", JsonSerializer.Serialize(row)));
            if (insert.ExecuteNonQuery() > 0 && advice.Category != "inventory") added++;
        }
        tx.Commit();
        job.IssueCount += added;
    }

    internal static void Finish(SqliteConnection c, Session job)
    {
        using var tx = c.BeginTransaction();
        using var cmd = Command(c, """
            UPDATE scans SET finished=$now,scanned=$n,reused=$reused,skipped=$skipped,
              issues=(SELECT count(*) FROM rows WHERE run=$r AND inventory=0) WHERE run=$r;
            INSERT INTO run_details(run,started,titles) VALUES($r,$start,$titles);
            -- A partial scan must not discard the latest full report (and vice versa).
            DELETE FROM rows WHERE run IN (SELECT run FROM scans WHERE owner=$o AND run<>$r
              AND scope=(SELECT scope FROM scans WHERE run=$r));
            DELETE FROM scans WHERE owner=$o AND run NOT IN
              (SELECT run FROM scans WHERE owner=$o ORDER BY finished DESC LIMIT 20);
            DELETE FROM probes WHERE owner=$o AND run NOT IN (SELECT run FROM scans WHERE owner=$o);
            """, tx, ("now", DateTimeOffset.UtcNow.ToString("O")), ("n", job.Scanned), ("reused", job.Reused),
            ("skipped", job.Skipped), ("o", job.Owner), ("r", job.RunId),
            ("start", job.StartedUtc.ToString("O")), ("titles", job.ProcessedTitles));
        cmd.ExecuteNonQuery();
        job.Cancellation.Token.ThrowIfCancellationRequested();
        tx.Commit();
    }

    internal static void Abort(SqliteConnection c, Session job)
    {
        using var cmd = Command(c, "DELETE FROM scans WHERE run=$r AND finished IS NULL", null, ("r", job.RunId));
        cmd.ExecuteNonQuery();
    }

    internal (int Total, List<(string Subject, Finding Row)> Rows, Dictionary<string, int>? Counts) Page(string owner, string run,
        string? id, bool inventory, bool dismissed, int offset, int limit, string? category = null, string? dubbing = null,
        bool trailersOnly = false)
    {
        using var c = Open();
        using var tx = c.BeginTransaction(deferred: true);
        var query = """
             FROM rows r LEFT JOIN decisions d ON d.id=r.id AND d.owner=$o
             WHERE r.run=$r AND r.inventory=$inv AND
             (($id='' AND (d.id IS NOT NULL)=$dis) OR r.id=$id)
            """;
        (string, object)[] args = [("o", owner), ("r", run), ("inv", inventory), ("id", id ?? ""), ("dis", dismissed)];
        // The serialized properties are PascalCase in SQLite, including pre-0.1.4 reports.
        // Filter before LIMIT so the page size, total and category counts stay consistent.
        Dictionary<string, int>? counts = null;
        int total;
        if (!inventory && id == null)
        {
            counts = new();
            using var groups = Command(c, "SELECT json_extract(r.payload,'$.Category'),count(*) " + query + " GROUP BY 1", tx, args);
            using var entries = groups.ExecuteReader();
            while (entries.Read()) counts[entries.GetString(0)] = entries.GetInt32(1);
            total = category == null ? counts.Values.Sum() : counts.GetValueOrDefault(category);
            if (category != null)
            {
                query += " AND json_extract(r.payload,'$.Category')=$category";
                args = [.. args, ("category", category)];
            }
        }
        else
        {
            if (trailersOnly) query += " AND json_extract(r.payload,'$.Kind')='trailer'";
            if (dubbing != null)
            {
                query += " AND COALESCE(json_extract(r.payload,'$.Dubbing.State'),'unknown') IN ($dub,$also)";
                args = [.. args, ("dub", dubbing), ("also", dubbing == "present" ? "later" : dubbing)];
            }
            using var count = Command(c, "SELECT count(*) " + query, tx, args);
            total = Convert.ToInt32(count.ExecuteScalar());
        }
        using var cmd = Command(c, "SELECT r.item,r.payload,d.id IS NOT NULL " + query +
            " ORDER BY r.rowid LIMIT $limit OFFSET $offset", tx, [.. args, ("limit", limit), ("offset", offset)]);
        using var reader = cmd.ExecuteReader();
        var rows = new List<(string, Finding)>();
        while (reader.Read())
            rows.Add((reader.GetString(0), JsonSerializer.Deserialize<Finding>(reader.GetString(1))!
                with { Dismissed = reader.GetBoolean(2) }));
        return (total, rows, counts);
    }

    internal bool Decide(string owner, string run, string id, bool dismiss)
    {
        using var c = Open();
        using var tx = c.BeginTransaction();
        using var check = Command(c, "SELECT 1 FROM rows WHERE run=$r AND id=$id AND inventory=0", tx,
            ("r", run), ("id", id));
        if (check.ExecuteScalar() is null) return false;
        using var cmd = Command(c, dismiss ? "INSERT OR IGNORE INTO decisions VALUES($o,$id)"
            : "DELETE FROM decisions WHERE owner=$o AND id=$id", tx, ("o", owner), ("id", id));
        cmd.ExecuteNonQuery();
        tx.Commit();
        return true;
    }
}
