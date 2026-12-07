using System.Net;
using System.Net.Sockets;
using MediaBrowser.Controller.Session;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Data.Sqlite;

namespace Mediaflow.Plugin.Statistics;

internal sealed record GeoArea(string State, string? Region = null, double? Latitude = null,
    double? Longitude = null, int? RadiusKm = null);

public static class GeoDirectory
{
    private static string? FilePath => Environment.GetEnvironmentVariable("MEDIAFLOW_GEOIP_FILE");
    public static bool Configured => FilePath is { Length: > 0 } path && Path.IsPathFullyQualified(path) && File.Exists(path);

    internal static SqliteConnection? Open()
    {
        var path = FilePath;
        if (string.IsNullOrWhiteSpace(path) || !Path.IsPathFullyQualified(path) || !File.Exists(path)) return null;
        var connection = new SqliteConnection(new SqliteConnectionStringBuilder
        {
            DataSource = path, Mode = SqliteOpenMode.ReadOnly, Pooling = false, DefaultTimeout = 1
        }.ToString());
        try
        {
            connection.Open();
            using var cmd = connection.CreateCommand();
            cmd.CommandText = "PRAGMA user_version";
            if (Convert.ToInt32(cmd.ExecuteScalar()) == 1) return connection;
        }
        catch (SqliteException) { }
        connection.Dispose();
        return null;
    }

    internal static GeoArea Locate(string? endpoint, SqliteConnection? database)
    {
        if (!IPAddress.TryParse(endpoint, out var address))
        {
            if (endpoint == null || !IPEndPoint.TryParse(endpoint, out var pair)) return new("unknown");
            address = pair.Address;
        }
        if (address.IsIPv4MappedToIPv6) address = address.MapToIPv4();
        var bytes = address.GetAddressBytes();
        var ipv4 = address.AddressFamily == AddressFamily.InterNetwork;
        if (IPAddress.IsLoopback(address) || address.IsIPv6LinkLocal || (!ipv4 && (bytes[0] & 0xFE) == 0xFC)
            || (ipv4 && (bytes[0] == 10 || (bytes[0] == 172 && bytes[1] is >= 16 and <= 31)
                || (bytes[0] == 192 && bytes[1] == 168) || (bytes[0] == 169 && bytes[1] == 254))))
            return new("local");
        if (database == null || (ipv4 && (bytes[0] is 0 or >= 224 || (bytes[0] == 100 && bytes[1] is >= 64 and <= 127)))
            || (!ipv4 && (bytes[0] & 0xE0) != 0x20)) return new("unknown");
        // The builder enforces disjoint ranges within each layer. A VPN match always takes precedence.
        foreach (var layer in new[] { "vpn", "region" })
        {
            using var cmd = database.Command("""
                SELECT name,lat,lon,radius FROM (
                    SELECT edge,name,lat,lon,radius FROM geo
                    WHERE kind=$layer AND family=$family AND base <= $ip ORDER BY base DESC LIMIT 1
                ) WHERE edge >= $ip
                """, ("layer", layer), ("family", ipv4 ? 4 : 6), ("ip", bytes));
            using var row = cmd.ExecuteReader();
            if (!row.Read()) continue;
            if (layer == "vpn") return new("vpn");
            return new("region", row.GetString(0), Math.Round(row.GetDouble(1), 1),
                Math.Round(row.GetDouble(2), 1), Math.Max(25, row.GetInt32(3)));
        }
        return new("unknown");
    }
}

[ApiController, Authorize(Policy = "RequiresElevation"), Route("Mediaflow/v1/statistics/admin/map")]
public sealed class StatisticsMapController(ViewerAccess access, ISessionManager sessions) : ControllerBase
{
    [HttpGet]
    public IActionResult Get()
    {
        var admin = access.Current(User);
        if (admin == null || !ViewerAccess.IsAdmin(admin)) return Forbid();
        var now = DateTime.UtcNow;
        var streams = sessions.Sessions.Select(s => new { s.UserId, Item = s.NowPlayingItem?.Id,
            s.RemoteEndPoint, Last = s.LastPlaybackCheckIn.ToUniversalTime() })
            .Where(s => s.UserId != Guid.Empty && s.Item.HasValue && s.Last <= now && now - s.Last <= TimeSpan.FromSeconds(30))
            .ToArray();
        var visible = access.VisibleIds(admin, streams.Select(s => s.Item!.Value));
        using var provider = GeoDirectory.Open();
        var groups = new Dictionary<GeoArea, (int Streams, HashSet<Guid> Viewers)>();
        bool readable = provider != null;
        foreach (var stream in streams.Where(s => visible.Contains(s.Item!.Value)))
        {
            GeoArea area;
            try { area = GeoDirectory.Locate(stream.RemoteEndPoint, readable ? provider : null); }
            catch (SqliteException) { readable = false; area = new("unknown"); }
            if (!groups.TryGetValue(area, out var group)) group = (0, []);
            group.Viewers.Add(stream.UserId);
            groups[area] = (group.Streams + 1, group.Viewers);
        }
        return Ok(new { source = "jellyfinSessionRemoteEndpoint", lookup = readable ? "localDatabase" : "unavailable",
            observedUtc = now, groups = groups.Select(g => new { g.Key.State, g.Key.Region, g.Key.Latitude,
                g.Key.Longitude, g.Key.RadiusKm, streams = g.Value.Streams, viewers = g.Value.Viewers.Count })
                .OrderBy(g => g.State).ThenBy(g => g.Region) });
    }
}
