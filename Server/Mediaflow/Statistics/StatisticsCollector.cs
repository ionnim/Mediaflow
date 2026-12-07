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
        services.AddSingleton<StatisticsCollector>();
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

public sealed class StatisticsCollector(StatisticsStore store, ISessionManager sessions, IActivityManager activity,
    ILogger<StatisticsCollector> logger) : BackgroundService
{
    // Bounded queue with backpressure. Each event captures values before Jellyfin mutates SessionInfo.
    private readonly Channel<Observation> _queue = Channel.CreateBounded<Observation>(new BoundedChannelOptions(512)
        { SingleReader = true, FullMode = BoundedChannelFullMode.Wait });
    private long _firstFailedWrite;
    private readonly MemoryCache _sourceCache = new(new MemoryCacheOptions { SizeLimit = 256 });

    internal Task Report(PlaybackProgressEventArgs e, string kind)
    {
        var session = e.Session;
        var item = e.Item?.Id ?? e.MediaInfo?.Id ?? Guid.Empty;
        if (session == null || item == Guid.Empty || session.UserId == Guid.Empty) return Task.CompletedTask;
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var state = session.PlayState;
        var paused = kind == "start" ? state?.IsPaused == true : e.IsPaused;
        var obs = Capture(kind, now, session, item, e.PlaySessionId, e.MediaSourceId, e.MediaInfo, paused,
            e.PlaybackPositionTicks, (e as PlaybackStopEventArgs)?.PlayedToCompletion, e.Item);
        return _queue.Writer.WriteAsync(obs).AsTask();
    }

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

    private MediaSourceInfo? ResolveEdition(Guid item, string? requested, BaseItem? libraryItem, BaseItemDto? media, string kind)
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
        return sources.FirstOrDefault(source => string.Equals(SourceKey(source.Id), requested, StringComparison.OrdinalIgnoreCase));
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
        bool resetAfterFailure = false;
        await foreach (var observation in _queue.Reader.ReadAllAsync(ct))
        {
            try { store.Record(observation, resetAfterFailure); resetAfterFailure = false; }
            catch (Exception ex)
            {
                resetAfterFailure = true;
                FlagCoverageGap();
                logger.LogError("Mediaflow statistics write failed ({Type})", ex.GetType().Name);
            }
        }
    }

    private async Task Reconcile(CancellationToken ct)
    {
        using var timer = new PeriodicTimer(TimeSpan.FromSeconds(15));
        do
        {
            try
            {
                var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                var present = new HashSet<string>();
                foreach (var session in sessions.Sessions)
                {
                    var item = session.NowPlayingItem;
                    if (item == null || item.Id == Guid.Empty || session.UserId == Guid.Empty) continue;
                    present.Add(session.Id);
                    var last = new DateTimeOffset(session.LastPlaybackCheckIn.ToUniversalTime()).ToUnixTimeMilliseconds();
                    if (last < now - 30_000 || last > now) continue;
                    var state = session.PlayState;
                    // Jellyfin extrapolates PositionTicks on its own timer. A poll can recover identity only.
                    var observed = Capture("poll", last, session, item.Id, null, state?.MediaSourceId,
                        item, state?.IsPaused == true, null, null, session.FullNowPlayingItem);
                    await _queue.Writer.WriteAsync(observed, ct).ConfigureAwait(false);
                }
                store.Maintain(now, present);
                var failedAt = Interlocked.Exchange(ref _firstFailedWrite, 0);
                try { store.Checkpoint(now, failedAt); }
                catch
                {
                    if (failedAt != 0) Interlocked.CompareExchange(ref _firstFailedWrite, failedAt, 0);
                    throw;
                }
            }
            catch (Exception ex) when (!ct.IsCancellationRequested)
            {
                FlagCoverageGap();
                logger.LogWarning("Mediaflow statistics reconciliation failed ({Type})", ex.GetType().Name);
            }
        } while (await timer.WaitForNextTickAsync(ct).ConfigureAwait(false));
    }

    private void FlagCoverageGap() => Interlocked.CompareExchange(ref _firstFailedWrite,
        DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), 0);

    public override void Dispose()
    {
        base.Dispose();
        _sourceCache.Dispose();
    }

    private void OnActivity(object? sender, GenericEventArgs<ActivityLogEntry> args)
    {
        var e = args.Argument;
        if (e.Type != "UserDownloadingContent" || !Guid.TryParse(e.ItemId, out var item) || e.UserId == Guid.Empty) return;
        try { store.Download(e.Id, new DateTimeOffset(e.Date.ToUniversalTime()).ToUnixTimeMilliseconds(), e.UserId, item); }
        catch (Exception ex) { logger.LogError("Mediaflow download request write failed ({Type})", ex.GetType().Name); }
    }
}
