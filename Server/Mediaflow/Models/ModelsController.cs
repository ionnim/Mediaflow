using Jellyfin.Data;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller.Library;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Net.Http.Headers;

namespace Mediaflow.Plugin.Models;

[ApiController, Authorize, Route("Mediaflow/v1/models")]
public sealed class ModelsController(ModelMirror mirror, ViewerAccess access, IUserManager users) : ControllerBase
{
    private static bool Enabled => MediaflowPlugin.Instance.Configuration.EnableModelMirror;

    [HttpGet]
    public IActionResult Manifest()
    {
        if (access.Current(User) is null) return Forbid();
        return Ok(new { schemaVersion = 1, models = ModelMirror.Catalog.Values.Where(m => Enabled && mirror.Available(m)) });
    }

    [HttpPost("{id}/lease")]
    public IActionResult Lease(string id)
    {
        var viewer = access.Current(User);
        if (viewer is null) return Forbid();
        if (!Enabled || !ModelMirror.Catalog.TryGetValue(id, out var model) || !mirror.Available(model)) return NotFound();
        return Ok(new { schemaVersion = 1, model, key = mirror.Grant(model, viewer.Id) });
    }

    [AllowAnonymous, HttpGet("{id}/file"), HttpHead("{id}/file")]
    public IActionResult Download(string id)
    {
        var header = Request.Headers.Authorization.ToString();
        if (header.StartsWith("Bearer ", StringComparison.Ordinal))
        {
            var viewer = mirror.LeasedViewer(header[7..], id);
            if (viewer is null || users.GetUserById(viewer.Value) is not { } user ||
                user.HasPermission(PermissionKind.IsDisabled)) return Unauthorized();
        }
        else if (access.Current(User) is null) return Unauthorized();
        if (!Enabled || !ModelMirror.Catalog.TryGetValue(id, out var model) || !mirror.Available(model)) return NotFound();
        if (Url.Action(nameof(License), new { id }) is { } license)
            Response.Headers.Link = $"<{license}>; rel=\"license\"";
        return PhysicalFile(mirror.PathFor(model), "application/octet-stream", model.Filename,
            null, new EntityTagHeaderValue("\"" + model.Sha256 + "\""), enableRangeProcessing: true);
    }

    [HttpGet("{id}/license")]
    public IActionResult License(string id)
    {
        if (access.Current(User) is null) return Forbid();
        if (!Enabled || !ModelMirror.Catalog.TryGetValue(id, out var model)) return NotFound();
        return File(ModelMirror.LicenseFor(model), "text/plain; charset=utf-8");
    }

    [HttpPut("{id}/file"), RequestSizeLimit(2_147_023_008L)]
    public async Task<IActionResult> Import(string id, CancellationToken token)
    {
        if (access.Current(User) is not { } user || !ViewerAccess.IsAdmin(user)) return Forbid();
        if (!Enabled || !ModelMirror.Catalog.TryGetValue(id, out var model)) return NotFound();
        return StatusCode(await mirror.Import(model, Request.Body, Request.ContentLength, token));
    }
}
