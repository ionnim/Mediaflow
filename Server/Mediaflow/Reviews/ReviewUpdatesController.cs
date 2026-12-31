using System.Collections.Concurrent;
using Microsoft.AspNetCore.Http;
using System.Threading.Channels;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;

namespace Mediaflow.Plugin.Reviews;

/// The event stream carries only a hint to re-read the authenticated HTTP view. Never
/// broadcast a review, author, score or title identifier to other households.
[ApiController, Authorize, Route("Mediaflow/v1/reviews/updates")]
public sealed class ReviewUpdatesController(ViewerAccess access) : ControllerBase
{
    private sealed record Listener(Guid Viewer, Guid? Item, Channel<Guid> Queue);
    private static readonly ConcurrentDictionary<Guid, Listener> Open = new();

    internal static void Changed(Guid item)
    {
        foreach (var listener in Open.Values)
            if (listener.Item == null || listener.Item == item) listener.Queue.Writer.TryWrite(item);
    }

    [HttpGet]
    public async Task<IActionResult> Subscribe([FromQuery] Guid? itemId = null)
    {
        var viewer = access.Current(User);
        if (viewer == null) return Forbid();
        if (itemId.HasValue && !access.VisibleIds(viewer, [itemId.Value]).Contains(itemId.Value)) return NotFound();
        if (Open.Values.Count(x => x.Viewer == viewer.Id) >= 12) return StatusCode(429);

        var id = Guid.NewGuid();
        var queue = Channel.CreateBounded<Guid>(new BoundedChannelOptions(32)
        {
            FullMode = BoundedChannelFullMode.DropOldest, SingleReader = true
        });
        Response.ContentType = "text/event-stream";
        Response.Headers["Cache-Control"] = "no-cache, no-store, no-transform";
        Response.Headers["X-Accel-Buffering"] = "no";
        using var life = CancellationTokenSource.CreateLinkedTokenSource(HttpContext.RequestAborted);
        life.CancelAfter(TimeSpan.FromMinutes(15));
        var ct = life.Token;
        Open[id] = new(viewer.Id, itemId, queue);
        try
        {
            await Send("ready");
            var changed = queue.Reader.WaitToReadAsync(ct).AsTask();
            using var timer = new PeriodicTimer(TimeSpan.FromSeconds(25));
            var ping = timer.WaitForNextTickAsync(ct).AsTask();
            while (!ct.IsCancellationRequested)
            {
                await Task.WhenAny(changed, ping);
                if (access.Current(User) is not { } current || current.Id != viewer.Id) break;
                if (changed.IsCompleted)
                {
                    if (!await changed) break;
                    await Task.Delay(200, ct);
                    var items = new HashSet<Guid>();
                    while (queue.Reader.TryRead(out var item)) items.Add(item);
                    if (access.VisibleIds(current, items).Count > 0) await Send("refresh");
                    changed = queue.Reader.WaitToReadAsync(ct).AsTask();
                }
                if (ping.IsCompleted)
                {
                    if (!await ping) break;
                    await Send("alive");
                    ping = timer.WaitForNextTickAsync(ct).AsTask();
                }
            }
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        catch (IOException) when (HttpContext.RequestAborted.IsCancellationRequested) { }
        finally
        {
            Open.TryRemove(id, out _);
            life.Cancel();
            queue.Writer.TryComplete();
        }
        return new EmptyResult();

        async Task Send(string signal)
        {
            await Response.WriteAsync($"data: {signal}\n\n", ct);
            await Response.Body.FlushAsync(ct);
        }
    }
}
