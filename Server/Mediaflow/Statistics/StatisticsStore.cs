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

internal readonly record struct PlaybackPresence(string Transport, string Viewer, string Item);

internal sealed record Observation(string Kind, long At, string Transport, string? PlayKey, Guid Viewer, Guid Item,
    string? Client, string? DeviceType, bool Paused, long? Position, long? Runtime, string? SourceId,
    string? Method, int? Bitrate, string? BitrateSource, string? Video, string? Audio, int? AudioIndex,
    string? TranscodeReasons, bool? ReportedComplete, PlaybackDetails Details,
    Guid? Series, int? Season, int? Episode, int? EpisodeEnd);

internal sealed record PlaybackDetails(string? ClientVersion, int? SourceWidth, int? SourceHeight, int? SourceChannels,
    string? OutputVideo, string? OutputAudio, int? OutputWidth, int? OutputHeight, int? OutputChannels);

public sealed class StatisticsStore
{
    private static readonly string AppendInterval = StatsSql.Read("AppendInterval");
    private static readonly string FindResumedView = StatsSql.Read("FindResumedView");
    private readonly PluginDatabase _db;
    private long _collectionWindow;

    public StatisticsStore(PluginDatabase db)
    {
        _db = db;
        using var connection = db.Open();
        // Publish the repaired intervals, migration marker and replacement
        // import view together. An interrupted upgrade can safely retry.
        using var transaction = connection.BeginTransaction();
        transaction.Execute(StatsSql.Read("StatisticsSchema"));
        transaction.Execute(StatsSql.Read("TracearrBitrateSchema"));
        transaction.Execute(StatsSql.Read("TracearrHistorySchema"));
        transaction.Execute(StatsSql.Read("PlaybackSchema"));
        transaction.Execute("UPDATE mf_sessions SET state='restart' WHERE state IN ('playing','paused','observed')");
        transaction.Commit();
    }

    internal void BreakIntervals()
    {
        using var c = _db.Open();
        c.Execute("UPDATE mf_sessions SET state='writeGap' WHERE state IN ('playing','paused','observed')");
    }

