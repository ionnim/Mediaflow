using Microsoft.Data.Sqlite;

namespace Mediaflow.Plugin.Index;

public sealed class LibraryIndexStore
{
    internal sealed record ScanState(string Phase, int Checked);
    private volatile ScanState _scan = new("starting", 0);
    internal ScanState Scan => _scan;
    internal void Report(string phase, int count) => _scan = new(phase, count);
    private readonly PluginDatabase _database;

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
