using Microsoft.AspNetCore.Mvc;
using JUser = Jellyfin.Database.Implementations.Entities.User;

namespace Mediaflow.Optimizer;

public sealed partial class OptimizerController
{
    [HttpGet("trailers")]
    public IActionResult TrailerStatus([FromQuery] int offset = 0) => Administrator() is { } admin
        ? Reply(admin, optimizer.TrailerStatus(admin, Math.Max(0,offset))) : Forbid();

    [HttpGet("trailers/metrics")]
    public Task<IActionResult> Metrics() => TrailerReply(async _ =>
        await optimizer.AvailableMetrics(HttpContext.RequestAborted).ConfigureAwait(false));

    [HttpPost("trailers/batch"), RequestSizeLimit(8 * 1024 * 1024)]
    public Task<IActionResult> Batch([FromBody] BatchRequest request, [FromQuery] int offset = 0,
        [FromQuery] bool enqueue = false) => TrailerReply(admin => Task.FromResult(
            optimizer.PlanBatch(admin, request, offset, enqueue, HttpContext.RequestAborted)));

    [HttpGet("trailers/queue")]
    public IActionResult QueuePage([FromQuery] string batch, [FromQuery] int offset = 0, [FromQuery] bool reviewOnly = false) =>
        Administrator() is { } admin ? Reply(admin, optimizer.QueuePage(admin, batch, Math.Max(0,offset), reviewOnly)) : Forbid();

    [HttpPost("trailers/queue"), RequestSizeLimit(1024)]
    public Task<IActionResult> Queue([FromBody] QueueAction action) =>
        TrailerReply(admin => Task.FromResult(optimizer.ControlQueue(admin, action)));

    [HttpGet("trailers/storage")]
    public IActionResult Storage() => Administrator() is { } admin ? Reply(admin, optimizer.StorageStatus()) : Forbid();

    [HttpPost("trailers/storage"), RequestSizeLimit(16384)]
    public Task<IActionResult> Storage([FromBody] TrailerStorage settings) => TrailerReply(admin =>
        optimizer.TrailerOperation(admin, null, false, null, false, null, HttpContext.RequestAborted, settings));

    [HttpGet("trailers/frame")]
    public async Task<IActionResult> Frame([FromQuery] string id, [FromQuery] string key, [FromQuery] int index,
        [FromQuery] bool after = false)
    {
        if (Administrator() is not { } admin) return Forbid();
        if (!Guid.TryParseExact(id, "N", out _) || !Guid.TryParseExact(key, "N", out _) || index is < 0 or > 4)
            return BadRequest();
        try
        {
            var bytes = await optimizer.ComparisonFrame(admin, id, key, index, after, HttpContext.RequestAborted).ConfigureAwait(false);
            if (Administrator()?.Id != admin.Id) return Forbid();
            Response.Headers["X-Content-Type-Options"] = "nosniff";
            return File(bytes, "image/png");
        }
        catch (Exception) { return NotFound(); }
    }

    [HttpPost("trailers/profile"), RequestSizeLimit(4096)]
    public Task<IActionResult> Profile([FromBody] TrailerProfile profile, [FromQuery] bool save = false) =>
        TrailerReply(admin => optimizer.TrailerOperation(admin, profile, save, null, false, null, HttpContext.RequestAborted));

    [HttpPost("trailers/preview"), RequestSizeLimit(8192)]
    public Task<IActionResult> Preview([FromBody] TrailerRequest request) => Prepare(request, false);

    [HttpPost("trailers/start"), RequestSizeLimit(8192)]
    public Task<IActionResult> CreateCopy([FromBody] TrailerRequest request) => Prepare(request, true);

    private Task<IActionResult> Prepare(TrailerRequest request, bool start) => TrailerReply(admin =>
    {
        if (!ValidId(request.Id) || (start && !ValidId(request.Plan ?? ""))) throw new TrailerError("Обновите предпросмотр.");
        return optimizer.TrailerOperation(admin, null, false, request, start, null, HttpContext.RequestAborted);
    });

    [HttpPost("trailers/action"), RequestSizeLimit(1024)]
    public Task<IActionResult> Act([FromBody] TrailerAction action) => TrailerReply(admin =>
    {
        if (!Guid.TryParseExact(action.Id, "N", out _)) throw new TrailerError("Задание недоступно.");
        if (action.Action != "cancel")
            return optimizer.TrailerOperation(admin, null, false, null, false, action, HttpContext.RequestAborted);
        optimizer.CancelTrailer(admin, action.Id);
        return Task.FromResult<object>(new { cancelled = true });
    });

    private async Task<IActionResult> TrailerReply(Func<JUser, Task<object>> run)
    {
        if (Administrator() is not { } admin) return Forbid();
        try { return Reply(admin, await run(admin).ConfigureAwait(false)); }
        catch (TrailerError error) { return Conflict(new { message = error.Message }); }
        catch (UnauthorizedAccessException)
        {
            if (Administrator()?.Id != admin.Id) return Forbid();
            return Conflict(new { message = "Проверьте права службы Jellyfin на чтение, создание и замену файлов в этой папке." });
        }
        catch (OperationCanceledException) { return Conflict(new { message = "Операция прервана." }); }
        catch (Exception) { return Conflict(new { message = OptimizerService.FileProblem }); }
    }
}
