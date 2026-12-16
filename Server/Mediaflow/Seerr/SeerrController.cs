using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using System.Text;

namespace Mediaflow.Plugin.Seerr;

[ApiController, Authorize, Route("Mediaflow/v1/seerr")]
public sealed class SeerrController(ViewerAccess access) : ControllerBase
{
    [HttpGet]
    public IActionResult Get()
    {
        if (access.Current(User) is null) return Forbid();
        SeerrAddress.TryNormalize(MediaflowPlugin.Instance.Configuration.SeerrUrl, out var url);
        return Ok(new { url });
    }
}

internal static class SeerrAddress
{
    private const string HttpsPrefix = "https://";

    public static bool TryNormalize(string? value, out string? address)
    {
        address = null;
        if (string.IsNullOrWhiteSpace(value)) return true;

        var text = value.Trim();
        if (text.Length > 2048 || !text.StartsWith(HttpsPrefix, StringComparison.OrdinalIgnoreCase)
            || text.IndexOfAny(['\\', '?', '#']) >= 0 || text.Any(char.IsControl)) return false;

        var authority = text.AsSpan(HttpsPrefix.Length);
        var path = authority.IndexOf('/');
        if (path >= 0) authority = authority[..path];
        if (authority.IsEmpty || authority.Contains('@') || authority.Contains('%')) return false;

        if (!Uri.TryCreate(text, UriKind.Absolute, out var url) || !url.IsWellFormedOriginalString()
            || url.HostNameType is not (UriHostNameType.Dns or UriHostNameType.IPv4 or UriHostNameType.IPv6)
            || url.Port <= 0) return false;

        var pathUri = url.AbsolutePath;
        if (pathUri.Contains("%2f", StringComparison.OrdinalIgnoreCase)
            || pathUri.Contains("%5c", StringComparison.OrdinalIgnoreCase)
            || pathUri.Contains("%25", StringComparison.OrdinalIgnoreCase)
            || Uri.UnescapeDataString(pathUri).Any(char.IsControl)) return false;

        var normalized = url.AbsoluteUri.TrimEnd('/');
        if (Encoding.UTF8.GetByteCount(normalized) > 2048) return false;
        address = normalized;
        return true;
    }
}
