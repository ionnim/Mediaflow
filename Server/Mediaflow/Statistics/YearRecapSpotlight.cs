using MediaBrowser.Controller.Dto;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Model.Entities;
using MediaBrowser.Model.Querying;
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

    private object SpotlightResult(SqliteTransaction transaction, JUser viewer, IDtoService dtos, YearSpotlight details,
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
        var people = YearPeople(viewer, dtos, details.Titles);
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

    private (object? Actor, object? Director) YearPeople(JUser viewer, IDtoService dtos, (BaseItem item, long count)[] titles)
    {
        // Resolve credits only for watched, accessible titles. Episodes were folded
        // into their parent series earlier, so a season contributes exactly one credit.
        if (titles.Length < 2) return default;
        var options = new DtoOptions(false)
        {
            Fields = [ItemFields.People], EnableImages = false, EnableUserData = false
        };
        var actors = new Dictionary<Guid, (string name, int titles)>();
        var directors = new Dictionary<Guid, (string name, int titles)>();
        foreach (var batch in titles.Select(t => t.item).Chunk(128))
        {
            HttpContext.RequestAborted.ThrowIfCancellationRequested();
            foreach (var dto in dtos.GetBaseItemDtos(batch.ToList(), options, viewer))
            {
                var seen = new HashSet<(Guid Person, bool Director)>();
                foreach (var person in dto.People ?? [])
                {
                    if (person.Id == Guid.Empty || string.IsNullOrWhiteSpace(person.Name)) continue;
                    var type = person.Type.ToString();
                    if (type is not ("Actor" or "GuestStar" or "Director")) continue;
                    var director = type == "Director";
                    if (!seen.Add((person.Id, director))) continue;
                    var counts = director ? directors : actors;
                    counts[person.Id] = (person.Name.Trim(), counts.GetValueOrDefault(person.Id).titles + 1);
                }
            }
        }
        return (TopCredit(actors), TopCredit(directors));
    }

    private static object? TopCredit(Dictionary<Guid, (string name, int titles)> counts) =>
        counts.Values.Where(v => v.titles >= 2).OrderByDescending(v => v.titles)
            .ThenBy(v => v.name, StringComparer.Ordinal).Select(v => new { v.name, v.titles }).FirstOrDefault();
}
