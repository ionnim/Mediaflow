using System.Text.Json;
using Microsoft.Data.Sqlite;

namespace Mediaflow.Plugin.Seerr;

// No caller-supplied identity, API address, quota bypass, approval or quality variant.
[System.Text.Json.Serialization.JsonUnmappedMemberHandling(System.Text.Json.Serialization.JsonUnmappedMemberHandling.Disallow)]
public sealed record QueueSelection(string MediaType, int MediaId, int[]? Seasons = null, int? ServerId = null,
    int? ProfileId = null, string? RootFolder = null, int[]? Tags = null, int? LanguageProfileId = null);

[System.Text.Json.Serialization.JsonUnmappedMemberHandling(System.Text.Json.Serialization.JsonUnmappedMemberHandling.Disallow)]
public sealed record QueueCommand(Guid CommandId, string Binding, long Version, string Action,
    QueueSelection[]? Requests = null, Guid? ItemId = null, int? Position = null);

internal sealed record QueueTitle(string Name, string? PosterPath, string? Year);
internal sealed record QueueEntry(Guid Id, Guid CommandId, QueueSelection Selection, QueueTitle Title, long Created,
    int[] Previous, string State = "waiting", string? Reason = null, int Failures = 0, long RetryAt = 0)
{
    internal int Cost => Selection.Seasons?.Length ?? 1;
    internal bool Locked => State is "sending" or "checking";
}

internal sealed record QueueEvent(Guid Id, Guid CommandId, string MediaType, int MediaId, int[]? Seasons,
    string Name, string Reason, int? RequestId = null, int? Status = null);

internal sealed class QueueState
{
    public List<QueueEntry> Entries { get; set; } = [];
    public List<QueueEvent> Events { get; set; } = [];
    public long SentVersion { get; set; }
    public int Failures { get; set; }
    [System.Text.Json.Serialization.JsonIgnore] public long Version { get; set; }

    internal void Finish(QueueEntry entry, string reason, int? requestId = null, int? status = null)
    {
        Entries.RemoveAll(e => e.Id == entry.Id);
        Events.Insert(0, new(entry.Id, entry.CommandId, entry.Selection.MediaType, entry.Selection.MediaId,
            entry.Selection.Seasons, entry.Title.Name, reason, requestId, status));
        if (Events.Count > 64) Events.RemoveAt(Events.Count - 1);
        if (requestId.HasValue && !Events.Skip(1).Any(e => e.RequestId == requestId)) SentVersion++;
    }

    internal void Replace(QueueEntry entry) => Entries[Entries.FindIndex(e => e.Id == entry.Id)] = entry;
}

internal sealed class QueueConflict : Exception;
internal sealed class QueueProblem(string reason, int retry = 0) : Exception
{
    internal string Reason => reason;
    internal int Retry => retry;
}

internal sealed record QueueOwner(Guid Viewer, string Binding);

// A revision contains both orders and the durable send journal. CAS and command receipt commit
// together. No SQLite handle is retained while contacting Seerr.
internal sealed class QueueStore
{
    readonly Func<SqliteConnection> open;

    internal QueueStore(Func<SqliteConnection> openConnection)
    {
        open = openConnection;
        using var db = open();
        using var cmd = db.CreateCommand();
        cmd.CommandText = """
            CREATE TABLE IF NOT EXISTS seerr_queue_v1 (
                viewer TEXT NOT NULL, binding TEXT NOT NULL, revision INTEGER NOT NULL,
                document TEXT NOT NULL, due INTEGER, PRIMARY KEY(viewer,binding));
            CREATE INDEX IF NOT EXISTS seerr_due_v1 ON seerr_queue_v1(due) WHERE due IS NOT NULL;
            CREATE TABLE IF NOT EXISTS seerr_commands_v1 (
                viewer TEXT NOT NULL, binding TEXT NOT NULL, command TEXT NOT NULL,
                PRIMARY KEY(viewer,binding,command));
            """;
        cmd.ExecuteNonQuery();
    }

