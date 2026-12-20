using Jellyfin.Data;
using Jellyfin.Data.Enums;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Entities.TV;
using Jellyfin.Database.Implementations.Entities;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller;
using MediaBrowser.Controller.Library;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;

namespace Mediaflow.Plugin.Seerr;

public sealed class SeerrQueueService : BackgroundService
{
    readonly HttpClient http = new(new SocketsHttpHandler
    {
        AllowAutoRedirect = false, UseCookies = false, PooledConnectionLifetime = TimeSpan.FromMinutes(5)
    }) { Timeout = TimeSpan.FromSeconds(12), MaxResponseContentBufferSize = 8 * 1024 * 1024 };
    readonly ILogger<SeerrQueueService> logger;
    internal QueueEngine Engine { get; }

    internal static bool Configured => Settings() is not null;
    static (string Address, string Key)? Settings()
    {
        var file = Environment.GetEnvironmentVariable("MEDIAFLOW_SEERR_API_KEY_FILE");
        string? key;
        try
        {
            if (!string.IsNullOrWhiteSpace(file))
            {
                if (!Path.IsPathFullyQualified(file) || !File.Exists(file) || new FileInfo(file).Length > 4096) return null;
                key = File.ReadAllText(file).Trim();
            }
            else key = Environment.GetEnvironmentVariable("MEDIAFLOW_SEERR_API_KEY")?.Trim();
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException)
        {
            return null;
        }
        if (string.IsNullOrEmpty(key) || key.Any(char.IsControl) ||
            !SeerrAddress.TryNormalize(MediaflowPlugin.Instance.Configuration.SeerrUrl, out var address) || address is null)
            return null;
        return (address, key);
    }

    public SeerrQueueService(PluginDatabase database, IUserManager viewers, IServerApplicationHost host,
        ILogger<SeerrQueueService> log, ViewerAccess access, ILibraryManager library)
    {
        logger = log;
        Engine = new QueueEngine(new QueueStore(database.Open), viewer =>
        {
            if (Settings() is not { } config || !Guid.TryParse(host.SystemId, out var server) ||
                viewers.GetUserById(viewer) is not { } user || user.HasPermission(PermissionKind.IsDisabled)) return null;
            return new QueueApi(http, new(config.Address, config.Key, server), TimeProvider.System);
        }, TimeProvider.System, (viewer, input) =>
        {
            var user = viewers.GetUserById(viewer);
            if (user == null || user.HasPermission(PermissionKind.IsDisabled)) throw new QueueProblem("identity");
            var roots = access.AvailableRoots(user);
            if (roots.Count == 0) return 0;
            var query = new InternalItemsQuery(user)
            {
                IncludeItemTypes = [input.MediaType == "movie" ? BaseItemKind.Movie : BaseItemKind.Series],
                Recursive = true, IsVirtualItem = false, GroupByPresentationUniqueKey = false,
                EnableTotalRecordCount = false, HasAnyProviderId = new() { ["Tmdb"] = input.MediaId.ToString() }
            };
            var titles = library.GetItemList(query, roots).Where(item => !item.IsVirtualItem &&
                item.IsVisible(user) && item.GetParents().All(p => p.IsVisible(user, true)) &&
                item.ProviderIds.TryGetValue("Tmdb", out var id) && id == input.MediaId.ToString()).ToArray();
            if (titles.Length == 0) return 0;
            if (input.Seasons == null) return 1;
            var episodes = new InternalItemsQuery(user)
            {
                IncludeItemTypes = [BaseItemKind.Episode], Recursive = true, IsVirtualItem = false,
                EnableTotalRecordCount = false, AncestorIds = titles.Select(t => t.Id).ToArray()
            };
            return library.GetItemList(episodes, roots).OfType<Episode>()
                .Where(e => e.ParentIndexNumber is int n && input.Seasons.Contains(n) && !e.IsVirtualItem &&
                    e.IsVisible(user) && e.GetParents().All(p => p.IsVisible(user, true)))
                .Select(e => e.ParentIndexNumber).Distinct().Count();
        });
    }

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        using var timer = new PeriodicTimer(TimeSpan.FromSeconds(30));
        while (await timer.WaitForNextTickAsync(stoppingToken))
        {
            if (!Configured) continue;
            try { await Engine.RunDue(stoppingToken); }
            catch (OperationCanceledException) when (stoppingToken.IsCancellationRequested) { break; }
            catch (Exception) { logger.LogWarning("Mediaflow could not check the request queue. Retrying later."); }
        }
    }

    public override void Dispose()
    {
        http.Dispose();
        base.Dispose();
    }
}

[ApiController, Authorize, Route("Mediaflow/v1/seerr/queue")]
public sealed class SeerrQueueController(ViewerAccess access, SeerrQueueService service) : ControllerBase
{
    [HttpGet]
    public Task<IActionResult> Get([FromQuery] int seerrUserId, CancellationToken ct) =>
        Invoke(seerrUserId, null, ct);

    [HttpPost]
    public Task<IActionResult> Change([FromQuery] int seerrUserId, [FromBody] QueueCommand command, CancellationToken ct) =>
        Invoke(seerrUserId, command, ct);

    async Task<IActionResult> Invoke(int seerrUserId, QueueCommand? command, CancellationToken ct)
    {
        if (access.Current(User) is not { } user || seerrUserId <= 0) return Forbid();
        try
        {
            return Ok(command is null ? await service.Engine.Read(user.Id, seerrUserId, ct)
                : await service.Engine.Apply(user.Id, seerrUserId, command, ct));
        }
        catch (QueueConflict) { return Conflict(new { reason = "changed" }); }
        catch (QueueProblem e)
        {
            return StatusCode(e.Reason switch
            {
                "offline" => 503, "identity" or "permission" => 403, _ => 422
            }, new { reason = e.Reason });
        }
    }
}
