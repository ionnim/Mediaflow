using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using MediaBrowser.Controller.Entities;

namespace Mediaflow.Plugin.Index;

internal sealed record MovieDocument(string Item, string Text, string Labels)
{
    internal const int Version = 1;
    internal const string Normalization = "movie-text-v1/eos-last-causal/l2-f32le";
    internal static Models.ModelAsset HarrierAsset => Models.ModelMirror.Catalog["harrier"];
    internal static string Harrier => HarrierAsset.Sha256;
    internal const int Dimensions = 640;

    internal static MovieDocument Create(BaseItem movie, IReadOnlyList<PersonInfo> people)
    {
        // Only fields consumed by the recommender. No media paths, provider URLs or user state.
        var actors = people.Where(p => p.Type.ToString() == "Actor").Take(32)
            .Select(p => new { Id = p.Id.ToString("N"), p.Name, p.Role, Type = "Actor" }).ToArray();
        var genres = movie.Genres.Take(32).ToArray();
        var tags = movie.Tags.Take(64).ToArray();
        var item = JsonSerializer.Serialize(new
        {
            Id = movie.Id.ToString("N"), movie.Name, Type = "Movie", movie.OriginalTitle,
            Overview = Clean(movie.Overview, 1600), Genres = genres, Tags = tags, People = actors,
            movie.ProductionYear, movie.CommunityRating, movie.RunTimeTicks,
            ProviderIds = movie.ProviderIds.Where(kv => new[] { "Tmdb", "Imdb", "Tvdb" }
                .Contains(kv.Key, StringComparer.OrdinalIgnoreCase)).ToDictionary()
        });
        var parts = new[] {
            Clean(movie.Name, 70), genres.Length > 0 ? "Main genre: " + Clean(genres[0], 28) : "",
            Clean(string.Join(", ", genres.Skip(1).Take(3)), 45),
            movie.ProductionYear?.ToString(CultureInfo.InvariantCulture), Clean(movie.Overview, 520),
            Clean(string.Join(", ", actors.Take(4).Select(p => p.Name)), 84) };
        return new(item, string.Join(" | ", parts.Where(p => !string.IsNullOrEmpty(p))),
            JsonSerializer.Serialize(MoodRules.Classify(genres, tags, Clean(movie.Overview, 1600))));
    }

    private static string Clean(string? text, int limit)
    {
        if (string.IsNullOrWhiteSpace(text)) return "";
        var scalarPrefix = string.Concat(text.EnumerateRunes().Take(limit * 2));
        var cleaned = Regex.Replace(scalarPrefix, @"\s+", " ").Trim().Replace('<', '‹').Replace('[', '［');
        var ends = StringInfo.ParseCombiningCharacters(cleaned);
        return ends.Length > limit ? cleaned[..ends[limit]] : cleaned;
    }
}

internal static class MoodRules
{
    internal const string Method = "metadata-en-ru-es-v1";
    // Genre, explicit tags and synopsis contribute separate evidence. Scores order labels,
    // they are not calibrated probabilities.
    internal static readonly Dictionary<string, string[]> Cues = new()
    {
        ["funny"] = ["comed", "комеди", "смешн", "забав", "funny", "humor", "cómic", "broma"],
        ["cozy"] = ["cozy", "cosy", "gentle", "heartwarm", "уют", "душевн", "тепл", "acogedor"],
        ["uplifting"] = ["inspir", "uplift", "hopeful", "вдохнов", "ободря", "esperanz"],
        ["romantic"] = ["roman", "любов", "романт", "мелодрам", "enamor"],
        ["exciting"] = ["action", "adventur", "приключ", "боевик", "захватыва", "aventura", "acción"],
        ["tense"] = ["thrill", "suspens", "триллер", "напряж", "тревож"],
        ["sad"] = ["tragic", "traged", "griev", "grief", "скорб", "печал", "утрат", "duelo", "trist"],
        ["dark"] = ["horror", "bleak", "grim", "ужас", "безысход", "мрач", "terror", "sombri"]
    };

    internal static string[] Classify(string[] genres, string[] tags, string overview)
    {
        string[] Tokens(string text) => Regex.Matches(text.ToLowerInvariant(), @"[\p{L}]+")
            .Select(m => m.Value).Take(500).ToArray();
        var genreWords = Tokens(string.Join(" ", genres));
        var tagWords = Tokens(string.Join(" ", tags));
        var words = Tokens(overview);
        bool Matches(string[] input, string[] cues) =>
            input.Any(w => cues.Any(c => w.StartsWith(c, StringComparison.Ordinal)));
        return Cues.Select(kv => (kv.Key, Score: (Matches(genreWords, kv.Value) ? 2 : 0)
                + (Matches(tagWords, kv.Value) ? 3 : 0) + (Matches(words, kv.Value) ? 2 : 0)))
            .Where(s => s.Score > 0).OrderByDescending(s => s.Score).ThenBy(s => s.Key, StringComparer.Ordinal)
            .Take(2).Select(s => s.Key).ToArray();
    }
}
