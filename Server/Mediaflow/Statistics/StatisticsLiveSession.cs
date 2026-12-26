using System.Text.Json;
using System.Text.Json.Serialization;
using Jellyfin.Api.Helpers;
using MediaBrowser.Common.Extensions;
using MediaBrowser.Controller.Session;
using MediaBrowser.Model.Session;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc;

namespace Mediaflow.Plugin.Statistics;

public sealed partial class StatisticsController
{
    private const int LiveMessageLimit = 1024;
    private static readonly JsonSerializerOptions LiveWireFormat = new(JsonSerializerDefaults.Web);

    [HttpGet("admin/live/session"), Authorize(Policy = "RequiresElevation")]
    public async Task<IActionResult> LiveSession(string sessionId, [FromQuery] bool inspectStream = false)
    {
        var viewer = access.Current(User);
        if (viewer == null || !ViewerAccess.IsAdmin(viewer)) return Forbid();
        var target = CurrentPlayback(sessionId);
        if (target is null || KeyFor(target) is not { } key || !access.VisibleIds(viewer, [key.ItemId]).Any()) return NotFound();

        var observation = ReadLiveObservation(key, target.LastPlaybackCheckIn);
        var area = locations.Current(target, key, locations.Available);
        string? sourceContainer = null;
        LiveStreamSample? sample = null;
        if (inspectStream)
        {
            var source = collector.ResolveEdition(key.ItemId, key.MediaSourceId,
                target.FullNowPlayingItem, target.NowPlayingItem, "details");
            sourceContainer = source?.Container;
            if (observation?.PlayKey is { } play && source?.Id is { } sourceId &&
                target.PlayState?.PlayMethod is PlayMethod.Transcode or PlayMethod.DirectStream)
            {
                sample = await streamProbe.Read(play, target.DeviceId, sourceId, HttpContext.RequestAborted)
                    .ConfigureAwait(false);
                // Progress can race a probe. Drop the stale sample and controls for this
                // refresh rather than telling the client that a still-listed session ended.
                if (sample != null && ReadLiveObservation(key, target.LastPlaybackCheckIn)?.Id != observation.Id)
                {
                    observation = null;
                    sample = null;
                }
            }
        }
        var mayControl = observation != null && target.SupportsRemoteControl && MayControl(viewer.Id, target);
        if (access.Current(User) is not { } fresh || fresh.Id != viewer.Id || !ViewerAccess.IsAdmin(fresh)) return Forbid();
        if (!ReferenceEquals(CurrentPlayback(sessionId), target) || KeyFor(target) != key) return NotFound();
        return new JsonResult(new
        {
            target = key,
            area,
            observation,
            sourceContainer,
            sample,
            canControlPlayback = mayControl && target.SupportsMediaControl,
            canDisplayMessage = mayControl && target.SupportedCommands.Contains(GeneralCommandType.DisplayMessage)
        }, LiveWireFormat);
    }

    [HttpPost("admin/live/command"), Authorize(Policy = "RequiresElevation")]
    [RequestSizeLimit(16 * 1024)]
    public async Task<IActionResult> LiveCommand([FromBody] LiveCommandRequest request)
    {
        var viewer = access.Current(User);
        if (viewer == null || !ViewerAccess.IsAdmin(viewer)) return Forbid();
        var playback = request.Command switch
        {
            "Pause" => PlaystateCommand.Pause,
            "Unpause" => PlaystateCommand.Unpause,
            "Stop" => PlaystateCommand.Stop,
            _ => (PlaystateCommand?)null
        };
        var message = request.Command == "DisplayMessage" ? request.Text?.Trim() : null;
        if (request.Target is not { } expected || string.IsNullOrWhiteSpace(expected.SessionId)
            || (playback == null && (string.IsNullOrEmpty(message) || message.Length > LiveMessageLimit))) return BadRequest();
        if (request.ObservationId is not > 0) return Conflict();

        try
        {
            var controller = await RequestHelpers.GetSession(sessionManager, userManager, HttpContext).ConfigureAwait(false);
            if (access.Current(User) is not { } fresh || fresh.Id != viewer.Id || !ViewerAccess.IsAdmin(fresh)) return Forbid();
            var target = CurrentPlayback(expected.SessionId);
            if (target is null || KeyFor(target) != expected) return Conflict();
            var checkIn = target.LastPlaybackCheckIn;
            if (ReadLiveObservation(expected, checkIn)?.Id != request.ObservationId) return Conflict();
            if (!access.VisibleIds(fresh, [expected.ItemId]).Any()) return Forbid();
            if (!target.SupportsRemoteControl || (playback.HasValue
                ? !target.SupportsMediaControl : !target.SupportedCommands.Contains(GeneralCommandType.DisplayMessage)))
                return StatusCode(StatusCodes.Status422UnprocessableEntity);
            if (!MayControl(fresh.Id, target)) return Forbid();
            if (KeyFor(target) != expected || target.LastPlaybackCheckIn != checkIn
                || !ReferenceEquals(CurrentPlayback(expected.SessionId), target)) return Conflict();

            var ct = HttpContext.RequestAborted;
            ct.ThrowIfCancellationRequested();
            if (playback is { } command)
                await sessionManager.SendPlaystateCommand(controller.Id, target.Id, new PlaystateRequest { Command = command }, ct).ConfigureAwait(false);
            else
                await sessionManager.SendMessageCommand(controller.Id, target.Id, new MessageCommand { Header = "Mediaflow", Text = message! }, ct).ConfigureAwait(false);
        }
        catch (ResourceNotFoundException)
        {
            return Conflict();
        }
        return NoContent();
    }

