using System.IO.Compression;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using Microsoft.Extensions.Logging;

namespace Mediaflow.Plugin.Spotlight;

public sealed partial class SpotlightIndex
{
    // One compressed catalog and sync baseline per viewer. A database hit only
    // saves DTO work. Never use stored rows as permission to serve a page.
    internal sealed record Stored(string Scope, DateTime Rebuilt, Version Current, Dictionary<Guid, Document> Titles);

    internal sealed class Store(Func<SqliteConnection> open, ILogger log)
    {
        private const int Format = 1;
        private bool initialized;

        private SqliteConnection Open()
        {
            var db = open();
            if (initialized) return db;
            try
            {
                using var cmd = db.CreateCommand();
                cmd.CommandText = """
                    CREATE TABLE IF NOT EXISTS spotlight_catalog(
                        viewer TEXT PRIMARY KEY, scope TEXT NOT NULL, format INTEGER NOT NULL,
                        saved INTEGER NOT NULL, payload BLOB NOT NULL
                    ) WITHOUT ROWID;
                    DELETE FROM spotlight_catalog WHERE format <> $format OR saved < $expires;
                    """;
                cmd.Parameters.AddWithValue("$format", Format);
                cmd.Parameters.AddWithValue("$expires", DateTimeOffset.UtcNow.AddDays(-30).ToUnixTimeSeconds());
                cmd.ExecuteNonQuery();
                initialized = true;
                return db;
            }
            catch { db.Dispose(); throw; }
        }

        internal Stored? Load(Guid viewer, string scope)
        {
            try
            {
                using var db = Open();
                using var cmd = db.CreateCommand();
                cmd.Parameters.AddWithValue("$viewer", viewer.ToString("N"));
                cmd.Parameters.AddWithValue("$scope", scope);
                cmd.CommandText = "DELETE FROM spotlight_catalog WHERE viewer=$viewer AND scope<>$scope";
                cmd.ExecuteNonQuery();
                cmd.CommandText = "SELECT payload FROM spotlight_catalog WHERE viewer=$viewer AND scope=$scope";
                if (cmd.ExecuteScalar() is not byte[] data) return null;
                using var stream = new MemoryStream(data);
                using var zip = new GZipStream(stream, CompressionMode.Decompress);
                var value = JsonSerializer.Deserialize<Stored>(zip);
                if (value?.Scope != scope || value.Titles == null || value.Current?.Persons == null ||
                    value.Current.Titles == null || value.Current.Hashes == null ||
                    value.Titles.Any(t => t.Value?.Credits == null || t.Value.Data.ValueKind != JsonValueKind.Object))
                    return null;
                return value;
            }
            catch (Exception ex) when (ex is SqliteException or IOException or InvalidDataException or JsonException)
            {
                log.LogWarning("Mediaflow will rebuild the local Spotlight catalog.");
                return null;
            }
        }

        internal void Save(Guid viewer, Stored value, CancellationToken ct)
        {
            try
            {
                using var stream = new MemoryStream();
                using (var zip = new GZipStream(stream, CompressionLevel.Fastest, true))
                    JsonSerializer.Serialize(zip, value);
                ct.ThrowIfCancellationRequested();
                using var db = Open();
                using var cmd = db.CreateCommand();
                cmd.CommandText = """
                    INSERT OR REPLACE INTO spotlight_catalog(viewer,scope,format,saved,payload)
                    VALUES ($viewer,$scope,$format,$saved,$payload)
                    """;
                cmd.Parameters.AddWithValue("$viewer", viewer.ToString("N"));
                cmd.Parameters.AddWithValue("$scope", value.Scope);
                cmd.Parameters.AddWithValue("$format", Format);
                cmd.Parameters.AddWithValue("$saved", DateTimeOffset.UtcNow.ToUnixTimeSeconds());
                cmd.Parameters.AddWithValue("$payload", stream.ToArray());
                cmd.ExecuteNonQuery();
            }
            catch (Exception ex) when (ex is SqliteException or IOException)
            {
                log.LogWarning("Mediaflow could not persist the Spotlight catalog. In-memory sync remains available.");
            }
        }
    }
}
