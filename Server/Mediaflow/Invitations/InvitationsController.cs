using System.Security.Cryptography;
using System.Text;
using Jellyfin.Data;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Library;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc;

namespace Mediaflow.Plugin.Invitations;

[ApiController, Authorize, Route("Mediaflow/v1/invitations")]
public sealed class InvitationsController(
    InvitationStore invitations, InvitedAccounts accounts, ViewerAccess access,
    IUserManager users, ILibraryManager library, IServerApplicationHost host) : ControllerBase
{
    private static readonly string OpenPage = ReadOpenPage();

    [HttpGet("options"), Authorize(Policy = "RequiresElevation")]
    public IActionResult Options()
    {
        var administrator = access.Current(User);
        if (administrator is null || !ViewerAccess.IsAdmin(administrator)) return Forbid();
        return Ok(new
        {
            host.SystemId,
            libraries = LibraryRoots().OrderBy(x => x.Name, StringComparer.CurrentCultureIgnoreCase)
                .Select(x => new { x.Id, x.Name }).ToArray()
        });
    }

    [HttpPost, Authorize(Policy = "RequiresElevation"), RequestSizeLimit(24576)]
    public IActionResult Create([FromBody] InvitationPermissions permissions)
    {
        var administrator = access.Current(User);
        if (administrator is null || !ViewerAccess.IsAdmin(administrator)) return Forbid();
        var ids = permissions.LibraryIds?.Distinct().ToArray() ?? [];
        if (permissions.AllLibraries ? ids.Length != 0 : ids.Length is 0 or > 256)
            return BadRequest();
        if (!permissions.AllLibraries && ids.Except(LibraryRoots().Select(x => x.Id)).Any())
            return Conflict();

        var invitation = invitations.Create(administrator.Id, permissions with { LibraryIds = ids });
        return StatusCode(StatusCodes.Status201Created, new { invitation.Token, invitation.ExpiresAt });
    }

    [HttpPost("preview"), AllowAnonymous, RequestSizeLimit(4096)]
    public IActionResult Preview([FromBody] InvitationToken body)
    {
        if (!InvitationStore.IsToken(body.Token)) return BadRequest();
        var invitation = invitations.Find(body.Token!);
        if (invitation is null || !StillAuthorized(invitation)) return StatusCode(StatusCodes.Status410Gone);
        return Ok(new { host.SystemId, serverName = host.FriendlyName, invitation.ExpiresAt });
    }

    [HttpPost("redeem"), AllowAnonymous, RequestSizeLimit(4096)]
    public async Task<IActionResult> Redeem([FromBody] RedeemInvitation body)
    {
        var name = body.Username?.Trim() ?? string.Empty;
        if (!InvitationStore.IsToken(body.Token) || !InvitedAccounts.ValidName(name) ||
            body.Password is not { Length: >= 8 and <= 256 } || string.IsNullOrWhiteSpace(body.Password))
            return BadRequest();

        if (!accounts.Slots.Wait(0)) return StatusCode(StatusCodes.Status429TooManyRequests);
        try
        {
            var invitation = invitations.Claim(body.Token!);
            if (invitation is null || !StillAuthorized(invitation))
                return StatusCode(StatusCodes.Status410Gone);
            if (!invitation.Permissions.AllLibraries &&
                invitation.Permissions.LibraryIds!.Except(LibraryRoots().Select(x => x.Id)).Any())
                return StatusCode(StatusCodes.Status410Gone);

            var userId = await accounts.Create(name, body.Password, invitation.Permissions).ConfigureAwait(false);
            if (userId is null)
            {
                invitations.Release(body.Token!);
                return Conflict();
            }

            return StatusCode(StatusCodes.Status201Created, new { userId });
        }
        finally { accounts.Slots.Release(); }
    }

    [HttpGet("open"), AllowAnonymous]
    public ContentResult Open()
    {
        var nonce = Convert.ToBase64String(RandomNumberGenerator.GetBytes(18));
        Response.Headers["Referrer-Policy"] = "no-referrer";
        Response.Headers["X-Content-Type-Options"] = "nosniff";
        Response.Headers.ContentSecurityPolicy =
            $"default-src 'none'; script-src 'nonce-{nonce}'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'";
        return Content(OpenPage.Replace("MEDIAFLOW_CSP_NONCE", nonce, StringComparison.Ordinal), "text/html", Encoding.UTF8);
    }

    private IEnumerable<CollectionFolder> LibraryRoots() =>
        library.GetUserRootFolder().Children.OfType<CollectionFolder>();

    private bool StillAuthorized(Invitation invitation) =>
        users.GetUserById(invitation.Creator) is { } creator &&
        ViewerAccess.IsAdmin(creator) && !creator.HasPermission(PermissionKind.IsDisabled);

    private static string ReadOpenPage()
    {
        using var stream = typeof(InvitationsController).Assembly
            .GetManifestResourceStream("Mediaflow.Plugin.Invitations.OpenInvitation.html")!;
        using var reader = new StreamReader(stream);
        return reader.ReadToEnd();
    }
}

public sealed record InvitationToken(string? Token);
public sealed record RedeemInvitation(string? Token, string? Username, string? Password);
