using System.Threading.Channels;
using Jellyfin.Data.Events;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Entities.TV;
using MediaBrowser.Controller.Events;
using MediaBrowser.Controller.Library;
using MediaBrowser.Controller.Session;
using MediaBrowser.Model.Activity;
using MediaBrowser.Model.Dto;
using MediaBrowser.Model.Entities;
using MediaBrowser.Model.Session;
using Microsoft.Data.Sqlite;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Caching.Memory;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;

namespace Mediaflow.Plugin.Statistics;

public static class StatisticsServices
{
    public static void AddStatistics(IServiceCollection services)
    {
        services.AddSingleton<StatisticsStore>();
        services.AddSingleton<YearRecapCache>();
        services.AddSingleton<LibraryAnalyticsWorker>();
        services.AddHostedService(sp => sp.GetRequiredService<LibraryAnalyticsWorker>());
        services.AddSingleton<PlaybackLocations>();
        services.AddSingleton<StatisticsCollector>();
        services.AddSingleton<LiveStreamProbe>();
        services.AddHostedService(sp => sp.GetRequiredService<StatisticsCollector>());
        services.AddScoped<IEventConsumer<PlaybackStartEventArgs>, PlaybackConsumer>();
        services.AddScoped<IEventConsumer<PlaybackProgressEventArgs>, PlaybackConsumer>();
        services.AddScoped<IEventConsumer<PlaybackStopEventArgs>, PlaybackConsumer>();
    }
}

public sealed class PlaybackConsumer(StatisticsCollector collector) :
    IEventConsumer<PlaybackStartEventArgs>, IEventConsumer<PlaybackProgressEventArgs>, IEventConsumer<PlaybackStopEventArgs>
{
    public Task OnEvent(PlaybackStartEventArgs e) => collector.Report(e, "start");
    public Task OnEvent(PlaybackProgressEventArgs e) => e.IsAutomated ? Task.CompletedTask : collector.Report(e, "progress");
    public Task OnEvent(PlaybackStopEventArgs e) => collector.Report(e, "stop");
}

