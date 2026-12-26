using Jellyfin.Api.Extensions;
using Jellyfin.Data;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Common.Configuration;
using MediaBrowser.Common.Plugins;
using MediaBrowser.Controller;
using MediaBrowser.Controller.Library;
using MediaBrowser.Controller.Plugins;
using MediaBrowser.Model.Plugins;
using MediaBrowser.Model.Serialization;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Extensions.DependencyInjection;
using System.Text.Json;
using JUser = Jellyfin.Database.Implementations.Entities.User;

namespace Mediaflow.Optimizer;

public sealed class OptimizerPlugin(IApplicationPaths paths, IXmlSerializer xml)
    : BasePlugin<BasePluginConfiguration>(paths, xml), IHasWebPages
{
    public override string Name => "Mediaflow Optimizer";
    public override Guid Id => Guid.Parse("8c73466f-94f2-4c06-a9a1-eb29a96b50d0");
    public IEnumerable<PluginPageInfo> GetPages() =>
        [new() { Name = Name, EmbeddedResourcePath = "Mediaflow.Optimizer.Configuration.html" }];
}

public sealed class Registration : IPluginServiceRegistrator
{
    public void RegisterServices(IServiceCollection services, IServerApplicationHost host)
    {
        services.AddSingleton<Store>();
        services.AddSingleton<OptimizerService>();
        services.AddHostedService(sp => sp.GetRequiredService<OptimizerService>());
    }
}

[ApiController, Authorize(Policy = "RequiresElevation"), Route("MediaflowOptimizer/v1")]
[ResponseCache(NoStore = true, Location = ResponseCacheLocation.None)]
public sealed class OptimizerController(OptimizerService optimizer, IUserManager users) : ControllerBase
{
    private static readonly JsonSerializerOptions JsonOptions = new(JsonSerializerDefaults.Web);
    private JUser? Administrator()
    {
        if (User.Identity?.IsAuthenticated != true || User.GetIsApiKey()) return null;
        return OptimizerService.Admin(users, User.GetUserId());
    }

    private IActionResult Reply(JUser admin, object value)
    {
        if (Administrator()?.Id != admin.Id) return Forbid();
        return new JsonResult(value, JsonOptions);
    }

    [HttpGet("status")]
    public IActionResult Status() => Administrator() is { } admin ? Reply(admin, optimizer.Status(admin)) : Forbid();

    [HttpGet("history")]
    public IActionResult History() => Administrator() is { } admin ? Reply(admin, optimizer.History(admin)) : Forbid();

    [HttpPost("libraries"), RequestSizeLimit(16384)]
    public IActionResult Configure([FromBody] LibrarySelection selection)
    {
        if (Administrator() is not { } admin) return Forbid();
        if (selection.Ids is not { Length: <= 128 } || selection.KeepLanguages is not { Length: > 0 and <= 32 }
            || selection.Ids.Any(id => !Guid.TryParse(id, out _))
            || selection.KeepLanguages.Any(code => code is not { Length: 2 or 3 } || !code.All(char.IsAsciiLetter)))
            return BadRequest();
        var normalized = new LibrarySelection(
            selection.Ids.Select(id => Guid.Parse(id).ToString("N")).Distinct().Order().ToArray(),
            selection.KeepLanguages.Select(code => code.ToLowerInvariant()).Distinct().Order().ToArray());
        return StatusCode(optimizer.Configure(admin, normalized));
    }

    [HttpPost("scan")]
    public IActionResult Scan() => Administrator() is { } admin ? StatusCode(optimizer.Start(admin)) : Forbid();

    [HttpPost("cancel")]
    public IActionResult Cancel() => Administrator() is { } admin ? StatusCode(optimizer.Cancel(admin)) : Forbid();

    [HttpGet("findings")]
    public IActionResult Findings([FromQuery] int offset = 0, [FromQuery] int limit = 50,
        [FromQuery] bool dismissed = false, [FromQuery] string? id = null, [FromQuery] bool inventory = false)
    {
        if (Administrator() is not { } admin) return Forbid();
        if (offset < 0 || limit is < 1 or > 100 || (id != null && !ValidId(id))) return BadRequest();
        return Reply(admin, optimizer.Page(admin, id, inventory, dismissed, offset, limit));
    }

    [HttpPost("findings/{id}/dismiss")]
    public IActionResult Dismiss(string id) => Decide(id, true);

    [HttpPost("findings/{id}/restore")]
    public IActionResult Restore(string id) => Decide(id, false);

    private static bool ValidId(string id) => id.Length == 64 && id.All(char.IsAsciiHexDigit);
    private IActionResult Decide(string id, bool dismiss)
    {
        if (Administrator() is not { } admin) return Forbid();
        if (!ValidId(id)) return BadRequest();
        return StatusCode(optimizer.Decide(admin, id, dismiss));
    }
}
