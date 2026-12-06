using Microsoft.Data.Sqlite;

namespace Mediaflow.Plugin.Statistics;

internal static class StatsSql
{
    internal static string Read(string name)
    {
        var assembly = typeof(StatsSql).Assembly;
        var resource = assembly.GetManifestResourceNames().Single(x => x.EndsWith("." + name + ".sql", StringComparison.Ordinal));
        using var stream = assembly.GetManifestResourceStream(resource)!;
        using var reader = new StreamReader(stream);
        return reader.ReadToEnd();
    }

    internal static SqliteCommand Command(this SqliteConnection connection, string sql, params (string Key, object? Value)[] parameters)
    {
        var command = connection.CreateCommand();
        command.CommandText = sql;
        foreach (var (key, value) in parameters)
            command.Parameters.AddWithValue("$" + key, value ?? DBNull.Value);
        return command;
    }

    internal static SqliteCommand Command(this SqliteTransaction transaction, string sql, params (string, object?)[] args)
    {
        var command = transaction.Connection!.Command(sql, args);
        command.Transaction = transaction;
        return command;
    }

    internal static void Execute(this SqliteTransaction t, string sql, params (string, object?)[] args)
    {
        using var command = t.Command(sql, args);
        command.ExecuteNonQuery();
    }

    internal static void Execute(this SqliteConnection c, string sql, params (string, object?)[] args)
    {
        using var command = c.Command(sql, args);
        command.ExecuteNonQuery();
    }
}

internal sealed record Observation(string Kind, long At, string Transport, string? PlayKey, Guid Viewer, Guid Item,
    string? Client, string? DeviceType, bool Paused, long? Position, long? Runtime, string? SourceId,
    string? Method, int? Bitrate, string? BitrateSource, string? Video, string? Audio, int? AudioIndex,
    string? TranscodeReasons, bool? ReportedComplete);

public sealed class StatisticsStore
{
    private static readonly string AppendInterval = StatsSql.Read("AppendInterval");
    private readonly PluginDatabase _db;
    private long _collectionWindow;

    public StatisticsStore(PluginDatabase db)
    {
        _db = db;
        using var connection = db.Open();
        connection.Execute(StatsSql.Read("StatisticsSchema"));
        connection.Execute("UPDATE mf_sessions SET state='restart' WHERE state IN ('playing','paused','observed')");
    }

    internal void Record(Observation e, bool resetAfterFailure)
    {
        using var c = _db.Open();
        using var transaction = c.BeginTransaction();
        if (resetAfterFailure)
            transaction.Execute("UPDATE mf_sessions SET state='writeGap' WHERE state IN ('playing','paused','observed')");
        if (e.Kind == "poll")
        {
            using var last = transaction.Command("SELECT max(last_seen) FROM mf_sessions WHERE transport=$transport",
                ("transport", e.Transport));
            if (last.ExecuteScalar() is long t && t >= e.At)
            {
                transaction.Commit();
                return;
            }
        }
        long? id = null;
        using (var lookup = transaction.Command("""
            SELECT id,play_key,viewer,item,last_seen,state FROM mf_sessions
            WHERE transport=$transport AND state IN ('playing','paused','observed')
            """, ("transport", e.Transport)))
        using (var r = lookup.ExecuteReader())
        {
            if (r.Read())
            {
                if (e.At < r.GetInt64(4)) return;
                var same = r.GetString(2) == e.Viewer.ToString("N") && r.GetString(3) == e.Item.ToString("N")
                    && (r.IsDBNull(1) || e.PlayKey == null || r.GetString(1) == e.PlayKey);
                if (e.Kind == "poll" && same) return;
                if (same && (e.Kind != "start" || (!r.IsDBNull(1) && e.PlayKey != null))) id = r.GetInt64(0);
            }
        }
        if (id == null)
        {
            // A late stop may follow a timeout or refer to the item replaced on this transport.
            // It has no matching open interval and must not create another history row.
            if (e.Kind == "stop")
            {
                transaction.Commit();
                return;
            }
            transaction.Execute("UPDATE mf_sessions SET state='replaced' WHERE transport=$key AND state IN ('playing','paused','observed')", ("key", e.Transport));
            using var insert = transaction.Command("""
                INSERT INTO mf_sessions(transport,play_key,viewer,item,client,device_type,started,last_seen,state,source,source_zone)
                VALUES($transport,$play,$viewer,$item,$client,$device,$at,$at,$state,$source,'UTC') RETURNING id
                """, ("transport", e.Transport), ("play", e.PlayKey), ("viewer", e.Viewer.ToString("N")),
                ("item", e.Item.ToString("N")), ("client", e.Client), ("device", e.DeviceType), ("at", e.At),
                ("state", "observed"), ("source", "jellyfin." + e.Kind));
            id = (long)insert.ExecuteScalar()!;
        }
        if (e.Kind == "stop") e = RestoreStopMetadata(transaction, e, id.Value);
        transaction.Execute(AppendInterval, ("id", id), ("at", e.At), ("position", e.Position), ("source", e.SourceId));
        transaction.Execute("""
            INSERT INTO mf_events(session,stamp,kind,paused,position_ms,runtime_ms,source_id,method,bitrate,bitrate_source,
                                  video,audio,audio_index,transcode_reasons)
            VALUES($id,$at,$kind,$paused,$pos,$run,$src,$method,$bps,$bpsSource,$video,$audio,$track,$reasons)
            """, ("id", id), ("at", e.At), ("kind", e.Kind), ("paused", e.Paused), ("pos", e.Position),
            ("run", e.Runtime), ("src", e.SourceId), ("method", e.Method), ("bps", e.Bitrate),
            ("bpsSource", e.BitrateSource), ("video", e.Video), ("audio", e.Audio),
            ("track", e.AudioIndex), ("reasons", e.TranscodeReasons));
        var state = e.Kind switch { "stop" => "stopped", "poll" => "observed", _ => e.Paused ? "paused" : "playing" };
        transaction.Execute("""
            UPDATE mf_sessions SET last_seen=$at,state=$state,reported_complete=$completed,play_key=coalesce(play_key,$play) WHERE id=$id
            """, ("at", e.At), ("state", state), ("completed", e.ReportedComplete), ("play", e.PlayKey), ("id", id));
        var window = Interlocked.Read(ref _collectionWindow);
        if (window != 0 && !resetAfterFailure)
            transaction.Execute("UPDATE mf_collection_windows SET observed_until=max(observed_until,$now) WHERE started=$start",
                ("now", e.At), ("start", window));
        transaction.Commit();
    }

