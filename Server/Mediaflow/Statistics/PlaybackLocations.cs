using System.Runtime.CompilerServices;
using MediaBrowser.Controller.Session;
using LiveKey = Mediaflow.Plugin.Statistics.StatisticsController.LivePlaybackKey;

namespace Mediaflow.Plugin.Statistics;

// A Jellyfin connection can outlive many plays. Keep only the current play's coarse area,
// keyed by the actual connection object so a replacement session cannot inherit it.
public sealed class PlaybackLocations(GeoDatabase database)
{
    private sealed record Snapshot(LiveKey Target, string? PlayId, GeoArea Area);
    private sealed class Slot { internal Snapshot? Current; }
    private readonly ConditionalWeakTable<SessionInfo, Slot> slots = new();

    internal bool Available => database.Available;

    internal void Report(SessionInfo session, Guid item, string kind, string? playId)
    {
        var slot = slots.GetOrCreateValue(session);
        if (string.IsNullOrWhiteSpace(playId)) playId = null;
        lock (slot)
        {
            var old = slot.Current;
            if (kind == "stop")
            {
                // A late stop for the previous play must not clear a replay of the same item.
                if (old?.Target.ItemId == item && (old.PlayId == null || playId == null || old.PlayId == playId))
                    slot.Current = null;
                return;
            }
            if (StatisticsController.KeyFor(session) is not { } target || target.ItemId != item) return;
            if (old?.Target == target)
            {
                if (kind != "start")
                {
                    if (old.PlayId == null && playId != null) slot.Current = old with { PlayId = playId };
                    return;
                }
                if (playId != null && playId == old.PlayId) return;
            }
            slot.Current = Capture(session, target, playId);
        }
    }

    internal GeoArea? Current(SessionInfo session, LiveKey target, bool available)
    {
        var slot = slots.GetOrCreateValue(session);
        lock (slot)
        {
            if (!session.IsActive || StatisticsController.KeyFor(session) != target) return null;
            // Some clients send only progress. Adopt an already running play on first observation.
            if (slot.Current?.Target != target) slot.Current = Capture(session, target, null);
            if (!session.IsActive || StatisticsController.KeyFor(session) != target) return null;
            var area = slot.Current.Area;
            // Disabling or removing GeoIP must immediately hide even previously resolved regions.
            return available || area.State == "local" ? area : new GeoArea("unknown");
        }
    }

    internal void ClearIfIdle(SessionInfo session)
    {
        if (!slots.TryGetValue(session, out var slot)) return;
        lock (slot)
            if (StatisticsController.KeyFor(session) == null) slot.Current = null;
    }

    private Snapshot Capture(SessionInfo session, LiveKey target, string? playId)
    {
        var endpoint = session.RemoteEndPoint;
        try
        {
            using var provider = new GeoDirectory(database);
            return new(target, playId, provider.Locate(endpoint));
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or Microsoft.Data.Sqlite.SqliteException)
        {
            // A missing/unreadable optional database must not break playback or time accounting.
            return new(target, playId, new("unknown"));
        }
    }
}
