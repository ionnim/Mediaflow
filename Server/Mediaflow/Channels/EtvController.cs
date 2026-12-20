using Jellyfin.Data;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;

namespace Mediaflow.Plugin.Channels;

[ApiController, Authorize, Route("Mediaflow/v1/etv")]
public sealed class EtvController(EtvSchedule schedule, ViewerAccess access, IServerApplicationHost host) : ControllerBase
{
    [HttpGet]
    public IActionResult Get(CancellationToken token)
    {
        var user = access.Current(User);
        if (user == null) return Forbid();
        if (Request.Query.Count > 0) return BadRequest();
        var slots = schedule.Read(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), token);
        var visible = slots != null && user.HasPermission(PermissionKind.EnableMediaPlayback)
            ? access.VisibleIds(user, slots.Select(s => s.ItemId)) : [];
        var channels = (slots ?? []).GroupBy(s => s.Number).Select(group => new
        {
            number = group.Key,
            programs = group.Select(s => new
            {
                s.StartMs, s.EndMs,
                itemId = visible.Contains(s.ItemId) ? s.ItemId.ToString("N") : null
            })
        });
        return Ok(new
        {
            serverId = host.SystemId, viewerId = user.Id.ToString("N"),
            serverTimeMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), ready = slots != null, channels
        });
    }
}
