using System.Text.Json;
using Jellyfin.Data.Enums;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Entities.Movies;
using MediaBrowser.Controller.Entities.TV;
using MediaBrowser.Controller.Library;

namespace Mediaflow.Plugin.Channels;

// Only editorial rules are bundled. All item IDs and running times come from this server.
internal static class EtvCatalog
{
    internal sealed record Video(Guid Id, long DurationMs);
    private sealed record Pick(string Title, string? OriginalTitle, int? Year, int? Season, int? Episode,
        string? EpisodeTitle, string? OriginalEpisodeTitle);
    private sealed record Rule(string Number, string[] Genres, string[] References, Pick[] Lineup);
    private sealed record Film(Video Video, string[] Titles, int? Year, float Rating, string? Provider,
        string? TitleKey, string[] Genres, string[] Tags, string[] Countries);
    private sealed record Choice(string Number, Film[] Original, Film[] Ranked, HashSet<Guid> Preferred)
    {
        public List<Film> Selected { get; } = [];
        public HashSet<string> Identities { get; } = [];
    }

    private static readonly Rule[] Rules = ReadRules();

    private static Rule[] ReadRules()
    {
        using var stream = typeof(EtvCatalog).Assembly.GetManifestResourceStream("Mediaflow.Plugin.Channels.catalog.json")!;
        return JsonSerializer.Deserialize<Rule[]>(stream, new JsonSerializerOptions(JsonSerializerDefaults.Web))!;
    }

    private static string Key(string value) => value.Trim().ToLowerInvariant().Replace('ё', 'е');
    private static string[] Names(params string?[] values) =>
        values.OfType<string>().Where(n => !string.IsNullOrWhiteSpace(n)).Select(Key).Distinct().ToArray();

    private static IEnumerable<BaseItem> Scan(ILibraryManager library, BaseItemKind type, CancellationToken token,
        Guid[]? parents = null)
    {
        const int page = 256;
        var seen = new HashSet<Guid>();
        for (var offset = 0; ; offset += page)
        {
            token.ThrowIfCancellationRequested();
            var query = new InternalItemsQuery
            {
                IncludeItemTypes = [type], Recursive = true, GroupByPresentationUniqueKey = false,
                EnableTotalRecordCount = false, OrderBy = [(ItemSortBy.SortName, SortOrder.Ascending)],
                StartIndex = offset, Limit = page
            };
            if (parents != null) query.AncestorIds = parents;
            var items = library.GetItemList(query);
            foreach (var item in items)
                if (seen.Add(item.Id) && !item.IsVirtualItem) yield return item;
            if (items.Count < page) yield break;
        }
    }

    private static Video? Playable(BaseItem item)
    {
        var duration = item.RunTimeTicks.GetValueOrDefault() / TimeSpan.TicksPerMillisecond;
        return duration is >= 60000 and <= 86400000 && !string.IsNullOrEmpty(item.Path) ? new(item.Id, duration) : null;
    }

    private static Film Describe(Movie movie, Video video)
    {
        var provider = new[] { "Tmdb", "Imdb", "Tvdb" }.Select(k =>
            movie.ProviderIds.TryGetValue(k, out var value) && !string.IsNullOrWhiteSpace(value)
                ? k + ":" + Key(value) : null).FirstOrDefault(v => v != null);
        var title = Key(string.IsNullOrWhiteSpace(movie.OriginalTitle) ? movie.Name : movie.OriginalTitle);
        return new(video, Names(movie.Name, movie.OriginalTitle), movie.ProductionYear, movie.CommunityRating!.Value,
            provider, movie.ProductionYear is int year ? $"{year}:{title}" : null,
            Names(movie.Genres), Names(movie.Tags), Names(movie.ProductionLocations));
    }

    private static bool Accepts(Rule rule, Film f, bool named) => rule.Number switch
    {
        "10" => true,
        "31" => named || f.Tags.Any(t => t is "christmas" or "christmas movie" or "holiday film" or "new year"
            or "рождество" or "рождественский фильм" or "новый год" or "новогодний фильм"),
        "91" => f.Year <= 1991 && (named || f.Countries.Any(c => c is "soviet union" or "ussr" or "u.s.s.r." or "ссср" or "советский союз")),
        "201" => f.Year is >= 1970 and <= 2009 && (named || f.Tags.Any(t => t is "cult classic" or "cult film" or "cult movie")),
        "202" => f.Tags.Any(t => t is "based on true story" or "based on a true story" or "based on real events"
            or "based on actual events" or "based on true events" or "true story" or "основано на реальных событиях"
            or "на реальных событиях" or "основано на реальной истории" or "реальная история"),
        "203" => f.Tags.Any(t => t is "based on comic" or "based on comics" or "based on comic book" or "based on a comic book"
            or "based on graphic novel" or "based on a graphic novel" or "по комиксу" or "по комиксам"
            or "на основе комикса" or "экранизация комикса" or "по графическому роману"),
        _ => f.Genres.Any(rule.Genres.Contains)
    };

