using System.Net.Http.Headers;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.Controllers;
using Microsoft.AspNetCore.Mvc.Filters;
using Microsoft.Data.Sqlite;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;

namespace Mediaflow.Plugin.Statistics;

public static class DeliveryServices
{
    public static bool Enabled => Environment.GetEnvironmentVariable("MEDIAFLOW_DELIVERY_METER") == "1";

    public static void Register(IServiceCollection services)
    {
        services.AddSingleton<DeliveryReceipts>();
        services.AddHostedService<DeliveryRetention>();
        services.Configure<MvcOptions>(options => options.Filters.Add<DeliveryReceiptFilter>());
    }
}

public sealed class DeliveryReceipts
{
    private readonly PluginDatabase _db;
    public DeliveryReceipts(PluginDatabase db)
    {
        _db = db;
        using var c = db.Open();
        c.Execute(StatsSql.Read("DeliverySchema"));
    }

    internal void Prune()
    {
        using var c = _db.Open();
        c.Execute("DELETE FROM mf_delivery_receipts WHERE stamp < $expiry",
            ("expiry", DateTimeOffset.UtcNow.AddDays(-90).ToUnixTimeMilliseconds()));
    }

    internal string Create(Guid viewer, Guid item, string kind, string? playKey, HttpResponse response)
    {
        var id = Guid.NewGuid().ToString("N");
        long? first = null, last = null, total = null;
        if (response.StatusCode == 206 && ContentRangeHeaderValue.TryParse(response.Headers.ContentRange.ToString(), out var range)
            && range.Unit.Equals("bytes", StringComparison.OrdinalIgnoreCase) && range.HasRange)
            (first, last, total) = (range.From, range.To, range.Length);
        else if (response.StatusCode == 200 && kind == "download")
            total = response.ContentLength;
        using var c = _db.Open();
        using var command = c.Command("""
            INSERT INTO mf_delivery_receipts(receipt,stamp,viewer,item,kind,play_session,origin_status,expected_body,
                range_start,range_end,resource_bytes)
            VALUES($id,$at,$viewer,$item,$kind,
                (SELECT CASE WHEN count(*)=1 THEN max(id) END FROM mf_sessions
                 WHERE viewer=$viewer AND item=$item AND play_key=$play AND state IN ('playing','paused','observed')),
                $status,$length,$first,$last,$total)
            """, ("id", id), ("at", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()), ("viewer", viewer.ToString("N")),
            ("item", item.ToString("N")), ("kind", kind), ("play", playKey), ("status", response.StatusCode),
            ("length", response.ContentLength), ("first", first), ("last", last), ("total", total));
        command.CommandTimeout = 1;
        command.ExecuteNonQuery();
        return id;
    }
}

internal sealed class DeliveryRetention(DeliveryReceipts receipts, ILogger<DeliveryRetention> logger) : BackgroundService
{
    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        using var timer = new PeriodicTimer(TimeSpan.FromHours(12));
        do
        {
            try { receipts.Prune(); }
            catch (SqliteException) { logger.LogWarning("Mediaflow delivery retention will retry"); }
        } while (await timer.WaitForNextTickAsync(stoppingToken).ConfigureAwait(false));
    }
}

// The downstream proxy records this *response* header, never a request header supplied by a client.
public sealed class DeliveryReceiptFilter(DeliveryReceipts receipts, ViewerAccess access,
    ILogger<DeliveryReceiptFilter> logger) : IAsyncResourceFilter
{
    public async Task OnResourceExecutionAsync(ResourceExecutingContext context, ResourceExecutionDelegate next)
    {
        var http = context.HttpContext;
        if (DeliveryServices.Enabled && HttpMethods.IsGet(http.Request.Method)
            && context.ActionDescriptor is ControllerActionDescriptor action
            && action.ControllerTypeInfo.Assembly.GetName().Name == "Jellyfin.Api"
            && ActionKind(action.ControllerName, action.MethodInfo.Name) is { } kind
            && Guid.TryParse(context.RouteData.Values["itemId"]?.ToString(), out var item)
            && access.Current(http.User) is { } user)
        {
            string? play = kind == "download" ? null : http.Request.Query["playSessionId"].FirstOrDefault();
            if (play?.Length > 128) play = null;
            http.Response.OnStarting(() =>
            {
                if (http.Response.StatusCode is 200 or 206)
                {
                    try { http.Response.Headers["X-Mediaflow-Receipt"] = receipts.Create(user.Id, item, kind, play, http.Response); }
                    catch (SqliteException) { logger.LogDebug("Mediaflow skipped a delivery receipt"); }
                }
                return Task.CompletedTask;
            });
        }
        await next().ConfigureAwait(false);
    }

    private static string? ActionKind(string controller, string method) => (controller, method) switch
    {
        ("Library", "GetDownload") => "download",
        ("Videos", "GetVideoStream" or "GetVideoStreamByContainer") => "video",
        ("Audio", "GetAudioStream" or "GetAudioStreamByContainer") => "audio",
        ("DynamicHls", "GetHlsVideoSegment" or "GetHlsAudioSegment") => "segment",
        _ => null
    };
}
