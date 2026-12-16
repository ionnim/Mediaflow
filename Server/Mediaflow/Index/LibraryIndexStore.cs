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
            CREATE TABLE IF NOT EXISTS idx_movie (
                id TEXT PRIMARY KEY, stamp INTEGER NOT NULL, format INTEGER NOT NULL, item TEXT NOT NULL,
                document TEXT NOT NULL, moods TEXT NOT NULL, manual TEXT, vector BLOB);
            CREATE INDEX IF NOT EXISTS idx_movie_pending_vector ON idx_movie(id) WHERE vector IS NULL;
            """);
        init.ExecuteNonQuery();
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
