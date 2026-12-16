using Jellyfin.Api.Controllers;
using MediaBrowser.Model.Session;
using Mediaflow.Plugin.Reviews;
using Microsoft.AspNetCore.Mvc.Controllers;
using Microsoft.AspNetCore.Mvc.Filters;

namespace Mediaflow.Plugin.Imports;

// A human edit that overlaps an import is either observed before the save or applied after it.
// Stripes avoid retaining item IDs. The network fetch and catalog scan never hold a stripe.
public sealed class ImportItemLocks : IAsyncActionFilter
{
    private readonly SemaphoreSlim[] _stripes = Enumerable.Range(0, 64).Select(_ => new SemaphoreSlim(1)).ToArray();
    internal SemaphoreSlim For(Guid item) => _stripes[(int)((uint)item.GetHashCode() % (uint)_stripes.Length)];

    public async Task OnActionExecutionAsync(ActionExecutingContext context, ActionExecutionDelegate next)
    {
        if (context.ActionDescriptor is not ControllerActionDescriptor action || WrittenItem(action, context.ActionArguments) is not { } item)
        {
            await next();
            return;
        }
        var gate = For(item);
        await gate.WaitAsync(context.HttpContext.RequestAborted);
        try { await next(); }
        finally { gate.Release(); }
    }

    private static Guid? WrittenItem(ControllerActionDescriptor action, IDictionary<string, object?> arguments)
    {
        var type = action.ControllerTypeInfo.AsType();
        var name = action.MethodInfo.Name;
        if (type == typeof(PlaystateController) && name.StartsWith("ReportPlayback", StringComparison.Ordinal))
        {
            if (arguments.TryGetValue("playbackStartInfo", out var start) && start is PlaybackStartInfo started) return started.ItemId;
            if (arguments.TryGetValue("playbackProgressInfo", out var progress) && progress is PlaybackProgressInfo continued) return continued.ItemId;
            if (arguments.TryGetValue("playbackStopInfo", out var stop) && stop is PlaybackStopInfo stopped) return stopped.ItemId;
        }
        var writes = (type == typeof(ItemsController) && name is "UpdateItemUserData" or "UpdateItemUserDataLegacy") ||
            (type == typeof(UserLibraryController) && (name.StartsWith("UpdateUserItemRating") || name.StartsWith("DeleteUserItemRating"))) ||
            (type == typeof(PlaystateController) && (name.StartsWith("MarkPlayedItem") || name.StartsWith("MarkUnplayedItem"))) ||
            (type == typeof(ReviewsController) && name is "Save" or "Delete" or "Moderate");
        return writes && (arguments.TryGetValue("itemId", out var value) || arguments.TryGetValue("id", out value)) && value is Guid item
            ? item : null;
    }
}
