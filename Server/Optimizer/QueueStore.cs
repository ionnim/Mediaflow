using System.Text.Json;

namespace Mediaflow.Optimizer;

internal sealed record QueuedClip(string Id, string Subject, string Item, string InventoryId, string FileName,
    string Title, string TrackHash, string? CopyDirectory = null);
internal sealed record QueueWork(string Owner, string Scope, string Batch, TrailerRules Rules, QueuedClip Clip);
internal sealed record BatchStatus(string Id, string Scope, string Created, bool Paused, string? Note, TrailerRules Rules,
    int Waiting, int Running, int Done, int Failed, int Cancelled, int Skipped, int Review, long PotentialBytes, long SavedBytes);

public sealed partial class Store
{
    internal HashSet<string> ReservedItems()
    {
        using var c = Open();
        using var cmd = Command(c, """
            SELECT item FROM trailer_queue WHERE state IN ('waiting','running') UNION
            SELECT json_extract(data,'$.Item') FROM trailer_jobs WHERE state NOT IN ('failed','cancelled','skipped','restored','discarded','finished')
            """);
        using var rows = cmd.ExecuteReader();
        var result = new HashSet<string>();
        while (rows.Read()) result.Add(rows.GetString(0));
        return result;
    }

    internal string Enqueue(string owner, string scope, TrailerRules rules, List<QueuedClip> clips, CancellationToken token)
    {
        using var c = Open();
        using var tx = c.BeginTransaction();
        var batch = Guid.NewGuid().ToString("N");
        using var insert = Command(c, """
            INSERT INTO trailer_batches(id,owner,scope,rules,created) VALUES($b,$o,$s,$r,$t)
            """, tx, ("b",batch), ("o",owner), ("s",scope), ("r",JsonSerializer.Serialize(rules)),
            ("t",DateTimeOffset.UtcNow.ToString("O")));
        insert.ExecuteNonQuery();
        using var add = Command(c, """
            INSERT INTO trailer_queue(id,batch,item,state,data) VALUES($i,$b,$item,'waiting',$d)
            """, tx, ("i",""), ("b",batch), ("item",""), ("d",""));
        foreach (var clip in clips)
        {
            token.ThrowIfCancellationRequested();
            add.Parameters["$i"].Value = clip.Id;
            add.Parameters["$item"].Value = clip.Item;
            add.Parameters["$d"].Value = JsonSerializer.Serialize(clip);
            add.ExecuteNonQuery();
        }
        tx.Commit();
        return batch;
    }

    internal List<BatchStatus> Batches(string owner)
    {
        using var c = Open();
        using var cmd = Command(c, """
            SELECT b.id,b.scope,b.created,b.paused,b.note,b.rules,
              sum(q.state='waiting'),sum(q.state='running'),sum(q.state='done'),sum(q.state='failed'),sum(q.state='cancelled'),sum(q.state='skipped'),
              sum(q.state='review'),
              sum(CASE WHEN j.state IN ('ready','applied') THEN json_extract(j.data,'$.Size')-json_extract(j.data,'$.ResultSize') ELSE 0 END),
              sum(CASE WHEN j.state='finished' THEN json_extract(j.data,'$.Size')-json_extract(j.data,'$.ResultSize') ELSE 0 END)
            FROM trailer_batches b JOIN trailer_queue q ON b.id=q.batch LEFT JOIN trailer_jobs j ON j.id=q.id
            WHERE b.owner=$o AND (b.rowid IN (SELECT rowid FROM trailer_batches WHERE owner=$o ORDER BY rowid DESC LIMIT 6)
              OR EXISTS(SELECT 1 FROM trailer_queue p WHERE p.batch=b.id AND p.state IN ('waiting','running','review')))
            GROUP BY b.id ORDER BY b.rowid DESC
            """, null, ("o",owner));
        using var r = cmd.ExecuteReader();
        var result = new List<BatchStatus>();
        while (r.Read())
            result.Add(new(r.GetString(0),r.GetString(1),r.GetString(2),r.GetBoolean(3),r.IsDBNull(4) ? null : r.GetString(4),
                JsonSerializer.Deserialize<TrailerRules>(r.GetString(5))!,r.GetInt32(6),r.GetInt32(7),r.GetInt32(8),r.GetInt32(9),r.GetInt32(10),
                r.GetInt32(11),r.GetInt32(12),r.GetInt64(13),r.GetInt64(14)));
        return result;
    }

