using Jellyfin.Api.Controllers;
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
        if (context.ActionDescriptor is not ControllerActionDescriptor action || !IsWrite(action) ||
            !(context.ActionArguments.TryGetValue("itemId", out var value) || context.ActionArguments.TryGetValue("id", out value)) || value is not Guid item)
        {
            await next();
            return;
        }
        var gate = For(item);
        await gate.WaitAsync(context.HttpContext.RequestAborted);
        try { await next(); }
        finally { gate.Release(); }
    }

    private static bool IsWrite(ControllerActionDescriptor action)
    {
        var type = action.ControllerTypeInfo.AsType();
        var name = action.MethodInfo.Name;
        return (type == typeof(ItemsController) && name is "UpdateItemUserData" or "UpdateItemUserDataLegacy") ||
            (type == typeof(UserLibraryController) && (name.StartsWith("UpdateUserItemRating") || name.StartsWith("DeleteUserItemRating"))) ||
            (type == typeof(ReviewsController) && name is "Save" or "Delete" or "Moderate");
    }
}
