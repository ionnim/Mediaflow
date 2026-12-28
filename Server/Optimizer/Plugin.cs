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
    public IEnumerable<PluginPageInfo> GetPages()
    {
        // Jellyfin Web links to the first configuration page. Give each release a fresh
        // URL while keeping existing bookmarks to the original page functional.
        const string resource = "Mediaflow.Optimizer.Configuration.html";
        yield return new PluginPageInfo { Name = $"MediaflowOptimizer-{typeof(OptimizerPlugin).Assembly.GetName().Version}",
            DisplayName = Name, EmbeddedResourcePath = resource };
        yield return new PluginPageInfo { Name = Name, EmbeddedResourcePath = resource };
    }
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
public sealed partial class OptimizerController(OptimizerService optimizer, IUserManager users) : ControllerBase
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

    [HttpGet("folders")]
    public IActionResult Folders([FromQuery] string libraryId, [FromQuery] string rootId,
        [FromQuery] string? relative = null, [FromQuery] int offset = 0, [FromQuery] int limit = 50,
        [FromQuery] string? search = null)
    {
        if (Administrator() is not { } admin) return Forbid();
        if (!Guid.TryParse(libraryId, out var library) || !ValidId(rootId) ||
            offset is < 0 or > 10_000_000 || limit is < 1 or > 100 || search is { Length: > 128 }) return BadRequest();
        var (status, page) = optimizer.Folders(admin, new(library.ToString("N"), rootId, relative ?? ""),
            offset, limit, search?.Trim(), HttpContext.RequestAborted);
        return page != null ? Reply(admin, page) : StatusCode(status);
    }

    [HttpPost("libraries"), RequestSizeLimit(512 * 1024)]
    public IActionResult Configure([FromBody] LibrarySelection selection)
    {
        if (Administrator() is not { } admin) return Forbid();
        if (selection.Ids is not { Length: <= 128 } || selection.KeepLanguages is not { Length: > 0 and <= 32 }
            || selection.StartAt is < 1 or > 10_000_000 || selection.Limit is < 0 or > 100_000
            || selection.Folders is { Length: > 64 }
            || selection.Folders?.Any(f => f == null || !Guid.TryParse(f.LibraryId, out _) ||
                !ValidId(f.RootId) || f.Relative is not { Length: <= 1024 }) == true
            || (selection.DubLanguage != null && !selection.KeepLanguages.Contains(selection.DubLanguage, StringComparer.OrdinalIgnoreCase))
            || selection.Ids.Any(id => !Guid.TryParse(id, out _))
            || selection.KeepLanguages.Any(code => code is not { Length: 2 or 3 } || !code.All(char.IsAsciiLetter)))
            return BadRequest();
        var normalized = new LibrarySelection(
            selection.Ids.Select(id => Guid.Parse(id).ToString("N")).Distinct().Order().ToArray(),
            selection.KeepLanguages.Select(code => code.ToLowerInvariant()).Distinct().Order().ToArray(),
            selection.Folders?.Select(f => f with { LibraryId = Guid.Parse(f.LibraryId).ToString("N") })
                .OrderBy(f => f.LibraryId, StringComparer.Ordinal).ThenBy(f => f.RootId, StringComparer.Ordinal)
                .ThenBy(f => f.Relative, StringComparer.Ordinal).ToArray(),
            selection.StartAt, selection.Limit, selection.TrailersOnly, selection.DubLanguage?.ToLowerInvariant(), selection.SkipChecked);
        return StatusCode(optimizer.Configure(admin, normalized));
    }

    [HttpPost("scan")]
    public IActionResult Scan([FromQuery] string? revision = null) =>
        Administrator() is { } admin ? StatusCode(optimizer.Start(admin, revision)) : Forbid();

    [HttpPost("resume")]
    public IActionResult Resume([FromQuery] string? runId)
    {
        if (Administrator() is not { } admin) return Forbid();
        if (!Guid.TryParseExact(runId, "N", out var run)) return BadRequest();
        return StatusCode(optimizer.Resume(admin, run.ToString("N")));
    }

    [HttpPost("cancel")]
    public IActionResult Cancel() => Administrator() is { } admin ? StatusCode(optimizer.Cancel(admin)) : Forbid();

    [HttpGet("findings")]
    public IActionResult Findings([FromQuery] int offset = 0, [FromQuery] int limit = 50,
        [FromQuery] bool dismissed = false, [FromQuery] string? id = null, [FromQuery] bool inventory = false,
        [FromQuery] string? category = null, [FromQuery] string? dubbing = null, [FromQuery] bool trailersOnly = false)
    {
        if (Administrator() is not { } admin) return Forbid();
        if (offset < 0 || limit is < 1 or > 100 || (id != null && !ValidId(id))) return BadRequest();
        if (category != null && (inventory || id != null || category is not ("video" or "tracks" or "trailer" or "path" or "disc" or "probe")))
            return BadRequest();
        if (dubbing != null && (!inventory || id != null || dubbing is not ("present" or "later" or "absent" or "unknown" or "original")))
            return BadRequest();
        if (trailersOnly && (!inventory || id != null)) return BadRequest();
        return Reply(admin, optimizer.Page(admin, id, inventory, dismissed, offset, limit, category, dubbing, trailersOnly));
    }

    [HttpPost("findings/{id}/dismiss")]
    public IActionResult Dismiss(string id) => Decide(id, true);

    [HttpPost("findings/{id}/restore")]
    public IActionResult Restore(string id) => Decide(id, false);

    private static bool ValidId(string? id) => id is { Length: 64 } && id.All(char.IsAsciiHexDigit);
    private IActionResult Decide(string id, bool dismiss)
    {
        if (Administrator() is not { } admin) return Forbid();
        if (!ValidId(id)) return BadRequest();
        return StatusCode(optimizer.Decide(admin, id, dismiss));
    }
}
