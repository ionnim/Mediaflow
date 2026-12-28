using System.Text.Json;

namespace Mediaflow.Optimizer;

internal sealed record TrailerJob(string Id, string Owner, string Subject, string Item, string Target, string FileName, string Title,
    TrailerChoice Choice, DateTimeOffset Created, string Original, long Size, string State = "encoding",
    string? Result = null, long? ResultSize = null, string? Error = null, QualityScore? Score = null, string? SmartKey = null, SavingsPlan? Budget = null,
    SmartAttempt? Attempt = null, TrailerReview? Review = null, bool ReducedLoad = false,
    string? CopyDirectory = null, FrameSet? Comparison = null)
{
    internal string? FinishToken() => State == "applied" && Result != null
        ? Store.Hash(new { action = "finish", Id, Owner, Original, Result, Target })
        : null;

    internal string? ReviewToken() => State == "review" && Review != null && Result != null
        ? Store.Hash(new { Id, Original, Result, ResultSize, Review, Score, Attempt, SmartKey })
        : null;
}

public sealed partial class Store
{
    internal TrailerProfile Defaults(TrailerProfile? update = null)
    {
        using var c = Open();
        if (update != null)
        {
            using var save = Command(c, "INSERT OR REPLACE INTO trailer_defaults VALUES(1,$p)", null,
                ("p", JsonSerializer.Serialize(update)));
            save.ExecuteNonQuery();
            return update;
        }
        using var read = Command(c, "SELECT profile FROM trailer_defaults WHERE id=1");
        return read.ExecuteScalar() is string json ? JsonSerializer.Deserialize<TrailerProfile>(json)!
            : new("h264", "optimal", "cpu");
    }

    internal void SaveTrailer(TrailerJob job)
    {
        using var c = Open();
        using var tx = c.BeginTransaction();
        using var save = Command(c, """
            INSERT INTO trailer_jobs VALUES($i,$o,$t,$s,$j)
            ON CONFLICT(id) DO UPDATE SET data=$j,state=$s WHERE owner=$o AND target=$t;
            """, tx, ("i", job.Id), ("o", job.Owner), ("t", job.Target), ("s", job.State),
            ("j", JsonSerializer.Serialize(job)));
        if (save.ExecuteNonQuery() != 1) throw new InvalidOperationException();
        if (job.Review != null && job.State is "applied" or "discarded")
        {
            using var resolve = Command(c, "UPDATE trailer_queue SET state=$s WHERE id=$i AND state='review'",
                tx, ("s", job.State == "applied" ? "done" : "skipped"), ("i", job.Id));
            resolve.ExecuteNonQuery();
        }
        tx.Commit();
    }

    internal HashSet<string> SkippedPlans(string owner)
    {
        using var c = Open();
        using var cmd = Command(c, """
            SELECT json_extract(data,'$.SmartKey') FROM trailer_jobs WHERE owner=$o
            AND state='discarded' AND json_extract(data,'$.Review') IS NOT NULL
            """,
            null, ("o",owner));
        using var reader = cmd.ExecuteReader();
        var result = new HashSet<string>();
        while (reader.Read()) if (!reader.IsDBNull(0)) result.Add(reader.GetString(0));
        return result;
    }

    internal bool Reserved(string target)
    {
        using var c = Open();
        using var read = Command(c, """
            SELECT 1 FROM trailer_jobs WHERE target=$t AND state NOT IN ('failed','cancelled','skipped','restored','discarded','finished')
            """, null, ("t", target));
        return read.ExecuteScalar() != null;
    }

    internal List<TrailerJob> TrailerJobs(string owner, string? id = null, int offset = 0)
    {
        using var c = Open();
        // Keep every pending copy and backup reachable, even after many subsequent jobs.
        using var read = Command(c, """
            SELECT state,data FROM trailer_jobs WHERE owner=$o AND ($i='' OR id=$i)
              AND ($i<>'' OR state NOT IN ('failed','cancelled','skipped','restored','discarded','finished') OR rowid IN
                (SELECT rowid FROM trailer_jobs WHERE owner=$o ORDER BY rowid DESC LIMIT 8))
            ORDER BY rowid DESC LIMIT 13 OFFSET $start
            """, null, ("o", owner), ("i", id ?? ""), ("start",offset));
        using var rows = read.ExecuteReader();
        var result = new List<TrailerJob>();
        while (rows.Read())
            result.Add(JsonSerializer.Deserialize<TrailerJob>(rows.GetString(1))! with { State = rows.GetString(0) });
        return result;
    }
}
