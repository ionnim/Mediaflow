using System.Globalization;
using System.Text;
using System.Net;
using System.Text.Json;
using Microsoft.Data.Sqlite;

namespace Mediaflow.Plugin.Spotlight;

internal readonly record struct NameKey(long Tmdb, string Language);
internal sealed record NameResult(NameKey Key, string? Name, string? Imdb, string? Birth, long Checked)
{
    internal bool Fresh(long now) => Checked > now - (Name == null ? 7 : 30) * 86400L;
    internal bool Usable(long now) => Name != null && Checked > now - 90 * 86400L;
    internal bool Matches(string? imdb, string? birth, bool eveningUtc)
    {
        if (Imdb != null && imdb != null && Imdb != imdb) return false;
        if (Birth == null || birth == null || Birth == birth) return true;
        // A date-only local midnight can arrive as the preceding UTC evening.
        // This exception is only for the same TMDB ID AND a matching IMDb ID.
        return eveningUtc && Imdb != null && Imdb == imdb &&
            DateOnly.TryParseExact(Birth, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out var remote) &&
            DateOnly.TryParseExact(birth, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out var local) &&
            remote.DayNumber == local.DayNumber + 1;
    }
}

// Seerr proxies TMDB's localized person details. Never infer a provider ID from a name,
// or send Jellyfin user, title, cast, session or playback data to the provider.
internal static class SpotlightTranslation
{
    internal static string? Language(string? value)
    {
        if (string.IsNullOrWhiteSpace(value)) return null;
        bool latin = false, russian = false;
        foreach (var c in value.Normalize(NormalizationForm.FormC))
        {
            if (!char.IsLetter(c)) continue;
            if (c is >= 'А' and <= 'я' or 'Ё' or 'ё') russian = true;
            else if (char.IsAsciiLetter(c) || c is >= '\u00c0' and <= '\u024f' or >= '\u1e00' and <= '\u1eff') latin = true;
            else return null;
        }
        return russian == latin ? null : russian ? "ru" : "en";
    }

    static string? Text(JsonElement json, string key) =>
        json.TryGetProperty(key, out var item) && item.ValueKind == JsonValueKind.String ? item.GetString()?.Trim() : null;

    internal static NameResult? Parse(NameKey key, JsonElement json, long now)
    {
        if (json.ValueKind != JsonValueKind.Object || !json.TryGetProperty("id", out var id)
            || id.ValueKind != JsonValueKind.Number || !id.TryGetInt64(out var number) || number != key.Tmdb
            || Text(json, "name") is not { Length: > 0 } primary) return null;
        var raw = Text(json, "imdbId");
        string? imdb = null;
        if (!string.IsNullOrEmpty(raw))
        {
            if (!raw.StartsWith("nm", StringComparison.OrdinalIgnoreCase) || !long.TryParse(raw.AsSpan(2),
                NumberStyles.None, CultureInfo.InvariantCulture, out var n) || n <= 0) return null;
            imdb = "nm" + n.ToString(CultureInfo.InvariantCulture);
        }
        var birth = Text(json, "birthday");
        if (string.IsNullOrEmpty(birth)) birth = null;
        else if (!DateOnly.TryParseExact(birth, "yyyy-MM-dd", CultureInfo.InvariantCulture,
                     DateTimeStyles.None, out _)) return null;

        bool Accept(string? name) => name is { Length: > 0 and <= 160 }
            && !name.Any(c => char.IsControl(c) || char.GetUnicodeCategory(c) == UnicodeCategory.Format ||
                c is '<' or '>' or '/' or '\\' or '@' or ':' or '\u2028' or '\u2029')
            && Language(name) == key.Language;
        string? translated = Accept(primary) ? primary : null;
        if (translated == null && json.TryGetProperty("alsoKnownAs", out var aliases) && aliases.ValueKind == JsonValueKind.Array)
            translated = aliases.EnumerateArray().Where(a => a.ValueKind == JsonValueKind.String)
                .Select(a => a.GetString()?.Trim()).FirstOrDefault(Accept);
        return new(key, translated, imdb, birth, now);
    }

