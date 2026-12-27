using System.Globalization;
using System.Text;

namespace Mediaflow.Plugin.Spotlight;

// Only IDs in the current viewer's cast reach this lookup. Keep the unmerged
// facts so removing a credit, changing a provider or revoking a folder can split
// a group on the next revision. Never modify Jellyfin person records.
internal static partial class SpotlightPeople
{
    internal sealed record Fact(Guid Id, string Name, string? Original, string? Tmdb, string? Imdb, string? Birth, bool EveningUtc = false)
    {
        internal readonly string Key = Normalize(Name);
        internal readonly string Roman = RomanKey(Name);
        internal bool Conflicts(Fact other) =>
            Tmdb != null && other.Tmdb != null && Tmdb != other.Tmdb ||
            Imdb != null && other.Imdb != null && Imdb != other.Imdb;
    }

    // A translated singleton keeps its own ID. Clients recheck group proposals using
    // PersonLibrary.aliases before choosing a single reachable route and JPEG.
    internal sealed record Identity(string group, string? original, string? tmdb, string? imdb, string? birth);

    // Resolve only absent spellings. Do not feed translated names into grouping
    // or change Jellyfin's primary name, credited ID, photo or original title.
    internal static Dictionary<NameKey, Fact> Missing(Dictionary<Guid, Fact> people, Dictionary<Guid, Identity> groups)
    {
        var result = new Dictionary<NameKey, Fact>();
        var members = groups.ToLookup(pair => pair.Value.group, pair => people[pair.Key]);
        foreach (var sameId in people.Values.Where(p => p.Tmdb != null).GroupBy(p => p.Tmdb!))
        {
            if (!long.TryParse(sameId.Key, NumberStyles.None, CultureInfo.InvariantCulture, out var id) || id <= 0) continue;
            var actor = sameId.Count() == 1 ? sameId.First() : sameId.OrderByDescending(p => p.Imdb != null)
                .ThenByDescending(p => p.Birth != null).ThenBy(p => p.Id).First();
            if (!string.IsNullOrWhiteSpace(actor.Original) || SpotlightTranslation.Language(actor.Name) is not { } source) continue;
            if (groups.TryGetValue(actor.Id, out var identity))
            {
                var peers = members[identity.group];
                if (peers.Any(p => p.Conflicts(actor) || !string.IsNullOrWhiteSpace(p.Original)
                    || SpotlightTranslation.Language(p.Name) != source)
                    || peers.Select(p => p.Birth).OfType<string>().Distinct().Skip(1).Any()
                    || peers.Select(p => p.Imdb).OfType<string>().Distinct().Skip(1).Any()
                    || sameId.Any(p => groups.GetValueOrDefault(p.Id)?.group != identity.group)) continue;
            }
            else if (sameId.Count() > 1) continue;
            result[new(id, source == "ru" ? "en" : "ru")] = actor;
        }
        return result;
    }

    internal static bool Known(Fact actor, Guid otherId, string? imdb, string? birth) =>
        actor.Id != otherId && (actor.Imdb == null || imdb == null || imdb == actor.Imdb)
        && (actor.Birth == null || birth == null || actor.Birth == birth);

    internal static void AddTranslation(Dictionary<Guid, Identity> projected, Fact actor, NameResult entry)
    {
        if (entry.Name == null || actor.Tmdb != entry.Key.Tmdb.ToString(CultureInfo.InvariantCulture)
            || !entry.Matches(actor.Imdb, actor.Birth, actor.EveningUtc) || !string.IsNullOrWhiteSpace(actor.Original)) return;
        var group = projected.GetValueOrDefault(actor.Id)?.group ?? actor.Id.ToString("N");
        projected[actor.Id] = new(group, entry.Name, actor.Tmdb, actor.Imdb, actor.Birth);
    }