    internal void Record(Observation e, bool extendCoverage)
    {
        using var c = _db.Open();
        using var transaction = c.BeginTransaction();
        // Jellyfin takes the item, play key and pause flag from the request,
        // but the position and source from a PlayState shared by browser tabs.
        // Concurrent reports can refer to an entirely different playing item.
        if (e.Kind is "progress" or "poll" && e.Runtime == null && e.Video == null && e.SourceId != null &&
            e.SourceId != e.Item.ToString("N"))
        {
            using var other = transaction.Command("""
                SELECT 1 FROM mf_sessions WHERE transport=$transport AND viewer=$viewer AND item=$source
                  AND last_seen >= $since LIMIT 1
                """, ("transport", e.Transport), ("viewer", e.Viewer.ToString("N")),
                ("source", e.SourceId), ("since", e.At - 315000));
            if (other.ExecuteScalar() != null)
                e = e with
                {
                    Position = null, SourceId = null, Method = null, Bitrate = null, BitrateSource = null,
                    Video = null, Audio = null, AudioIndex = null, TranscodeReasons = null,
                    Details = new(e.Details.ClientVersion, null, null, null, null, null, null, null, null)
                };
        }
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
        var adoptPoll = false;
        using (var lookup = transaction.Command("""
            SELECT id,play_key,viewer,item,last_seen,state,
              CASE WHEN state='observed' THEN (SELECT source_id FROM mf_events WHERE session=mf_sessions.id ORDER BY id DESC LIMIT 1) END
            FROM mf_sessions
            WHERE transport=$transport AND state IN ('playing','paused','observed')
            """, ("transport", e.Transport)))
        using (var r = lookup.ExecuteReader())
        {
            if (r.Read())
            {
                var same = r.GetString(2) == e.Viewer.ToString("N") && r.GetString(3) == e.Item.ToString("N")
                    && (r.IsDBNull(1) || e.PlayKey == null || r.GetString(1) == e.PlayKey);
                // SessionInfo can be visible just before the start event reaches the queue.
                // Upgrade only a placeholder from this reconciliation period. A busy
                // server can take several seconds to deliver the matching first event.
                adoptPoll = same && e.Kind == "start" && r.GetString(5) == "observed" &&
                    r.IsDBNull(1) && Math.Abs(e.At - r.GetInt64(4)) <= StatisticsCollector.PollSeconds * 1000 &&
                    (r.IsDBNull(6) || e.SourceId == null || string.Equals(r.GetString(6), e.SourceId, StringComparison.OrdinalIgnoreCase));
                if (!adoptPoll && e.At < r.GetInt64(4)) return;
                if (e.Kind == "poll" && same) return;
                if (same && (e.Kind != "start" || adoptPoll || (!r.IsDBNull(1) && e.PlayKey != null))) id = r.GetInt64(0);
            }
        }
        // A paused tab may close while a different item occupies SessionInfo.
        // Close only its exact previous playback. Never open a row for a late
        // Stop, displace the foreground tab or infer watch time in the gap.
        var lateStop = id == null && e.Kind == "stop";
        if (lateStop)
        {
            if (e.PlayKey == null) return;
            using var previous = transaction.Command("""
                SELECT id FROM mf_sessions
                WHERE id=(SELECT max(id) FROM mf_sessions WHERE transport=$transport AND item=$item)
                  AND state IN ('replaced','signalLost') AND last_seen<=$at
                  AND viewer=$viewer AND play_key=$play AND client IS $client AND device_type IS $device
                """, ("transport", e.Transport), ("item", e.Item.ToString("N")), ("at", e.At),
                ("viewer", e.Viewer.ToString("N")), ("play", e.PlayKey), ("client", e.Client), ("device", e.DeviceType));
            if (previous.ExecuteScalar() is not long closed) return;
            id = closed;
        }
        var beginsView = id == null || adoptPoll;
        if (id == null)
        {
            transaction.Execute("UPDATE mf_sessions SET state='replaced' WHERE transport=$key AND state IN ('playing','paused','observed')", ("key", e.Transport));
            using var insert = transaction.Command("""
                INSERT INTO mf_sessions(transport,play_key,viewer,item,client,device_type,started,last_seen,state,source,source_zone)
                VALUES($transport,$play,$viewer,$item,$client,$device,$at,$at,$state,$source,'UTC') RETURNING id
                """, ("transport", e.Transport), ("play", e.PlayKey), ("viewer", e.Viewer.ToString("N")),
                ("item", e.Item.ToString("N")), ("client", e.Client), ("device", e.DeviceType), ("at", e.At),
                ("state", "observed"), ("source", "jellyfin." + e.Kind));
            id = (long)insert.ExecuteScalar()!;
        }
        if (adoptPoll)
            transaction.Execute("UPDATE mf_sessions SET started=$at,source='jellyfin.start' WHERE id=$id",
                ("at", e.At), ("id", id));
        if (beginsView)
        {
            // Start may be the first event or replace a poll-only row. Keep the same
            // resume logic in either case. Existing confirmed views remain unchanged.
            var viewId = id.Value;
            if (e.Kind == "start" && e.Position > 1000 && e.Runtime > e.Position && !string.IsNullOrEmpty(e.SourceId))
            {
                using var previous = transaction.Command(FindResumedView, ("id", id), ("at", e.At), ("transport", e.Transport),
                    ("viewer", e.Viewer.ToString("N")), ("item", e.Item.ToString("N")), ("source", e.SourceId),
                    ("runtime", e.Runtime), ("position", e.Position));
                if (previous.ExecuteScalar() is long resumed) viewId = resumed;
            }
            transaction.Execute("INSERT OR REPLACE INTO mf_playback_views VALUES($id,$view,$series,$season,$episode,$episodeEnd)",
                ("id", id), ("view", viewId), ("series", e.Series?.ToString("N")), ("season", e.Season),
                ("episode", e.Episode), ("episodeEnd", e.EpisodeEnd));
        }
        if (e.Kind == "stop") e = RestoreStopMetadata(transaction, e, id.Value);
        if (!adoptPoll && !lateStop)
            transaction.Execute(AppendInterval, ("id", id), ("at", e.At), ("position", e.Position), ("source", e.SourceId));
        transaction.Execute("""
            INSERT INTO mf_events(session,stamp,kind,paused,position_ms,runtime_ms,source_id,method,bitrate,bitrate_source,
                                  video,audio,audio_index,transcode_reasons)
            VALUES($id,$at,$kind,$paused,$pos,$run,$src,$method,$bps,$bpsSource,$video,$audio,$track,$reasons)
            """, ("id", id), ("at", e.At), ("kind", e.Kind), ("paused", e.Paused), ("pos", e.Position),
            ("run", e.Runtime), ("src", e.SourceId), ("method", e.Method), ("bps", e.Bitrate),
            ("bpsSource", e.BitrateSource), ("video", e.Video), ("audio", e.Audio),
            ("track", e.AudioIndex), ("reasons", e.TranscodeReasons));
        if (e.Kind is "start" or "progress")
            transaction.Execute("""
                INSERT INTO mf_playback_details(event,client_version,source_width,source_height,source_channels,
                    output_video,output_audio,output_width,output_height,output_channels)
                VALUES(last_insert_rowid(),$version,$width,$height,$channels,$video,$audio,$outWidth,$outHeight,$outChannels)
                """, ("version", e.Details.ClientVersion), ("width", e.Details.SourceWidth), ("height", e.Details.SourceHeight),
                ("channels", e.Details.SourceChannels), ("video", e.Details.OutputVideo), ("audio", e.Details.OutputAudio),
                ("outWidth", e.Details.OutputWidth), ("outHeight", e.Details.OutputHeight), ("outChannels", e.Details.OutputChannels));
        var state = e.Kind switch { "stop" => "stopped", "poll" => "observed", _ => e.Paused ? "paused" : "playing" };
        transaction.Execute("""
            UPDATE mf_sessions SET last_seen=$at,state=$state,reported_complete=$completed,play_key=coalesce(play_key,$play) WHERE id=$id
            """, ("at", e.At), ("state", state), ("completed", e.ReportedComplete), ("play", e.PlayKey), ("id", id));
        var window = Interlocked.Read(ref _collectionWindow);
        if (window != 0 && extendCoverage)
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
        // Jellyfin fills an omitted stop MediaSourceId with the main item's ID. If this
        // contradicts the preceding report, the ending edition cannot be identified.
        if (e.SourceId != null && source != null && !string.Equals(e.SourceId, source, StringComparison.OrdinalIgnoreCase))
            return e with { SourceId = null, Runtime = null, Method = null, Video = null, Audio = null,
                AudioIndex = null, Bitrate = null, BitrateSource = null };
        if (e.SourceId != null && source == null) return e;
        return e with
        {
            SourceId = e.SourceId ?? source,
            Method = e.Method ?? (r.IsDBNull(1) ? null : r.GetString(1)),
            Runtime = e.Runtime ?? (r.IsDBNull(2) ? null : r.GetInt64(2))
        };
    }

