using System.Security.Claims;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Entities.Movies;
using MediaBrowser.Controller.Entities.TV;
using MediaBrowser.Controller.Library;
using MediaBrowser.Controller.Session;
using MediaBrowser.Model.Entities;
using Microsoft.Extensions.Caching.Memory;
using JUser = Jellyfin.Database.Implementations.Entities.User;

namespace Mediaflow.Plugin.Imports;

public sealed class KinopoiskUndo : IDisposable
{
    private readonly IUserDataManager _data;
    private readonly object _gate = new();
    private readonly MemoryCache _latest = new(new MemoryCacheOptions { SizeLimit = 64 });
    private readonly Dictionary<Guid, Batch> _active = [];

    public KinopoiskUndo(IUserDataManager data)
    {
        _data = data;
        _data.UserDataSaved += Changed;
    }

    public void Dispose()
    {
        _data.UserDataSaved -= Changed;
        _latest.Dispose();
    }

    internal sealed class Batch(Guid viewerId)
    {
        internal Guid ViewerId { get; } = viewerId;
        internal Guid Id { get; } = Guid.NewGuid();
        internal Dictionary<Guid, Change> Items { get; } = [];
        internal List<Guid> Restored { get; } = [];
        internal int Unmarked;
        internal int RatingsRemoved;
        internal int Preserved;
    }

    internal sealed class Change(UserItemData before, UserItemData after)
    {
        internal bool Watched { get; } = before.Played != after.Played;
        internal bool Rated { get; } = before.Rating != after.Rating;
        internal bool PlayedBefore { get; } = before.Played;
        internal double? RatingBefore { get; } = before.Rating;
        internal double? RatingAfter { get; } = after.Rating;
        internal bool WatchChanged;
        internal bool RatingChanged;
    }

    internal Batch Begin(Guid viewerId)
    {
        lock (_gate) return _active[viewerId] = new(viewerId);
    }

    internal void Arm(Batch batch, Guid itemId, UserItemData before, UserItemData after)
    {
        lock (_gate) batch.Items.Add(itemId, new(before, after));
    }

    internal void Disarm(Batch batch, Guid itemId)
    {
        lock (_gate) batch.Items.Remove(itemId);
    }

    internal KinopoiskUndoReceipt? Finish(Batch batch)
    {
        lock (_gate)
        {
            _active.Remove(batch.ViewerId);
            if (batch.Items.Count == 0) return null;
            _latest.Set(batch.ViewerId, batch, new MemoryCacheEntryOptions().SetSize(1));
            if (!_latest.TryGetValue<Batch>(batch.ViewerId, out var saved) || saved != batch) return null;
            // A UUID and a mask recording which prior values were unset. Import only fills empty fields.
            var previous = new byte[17 * batch.Items.Count];
            var offset = 0;
            foreach (var (id, change) in batch.Items)
            {
                id.TryWriteBytes(previous.AsSpan(offset, 16), bigEndian: true, out _);
                previous[offset + 16] = (byte)((change.Watched ? 1 : 0) | (change.Rated ? 2 : 0));
                offset += 17;
            }
            return new(batch.Id, previous);
        }
    }

    private void Changed(object? sender, UserDataSaveEventArgs e)
    {
        lock (_gate)
        {
            if (_active.TryGetValue(e.UserId, out var current)) Observe(current, e.Item.Id, e.UserData);
            if (_latest.TryGetValue<Batch>(e.UserId, out var latest) && latest != null) Observe(latest, e.Item.Id, e.UserData);
        }
    }

    private static void Observe(Batch batch, Guid itemId, UserItemData data)
    {
        if (!batch.Items.TryGetValue(itemId, out var change)) return;
        if (change.Watched && (!data.Played || HasPlayback(data))) change.WatchChanged = true;
        if (change.Rated && data.Rating != change.RatingAfter) change.RatingChanged = true;
    }

    internal async Task<KinopoiskUndoResult?> Restore(ClaimsPrincipal principal, JUser viewer, Guid receiptId, ViewerAccess access,
        ILibraryManager library, ISessionManager sessions, ImportItemLocks itemLocks, Func<BaseItem, bool> ratingUnchanged,
        CancellationToken token)
    {
        Batch batch;
        Guid[] ids;
        lock (_gate)
        {
            if (!_latest.TryGetValue<Batch>(viewer.Id, out var saved) || saved == null || saved.Id != receiptId) return null;
            batch = saved;
            ids = batch.Items.Keys.ToArray();
        }
        var visible = access.VisibleIds(viewer, ids);
        foreach (var itemId in ids)
        {
            if (token.IsCancellationRequested || access.Current(principal) is not { } current || current.Id != viewer.Id) break;
            var gate = itemLocks.For(itemId);
            try { await gate.WaitAsync(token); }
            catch (OperationCanceledException) { break; }
            try
            {
                var item = visible.Contains(itemId) && access.VisibleIds(current, [itemId]).Contains(itemId)
                    ? library.GetItemById(itemId) : null;
                var change = batch.Items[itemId];
                var unmarked = false;
                var ratingRemoved = false;
                if (item is Movie or Series && item.LocationType != MediaBrowser.Model.Entities.LocationType.Virtual &&
                    !IsPlaying(sessions, current, item))
                {
                    var mayUndoRating = change.Rated && ratingUnchanged(item);
                    var data = _data.GetUserData(current, item) ?? throw new InvalidOperationException();
                    lock (_gate)
                    {
                        unmarked = change.Watched && !change.WatchChanged && data.Played && !HasPlayback(data);
                        ratingRemoved = mayUndoRating && !change.RatingChanged && data.Rating == change.RatingAfter;
                    }
                    if (unmarked || ratingRemoved)
                        _data.SaveUserData(current, item, Copy(data, unmarked ? change.PlayedBefore : data.Played,
                            ratingRemoved ? change.RatingBefore : data.Rating), UserDataSaveReason.Import, token);
                }
                lock (_gate)
                {
                    if (unmarked) batch.Unmarked++;
                    if (ratingRemoved) batch.RatingsRemoved++;
                    if (change.Watched == unmarked && change.Rated == ratingRemoved) batch.Restored.Add(itemId);
                    else batch.Preserved++;
                    batch.Items.Remove(itemId);
                }
            }
            catch (OperationCanceledException) { break; }
            catch (Exception e) when (e is not OutOfMemoryException) { /* Leave uncommitted changes available for retry. */ }
            finally { gate.Release(); }
        }
        lock (_gate) return new(batch.Unmarked, batch.RatingsRemoved, batch.Preserved, batch.Items.Count, batch.Restored.ToArray());
    }

    internal static bool IsPlaying(ISessionManager sessions, JUser viewer, BaseItem item) =>
        sessions.Sessions.Any(s => s.UserId == viewer.Id && s.NowPlayingItem?.Id == item.Id);

    internal static bool HasPlayback(UserItemData data) =>
        data.PlaybackPositionTicks != 0 || data.PlayCount != 0 || data.LastPlayedDate.HasValue;

    // The manager caches its mutable object. Stage a copy so a failed save cannot change the cache.
    internal static UserItemData Copy(UserItemData data, bool played, double? rating) => new()
    {
        Key = data.Key, Played = played, Rating = rating, PlaybackPositionTicks = data.PlaybackPositionTicks,
        PlayCount = data.PlayCount, LastPlayedDate = data.LastPlayedDate, IsFavorite = data.IsFavorite,
        AudioStreamIndex = data.AudioStreamIndex, SubtitleStreamIndex = data.SubtitleStreamIndex
    };
}