public sealed class StatisticsCollector(StatisticsStore store, ISessionManager sessions, IActivityManager activity, PlaybackLocations locations,
    ILogger<StatisticsCollector> logger) : BackgroundService
{
    private const int Capacity = 1024;
    private const int Reserved = 128;
    // Reserve room for starts, stops and maintenance without reordering accepted events.
    private readonly Channel<Pending> _queue = Channel.CreateBounded<Pending>(new BoundedChannelOptions(Capacity)
        { SingleReader = true });
    private readonly object _admission = new();
    private long _pendingGap;
    private int _dropped;
    private readonly MemoryCache _sourceCache = new(new MemoryCacheOptions { SizeLimit = 256 });

    private abstract record Work(long At);
    private sealed record Playback(Observation Value) : Work(Value.At);
    private sealed record DownloadRequest(long Id, long Stamp, Guid Viewer, Guid Item) : Work(Stamp);
    private sealed record Maintenance(long Stamp, HashSet<PlaybackPresence> Present) : Work(Stamp);
    private sealed record Pending(Work Work, long GapAt);
    internal const int PollSeconds = 15;

    internal Task Report(PlaybackProgressEventArgs e, string kind)
    {
        var session = e.Session;
        var item = e.Item?.Id ?? e.MediaInfo?.Id ?? Guid.Empty;
        if (session == null || item == Guid.Empty || session.UserId == Guid.Empty) return Task.CompletedTask;
        if (e.Item is { } reported && !PlaybackQueries.Allows(reported)) return Task.CompletedTask;
        // The endpoint in SessionInfo can change on the next request, even during a pause.
        // Capture the coarse result before queuing anything. Never persist an IP or a location.
        locations.Report(session, item, kind, e.PlaySessionId);
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var state = session.PlayState;
        var paused = kind == "start" ? state?.IsPaused == true : e.IsPaused;
        var obs = Capture(kind, now, session, item, e.PlaySessionId, e.MediaSourceId, e.MediaInfo, paused,
            e.PlaybackPositionTicks, (e as PlaybackStopEventArgs)?.PlayedToCompletion, e.Item);
        Enqueue(new Playback(obs), kind is "start" or "stop");
        return Task.CompletedTask;
    }

    private void Enqueue(Work work, bool critical)
    {
        lock (_admission)
        {
            if ((critical || _queue.Reader.Count < Capacity - Reserved) && _queue.Writer.TryWrite(new(work, _pendingGap)))
            {
                _pendingGap = 0;
                return;
            }
            _pendingGap = FirstGap(_pendingGap, work.At);
            _dropped++;
        }
    }

    private static long FirstGap(long current, long next) => current == 0 ? next : Math.Min(current, next);

    private Observation Capture(string kind, long stamp, SessionInfo s, Guid item, string? playKey, string? sourceId,
        BaseItemDto? media, bool paused, long? ticks, bool? completed, BaseItem? libraryItem)
    {
        var state = s.PlayState;
        // Jellyfin clears session.PlayState before publishing a stop.
        var method = kind == "stop" ? null : state?.PlayMethod;
        sourceId = SourceKey(sourceId);
        var source = ResolveEdition(item, sourceId, libraryItem, media, kind);
        var transcode = method == PlayMethod.Transcode ? s.TranscodingInfo : null;
        int? bitrate = method switch { PlayMethod.Transcode => transcode?.Bitrate, PlayMethod.DirectPlay or PlayMethod.DirectStream => source?.Bitrate, _ => null };
        if (bitrate <= 0) bitrate = null;
        var streams = source?.MediaStreams;
        var videoStreams = streams?.Where(x => x.Type == MediaStreamType.Video).Take(2).ToArray();
        var video = videoStreams is { Length: 1 } ? videoStreams[0] : null;
        var audio = streams?.FirstOrDefault(x => x.Type == MediaStreamType.Audio && x.Index == state?.AudioStreamIndex);
        var episode = libraryItem as Episode;
        return new(kind, stamp, s.Id, string.IsNullOrWhiteSpace(playKey) ? null : playKey, s.UserId, item, s.Client, s.DeviceType, paused,
            ticks >= 0 ? ticks / 10000 : null, source?.RunTimeTicks / 10000,
            SourceKey(source?.Id) ?? sourceId, method?.ToString(), bitrate,
            bitrate == null ? null : transcode == null ? "sourceAdvertised" : "transcodeAdvertised",
            video?.Codec, audio?.Codec, state?.AudioStreamIndex, transcode?.TranscodeReasons.ToString(), completed,
            new(s.ApplicationVersion, video?.Width, video?.Height, audio?.Channels, transcode?.VideoCodec,
                transcode?.AudioCodec, transcode?.Width, transcode?.Height, transcode?.AudioChannels),
            episode?.SeriesId is { } series && series != Guid.Empty ? series : null,
            episode?.ParentIndexNumber, episode?.IndexNumber, episode?.IndexNumberEnd);
    }

    internal MediaSourceInfo? ResolveEdition(Guid item, string? requested, BaseItem? libraryItem, BaseItemDto? media, string kind)
    {
        if (kind == "stop" && string.IsNullOrEmpty(requested)) return null;
        if (libraryItem?.Id == item)
        {
            // NowPlayingItem can describe the main file or even the previously selected edition.
            // GetMediaSources enumerates the item's actual editions and their own stream lists.
            var source = _sourceCache.GetOrCreate((item, requested), entry =>
            {
                entry.Size = 1;
                entry.AbsoluteExpirationRelativeToNow = TimeSpan.FromMinutes(2);
                try { return SelectEdition(libraryItem.GetMediaSources(false), requested); }
                catch (Exception ex)
                {
                    logger.LogDebug("Mediaflow statistics could not read source metadata ({Type})", ex.GetType().Name);
                    return null;
                }
            });
            if (source != null || string.IsNullOrEmpty(requested)) return source;
        }
        // Some live sources exist only in the event DTO. Require its own explicitly matched
        // edition, or an explicitly single-edition DTO when the library item is unavailable.
        if (media?.Id != item || media.MediaSources == null) return null;
        if (string.IsNullOrEmpty(requested) && media.MediaSourceCount != 1) return null;
        return SelectEdition(media.MediaSources, requested);
    }

    private static MediaSourceInfo? SelectEdition(IReadOnlyList<MediaSourceInfo> sources, string? requested)
    {
        if (string.IsNullOrEmpty(requested)) return sources.Count == 1 ? sources[0] : null;
        return sources.FirstOrDefault(source => string.Equals(SourceKey(source.Id), SourceKey(requested), StringComparison.OrdinalIgnoreCase));
    }

    private static string? SourceKey(string? id) => Guid.TryParse(id, out var guid) ? guid.ToString("N") : id;

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        activity.EntryCreated += OnActivity;
        try
        {
            await Task.WhenAll(Consume(stoppingToken), Reconcile(stoppingToken)).ConfigureAwait(false);
        }
        finally
        {
            activity.EntryCreated -= OnActivity;
            _queue.Writer.TryComplete();
        }
    }

    private async Task Consume(CancellationToken ct)
    {
        bool breakIntervals = false;
        long gapAt = 0;
        await foreach (var pending in _queue.Reader.ReadAllAsync(ct))
        {
            if (pending.GapAt != 0)
            {
                gapAt = FirstGap(gapAt, pending.GapAt);
                breakIntervals = true;
            }
            for (int attempt = 0; ; attempt++)
            {
                try
                {
                    ct.ThrowIfCancellationRequested();
                    if (breakIntervals)
                    {
                        store.BreakIntervals();
                        breakIntervals = false;
                    }
                    switch (pending.Work)
                    {
                        case Playback playback:
                            store.Record(playback.Value, gapAt == 0);
                            break;
                        case DownloadRequest download:
                            store.Download(download.Id, download.At, download.Viewer, download.Item);
                            break;
                        case Maintenance maintenance:
                            store.Maintain(maintenance.At, maintenance.Present);
                            store.Checkpoint(maintenance.At, gapAt);
                            gapAt = 0;
                            break;
                    }
                    break;
                }
                catch (SqliteException ex) when ((ex.SqliteErrorCode is 5 or 6) && attempt < 2)
                {
                    await Task.Delay(TimeSpan.FromMilliseconds(250), ct).ConfigureAwait(false);
                }
                catch (Exception ex) when (!ct.IsCancellationRequested)
                {
                    breakIntervals = true;
                    gapAt = FirstGap(gapAt, pending.Work.At);
                    logger.LogWarning("Mediaflow statistics write failed ({Type})", ex.GetType().Name);
                    break;
                }
            }
        }
    }

    private async Task Reconcile(CancellationToken ct)
    {
        using var timer = new PeriodicTimer(TimeSpan.FromSeconds(PollSeconds));
        do
        {
            try
            {
                var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                var present = new HashSet<PlaybackPresence>();
                foreach (var session in sessions.Sessions)
                {
                    var item = session.NowPlayingItem;
                    if (item == null || item.Id == Guid.Empty || session.UserId == Guid.Empty)
                    {
                        locations.ClearIfIdle(session);
                        continue;
                    }
                    if (!session.IsActive) continue;
                    if (session.FullNowPlayingItem is { } current && current.Id == item.Id && !PlaybackQueries.Allows(current)) continue;
                    present.Add(new(session.Id, session.UserId.ToString("N"), item.Id.ToString("N")));
                    var last = new DateTimeOffset(session.LastPlaybackCheckIn.ToUniversalTime()).ToUnixTimeMilliseconds();
                    if (last < now - 30_000 || last > now) continue;
                    var state = session.PlayState;
                    // Jellyfin extrapolates PositionTicks on its own timer. A poll can recover identity only.
                    var observed = Capture("poll", last, session, item.Id, null, state?.MediaSourceId,
                        item, state?.IsPaused == true, null, null, session.FullNowPlayingItem);
                    Enqueue(new Playback(observed), false);
                }
                Enqueue(new Maintenance(now, present), true);
                int dropped;
                lock (_admission) { dropped = _dropped; _dropped = 0; }
                if (dropped > 0) logger.LogWarning("Mediaflow statistics queue skipped {Count} records; coverage is incomplete", dropped);
            }
            catch (Exception ex) when (!ct.IsCancellationRequested)
            {
                lock (_admission) { _pendingGap = FirstGap(_pendingGap, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()); }
                logger.LogWarning("Mediaflow statistics reconciliation failed ({Type})", ex.GetType().Name);
            }
        } while (await timer.WaitForNextTickAsync(ct).ConfigureAwait(false));
    }

    public override void Dispose()
    {
        base.Dispose();
        _sourceCache.Dispose();
    }

    private void OnActivity(object? sender, GenericEventArgs<ActivityLogEntry> args)
    {
        var e = args.Argument;
        if (e.Type != "UserDownloadingContent" || !Guid.TryParse(e.ItemId, out var item) || e.UserId == Guid.Empty) return;
        Enqueue(new DownloadRequest(e.Id, new DateTimeOffset(e.Date.ToUniversalTime()).ToUnixTimeMilliseconds(), e.UserId, item), true);
    }
}
