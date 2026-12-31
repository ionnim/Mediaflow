using MediaBrowser.Controller.Entities;
using MediaBrowser.Model.Entities;
using Microsoft.Data.Sqlite;
using JUser = Jellyfin.Database.Implementations.Entities.User;

namespace Mediaflow.Plugin.Statistics;

public sealed partial class StatisticsController
{
    private sealed class YearSpotlight(int dayCount)
    {
        internal BaseItem? FirstMovie;
        internal long FirstTime = long.MaxValue;
        internal long Total, Night;
        internal readonly long[] Days = new long[dayCount];
        internal (BaseItem item, long count)[] Titles = [];
    }

    private object SpotlightResult(SqliteTransaction transaction, JUser viewer, YearSpotlight details,
        long from, long until)
    {
        // A missing collector day breaks a streak. An archive start can light a cell
        // but cannot add minutes or extend a streak. A day in progress ends at the cutoff.
        int run = 0, streak = 0, previous = 0;
        using (var days = transaction.Command("""
            SELECT ordinal,active_ms,covered_ms>=min(finish,$until)-start
            FROM mf_year_days WHERE active_ms>0 ORDER BY ordinal
            """, ("until", until)))
        using (var day = days.ExecuteReader())
        {
            while (day.Read())
            {
                var ordinal = day.GetInt32(0);
                details.Days[ordinal - 1] = day.GetInt64(1);
                run = !day.GetBoolean(2) ? 0 : previous + 1 == ordinal ? run + 1 : 1;
                previous = ordinal;
                streak = Math.Max(streak, run);
            }
        }
        // One retained personal entry per title. Edits do not move a review to a later year.
        var feedback = Rows(transaction, """
            SELECT count(rating) ratings,avg(rating) averageRating,count(*) FILTER(WHERE length(trim(content))>0) reviews
            FROM mf_reviews JOIN mf_visible ON item_id=item
            """ + " WHERE " + ReviewYear, ("personal", viewer.Id.ToString("N")), ("from", from), ("until", until)).Single();
        var people = YearPeople(viewer, details.Titles);
        var posters = details.Titles
            .Where(t => !string.IsNullOrWhiteSpace(t.item.Name) && t.item.HasImage(ImageType.Primary, 0))
            .OrderByDescending(t => t.count).ThenBy(t => t.item.Id).Take(6)
            .Select(t => RecapTitle(t.item, t.count)).ToArray();
        return new
        {
            firstMovie = RecapTitle(details.FirstMovie, 1),
            firstMovieUtcMs = details.FirstMovie == null ? (long?)null : details.FirstTime,
            nightStarts = details.Night, totalStarts = details.Total, streak, days = details.Days,
            actor = people.Actor, director = people.Director, posters,
            ratings = feedback["ratings"], averageRating = feedback["averageRating"], reviews = feedback["reviews"]
        };
    }

    private (object? Actor, object? Director) YearPeople(JUser viewer, (BaseItem item, long count)[] titles)
    {
        if (titles.Length < 2) return default;
        // A series has already been folded into one work. Read just the credits,
        // without building title DTOs or computing image tags for the entire cast.
        var actors = new List<(string Lookup, string Name)>();
        var directors = new List<(string Lookup, string Name)>();
        foreach (var batch in titles.Select(t => t.item).Where(t => t.SupportsPeople && t.IsVisible(viewer)).Chunk(128))
        {
            HttpContext.RequestAborted.ThrowIfCancellationRequested();
#if NET10_0_OR_GREATER
            var people = libraryManager.GetPeopleByItems(batch.Select(t => t.Id).ToArray());
#endif
            foreach (var title in batch)
            {
                HttpContext.RequestAborted.ThrowIfCancellationRequested();
#if NET10_0_OR_GREATER
                var source = people.GetValueOrDefault(title.Id) ?? [];
#else
                var source = libraryManager.GetPeople(title);
#endif
                // Match Jellyfin's per-title name lookup and cast order. In particular,
                // two roles on the same film cannot turn it into two different works.
                var names = source.Where(p => !string.IsNullOrWhiteSpace(p.Name))
                    .OrderBy(p => p.SortOrder ?? int.MaxValue)
                    .ThenBy(p => p.Type.ToString() switch { "Actor" => 0, "GuestStar" => 1, "Director" => 2, _ => 3 })
                    .GroupBy(p => p.Name, StringComparer.OrdinalIgnoreCase);
                foreach (var name in names)
                {
                    var actor = name.FirstOrDefault(p => p.Type.ToString() is "Actor" or "GuestStar");
                    var director = name.FirstOrDefault(p => p.Type.ToString() == "Director");
                    if (actor != null) actors.Add((name.Key, actor.Name));
                    if (director != null) directors.Add((name.Key, director.Name));
                }
            }
        }

        var resolved = new Dictionary<string, Guid>(StringComparer.Ordinal);
        return (TopCredit(actors), TopCredit(directors));

        object? TopCredit(List<(string Lookup, string Name)> credits)
        {
            // Jellyfin matches a credited name to a visible person's name ignoring
            // case. Its number of works is an upper bound for each matching ID.
            // Resolve every possible winner, including ties and case variants.
            var counts = new Dictionary<Guid, (string name, int titles)>();
            var threshold = 2;
            foreach (var group in credits.GroupBy(c => c.Lookup, StringComparer.OrdinalIgnoreCase)
                         .Where(g => g.Count() >= 2).OrderByDescending(g => g.Count()))
            {
                HttpContext.RequestAborted.ThrowIfCancellationRequested();
                if (group.Count() < threshold) break;
                foreach (var (lookup, name) in group)
                {
                    if (!resolved.TryGetValue(lookup, out var id))
                    {
                        id = YearPersonId(lookup, viewer);
                        resolved[lookup] = id;
                    }
                    if (id == Guid.Empty) continue;
                    var count = counts.GetValueOrDefault(id).titles + 1;
                    counts[id] = (name.Trim(), count);
                    threshold = Math.Max(threshold, count);
                }
            }
            return counts.Values.Where(v => v.titles >= threshold).OrderBy(v => v.name, StringComparer.Ordinal)
                .Select(v => new { v.name, v.titles }).FirstOrDefault();
        }
    }

    private Guid YearPersonId(string name, JUser viewer)
    {
        Person? person;
        try { person = libraryManager.GetPerson(name); }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            // Like Jellyfin's AttachPeople, skip an unresolvable credit.
            return Guid.Empty;
        }
        return person != null && StringComparer.OrdinalIgnoreCase.Equals(name, person.Name) && person.IsVisible(viewer)
            ? person.Id : Guid.Empty;
    }
}