    // Mirror PersonLibrary.aliases. A shared spelling alone is not evidence.
    // Index candidate keys once, never compare the entire cast to every actor.
    internal static Dictionary<Guid, Identity> Group(IEnumerable<Fact> people, CancellationToken token)
    {
        var groups = new Dictionary<Guid, Identity>();
        var tmdb = people.Where(p => p.Tmdb != null).ToLookup(p => p.Tmdb!);
        var imdb = people.Where(p => p.Imdb != null).ToLookup(p => p.Imdb!);
        var birthdays = people.Where(p => p.Birth != null && p.Roman != "").ToLookup(p => (p.Birth, p.Roman));
        var seeds = tmdb.Concat(imdb).Where(g => g.Count() > 1).SelectMany(g => g)
            .Concat(birthdays.Where(g => g.Count() > 1).SelectMany(g => g)).DistinctBy(x => x.Id)
            .OrderByDescending(x => x.Tmdb != null).ThenByDescending(x => x.Imdb != null)
            .ThenByDescending(x => Russian(x.Name)).ThenBy(x => x.Id);
        foreach (var seed in seeds)
        {
            token.ThrowIfCancellationRequested();
            if (groups.ContainsKey(seed.Id)) continue;
            var anchors = new List<Fact> { seed };
            var direct = seed.Tmdb == null ? Enumerable.Empty<Fact>() : tmdb[seed.Tmdb];
            // An unlabelled intermediary must not bridge different IMDb identities.
            if (seed.Imdb == null && direct.Where(p => p.Imdb != null).Select(p => p.Imdb).Distinct().Take(2).Count() > 1)
                continue;
            foreach (var person in direct.Concat(birthdays[(seed.Birth, seed.Roman)]).DistinctBy(x => x.Id).OrderBy(x => x.Id))
            {
                if (person.Id == seed.Id || groups.ContainsKey(person.Id) || anchors.Any(person.Conflicts)) continue;
                anchors.Add(person);
            }
            var matches = new List<Fact>(anchors);
            var imdbId = anchors.Select(x => x.Imdb).FirstOrDefault(x => x != null);
            var dates = anchors.Select(x => x.Birth).OfType<string>().Distinct().ToArray();
            if (imdbId != null && dates.Length <= 1)
            {
                var known = anchors.Select(a => a.Id).ToHashSet();
                foreach (var candidate in imdb[imdbId])
                {
                    if (known.Contains(candidate.Id) || groups.ContainsKey(candidate.Id)) continue;
                    var dated = dates.Length == 1 && candidate.Birth != null;
                    if (dated && dates[0] != candidate.Birth) continue;
                    var conflict = anchors.Any(candidate.Conflicts);
                    if (conflict && !dated) continue;
                    // Tentative aliases never validate a third record.
                    if (anchors.Any(a => (!conflict || a.Key != candidate.Key) && NamesMatch(a, candidate)))
                        matches.Add(candidate);
                }
            }
            if (matches.Count < 2) continue;
            foreach (var p in matches)
                groups.Add(p.Id, new(seed.Id.ToString("N"), p.Original, p.Tmdb, p.Imdb, p.Birth));
        }
        return groups;
    }

    private static bool Russian(string name) =>
        name.Any(c => c is >= '\u0400' and <= '\u04ff') && !name.Any(char.IsAsciiLetter);

    private static string Normalize(string name)
    {
        var result = new StringBuilder();
        var space = false;
        foreach (var c in name.ToLowerInvariant().Normalize(NormalizationForm.FormKD))
        {
            if (char.GetUnicodeCategory(c) == UnicodeCategory.NonSpacingMark) continue;
            if (!char.IsLetterOrDigit(c)) { space = result.Length > 0; continue; }
            if (space) result.Append(' ');
            result.Append(c);
            space = false;
        }
        return result.ToString();
    }

    private static string RomanKey(string name)
    {
        if (!Russian(name)) return Normalize(name);
        // Foundation .toLatin followed by case/diacritic folding, Russian alphabet.
        const string letters = "абвгдеёжзийклмнопрстуфхцчшщъыьэюя";
        const string roman = "abvgdeezzijklmnoprstufhccssʺyʹeua";
        var text = new StringBuilder();
        foreach (var c in name.ToLowerInvariant())
        {
            var i = letters.IndexOf(c);
            text.Append(i < 0 ? c : roman[i]);
        }
        return Normalize(text.ToString());
    }

    private static bool NamesMatch(Fact a, Fact b) =>
        Match(a.Name, b.Name) || a.Original != null && Match(a.Original, b.Name)
        || b.Original != null && (Match(a.Name, b.Original) || a.Original != null && Match(a.Original, b.Original));

    private static bool Match(string left, string right)
    {
        var x = RomanKey(left);
        var y = RomanKey(right);
        if (x == "" || y == "") return false;
        if (x == y) return true;
        if (Russian(left) == Russian(right) || !(Russian(left) ? right : left).Any(char.IsAsciiLetter)) return false;
        var a = x.Split(' ');
        var b = y.Split(' ');
        if (a.Length < 2 || a.Length != b.Length) return false;
        for (var i = 0; i < a.Length; i++)
        {
            if (a[i] == b[i]) continue;
            if (a[i].Length < 3 || b[i].Length < 3) return false;
            var sound = Soundex(a[i]);
            if (sound.Length < 2 || sound != Soundex(b[i])) return false;
        }
        return true;
    }

    private static string Soundex(string word)
    {
        var result = new StringBuilder();
        var last = ' ';
        foreach (var c in word)
        {
            var code = c switch {
                'b' or 'f' or 'p' or 'v' => '1',
                'c' or 'g' or 'j' or 'k' or 'q' or 's' or 'x' or 'z' => '2',
                'd' or 't' => '3', 'l' => '4', 'm' or 'n' => '5', 'r' => '6',
                'a' or 'e' or 'i' or 'o' or 'u' or 'y' => '0',
                'h' or 'w' => '-', _ => '?'
            };
            if (code == '?') return "";
            if (code == '-') continue;
            if (code == '0')
            {
                if (result.Length == 0) result.Append(code);
                last = ' ';
                continue;
            }
            if (last != code) result.Append(code);
            last = code;
        }
        return result.ToString();
    }
}
