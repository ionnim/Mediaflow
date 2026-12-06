using System.Security.Claims;
using Jellyfin.Api.Extensions;
using Jellyfin.Data;
using Jellyfin.Database.Implementations.Entities;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Library;

namespace Mediaflow.Plugin;

public sealed class ViewerAccess(IUserManager users, ILibraryManager library)
{
    public User? Current(ClaimsPrincipal principal)
    {
        if (principal.Identity?.IsAuthenticated != true || principal.GetIsApiKey()) return null;
        var id = principal.GetUserId();
        var user = id == Guid.Empty ? null : users.GetUserById(id);
        return user is not null && !user.HasPermission(PermissionKind.IsDisabled) ? user : null;
    }

    public static bool IsAdmin(User user) => user.HasPermission(PermissionKind.IsAdministrator);

    public HashSet<Guid> VisibleIds(User user, IEnumerable<Guid> requested)
    {
        var visible = new HashSet<Guid>();
        var ids = requested.Distinct().Where(id => id != Guid.Empty).ToArray();
        if (ids.Length == 0) return visible;
        // Jellyfin skips AddUserToQuery's folder restriction when ItemIds is nonempty.
        var roots = library.GetUserRootFolder().GetChildren(user, true).OfType<CollectionFolder>().Cast<BaseItem>().ToList();
        if (roots.Count == 0) return visible;
        foreach (var group in ids.Chunk(256))
        {
            var query = new InternalItemsQuery(user)
            {
                ItemIds = group, Recursive = true, GroupByPresentationUniqueKey = false, EnableTotalRecordCount = false
            };
            foreach (var item in library.GetItemList(query, roots))
                if (item.IsVisible(user) && item.GetParents().All(p => p.IsVisible(user, true)))
                    visible.Add(item.Id);
        }
        return visible;
    }
}