    internal void Maintain(long now, HashSet<PlaybackPresence> present)
    {
        using var c = _db.Open();
        var stale = new List<long>();
        // A slow client's next report still belongs to this playback. Presence keeps the
        // identity only. AppendInterval marks the entire gap unknown, even across a pause.
        // Jellyfin can retain NowPlayingItem after a player vanishes without sending
        // Stop. Allow for a missed minute heartbeat, but do not keep ghosts indefinitely.
        using (var lookup = c.Command("SELECT id,transport,viewer,item,state,last_seen FROM mf_sessions WHERE state IN ('playing','paused','observed') AND last_seen<$stale", ("stale", now - 30_000)))
        using (var reader = lookup.ExecuteReader())
            while (reader.Read())
                if (!present.Contains(new(reader.GetString(1), reader.GetString(2), reader.GetString(3))) ||
                    (reader.GetString(4) != "paused" && reader.GetInt64(5) < now - 120_000))
                    stale.Add(reader.GetInt64(0));
        if (stale.Count == 0) return;
        using var transaction = c.BeginTransaction();
        foreach (var id in stale)
            transaction.Execute("UPDATE mf_sessions SET state='signalLost' WHERE id=$id AND state IN ('playing','paused','observed') AND last_seen<$stale",
                ("id", id), ("stale", now - 30_000));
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
