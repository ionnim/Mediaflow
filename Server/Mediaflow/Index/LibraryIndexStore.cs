using Microsoft.Data.Sqlite;
using System.Threading.Channels;

namespace Mediaflow.Plugin.Index;

public sealed class LibraryIndexStore
{
    // SQLite is the durable queue. The channel only wakes the single reader after commit.
    private readonly Channel<bool> _pending = Channel.CreateBounded<bool>(1);
    internal void NotifyPending() => _pending.Writer.TryWrite(true);
    internal ValueTask<bool> WaitPending(CancellationToken token) => _pending.Reader.ReadAsync(token);
    internal sealed record ScanState(string Phase, int Checked);
    private volatile ScanState _scan = new("starting", 0);
    internal ScanState Scan => _scan;
    internal void Report(string phase, int count) => _scan = new(phase, count);
    private readonly PluginDatabase _database;
    private readonly object _validationLock = new();
    private readonly Dictionary<Guid, long> _viewerChanges = new();
    private readonly Guid _instance = Guid.NewGuid();
    private bool _tracking;
    private long _libraryChange;
    private long _viewerChange;

    internal void TrackValidation(bool tracking)
    {
        lock (_validationLock)
        {
            _libraryChange++;
            _tracking = tracking;
        }
    }

    internal void InvalidateLibrary()
    {
        lock (_validationLock) { _libraryChange++; }
    }

    internal void InvalidateViewer(Guid viewer)
    {
        lock (_validationLock)
            if (_viewerChanges.ContainsKey(viewer)) _viewerChanges[viewer] = ++_viewerChange;
    }

    internal (Guid Instance, long Library, long Viewer)? ValidationState(Guid viewer)
    {
        lock (_validationLock)
        {
            if (!_tracking) return null;
            if (!_viewerChanges.TryGetValue(viewer, out var stamp))
            {
                if (_viewerChanges.Count >= 1024) _viewerChanges.Clear();
                _viewerChanges[viewer] = stamp = ++_viewerChange;
            }
            return (_instance, _libraryChange, stamp);
        }
    }

    public LibraryIndexStore(PluginDatabase database)
    {
        _database = database;
        using var connection = Open();
        using var init = Query(connection, """
            CREATE TABLE IF NOT EXISTS idx_state (id INTEGER PRIMARY KEY CHECK(id=1), version TEXT NOT NULL);
            INSERT OR IGNORE INTO idx_state VALUES(1,'');
            CREATE TABLE IF NOT EXISTS idx_encoder (id INTEGER PRIMARY KEY CHECK(id=1), sha256 TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS idx_hardware (id INTEGER PRIMARY KEY CHECK(id=1), mode TEXT NOT NULL, threads INTEGER NOT NULL);
            INSERT OR IGNORE INTO idx_hardware VALUES(1,'auto',0);
            CREATE TABLE IF NOT EXISTS idx_movie (
                id TEXT PRIMARY KEY, stamp INTEGER NOT NULL, format INTEGER NOT NULL, item TEXT NOT NULL,
                document TEXT NOT NULL, moods TEXT NOT NULL, manual TEXT, vector BLOB);
            CREATE INDEX IF NOT EXISTS idx_movie_pending_vector ON idx_movie(id) WHERE vector IS NULL;
            """);
        init.ExecuteNonQuery();
        using (var settings = Query(connection, "SELECT mode,threads FROM idx_hardware WHERE id=1"))
        using (var reader = settings.ExecuteReader())
        {
            reader.Read();
            _hardware = new(reader.GetString(0), Math.Clamp(reader.GetInt32(1), 0, HarrierPlan.MaximumThreads), null);
        }
        using var read = Query(connection, "SELECT sha256 FROM idx_encoder WHERE id=1");
        var previous = read.ExecuteScalar() as string;
        var model = HarrierRuntime.StartupModel(database.DirectoryPath, previous);
        if (previous != model.Sha256) SwitchEncoder(model, previous == null && model == HarrierRuntime.Legacy);
    }

    private readonly object _hardwareGate = new();
    private volatile HarrierPlan _hardware;
    internal HarrierPlan Hardware => _hardware;

    internal bool SetHardware(string? mode, int threads)
    {
        if (mode is not ("auto" or "gpu" or "cpu") || threads < 0 || threads > HarrierPlan.MaximumThreads) return false;
        lock (_hardwareGate)
        {
            using var db = Open();
            using var cmd = Query(db, "UPDATE idx_hardware SET mode=$mode,threads=$threads WHERE id=1", null,
                ("$mode", mode), ("$threads", threads));
            cmd.ExecuteNonQuery();
            _hardware = new(mode, threads, null);
        }
        NotifyPending();
        return true;
    }

    internal string DirectoryPath => _database.DirectoryPath;

    // Model identity, vectors and the page revision are committed together.
    internal void SwitchEncoder(Models.ModelAsset model, bool keepLegacy = false)
    {
        using var connection = Open();
        using var tx = connection.BeginTransaction();
        using var reset = Query(connection, """
            UPDATE idx_movie SET vector=NULL WHERE vector IS NOT NULL AND ($reset OR length(vector) NOT IN (0,2560))
            """, tx, ("$reset", !keepLegacy));
        reset.ExecuteNonQuery();
        using var remember = Query(connection, "INSERT OR REPLACE INTO idx_encoder VALUES(1,$sha)", tx,
            ("$sha", model.Sha256));
        remember.ExecuteNonQuery();
        using var bump = Query(connection,
            "UPDATE idx_state SET version=lower(hex(randomblob(16))) WHERE version<>''", tx);
        bump.ExecuteNonQuery();
        tx.Commit();
        NotifyPending();
    }

    internal static Models.ModelAsset Encoder(SqliteConnection connection, SqliteTransaction? tx = null)
    {
        using var read = Query(connection, "SELECT sha256 FROM idx_encoder WHERE id=1", tx);
        return (string?)read.ExecuteScalar() == HarrierRuntime.Legacy.Sha256 ? HarrierRuntime.Legacy : HarrierRuntime.Current;
    }

    internal SqliteConnection Open() => _database.Open();

    internal static SqliteCommand Query(SqliteConnection connection, string sql,
        SqliteTransaction? tx = null, params (string Key, object? Value)[] values)
    {
        var cmd = connection.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = sql;
        foreach (var (key, value) in values) cmd.Parameters.AddWithValue(key, value ?? DBNull.Value);
        return cmd;
    }

    internal static void Bump(SqliteConnection connection, SqliteTransaction tx)
    {
        using var bump = Query(connection, "UPDATE idx_state SET version=lower(hex(randomblob(16)))", tx);
        bump.ExecuteNonQuery();
    }
}