    internal List<QueueOwner> Due(long now)
    {
        using var db = open();
        using var cmd = db.CreateCommand();
        cmd.CommandText = "SELECT viewer,binding FROM seerr_queue_v1 WHERE due <= $now ORDER BY due";
        cmd.Parameters.AddWithValue("$now", now);
        using var reader = cmd.ExecuteReader();
        var result = new List<QueueOwner>();
        while (reader.Read()) result.Add(new(Guid.Parse(reader.GetString(0)), reader.GetString(1)));
        return result;
    }

    static void Scope(SqliteCommand cmd, QueueOwner owner)
    {
        cmd.Parameters.AddWithValue("$v", owner.Viewer.ToString("N"));
        cmd.Parameters.AddWithValue("$b", owner.Binding);
    }

    internal QueueState Read(QueueOwner owner)
    {
        using var db = open();
        using var cmd = db.CreateCommand();
        Scope(cmd, owner);
        cmd.CommandText = "SELECT revision,document FROM seerr_queue_v1 WHERE viewer=$v AND binding=$b";
        using var reader = cmd.ExecuteReader();
        if (!reader.Read()) return new();
        var state = JsonSerializer.Deserialize<QueueState>(reader.GetString(1))!;
        state.Version = reader.GetInt64(0);
        return state;
    }

    internal bool Received(QueueOwner owner, Guid command)
    {
        using var db = open();
        using var cmd = db.CreateCommand();
        Scope(cmd, owner);
        cmd.CommandText = "SELECT 1 FROM seerr_commands_v1 WHERE viewer=$v AND binding=$b AND command=$c";
        cmd.Parameters.AddWithValue("$c", command.ToString("N"));
        return cmd.ExecuteScalar() is not null;
    }

    internal void Save(QueueOwner owner, QueueState state, long now, Guid? command = null)
    {
        using var db = open();
        using var tx = db.BeginTransaction();
        using var cmd = db.CreateCommand();
        cmd.Transaction = tx;
        Scope(cmd, owner);
        cmd.Parameters.AddWithValue("$r", state.Version);
        cmd.Parameters.AddWithValue("$doc", JsonSerializer.Serialize(state));
        var active = state.Entries.Where(e => e.State != "attention").ToArray();
        cmd.Parameters.AddWithValue("$due", active.Length == 0 ? DBNull.Value :
            Math.Max(now, active.Min(e => e.RetryAt)));
        cmd.CommandText = state.Version == 0
            ? "INSERT OR IGNORE INTO seerr_queue_v1 VALUES ($v,$b,1,$doc,$due)"
            : "UPDATE seerr_queue_v1 SET revision=revision+1,document=$doc,due=$due WHERE viewer=$v AND binding=$b AND revision=$r";
        if (cmd.ExecuteNonQuery() != 1) throw new QueueConflict();
        if (command.HasValue)
        {
            cmd.Parameters.AddWithValue("$c", command.Value.ToString("N"));
            cmd.CommandText = "INSERT OR IGNORE INTO seerr_commands_v1 VALUES ($v,$b,$c)";
            if (cmd.ExecuteNonQuery() != 1) throw new QueueConflict();
        }
        tx.Commit();
        state.Version++;
    }

    internal void Resume(QueueOwner owner, long revision, long due) => Schedule(owner, revision, due, onlyPaused: true);

    internal void Schedule(QueueOwner owner, long revision, long? due, bool onlyPaused = false)
    {
        using var db = open();
        using var cmd = db.CreateCommand();
        Scope(cmd, owner);
        cmd.CommandText = "UPDATE seerr_queue_v1 SET due=$due WHERE viewer=$v AND binding=$b AND revision=$r";
        if (onlyPaused) cmd.CommandText += " AND due IS NULL";
        cmd.Parameters.AddWithValue("$r", revision);
        cmd.Parameters.AddWithValue("$due", (object?)due ?? DBNull.Value);
        cmd.ExecuteNonQuery();
    }
}