    private static Observation RestoreStopMetadata(SqliteTransaction t, Observation e, long session)
    {
        using var select = t.Command("""
            SELECT source_id,method,runtime_ms FROM mf_events
            WHERE session=$session ORDER BY id DESC LIMIT 1
            """, ("session", session));
        using var r = select.ExecuteReader();
        if (!r.Read()) return e;
        var source = r.IsDBNull(0) ? null : r.GetString(0);
        if (e.SourceId != null && !string.Equals(e.SourceId, source, StringComparison.OrdinalIgnoreCase)) return e;
        return e with
        {
            SourceId = e.SourceId ?? source,
            Method = e.Method ?? (r.IsDBNull(1) ? null : r.GetString(1)),
            Runtime = e.Runtime ?? (r.IsDBNull(2) ? null : r.GetInt64(2))
        };
    }

    internal void Maintain(long now, HashSet<string> present)
    {
        var cutoff = now - (long)TimeSpan.FromDays(90).TotalMilliseconds;
        using var c = _db.Open();
        using var transaction = c.BeginTransaction();
        var stale = new List<string>();
        using (var lookup = transaction.Command("SELECT transport,state FROM mf_sessions WHERE state IN ('playing','paused','observed') AND last_seen<$stale", ("stale", now - 30_000)))
        using (var reader = lookup.ExecuteReader())
            while (reader.Read())
                if (reader.GetString(1) != "paused" || !present.Contains(reader.GetString(0)))
                    stale.Add(reader.GetString(0));
        foreach (var key in stale)
            transaction.Execute("UPDATE mf_sessions SET state='signalLost' WHERE transport=$key AND state IN ('playing','paused','observed') AND last_seen<$stale",
                ("key", key), ("stale", now - 30_000));
        transaction.Execute("DELETE FROM mf_sessions WHERE last_seen<$before", ("before", cutoff));
        transaction.Execute("DELETE FROM mf_downloads WHERE stamp<$before", ("before", cutoff));
        transaction.Execute("DELETE FROM mf_snapshots WHERE id<$before", ("before", cutoff));
        transaction.Execute("""
            INSERT INTO mf_retention VALUES(1,$cutoff)
            ON CONFLICT(id) DO UPDATE SET deleted_before=max(deleted_before,excluded.deleted_before)
            """, ("cutoff", cutoff));
        transaction.Commit();
    }

    // Called only by the collector's maintenance loop. A write failure ends the previous
    // known-good window; the gap to the first healthy checkpoint is visible to the client.
    internal void Checkpoint(long now, long failureStarted)
    {
        using var c = _db.Open();
        using var transaction = c.BeginTransaction();
        var window = Interlocked.Read(ref _collectionWindow);
        if (window == 0 || failureStarted > 0)
        {
            if (window != 0)
                transaction.Execute("UPDATE mf_collection_windows SET observed_until=max(started,min(observed_until,$failed)) WHERE started=$start",
                    ("failed", failureStarted), ("start", window));
            // Handle an immediate restart without merging two collection windows.
            using var next = transaction.Command("SELECT max($now,coalesce(max(started)+1,$now)) FROM mf_collection_windows",
                ("now", now));
            window = (long)next.ExecuteScalar()!;
            transaction.Execute("INSERT INTO mf_collection_windows VALUES($start,$start)", ("start", window));
        }
        else
        {
            transaction.Execute("UPDATE mf_collection_windows SET observed_until=max(observed_until,$now) WHERE started=$start",
                ("now", now), ("start", window));
        }
        transaction.Commit();
        Interlocked.Exchange(ref _collectionWindow, window);
    }

    internal void Download(long id, long at, Guid viewer, Guid item)
    {
        using var c = _db.Open();
        c.Execute("INSERT OR IGNORE INTO mf_downloads VALUES($id,$at,$user,$item)",
            ("id", id), ("at", at), ("user", viewer.ToString("N")), ("item", item.ToString("N")));
    }
}
