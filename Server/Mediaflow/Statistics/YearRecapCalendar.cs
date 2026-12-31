using Microsoft.Data.Sqlite;

namespace Mediaflow.Plugin.Statistics;

// Boundaries are absolute instants. A local day can be shorter or longer than 24 hours.
internal sealed class YearRecapCalendar(int year, TimeZoneInfo zone, DateTimeOffset now)
{
    internal readonly int Year = year;
    internal readonly int DayCount = DateTime.IsLeapYear(year) ? 366 : 365;
    internal readonly string ZoneId = zone.Id;
    internal readonly long From = Boundary(new DateTime(year, 1, 1), zone);
    internal readonly long Until = Math.Min(now.ToUnixTimeMilliseconds() + 1, Boundary(new DateTime(year + 1, 1, 1), zone));

    internal static TimeZoneInfo? ResolveZone(string? timeZone)
    {
        var zone = TimeZoneInfo.Utc;
        if (timeZone != null && timeZone != "UTC")
        {
            if (timeZone.Length is 0 or > 100 || timeZone.StartsWith('/') || timeZone.Contains("..") ||
                timeZone.Any(c => !char.IsAsciiLetterOrDigit(c) && c is not ('+' or '-' or '_' or '/')) ||
                !TimeZoneInfo.TryFindSystemTimeZoneById(timeZone, out zone) || !zone.HasIanaId) return null;
        }
        return zone;
    }

    internal static YearRecapCalendar? Resolve(int? requested, string? timeZone)
    {
        var zone = ResolveZone(timeZone);
        if (zone == null) return null;
        var now = DateTimeOffset.UtcNow;
        var current = TimeZoneInfo.ConvertTime(now, zone).Year;
        var year = requested ?? current;
        return year < 1970 || year > current ? null : new YearRecapCalendar(year, zone, now);
    }

    internal static long Boundary(DateTime wallTime, TimeZoneInfo zone)
    {
        // Some historical transitions occurred at midnight. Pick the first valid instant.
        while (zone.IsInvalidTime(wallTime)) wallTime = wallTime.AddMinutes(1);
        var offset = zone.IsAmbiguousTime(wallTime) ? zone.GetAmbiguousTimeOffsets(wallTime).Max() : zone.GetUtcOffset(wallTime);
        return new DateTimeOffset(wallTime, offset).ToUnixTimeMilliseconds();
    }

    internal void Stage(SqliteTransaction transaction)
    {
        transaction.Execute("""
            CREATE TEMP TABLE mf_year_dates(
                start INTEGER PRIMARY KEY,finish INTEGER,ordinal INTEGER,month INTEGER,dawn INTEGER,dusk INTEGER)
            """);
        using var insert = transaction.Command("INSERT INTO mf_year_dates VALUES($a,$b,$day,$month,$dawn,$dusk)",
            ("a", 0L), ("b", 0L), ("day", 0), ("month", 0), ("dawn", 0L), ("dusk", 0L));
        var start = From;
        for (var date = new DateTime(Year, 1, 1); date.Year == Year && start < Until; date = date.AddDays(1))
        {
            var finish = Boundary(date.AddDays(1), zone);
            if (finish <= start) continue;
            insert.Parameters["$a"].Value = start;
            insert.Parameters["$b"].Value = finish;
            insert.Parameters["$day"].Value = date.DayOfYear;
            insert.Parameters["$month"].Value = date.Month;
            insert.Parameters["$dawn"].Value = Boundary(date.AddHours(6), zone);
            insert.Parameters["$dusk"].Value = Boundary(date.AddHours(22), zone);
            insert.ExecuteNonQuery();
            start = finish;
        }
    }
}
