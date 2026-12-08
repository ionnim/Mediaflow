using System.Net.Http.Headers;
using System.Threading.Channels;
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
        services.AddHostedService(sp => sp.GetRequiredService<DeliveryReceipts>());
        services.AddHostedService<DeliveryRetention>();
        services.Configure<MvcOptions>(options => options.Filters.Add<DeliveryReceiptFilter>());
    }
}

public sealed class DeliveryReceipts : BackgroundService
{
    private sealed record Receipt(string Id, long At, Guid Viewer, Guid Item, string Kind, string? PlayKey,
        int Status, long? Length, long? First, long? Last, long? Total);

    private readonly PluginDatabase _db;
    private readonly ILogger<DeliveryReceipts> _logger;
    private readonly Channel<Receipt> _queue = Channel.CreateBounded<Receipt>(new BoundedChannelOptions(2048)
        { SingleReader = true });
    private int _skipped;

    public DeliveryReceipts(PluginDatabase db, ILogger<DeliveryReceipts> logger)
    {
        _db = db;
        _logger = logger;
        using var c = db.Open();
        c.Execute(StatsSql.Read("DeliverySchema"));
    }

    internal void Prune()
    {
        using var c = _db.Open();
        c.Execute("DELETE FROM mf_delivery_receipts WHERE stamp < $expiry",
            ("expiry", DateTimeOffset.UtcNow.AddDays(-90).ToUnixTimeMilliseconds()));
    }

    internal string? Enqueue(Guid viewer, Guid item, string kind, string? playKey, HttpResponse response)
    {
        var id = Guid.NewGuid().ToString("N");
        long? first = null, last = null, total = null;
        if (response.StatusCode == 206 && ContentRangeHeaderValue.TryParse(response.Headers.ContentRange.ToString(), out var range)
            && range.Unit.Equals("bytes", StringComparison.OrdinalIgnoreCase) && range.HasRange)
            (first, last, total) = (range.From, range.To, range.Length);
        else if (response.StatusCode == 200 && kind == "download")
            total = response.ContentLength;
        var receipt = new Receipt(id, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), viewer, item, kind, playKey,
            response.StatusCode, response.ContentLength, first, last, total);
        if (_queue.Writer.TryWrite(receipt)) return id;
        Interlocked.Increment(ref _skipped);
        return null;
    }

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        var batch = new List<Receipt>(64);
        while (await _queue.Reader.WaitToReadAsync(stoppingToken).ConfigureAwait(false))
        {
            batch.Clear();
            while (batch.Count < 64 && _queue.Reader.TryRead(out var receipt)) batch.Add(receipt);
            for (int attempt = 0; ; attempt++)
            {
                try { Save(batch); break; }
                catch (SqliteException ex) when ((ex.SqliteErrorCode is 5 or 6) && attempt < 2)
                {
                    await Task.Delay(TimeSpan.FromMilliseconds(250), stoppingToken).ConfigureAwait(false);
                }
                catch (SqliteException)
                {
                    Interlocked.Add(ref _skipped, batch.Count);
                    break;
                }
            }
            var skipped = Interlocked.Exchange(ref _skipped, 0);
            if (skipped > 0) _logger.LogWarning("Mediaflow skipped {Count} delivery receipts", skipped);
        }
    }

    private void Save(List<Receipt> batch)
    {
        using var c = _db.Open();
        using var transaction = c.BeginTransaction();
        foreach (var receipt in batch)
            transaction.Execute("""
            INSERT OR IGNORE INTO mf_delivery_receipts(receipt,stamp,viewer,item,kind,play_session,origin_status,expected_body,
                range_start,range_end,resource_bytes)
            VALUES($id,$at,$viewer,$item,$kind,
                (SELECT CASE WHEN count(*)=1 THEN max(id) END FROM mf_sessions
                 WHERE viewer=$viewer AND item=$item AND play_key=$play AND started<=$at
                   AND (state IN ('playing','paused','observed') OR last_seen>=$at)),
                $status,$length,$first,$last,$total)
            """, ("id", receipt.Id), ("at", receipt.At), ("viewer", receipt.Viewer.ToString("N")),
            ("item", receipt.Item.ToString("N")), ("kind", receipt.Kind), ("play", receipt.PlayKey), ("status", receipt.Status),
            ("length", receipt.Length), ("first", receipt.First), ("last", receipt.Last), ("total", receipt.Total));
        transaction.Commit();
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
public sealed class DeliveryReceiptFilter(DeliveryReceipts receipts, ViewerAccess access) : IAsyncResourceFilter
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
                if (http.Response.StatusCode is 200 or 206 && receipts.Enqueue(user.Id, item, kind, play, http.Response) is { } receipt)
                    http.Response.Headers["X-Mediaflow-Receipt"] = receipt;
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
