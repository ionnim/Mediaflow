using System.Net;
using System.Net.Sockets;
using MediaBrowser.Controller;
using MediaBrowser.Controller.Session;
using LiveKey = Mediaflow.Plugin.Statistics.StatisticsController.LivePlaybackKey;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Data.Sqlite;

namespace Mediaflow.Plugin.Statistics;

internal sealed class GeoDirectory : IDisposable
{
    private static string? FilePath => Environment.GetEnvironmentVariable("MEDIAFLOW_GEOIP_FILE");
    internal static bool External => !string.IsNullOrWhiteSpace(FilePath);
    private readonly GeoDatabase managed;
    private readonly SqliteConnection? database;
    internal bool Readable { get; private set; }

    internal GeoDirectory(GeoDatabase managed)
    {
        this.managed = managed;
        database = Open();
        Readable = External ? database != null : managed.Available;
    }

    public void Dispose() => database?.Dispose();

    internal static bool Recent(SessionInfo session, DateTime now)
    {
        var last = session.LastPlaybackCheckIn.ToUniversalTime();
        return session.IsActive && last <= now && now - last <= TimeSpan.FromSeconds(30);
    }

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
            if (Convert.ToInt32(cmd.ExecuteScalar()) == 1)
            {
                cmd.CommandText = "SELECT kind,family,base,edge,name,lat,lon,radius FROM geo LIMIT 0";
                cmd.ExecuteNonQuery();
                return connection;
            }
        }
        catch (SqliteException) { }
        connection.Dispose();
        return null;
    }

    internal GeoArea Locate(string? endpoint)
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
        if (!Readable || (ipv4 && (bytes[0] is 0 or >= 224 || (bytes[0] == 100 && bytes[1] is >= 64 and <= 127)))
            || (!ipv4 && (bytes[0] & 0xE0) != 0x20)) return new("unknown");
        if (database == null) return managed.Lookup(address) ?? new("unknown");
        try { return Lookup(bytes, ipv4); }
        catch (Exception ex) when (ex is SqliteException or InvalidCastException or OverflowException or InvalidOperationException)
        {
            Readable = false;
            return new("unknown");
        }
    }

    private GeoArea Lookup(byte[] bytes, bool ipv4)
    {
        // The builder enforces disjoint ranges within each layer. A VPN match always takes precedence.
        foreach (var layer in new[] { "vpn", "region" })
        {
            using var cmd = database!.Command("""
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
public sealed class StatisticsMapController(ViewerAccess access, ISessionManager sessions,
    GeoDatabase geo, IServerApplicationHost host) : ControllerBase
{
    [HttpGet]
    public IActionResult Get([FromQuery] bool includeTargets = false)
    {
        var admin = access.Current(User);
        if (admin == null || !ViewerAccess.IsAdmin(admin)) return Forbid();
        var now = DateTime.UtcNow;
        var streams = sessions.Sessions.Where(s => GeoDirectory.Recent(s, now))
            .Select(s => (Session: s, Target: StatisticsController.KeyFor(s), s.RemoteEndPoint))
            .Where(s => s.Target != null).ToArray();
        var visible = access.VisibleIds(admin, streams.Select(s => s.Target!.ItemId));
        using var provider = new GeoDirectory(geo);
        var groups = new Dictionary<GeoArea, List<LiveKey>>();
        foreach (var stream in streams)
        {
            var key = stream.Target!;
            if (!visible.Contains(key.ItemId) || StatisticsController.KeyFor(stream.Session) != key
                || stream.RemoteEndPoint != stream.Session.RemoteEndPoint) continue;
            var area = provider.Locate(stream.RemoteEndPoint);
            if (!groups.TryGetValue(area, out var group)) groups[area] = group = [];
            group.Add(key);
        }
        if (access.Current(User) is not { } current || current.Id != admin.Id || !ViewerAccess.IsAdmin(current)) return Forbid();
        var source = "jellyfinSessionRemoteEndpoint";
        var lookup = provider.Readable ? "localDatabase" : "unavailable";
        var ordered = groups.OrderBy(g => g.Key.State).ThenBy(g => g.Key.Region);
        if (includeTargets)
            return Ok(new { source, lookup, observedUtc = now, serverId = host.SystemId, linked = true,
                groups = ordered.Select(g => new { g.Key.State, g.Key.Region, g.Key.Latitude, g.Key.Longitude, g.Key.Provider,
                    g.Key.RadiusKm, streams = g.Value.Count, viewers = g.Value.Select(t => t.UserId).Distinct().Count(),
                    targets = g.Value }) });
        // Preserve the aggregate-only contract for callers that did not opt in to playback links.
        return Ok(new { source, lookup, observedUtc = now, groups = ordered.Select(g => new { g.Key.State,
            g.Key.Region, g.Key.Latitude, g.Key.Longitude, g.Key.RadiusKm, streams = g.Value.Count,
            viewers = g.Value.Select(t => t.UserId).Distinct().Count() }) });
    }
}