    internal List<(QueuedClip Clip, string State, string? Note, TrailerJob? Job)> QueuePage(string owner, string batch, int offset, bool reviewOnly)
    {
        using var c = Open();
        using var cmd = Command(c, """
            SELECT q.data,q.state,q.note,j.data FROM trailer_queue q JOIN trailer_batches b ON b.id=q.batch
            LEFT JOIN trailer_jobs j ON j.id=q.id AND j.owner=b.owner AND q.state IN ('review','done') AND j.state IN ('review','ready')
            WHERE b.owner=$o AND q.batch=$b AND ($only=0 OR q.state='review') ORDER BY q.rowid LIMIT 20 OFFSET $offset
            """, null, ("o",owner), ("b",batch), ("offset",offset), ("only",reviewOnly ? 1 : 0));
        using var reader = cmd.ExecuteReader();
        var result = new List<(QueuedClip, string, string?, TrailerJob?)>();
        while (reader.Read()) result.Add((JsonSerializer.Deserialize<QueuedClip>(reader.GetString(0))!,
            reader.GetString(1), reader.IsDBNull(2) ? null : reader.GetString(2),
            reader.IsDBNull(3) ? null : JsonSerializer.Deserialize<TrailerJob>(reader.GetString(3))));
        return result;
    }

    // Only the hosted queue worker can claim a row. Its caller holds the service gate.
    internal QueueWork? Claim(bool playing)
    {
        using var c = Open();
        using var tx = c.BeginTransaction();
        using var cmd = Command(c, """
            SELECT b.owner,b.scope,b.id,b.rules,q.data FROM trailer_queue q JOIN trailer_batches b ON b.id=q.batch
            WHERE q.state='waiting' AND b.paused=0 AND ($playing=0 OR json_extract(b.rules,'$.AllowPlayback')=1)
            ORDER BY q.rowid LIMIT 1
            """, tx, ("playing",playing ? 1 : 0));
        QueueWork work;
        using (var row = cmd.ExecuteReader())
        {
            if (!row.Read()) return null;
            work = new(row.GetString(0),row.GetString(1),row.GetString(2),
                JsonSerializer.Deserialize<TrailerRules>(row.GetString(3))!, JsonSerializer.Deserialize<QueuedClip>(row.GetString(4))!);
        }
        using var mark = Command(c, "UPDATE trailer_queue SET state='running',note=NULL WHERE id=$i", tx, ("i",work.Clip.Id));
        mark.ExecuteNonQuery();
        tx.Commit();
        return work;
    }

    internal void UpdateQueue(QueueWork work, string state, string? note, string? pause = null)
    {
        using var c = Open();
        using var tx = c.BeginTransaction();
        using var cmd = Command(c, "UPDATE trailer_queue SET state=$s,note=$n WHERE id=$i AND state='running'", tx,
            ("s",state), ("n",(object?)note ?? DBNull.Value), ("i",work.Clip.Id));
        cmd.ExecuteNonQuery();
        if (state == "waiting")
        {
            using var reset = Command(c, "DELETE FROM trailer_jobs WHERE id=$i AND state IN ('cancelled','failed')", tx, ("i",work.Clip.Id));
            reset.ExecuteNonQuery();
        }
        if (pause != null)
        {
            using var block = Command(c, "UPDATE trailer_batches SET paused=1,note=$n,rules=json_remove(rules,'$.AllowPlayback') WHERE id=$b", tx,
                ("n",pause), ("b",work.Batch));
            block.ExecuteNonQuery();
        }
        tx.Commit();
    }

    internal bool ChangeQueue(string owner, QueueAction action, string scope)
    {
        string sql = action.Action switch
        {
            "pause" => "UPDATE trailer_batches SET paused=1,rules=json_remove(rules,'$.AllowPlayback') WHERE id=$i AND owner=$o",
            "resume" => "UPDATE trailer_batches SET paused=0,note=NULL WHERE id=$i AND owner=$o AND scope=$s",
            "allowPlayback" or "waitForIdle" => """
                UPDATE trailer_batches SET rules=json_set(rules,'$.AllowPlayback',json($allow))
                WHERE id=$i AND owner=$o AND scope=$s AND paused=0
                  AND EXISTS(SELECT 1 FROM trailer_queue WHERE batch=$i AND state='waiting')
                """,
            "cancel" => """
                UPDATE trailer_queue SET state='cancelled' WHERE batch=$i AND state='waiting'
                AND batch IN (SELECT id FROM trailer_batches WHERE owner=$o)
                """,
            "skip" => """
                UPDATE trailer_queue SET state='cancelled' WHERE id=$i AND state='waiting'
                AND batch IN (SELECT id FROM trailer_batches WHERE owner=$o)
                """,
            _ => throw new TrailerError("Неизвестная команда очереди.")
        };
        using var c = Open();
        using var cmd = Command(c, sql, null, ("i",action.Id), ("o",owner));
        if (action.Action is "resume" or "allowPlayback" or "waitForIdle") cmd.Parameters.AddWithValue("$s",scope);
        if (action.Action is "allowPlayback" or "waitForIdle")
            cmd.Parameters.AddWithValue("$allow",action.Action == "allowPlayback" ? "true" : "false");
        return cmd.ExecuteNonQuery() > 0;
    }
}
