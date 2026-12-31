using MediaBrowser.Common.Configuration;
using MediaBrowser.Common.Plugins;
using MediaBrowser.Controller;
using MediaBrowser.Controller.Plugins;
using MediaBrowser.Model.Plugins;
using MediaBrowser.Model.Serialization;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.Controllers;
using Microsoft.AspNetCore.Mvc.Filters;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Xml.Serialization;

namespace Mediaflow.Plugin;

public sealed class Configuration : BasePluginConfiguration
{
    public bool EnableModelMirror { get; set; }
    public bool EnableEnhancedReviewSync { get; set; }
    public long ModelQuotaBytes { get; set; } = 8_000_000_000;
    public string? SeerrUrl { get; set; }
    public bool EnableSpotlightNames { get; set; } = true;

    // XML persists only the protected value. The dashboard can write a replacement but never read it.
    [JsonIgnore]
    public string? ProtectedSeerrApiKey { get; set; }

    private string? pendingSeerrKey;
    [XmlIgnore, JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? SeerrApiKey { get => null; set => pendingSeerrKey = value; }

    [XmlIgnore, JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public bool RemoveSeerrApiKey { get; set; }

    [XmlIgnore]
    public string SeerrApiKeyStatus => MediaflowPlugin.Instance.SeerrKeys.Status(SeerrUrl, ProtectedSeerrApiKey);

    [XmlIgnore]
    public bool SeerrServiceKeyConfigured => Seerr.SeerrKeys.HasServiceKey;

    internal void PrepareSeerr(Configuration previous, Seerr.SeerrKeys keys)
    {
        var input = pendingSeerrKey;
        pendingSeerrKey = null;
        if (!Seerr.SeerrAddress.TryNormalize(SeerrUrl, out var address))
            throw new ArgumentException("Enter a valid HTTPS base URL for Seerr.");
        ProtectedSeerrApiKey = keys.Update(previous.SeerrUrl, previous.ProtectedSeerrApiKey, address, input, RemoveSeerrApiKey);
        RemoveSeerrApiKey = false;
        SeerrUrl = address;
    }
}

public sealed class MediaflowPlugin : BasePlugin<Configuration>, IHasWebPages
{
    public static MediaflowPlugin Instance { get; private set; } = null!;
    public override string Name => "Mediaflow";
    public override Guid Id => Guid.Parse("61d43891-8aa9-4225-ba91-a091eace7262");

    private readonly object settingsLock = new();
    internal Seerr.SeerrKeys SeerrKeys { get; }

    public MediaflowPlugin(IApplicationPaths paths, IXmlSerializer xml, ILogger<MediaflowPlugin> logger) : base(paths, xml)
    {
        SeerrKeys = new(paths.DataPath);
        Instance = this;
        PluginUpdateGuard.Protect(paths.PluginsPath, Id, logger);
    }

    public IEnumerable<PluginPageInfo> GetPages() =>
        [new() { Name = Name, EmbeddedResourcePath = "Mediaflow.Plugin.Seerr.Configuration.html" }];

    internal void ConfigureMirror(bool enabled, long quota)
    {
        lock (settingsLock)
        {
            var config = Configuration;
            var previous = (config.EnableModelMirror, config.ModelQuotaBytes);
            try
            {
                (config.EnableModelMirror, config.ModelQuotaBytes) = (enabled, quota);
                SaveConfiguration();
            }
            catch
            {
                (config.EnableModelMirror, config.ModelQuotaBytes) = previous;
                throw;
            }
        }
    }

    public override void UpdateConfiguration(BasePluginConfiguration configuration)
    {
        lock (settingsLock)
        {
            if (configuration is Configuration updated) updated.PrepareSeerr(Configuration, SeerrKeys);
            base.UpdateConfiguration(configuration);
        }
    }
}

public sealed class Registration : IPluginServiceRegistrator
{
    public void RegisterServices(IServiceCollection services, IServerApplicationHost host)
    {
        services.AddSingleton<PluginDatabase>();
        services.AddSingleton<ViewerAccess>();
        services.AddSingleton<Statistics.GeoDatabase>();
        services.AddHostedService(provider => provider.GetRequiredService<Statistics.GeoDatabase>());
        services.AddSingleton<Seerr.SeerrQueueService>();
        services.AddHostedService(provider => provider.GetRequiredService<Seerr.SeerrQueueService>());
        services.AddSingleton<Channels.EtvSchedule>();
        services.AddHostedService(provider => provider.GetRequiredService<Channels.EtvSchedule>());
        services.AddSingleton<Imports.KinopoiskImport>();
        services.AddSingleton<Imports.KinopoiskUndo>();
        services.AddSingleton<Imports.ImportItemLocks>();
        services.Configure<MvcOptions>(options => options.Filters.AddService<Imports.ImportItemLocks>());
        services.AddSingleton<Models.ModelMirror>();
        services.AddSingleton<Models.ModelDownloads>();
        services.AddHostedService(provider => provider.GetRequiredService<Models.ModelDownloads>());
        services.AddSingleton<Invitations.InvitationStore>();
        services.AddSingleton<Invitations.InvitedAccounts>();
        Statistics.StatisticsServices.AddStatistics(services);
        Statistics.DeliveryServices.Register(services);
        Reviews.ReviewServices.AddReviews(services);
        Index.IndexServices.AddIndex(services);
        services.AddSingleton<Spotlight.SpotlightNames>();
        services.AddHostedService(provider => provider.GetRequiredService<Spotlight.SpotlightNames>());
        services.AddSingleton<Spotlight.SpotlightIndex>();
        services.Configure<MvcOptions>(options => options.Filters.Add(new MediaflowResults()));
    }
}

// Limit this wire format to the plugin's own routes. Jellyfin has its own global JSON conventions.
internal sealed class MediaflowResults : IResultFilter
{
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);
    public void OnResultExecuting(ResultExecutingContext ctx)
    {
        if (ctx.ActionDescriptor is not ControllerActionDescriptor action ||
            action.ControllerTypeInfo.Assembly != typeof(MediaflowPlugin).Assembly) return;
        if (ctx.HttpContext.Response.HasStarted) return;
        ctx.HttpContext.Response.Headers.CacheControl = "private, no-store";
        if (ctx.Result is ObjectResult { Value: not null } result)
            ctx.Result = new JsonResult(result.Value, Json) { StatusCode = result.StatusCode };
    }

    public void OnResultExecuted(ResultExecutedContext ctx) { }
}

[ApiController, Authorize, Route("Mediaflow/v1/capabilities")]
public sealed class CapabilitiesController(ViewerAccess access, IServerApplicationHost host, Index.HarrierTask harrier) : ControllerBase
{
    [HttpGet]
    public IActionResult Get()
    {
        var user = access.Current(User);
        if (user is null) return Forbid();
        List<string> features = ["statistics", "reviews", "reviewSpoilers", "reviewReactions", "reviewFeed", "reviewSummary",
            "reviewFinale", "reviewUpdates", "index", "moods", "spotlight", "spotlightPeopleV2", "kinopoiskImport", "kinopoiskPreview", "kinopoiskCatalogMatch"];
        features.Add("etv");
        features.Add("completedDownloads");
        if (Seerr.SeerrQueueService.Configured) features.Add("seerrRequestQueueV1");
        if (ViewerAccess.IsAdmin(user)) features.Add("invitations");
        if (harrier.State is "ready" or "encoding") features.Add("indexQuery");
        if (MediaflowPlugin.Instance.Configuration.EnableModelMirror) features.Add("models");
        return Ok(new { apiVersion = 1, serverId = host.SystemId, features });
    }
}
