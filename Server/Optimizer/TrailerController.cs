using Microsoft.AspNetCore.Mvc;
using JUser = Jellyfin.Database.Implementations.Entities.User;

namespace Mediaflow.Optimizer;

public sealed partial class OptimizerController
{
    [HttpGet("trailers")]
    public IActionResult TrailerStatus() => Administrator() is { } admin
        ? Reply(admin, optimizer.TrailerStatus(admin)) : Forbid();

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