    internal static async Task<(NameResult? Result, TimeSpan Pause)> Fetch(HttpClient http,
        (string Address, string Key) target, NameKey key, CancellationToken ct)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, target.Address + "/api/v1/person/"
            + key.Tmdb.ToString(CultureInfo.InvariantCulture) + "?language=" + key.Language);
        request.Headers.Add("X-API-Key", target.Key);
        try
        {
            using var response = await http.SendAsync(request, ct);
            var now = DateTimeOffset.UtcNow;
            if (response.StatusCode == HttpStatusCode.NotFound)
                return (new(key, null, null, null, now.ToUnixTimeSeconds()), default);
            if (response.StatusCode != HttpStatusCode.OK)
            {
                var retry = response.Headers.RetryAfter;
                var wait = retry?.Delta ?? retry?.Date - now ?? TimeSpan.Zero;
                var minimum = response.StatusCode switch
                {
                    HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden => TimeSpan.FromMinutes(15),
                    HttpStatusCode.TooManyRequests or HttpStatusCode.ServiceUnavailable => TimeSpan.FromMinutes(1),
                    _ => TimeSpan.Zero
                };
                return (null, wait > minimum ? wait : minimum);
            }
            using var doc = JsonDocument.Parse(await response.Content.ReadAsByteArrayAsync(ct));
            return (Parse(key, doc.RootElement, now.ToUnixTimeSeconds()), default);
        }
        catch (Exception ex) when (!ct.IsCancellationRequested && ex is HttpRequestException or
            IOException or JsonException or OperationCanceledException or FormatException or InvalidOperationException)
        {
            return (null, default);
        }
    }
}

// One row per public provider ID and requested language, shared across devices and viewers.
// Database work is confined to the background worker and never spans network requests.
internal sealed class SpotlightNameStore(Func<SqliteConnection> open)
{
    internal List<NameResult> Load(long now)
    {
        using var db = open();
        using var cmd = db.CreateCommand();
        cmd.CommandText = """
            CREATE TABLE IF NOT EXISTS spotlight_person_names(
                tmdb INTEGER NOT NULL, lang TEXT NOT NULL, name TEXT, imdb TEXT, birth TEXT,
                checked_at INTEGER NOT NULL, PRIMARY KEY(tmdb, lang)) WITHOUT ROWID;
            DELETE FROM spotlight_person_names WHERE checked_at <= $old;
            """;
        cmd.Parameters.AddWithValue("$old", now - 90 * 86400L);
        cmd.ExecuteNonQuery();
        cmd.CommandText = "SELECT tmdb,lang,name,imdb,birth,checked_at FROM spotlight_person_names";
        var entries = new List<NameResult>();
        using var reader = cmd.ExecuteReader();
        string? Optional(int i) => reader.IsDBNull(i) ? null : reader.GetString(i);
        while (reader.Read()) entries.Add(new(new(reader.GetInt64(0), reader.GetString(1)),
            Optional(2), Optional(3), Optional(4), reader.GetInt64(5)));
        return entries;
    }

    internal void Save(IReadOnlyCollection<NameResult> entries)
    {
        if (entries.Count == 0) return;
        using var db = open();
        using var tx = db.BeginTransaction();
        using var cmd = db.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = """
            INSERT OR REPLACE INTO spotlight_person_names(tmdb,lang,name,imdb,birth,checked_at)
            VALUES($id,$lang,$name,$imdb,$birth,$time)
            """;
        foreach (var item in entries)
        {
            cmd.Parameters.Clear();
            cmd.Parameters.AddWithValue("$id", item.Key.Tmdb);
            cmd.Parameters.AddWithValue("$lang", item.Key.Language);
            cmd.Parameters.AddWithValue("$name", (object?)item.Name ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$imdb", (object?)item.Imdb ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$birth", (object?)item.Birth ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$time", item.Checked);
            cmd.ExecuteNonQuery();
        }
        tx.Commit();
    }
}