    private SessionInfo? CurrentPlayback(string id) =>
        sessionManager.Sessions.FirstOrDefault(session => session.Id == id && session.IsActive && session.NowPlayingItem != null);

    private bool MayControl(Guid viewer, SessionInfo target) =>
        sessionManager.GetSessions(viewer, target.DeviceId, null, viewer, false)
            .Any(session => session.Id == target.Id);

    internal static LivePlaybackKey? KeyFor(SessionInfo session) =>
        session.NowPlayingItem is { } item && item.Id != Guid.Empty && session.UserId != Guid.Empty
            ? new(session.Id, session.UserId, item.Id, OptionalId(session.PlaylistItemId),
                OptionalId(session.PlayState?.MediaSourceId), OptionalId(session.PlayState?.LiveStreamId))
            : null;

    private static string? OptionalId(string? value) => string.IsNullOrWhiteSpace(value) ? null : value;

    private LiveObservation? ReadLiveObservation(LivePlaybackKey key, DateTime lastPlaybackCheckIn)
    {
        _ = store;
        using var c = db.Open();
        using var command = c.Command("""
            SELECT s.id,s.started,CASE WHEN s.source='jellyfin.start' THEN s.started END,
                (SELECT sum(finish-start) FROM mf_intervals WHERE session=s.id AND kind='active'
                    AND position_start IS NOT NULL AND position_end IS NOT NULL),e.bitrate,e.bitrate_source,e.method,s.play_key
            FROM mf_sessions s
            LEFT JOIN mf_events e ON e.id=(SELECT max(id) FROM mf_events WHERE session=s.id)
            -- A provisional poll can still be claimed by the first real start.
            -- Never issue a remote control target on that basis alone.
            WHERE s.transport=$transport AND s.viewer=$viewer AND s.item=$item AND s.state IN ('playing','paused')
                AND s.last_seen >= $checkIn
                AND ($source IS NULL OR e.source_id IS NULL OR e.source_id=$source)
            """, ("transport", key.SessionId), ("viewer", key.UserId.ToString("N")), ("item", key.ItemId.ToString("N")),
            // The collector may still be writing the latest Jellyfin event for a replay of the same item.
            ("checkIn", new DateTimeOffset(lastPlaybackCheckIn.ToUniversalTime()).ToUnixTimeMilliseconds()),
            ("source", Guid.TryParse(key.MediaSourceId, out var sourceId) ? sourceId.ToString("N") : key.MediaSourceId));
        using var row = command.ExecuteReader();
        return row.Read() ? new(row.GetInt64(0), row.GetInt64(1), row.IsDBNull(2) ? null : row.GetInt64(2),
            row.IsDBNull(3) ? null : row.GetInt64(3), row.IsDBNull(4) ? null : row.GetInt32(4),
            row.IsDBNull(5) ? null : row.GetString(5), row.IsDBNull(6) ? null : row.GetString(6),
            row.IsDBNull(7) ? null : row.GetString(7)) : null;
    }

    public sealed record LivePlaybackKey(string SessionId, Guid UserId, Guid ItemId, string? PlaylistItemId, string? MediaSourceId, string? LiveStreamId);
    public sealed record LiveCommandRequest(LivePlaybackKey? Target, long? ObservationId, string Command, string? Text);
    private sealed record LiveObservation(long Id, long ObservedSinceUtcMs, long? StartedUtcMs, long? ActiveMs,
        int? AdvertisedBitrate, string? BitrateSource, string? PlaybackMethod, [property: JsonIgnore] string? PlayKey);
}
