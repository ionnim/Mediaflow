using MediaBrowser.Controller.Entities.Movies;
using MediaBrowser.Controller.Entities.TV;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Extensions.Caching.Memory;

namespace Mediaflow.Plugin.Statistics;

public sealed partial class StatisticsController
{
    private static readonly string PopularTitlesQuery = StatsSql.Read("PopularTitles");

    // This discovery shelf has no user, date, sort or reporting parameters. Only return IDs.
    [HttpGet("popular")]
    public IActionResult PopularTitles()
    {
        if (Request.Query.Count != 0) return BadRequest();
        var now = DateTimeOffset.UtcNow;
        return WithViewer(false, now.AddDays(-30).ToUnixTimeMilliseconds(), now.ToUnixTimeMilliseconds(),
            (connection, viewer, start, end) =>
        {
            // Share only the unfiltered durations. Recheck library and parental access on every read.
            var durations = cache.GetOrCreate(("popular-titles", db.DirectoryPath), entry =>
            {
                entry.AbsoluteExpirationRelativeToNow = TimeSpan.FromMinutes(5);
                var totals = new Dictionary<Guid, long>();
                using var transaction = connection.BeginTransaction(deferred: true);
                transaction.Execute(PlaybackQueries.Intervals, ("from", start), ("until", end), ("personal", null));
                using var query = transaction.Command(PopularTitlesQuery, ("from", start), ("until", end),
                    ("origin", Path.GetFileName(db.DirectoryPath)));
                using var cancel = HttpContext.RequestAborted.Register(query.Cancel);
                using var rows = query.ExecuteReader();
                while (rows.Read())
                    if (Guid.TryParse(rows.GetString(0), out var id))
                        totals[id] = totals.GetValueOrDefault(id) + rows.GetInt64(1);
                return totals;
            })!;

            var roots = access.AvailableRoots(viewer);
            var movies = new Dictionary<Guid, long>();
            var shows = new Dictionary<Guid, long>();
            foreach (var item in access.VisibleItems(viewer, durations.Keys, roots).DistinctBy(i => i.Id))
            {
                HttpContext.RequestAborted.ThrowIfCancellationRequested();
                if (item.IsVirtualItem || !durations.TryGetValue(item.Id, out var elapsed)) continue;
                if (item is Movie) movies[item.Id] = elapsed;
                else if (item is Series || item is Episode)
                {
                    var series = item is Episode episode ? episode.SeriesId : item.Id;
                    if (series != Guid.Empty) shows[series] = shows.GetValueOrDefault(series) + elapsed;
                }
            }

            // An episode alone does not grant access to its parent series.
            var parents = access.VisibleItems(viewer, shows.Keys, roots)
                .OfType<Series>().Where(s => !s.IsVirtualItem).Select(s => s.Id).ToHashSet();
            var ids = movies.Concat(shows.Where(pair => parents.Contains(pair.Key)))
                .OrderByDescending(pair => pair.Value).ThenBy(pair => pair.Key)
                .Select(pair => pair.Key.ToString("N")).ToArray();
            return Ok(ids);
        });
    }
}
