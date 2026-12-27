using System.Collections.Concurrent;
using System.Globalization;
using System.IO.Compression;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using static Mediaflow.Plugin.Spotlight.SpotlightPeople;

namespace Mediaflow.Plugin.Spotlight;

internal sealed record WikiPerson(long Tmdb, string? Birth, string Name);

// The compressed CC0 directory is identical on every server. Only keep records
// relevant to this server in the hot cache. Neither data source receives titles.
internal sealed class SpotlightWikidata(Func<SqliteConnection> open)
{
    readonly ConcurrentDictionary<string, WikiPerson> entries = new();
    static readonly WikiPerson MissingPerson = new(0, null, "");
    static readonly string Snapshot = typeof(SpotlightWikidata).Assembly.ManifestModule.ModuleVersionId.ToString("N");

    internal WikiPerson? Find(string? imdb) =>
        imdb != null && entries.TryGetValue(imdb, out var hit) && hit.Tmdb > 0 ? hit : null;

    internal bool Pending(NameKey key, Fact actor) =>
        key.Language == "ru" && actor.Imdb != null && !entries.ContainsKey(actor.Imdb);

    // All disk access and decompression runs on the single background worker.
    internal void Restore()
    {
        using var db = open();
        using var cmd = db.CreateCommand();
        cmd.CommandText = """
            CREATE TABLE IF NOT EXISTS spotlight_wikidata(
                imdb TEXT PRIMARY KEY, tmdb INTEGER NOT NULL, birth TEXT, name TEXT NOT NULL, snapshot TEXT NOT NULL
            ) WITHOUT ROWID;
            DELETE FROM spotlight_wikidata WHERE snapshot <> $snapshot;
            """;
        cmd.Parameters.AddWithValue("$snapshot", Snapshot);
        cmd.ExecuteNonQuery();
        cmd.CommandText = "SELECT imdb,tmdb,birth,name FROM spotlight_wikidata";
        using var reader = cmd.ExecuteReader();
        while (reader.Read())
            entries[reader.GetString(0)] = reader.GetInt64(1) == 0 ? MissingPerson :
                new(reader.GetInt64(1), reader.IsDBNull(2) ? null : reader.GetString(2), reader.GetString(3));
    }

    internal void Warm(IEnumerable<string> imdbIds, CancellationToken ct)
    {
        var requested = imdbIds.Where(id => !entries.ContainsKey(id)).Distinct()
            .ToDictionary(id => id, _ => MissingPerson);
        if (requested.Count == 0) return;
        using (var stream = typeof(SpotlightWikidata).Assembly.GetManifestResourceStream("Mediaflow.Spotlight.Wikidata.ru.gz")
                   ?? throw new InvalidDataException("Missing Wikidata names"))
        using (var zip = new GZipStream(stream, CompressionMode.Decompress))
        using (var reader = new StreamReader(zip))
        {
            while (reader.ReadLine() is { } line)
            {
                ct.ThrowIfCancellationRequested();
                int tab = line.IndexOf('\t');
                if (tab < 1) throw new InvalidDataException("Invalid Wikidata ID");
                var imdb = "nm" + line[..tab];
                if (!requested.ContainsKey(imdb)) continue;
                var fields = line.Split('\t');
                if (fields.Length != 4 || !long.TryParse(fields[1], NumberStyles.None, CultureInfo.InvariantCulture, out var tmdb)
                    || tmdb <= 0 || fields[3].Length > 160 || SpotlightTranslation.Language(fields[3]) != "ru")
                    throw new InvalidDataException("Invalid Wikidata entry");
                requested[imdb] = new(tmdb, fields[2].Length == 0 ? null : fields[2], fields[3]);
            }
        }
        using var db = open();
        using var tx = db.BeginTransaction();
        using var cmd = db.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = """
            INSERT OR REPLACE INTO spotlight_wikidata(imdb,tmdb,birth,name,snapshot)
            VALUES($imdb,$tmdb,$birth,$name,$snapshot)
            """;
        cmd.Parameters.AddWithValue("$snapshot", Snapshot);
        var id = cmd.Parameters.Add("$imdb", SqliteType.Text);
        var person = cmd.Parameters.Add("$tmdb", SqliteType.Integer);
        var birth = cmd.Parameters.Add("$birth", SqliteType.Text);
        var name = cmd.Parameters.Add("$name", SqliteType.Text);
        foreach (var (imdb, row) in requested)
        {
            ct.ThrowIfCancellationRequested();
            id.Value = imdb;
            person.Value = row.Tmdb;
            birth.Value = (object?)row.Birth ?? DBNull.Value;
            name.Value = row.Name;
            cmd.ExecuteNonQuery();
        }
        tx.Commit();
        foreach (var (imdb, row) in requested) entries[imdb] = row;
    }

