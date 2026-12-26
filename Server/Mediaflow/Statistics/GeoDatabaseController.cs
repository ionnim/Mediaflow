using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;

namespace Mediaflow.Plugin.Statistics;

[ApiController, Authorize(Policy = "RequiresElevation"), Route("Mediaflow/v1/statistics/admin/geoip")]
public sealed class GeoDatabaseController(ViewerAccess access, GeoDatabase database) : ControllerBase
{
    private bool Authorized() => access.Current(User) is { } user && ViewerAccess.IsAdmin(user);

    [HttpGet, ResponseCache(NoStore = true, Location = ResponseCacheLocation.None)]
    public IActionResult Get() => Authorized() ? Ok(database.Status()) : Forbid();

    [HttpPost("settings"), RequestSizeLimit(4096)]
    public IActionResult Configure([FromBody] GeoSettings input) =>
        Change(() => database.Configure(input.Revision, input.Account, input.LicenseKey, input.RemoveKey, input.Automatic, input.Source));

    [HttpPost("update")]
    public IActionResult Update([FromQuery] long revision) => Change(() => database.RequestCheck(revision));

    [HttpPost("remove")]
    public IActionResult Remove([FromQuery] long revision) => Change(() => database.Remove(revision));

    [HttpPost("upload"), RequestSizeLimit(GeoLiteDownload.Limit), Consumes("application/octet-stream")]
    public async Task<IActionResult> Upload([FromQuery] long revision)
    {
        if (!Authorized()) return Forbid();
        try { return StatusCode(await database.Upload(revision, Request.Body, Authorized, HttpContext.RequestAborted)); }
        catch (Exception) { return StatusCode(503); }
    }

    private IActionResult Change(Func<int> change)
    {
        if (!Authorized()) return Forbid();
        try { return StatusCode(change()); }
        catch (Exception) { return StatusCode(503); }
    }

    public sealed class GeoSettings
    {
        public long Revision { get; set; }
        public string? Source { get; set; }
        public string? Account { get; set; }
        public string? LicenseKey { get; set; }
        public bool RemoveKey { get; set; }
        public bool Automatic { get; set; }
    }
}
