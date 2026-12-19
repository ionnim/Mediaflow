using System.Text.RegularExpressions;
using Jellyfin.Data;
using Jellyfin.Data.Enums;
using Jellyfin.Data.Events.Users;
using Jellyfin.Database.Implementations;
using Jellyfin.Database.Implementations.Entities;
using Jellyfin.Database.Implementations.Enums;
using Jellyfin.Server.Implementations.Users;
using MediaBrowser.Controller.Events;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Logging;

namespace Mediaflow.Plugin.Invitations;

public sealed partial class InvitedAccounts(
    IDbContextFactory<JellyfinDbContext> database,
    Microsoft.Extensions.Logging.ILogger<DefaultAuthenticationProvider> authLogger,
    MediaBrowser.Model.Cryptography.ICryptoProvider crypto,
    IEventManager events,
    ILogger<InvitedAccounts> logger)
{
    private readonly DefaultAuthenticationProvider _authentication = new(authLogger, crypto);
    internal SemaphoreSlim Slots { get; } = new(2);

    // Jellyfin's username character set, with the invitation's length limit checked separately.
    [GeneratedRegex(@"\A[\w \-'._@+]+\z", RegexOptions.CultureInvariant)]
    private static partial Regex Username();

    internal static bool ValidName(string name) => name.Length is > 0 and <= 64 && Username().IsMatch(name);

    internal async Task<Guid?> Create(string name, string password, InvitationPermissions permissions)
    {
        var user = new User(name, typeof(DefaultAuthenticationProvider).FullName!,
            typeof(DefaultPasswordResetProvider).FullName!);
        user.AddDefaultPermissions();
        user.AddDefaultPreferences();
        user.SetPermission(PermissionKind.IsAdministrator, false);
        user.SetPermission(PermissionKind.IsHidden, true);
        user.SetPermission(PermissionKind.EnableAllFolders, permissions.AllLibraries);
        user.SetPreference(PreferenceKind.EnabledFolders, permissions.LibraryIds ?? []);
        user.SetPermission(PermissionKind.EnableRemoteAccess, true);
        user.SetPermission(PermissionKind.EnableMediaPlayback, true);
        user.SetPermission(PermissionKind.EnableContentDownloading, permissions.AllowDownloads);
        user.SetPermission(PermissionKind.EnableAudioPlaybackTranscoding, permissions.AllowTranscoding);
        user.SetPermission(PermissionKind.EnableVideoPlaybackTranscoding, permissions.AllowTranscoding);
        user.SetPermission(PermissionKind.EnableLiveTvAccess, permissions.AllowLiveTv);
        user.SetPermission(PermissionKind.EnableAllChannels, permissions.AllowLiveTv);
        user.SetPermission(PermissionKind.EnableContentDeletion, false);
        user.SetPermission(PermissionKind.EnableLiveTvManagement, false);
        user.SetPermission(PermissionKind.EnablePublicSharing, false);
        user.SetPermission(PermissionKind.EnableSharedDeviceControl, false);
        user.SetPermission(PermissionKind.EnableRemoteControlOfOtherUsers, false);
        user.SetPermission(PermissionKind.EnableMediaConversion, false);
        user.SetPermission(PermissionKind.EnableCollectionManagement, false);
        user.SetPermission(PermissionKind.EnableSubtitleManagement, false);
        user.SetPermission(PermissionKind.EnableLyricManagement, false);
        user.SyncPlayAccess = SyncPlayUserAccessType.None;

        // The native creation method saves a passwordless user before setting the password.
        // Publish this account to Jellyfin only after both credentials and permissions exist.
        await _authentication.ChangePassword(user, password).ConfigureAwait(false);
        await using (var context = await database.CreateDbContextAsync().ConfigureAwait(false))
        {
            await using var tx = await context.Database.BeginTransactionAsync().ConfigureAwait(false);
            if (await context.Users.AnyAsync(x => x.NormalizedUsername == user.NormalizedUsername).ConfigureAwait(false))
                return null;
            user.InternalId = (await context.Users.MaxAsync(x => (long?)x.InternalId).ConfigureAwait(false) ?? 0L) + 1;
            context.Users.Add(user);
            await context.SaveChangesAsync().ConfigureAwait(false);
            await tx.CommitAsync().ConfigureAwait(false);
        }

        try { await events.PublishAsync(new UserCreatedEventArgs(user)).ConfigureAwait(false); }
        catch (Exception) { logger.LogWarning("A viewer was registered, but Jellyfin did not publish the user creation event."); }
        return user.Id;
    }
}