    // An alternative TMDB ID is never inferred from a name. Even an exact
    // IMDb match needs a birth date and a common credit before use.
    internal NameKey? Alternative(NameKey key, Fact actor)
    {
        if (key.Language != "ru" || actor.Birth == null || Find(actor.Imdb) is not { Birth: not null } person
            || person.Tmdb == key.Tmdb) return null;
        var candidate = new NameKey(person.Tmdb, "ru");
        return new NameResult(candidate, person.Name, actor.Imdb, person.Birth, 0)
            .Matches(actor.Imdb, actor.Birth, actor.EveningUtc) ? candidate : null;
    }

    // Both positive and negative Seerr answers are cached independently of the
    // viewer. Always re-evaluate the evidence against the current profile.
    internal NameResult? Resolve(NameKey key, Fact actor, IReadOnlyDictionary<NameKey, NameResult> cache,
        long now, IReadOnlySet<long>? titles = null)
    {
        cache.TryGetValue(key, out var raw);
        if (raw != null && raw.Usable(now) && raw.Matches(actor.Imdb, actor.Birth, actor.EveningUtc))
            return raw;
        if (key.Language != "ru" || actor.Imdb == null || Find(actor.Imdb) is not { } wiki) return null;

        var correctKey = new NameKey(wiki.Tmdb, "ru");
        if (!cache.TryGetValue(correctKey, out var details) || details.Checked <= now - 90 * 86400L
            || details.Imdb != actor.Imdb || !details.Matches(actor.Imdb, actor.Birth, actor.EveningUtc)
            || (wiki.Birth != null && details.Birth != null && wiki.Birth != details.Birth)) return null;
        if (correctKey != key && (Alternative(key, actor) != correctKey || details.Birth == null
            || titles == null || details.Credits == null || !details.Credits.Any(titles.Contains))) return null;

        // Only project a spelling. Never replace a provider ID on the actor,
        // alter a group or store the alternative under the original cache key.
        var result = new NameResult(key, details.Name ?? wiki.Name, actor.Imdb, details.Birth ?? wiki.Birth, details.Checked);
        return result.Matches(actor.Imdb, actor.Birth, actor.EveningUtc) ? result : null;
    }

    // The TMDB ID spaces for movies and series overlap. Keep the two distinct.
    internal static long Title(long id, bool series) => series ? -id : id;

    internal static long[]? Cast(JsonElement json, long person)
    {
        if (json.ValueKind != JsonValueKind.Object || !json.TryGetProperty("id", out var id)
            || id.ValueKind != JsonValueKind.Number || !id.TryGetInt64(out var n) || n != person
            || !json.TryGetProperty("cast", out var cast) || cast.ValueKind != JsonValueKind.Array) return null;
        var titles = new HashSet<long>();
        foreach (var item in cast.EnumerateArray())
        {
            if (item.ValueKind != JsonValueKind.Object || !item.TryGetProperty("id", out var number)
                || number.ValueKind != JsonValueKind.Number || !number.TryGetInt64(out var value) || value <= 0
                || !item.TryGetProperty("mediaType", out var type) || type.ValueKind != JsonValueKind.String
                || type.GetString() is not ("movie" or "tv")) continue;
            titles.Add(Title(value, type.GetString() == "tv"));
        }
        return titles.Order().ToArray();
    }
}
