using MediaBrowser.Common.Configuration;
using MediaBrowser.Controller;
using Microsoft.Data.Sqlite;

namespace Mediaflow.Plugin;

public sealed class PluginDatabase
{
    public string DirectoryPath { get; }
    private readonly string _connectionString;

    public PluginDatabase(IApplicationPaths paths, IServerApplicationHost host)
    {
        DirectoryPath = Path.Combine(paths.DataPath, "mediaflow", Guid.Parse(host.SystemId).ToString("N"));
        Directory.CreateDirectory(DirectoryPath);
        _connectionString = new SqliteConnectionStringBuilder
        {
            DataSource = Path.Combine(DirectoryPath, "mediaflow.db"),
            ForeignKeys = true,
            DefaultTimeout = 5
        }.ToString();
        using var db = Open();
        using var cmd = db.CreateCommand();
        cmd.CommandText = "PRAGMA journal_mode=WAL";
        cmd.ExecuteScalar();
    }

    public SqliteConnection Open()
    {
        var db = new SqliteConnection(_connectionString);
        db.Open();
        return db;
    }
}