    private static Choice Rank(Rule rule, Film[] movies, ILookup<string, Film> byTitle)
    {
        var original = rule.Lineup.Select(p => Names(p.Title, p.OriginalTitle).SelectMany(n => byTitle[n])
            .Where(f => p.Year == null || p.Year == f.Year).DistinctBy(f => f.Video.Id).Take(2).ToArray())
            .Where(matches => matches.Length == 1).Select(matches => matches[0]).ToArray();
        var observed = original.Select(f => f.Video.Id).ToHashSet();
        var references = rule.References.Select(Key).ToHashSet();
        var preferred = movies.Where(f => f.Titles.Any(references.Contains)).Select(f => f.Video.Id).ToHashSet();
        var ranked = movies.Where(f => observed.Contains(f.Video.Id) || Accepts(rule, f, preferred.Contains(f.Video.Id)))
            .OrderByDescending(f => preferred.Contains(f.Video.Id)).ThenByDescending(f => f.Rating).ThenBy(f => f.Video.Id).ToArray();
        if (rule.Number == "201")
            ranked = ranked.GroupBy(f => f.Year / 10).OrderBy(g => g.Key)
                .SelectMany(g => g.Select((film, index) => (film, index))).OrderBy(x => x.index).Select(x => x.film).ToArray();
        return new(rule.Number, original, ranked, preferred);
    }

    internal static Dictionary<string, Video[]> Build(ILibraryManager library, CancellationToken token)
    {
        var movies = Scan(library, BaseItemKind.Movie, token).OfType<Movie>()
            .Where(m => m.CommunityRating > 6 && Playable(m) != null).Select(m => Describe(m, Playable(m)!)).ToArray();
        var byTitle = movies.SelectMany(f => f.Titles.Select(name => (name, f))).ToLookup(x => x.name, x => x.f);
        var providers = movies.Where(f => f.TitleKey != null && f.Provider != null).GroupBy(f => f.TitleKey!)
            .ToDictionary(g => g.Key, g => g.Select(f => f.Provider).Distinct().Take(2).ToArray());
        var choices = Rules.Where(r => r.Number != "20").Select(rule => Rank(rule, movies, byTitle))
            .OrderBy(c => c.Number == "10").ThenBy(c => c.Ranked.Length).ThenBy(c => c.Number).ToArray();
        var uses = new Dictionary<string, int>();
        string Identity(Film f) => f.Provider ?? (f.TitleKey is string key
            ? providers.GetValueOrDefault(key) is [string provider] ? provider : key : f.Video.Id.ToString("N"));
        bool Available(Choice c, Film f) => !c.Identities.Contains(Identity(f)) && uses.GetValueOrDefault(Identity(f)) < 2;
        void Select(Choice c, Film f)
        {
            var key = Identity(f);
            c.Selected.Add(f);
            c.Identities.Add(key);
            uses[key] = uses.GetValueOrDefault(key) + 1;
        }

        // Reserve editorial picks first. Rotate through the themes so a broad rule cannot exhaust a small library.
        foreach (var c in choices)
            foreach (var f in c.Original)
                if (Available(c, f)) Select(c, f);
        for (int i = 0; i < 32; ++i)
        {
            token.ThrowIfCancellationRequested();
            foreach (var c in choices.Where(c => c.Selected.Count < 32))
            {
                var available = c.Ranked.Where(f => Available(c, f));
                var next = available.FirstOrDefault(f => c.Preferred.Contains(f.Video.Id))
                    ?? available.FirstOrDefault(f => !uses.ContainsKey(Identity(f))) ?? available.FirstOrDefault();
                if (next != null) Select(c, next);
            }
        }
        var result = new Dictionary<string, Video[]>();
        foreach (var c in choices.Where(c => c.Selected.Count > 0))
        {
            var selected = c.Selected.ToHashSet();
            result[c.Number] = c.Original.Where(selected.Contains).Concat(c.Selected.Except(c.Original)).Select(f => f.Video).ToArray();
        }
        var episodes = Episodes(library, Rules.Single(r => r.Number == "20").Lineup, token);
        if (episodes.Length > 0) result["20"] = episodes;
        return result;
    }

    private static Video[] Episodes(ILibraryManager library, Pick[] picks, CancellationToken token)
    {
        var titles = picks.SelectMany(p => Names(p.Title, p.OriginalTitle)).ToHashSet();
        var shows = Scan(library, BaseItemKind.Series, token).Where(s => Names(s.Name, s.OriginalTitle).Any(titles.Contains))
            .ToDictionary(s => s.Id, s => Names(s.Name, s.OriginalTitle));
        if (shows.Count == 0) return [];
        var episodes = Scan(library, BaseItemKind.Episode, token, shows.Keys.ToArray()).OfType<Episode>()
            .Where(e => shows.ContainsKey(e.SeriesId) && Playable(e) != null)
            .ToLookup(e => (e.ParentIndexNumber, e.IndexNumber));
        var result = new List<Video>();
        foreach (var p in picks)
        {
            var series = Names(p.Title, p.OriginalTitle);
            var matches = episodes[(p.Season, p.Episode)].Where(e => shows[e.SeriesId].Any(series.Contains)).ToArray();
            if (matches.Length > 1)
            {
                var names = Names(p.EpisodeTitle, p.OriginalEpisodeTitle);
                matches = matches.Where(e => Names(e.Name, e.OriginalTitle).Any(names.Contains)).ToArray();
            }
            if (matches.Length == 1) result.Add(Playable(matches[0])!);
        }
        return result.ToArray();
    }
}
