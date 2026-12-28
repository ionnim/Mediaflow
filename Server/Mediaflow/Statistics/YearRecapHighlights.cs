using System.Text.Json;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Entities.Movies;
using MediaBrowser.Controller.Entities.TV;
using Microsoft.Data.Sqlite;

namespace Mediaflow.Plugin.Statistics;

public sealed partial class StatisticsController
{
    private static readonly string YearStarts = StatsSql.Read("YearRecapStarts");

    private object YearHighlights(SqliteTransaction transaction, Dictionary<string, BaseItem> media, Dictionary<Guid, Series> parents,
        (string, object?)[] period, Dictionary<string, object?> facts, long archiveSessions, int year, YearSpotlight? details)
    {
        // Match the client's history selection, including its combined-history case
        // when the raw import contains a session already observed by this plugin.
        var includeNative = details != null || (long)facts["sessions"]! > 1 || (archiveSessions > 0 && (long)facts["confirmedViews"]! > 0);
        if (!includeNative && archiveSessions > 0)
        {
            // An archive-only year needs no second scan to look for native duplicates.
            using var raw = transaction.Command("""
                SELECT 1 WHERE EXISTS (
                    SELECT 1 FROM mf_sessions WHERE viewer=$personal AND started >= $yearStart AND started < $until
                ) AND EXISTS (
                    SELECT 1 FROM mf_import_history h JOIN mf_visible v ON h.item=v.item
                    WHERE h.source='tracearr' AND h.origin_server=$origin AND h.viewer=$personal
                      AND h.started_utc_ms >= $yearStart AND h.started_utc_ms < $until LIMIT 1 OFFSET $expected
                )
                """, [.. period, ("expected", archiveSessions)]);
            using var cancel = HttpContext.RequestAborted.Register(raw.Cancel);
            includeNative = raw.ExecuteScalar() is not null;
        }

        var movies = new Dictionary<string, long>(StringComparer.Ordinal);
        var series = new Dictionary<Guid, long>();
        var episodes = new HashSet<string>(StringComparer.Ordinal);
        var subjectsToday = new HashSet<Guid>();
        var months = new long[12];
        var weekdays = new long[7];
        long nativeStarts = 0, currentDay = long.MinValue;
        int daysWithStarts = 0, busiest = 2;
        object? busyDay = null;
        var date = default(DateTime);
        var firstDate = new DateTime(year, 1, 1);
        using var command = transaction.Command(YearStarts, [.. period, ("includeNative", includeNative)]);
        using var abort = HttpContext.RequestAborted.Register(command.Cancel);
        using var reader = command.ExecuteReader();
        while (reader.Read())
        {
            HttpContext.RequestAborted.ThrowIfCancellationRequested();
            var day = reader.GetInt64(0);
            var id = reader.GetString(1);
            var count = reader.GetInt64(2);
            var ordinal = reader.GetInt32(6);
            var item = media[id];
            Guid subject;
            if (item is Movie)
            {
                subject = item.Id;
                movies[id] = movies.GetValueOrDefault(id) + count;
                if (details != null && !string.IsNullOrWhiteSpace(item.Name) && reader.GetInt64(4) < details.FirstTime)
                {
                    details.FirstTime = reader.GetInt64(4);
                    details.FirstMovie = item;
                }
            }
            else if (item is Episode episode && parents.ContainsKey(episode.SeriesId))
            {
                subject = episode.SeriesId;
                if (episodes.Add(id)) series[subject] = series.GetValueOrDefault(subject) + 1;
            }
            else continue;

            if (day != currentDay)
            {
                currentDay = day;
                date = firstDate.AddDays(ordinal - 1);
                subjectsToday.Clear();
                daysWithStarts++;
            }
            nativeStarts += reader.GetInt64(3);
            if (details != null)
            {
                details.Total += count;
                details.Night += reader.GetInt64(5);
                if (count > reader.GetInt64(3)) details.Days[ordinal - 1] = -1;
            }
            months[date.Month - 1] += count;
            weekdays[((int)date.DayOfWeek + 6) % 7] += count;
            if (subjectsToday.Add(subject) && subjectsToday.Count >= busiest)
            {
                busiest = subjectsToday.Count;
                busyDay = new { dateUtcMs = day, titles = busiest };
            }
        }

        var films = movies.Select(pair => (item: media[pair.Key], count: pair.Value)).ToArray();
        var shows = series.Select(pair => (item: (BaseItem)parents[pair.Key], count: pair.Value)).ToArray();
        if (details != null) details.Titles = films.Concat(shows).ToArray();
        // Keep aliases together so that the client can translate and count each
        // genre once per film or series using the same rules as the catalog.
        var genreGroups = films.Concat(shows).Select(title => title.item.Genres
                .Where(g => !string.IsNullOrWhiteSpace(g)).Select(g => g.Trim())
                .Distinct(StringComparer.OrdinalIgnoreCase).Order(StringComparer.Ordinal).ToArray())
            .Where(names => names.Length > 0).GroupBy(names => JsonSerializer.Serialize(names), StringComparer.Ordinal)
            .OrderBy(group => group.Key, StringComparer.Ordinal)
            .Select(group => new { names = group.First(), titles = group.Count() }).ToArray();
        return new
        {
            version = 1, archiveSessions, nativeStarts, movies = movies.Count, episodes = episodes.Count,
            months, weekdays, daysWithStarts, busyDay, movie = Leader(films), series = Leader(shows), genreGroups
        };
    }

    private static object? Leader(IEnumerable<(BaseItem item, long count)> candidates)
    {
        var best = candidates.Where(v => !string.IsNullOrWhiteSpace(v.item.Name))
            .OrderByDescending(v => v.count).ThenBy(v => v.item.Id.ToString("N"), StringComparer.Ordinal).FirstOrDefault();
        return RecapTitle(best.item, best.count);
    }
}
