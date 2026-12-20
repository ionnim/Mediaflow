using MediaBrowser.Controller.Entities.Movies;
using MediaBrowser.Controller.Entities.TV;
using MediaBrowser.Controller.Library;
using Microsoft.Data.Sqlite;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;

namespace Mediaflow.Plugin.Channels;

internal sealed record Broadcast(string Number, long StartMs, long EndMs, Guid ItemId);

public sealed class EtvSchedule(PluginDatabase database, ILibraryManager library, ILogger<EtvSchedule> log) : BackgroundService
{
    private const long DayMs = 86_400_000;
    private readonly SemaphoreSlim _changed = new(0, 1);
    private volatile bool _ready;

    private void Changed(object? sender, ItemChangeEventArgs e)
    {
        if (e.Item is not (Movie or Episode or Series)) return;
        try { _changed.Release(); }
        catch (SemaphoreFullException) { } // The pending scan already covers this change.
    }

    protected override async Task ExecuteAsync(CancellationToken token)
    {
        await Task.Yield();
        library.ItemAdded += Changed;
        library.ItemUpdated += Changed;
        library.ItemRemoved += Changed;
        try
        {
            while (!token.IsCancellationRequested)
            {
                try
                {
                    if (!_ready)
                    {
                        using var db = database.Open();
                        using var setup = db.CreateCommand();
                        setup.CommandText = """
                            CREATE TABLE IF NOT EXISTS etv_programs(
                                channel TEXT NOT NULL, start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL,
                                item TEXT NOT NULL, ordinal INTEGER NOT NULL, PRIMARY KEY(channel, start_ms));
                            SELECT MAX(end_ms) FROM etv_programs;
                            """;
                        _ready = setup.ExecuteScalar() is long end && end > DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                    }
                    // Let the initial library scan settle. No playback sessions are opened here.
                    await Task.Delay(TimeSpan.FromSeconds(4), token);
                    _changed.Wait(0);
                    var lineups = EtvCatalog.Build(library, token);
                    Extend(lineups, token);
                    _ready = true;
                    // Coalesce imports. Once every channel has a lineup, the daily extension suffices.
                    if (lineups.Count == 13) await Task.Delay(TimeSpan.FromDays(1), token);
                    else if (await _changed.WaitAsync(TimeSpan.FromDays(1), token) && lineups.Count > 0)
                        await Task.Delay(TimeSpan.FromMinutes(5), token);
                }
                catch (Exception ex) when (!token.IsCancellationRequested)
                {
                    log.LogWarning("ETV update failed ({Type}), retrying", ex.GetType().Name);
                    await Task.Delay(TimeSpan.FromSeconds(30), token);
                }
            }
        }
        finally
        {
            library.ItemRemoved -= Changed;
            library.ItemUpdated -= Changed;
            library.ItemAdded -= Changed;
        }
    }

    private void Extend(Dictionary<string, EtvCatalog.Video[]> lineups, CancellationToken token)
    {
        long now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        using var db = database.Open();
        using var transaction = db.BeginTransaction();
        using var last = db.CreateCommand();
        last.Transaction = transaction;
        last.CommandText = "SELECT end_ms,item,ordinal FROM etv_programs WHERE channel=$channel ORDER BY start_ms DESC LIMIT 1";
        last.Parameters.Add("$channel", SqliteType.Text);
        using var insert = db.CreateCommand();
        insert.Transaction = transaction;
        insert.CommandText = "INSERT INTO etv_programs(channel,start_ms,end_ms,item,ordinal) VALUES($channel,$start,$end,$item,$ordinal)";
        insert.Parameters.Add("$channel", SqliteType.Text);
        insert.Parameters.Add("$start", SqliteType.Integer);
        insert.Parameters.Add("$end", SqliteType.Integer);
        insert.Parameters.Add("$item", SqliteType.Text);
        insert.Parameters.Add("$ordinal", SqliteType.Integer);
        foreach (var (number, videos) in lineups)
        {
            last.Parameters["$channel"].Value = number;
            long start = now;
            int index = 0;
            using (var row = last.ExecuteReader())
            {
                if (row.Read())
                {
                    start = Math.Max(now, row.GetInt64(0));
                    var id = Guid.Parse(row.GetString(1));
                    var previous = row.GetInt32(2);
                    if (previous >= videos.Length || videos[previous].Id != id)
                        previous = Array.FindIndex(videos, v => v.Id == id);
                    index = (previous + 1) % videos.Length;
                }
            }
            // Keep a day in reserve between daily runs. Never replace a published time slot.
            insert.Parameters["$channel"].Value = number;
            while (start < now + 8 * DayMs)
            {
                token.ThrowIfCancellationRequested();
                var video = videos[index];
                insert.Parameters["$start"].Value = start;
                start += video.DurationMs;
                insert.Parameters["$end"].Value = start;
                insert.Parameters["$item"].Value = video.Id.ToString("N");
                insert.Parameters["$ordinal"].Value = index;
                insert.ExecuteNonQuery();
                index = (index + 1) % videos.Length;
            }
        }
        using var prune = db.CreateCommand();
        prune.Transaction = transaction;
        prune.CommandText = "DELETE FROM etv_programs WHERE end_ms <= $now";
        prune.Parameters.AddWithValue("$now", now);
        prune.ExecuteNonQuery();
        transaction.Commit();
    }

    internal List<Broadcast>? Read(long now, CancellationToken token)
    {
        if (!_ready) return null;
        using var db = database.Open();
        using var read = db.CreateCommand();
        read.CommandText = """
            SELECT channel,start_ms,end_ms,item FROM etv_programs
            WHERE end_ms > $now AND start_ms < $until ORDER BY channel, start_ms
            """;
        read.Parameters.AddWithValue("$now", now);
        read.Parameters.AddWithValue("$until", now + 7 * DayMs);
        using var rows = read.ExecuteReader();
        var result = new List<Broadcast>();
        while (rows.Read())
        {
            token.ThrowIfCancellationRequested();
            result.Add(new(rows.GetString(0), rows.GetInt64(1), rows.GetInt64(2), Guid.Parse(rows.GetString(3))));
        }
        return result;
    }
}
