using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;

namespace Mediaflow.Plugin.Models;

[ApiController, Authorize(Policy = "RequiresElevation"), Route("Mediaflow/v1/models/admin")]
public sealed class ModelAdminController(ViewerAccess access, ModelDownloads downloads) : ControllerBase
{
    private bool Authorized() => access.Current(User) is { } user && ViewerAccess.IsAdmin(user);

    [HttpGet]
    public IActionResult Get() => Authorized() ? Ok(downloads.Status()) : Forbid();

    public sealed record Settings(bool Enabled, long QuotaBytes);

    [HttpPost("settings"), RequestSizeLimit(4096)]
    public IActionResult Configure([FromBody] Settings input) =>
        Change(() => downloads.Configure(input.Enabled, input.QuotaBytes));

    [HttpPost("{id}/download")]
    public IActionResult Download(string id) => Change(() => downloads.Change(id, "download"));

    [HttpPost("{id}/cancel")]
    public IActionResult Cancel(string id) => Change(() => downloads.Change(id, "cancel"));

    [HttpPost("{id}/remove")]
    public IActionResult Remove(string id) => Change(() => downloads.Change(id, "remove"));

    private IActionResult Change(Func<int> change)
    {
        if (!Authorized()) return Forbid();
        try { return StatusCode(change()); }
        catch (IOException) { return StatusCode(503); }
        catch (UnauthorizedAccessException) { return StatusCode(503); }
    }
}
