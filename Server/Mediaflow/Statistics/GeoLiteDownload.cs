using System.Formats.Tar;
using System.IO.Compression;
using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Serialization;
using MaxMind.Db;

namespace Mediaflow.Plugin.Statistics;

internal sealed record GeoArea(string State, string? Region = null, double? Latitude = null,
    double? Longitude = null, int? RadiusKm = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Provider = null);

// The only remote requests are for the whole database. No lookup address is accepted here.
internal sealed class GeoLiteDownload(HttpClient http)
{
    internal const long Limit = 192L * 1024 * 1024;
    private const string Source = "https://download.maxmind.com/geoip/databases/GeoLite2-City/download?suffix=tar.gz";
    private const string Storage = "mm-prod-geoip-databases.a2649acb697e2c09b632799562c076f2.r2.cloudflarestorage.com";

    private async Task<HttpResponseMessage> Fetch(HttpMethod method, string suffix, string credentials, CancellationToken ct)
    {
        using var request = new HttpRequestMessage(method, Source + suffix);
        request.Headers.Authorization = new AuthenticationHeaderValue("Basic", credentials);
        var response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct);
        if (response.IsSuccessStatusCode) return response;
        using (response)
        {
            if (response.StatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden)
                throw new UnauthorizedAccessException();
            if ((int)response.StatusCode is not (301 or 302 or 303 or 307 or 308)
                || response.Headers.Location is not { IsAbsoluteUri: true } location
                || location.Scheme != "https" || !location.IsDefaultPort || location.Host != Storage
                || location.UserInfo.Length != 0)
                throw new HttpRequestException();
            // The object store gets only its signed URL, never the MaxMind account credentials.
            using var next = new HttpRequestMessage(method, location);
            var file = await http.SendAsync(next, HttpCompletionOption.ResponseHeadersRead, ct);
            if (file.IsSuccessStatusCode) return file;
            file.Dispose();
            throw new HttpRequestException();
        }
    }

    internal async Task<(bool Changed, DateTimeOffset? Modified)> Check(
        string account, string key, DateTimeOffset? installed, string destination, CancellationToken ct)
    {
        var credentials = Convert.ToBase64String(Encoding.ASCII.GetBytes(account + ":" + key));
        using var head = await Fetch(HttpMethod.Head, "", credentials, ct);
        var modified = head.Content.Headers.LastModified;
        if (modified != null && installed == modified) return (false, installed);

        using var checksum = await Fetch(HttpMethod.Get, ".sha256", credentials, ct);
        using var text = new MemoryStream();
        await Copy(await checksum.Content.ReadAsStreamAsync(ct), text, 1024, ct);
        var expected = Encoding.ASCII.GetString(text.ToArray()).Trim().Split((char[]?)null, 2)[0];
        if (expected.Length != 64 || !expected.All(char.IsAsciiHexDigit)) throw new InvalidDataException();

        using var archive = await Fetch(HttpMethod.Get, "", credentials, ct);
        await using var file = new FileStream(destination + ".tgz", FileMode.CreateNew, FileAccess.ReadWrite,
            FileShare.None, 65536, FileOptions.Asynchronous | FileOptions.DeleteOnClose);
        await Copy(await archive.Content.ReadAsStreamAsync(ct), file, Limit, ct);
        file.Position = 0;
        var hash = Convert.ToHexString(await SHA256.HashDataAsync(file, ct));
        if (!hash.Equals(expected, StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException();
        file.Position = 0;
        await using var gzip = new GZipStream(file, CompressionMode.Decompress, leaveOpen: true);
        await using var tar = new TarReader(gzip, leaveOpen: true);
        long remaining = Limit;
        var count = 0;
        while (await tar.GetNextEntryAsync(cancellationToken: ct) is { } entry)
        {
            if (++count > 32 || (remaining -= entry.Length) < 0) throw new InvalidDataException();
            if (entry.EntryType is not (TarEntryType.RegularFile or TarEntryType.V7RegularFile)
                || entry.DataStream == null || Path.GetFileName(entry.Name) != "GeoLite2-City.mmdb") continue;
            // Do not extract any path from the archive.
            await using var output = File.Create(destination);
            await Copy(entry.DataStream, output, Limit, ct);
            if (output.Length != entry.Length) throw new InvalidDataException();
            return (true, archive.Content.Headers.LastModified ?? modified);
        }
        throw new InvalidDataException();
    }

    internal static async Task Copy(Stream input, Stream output, long remaining, CancellationToken ct)
    {
        var buffer = new byte[65536];
        int length;
        while ((length = await input.ReadAsync(buffer, ct)) > 0)
        {
            if ((remaining -= length) < 0) throw new InvalidDataException();
            await output.WriteAsync(buffer.AsMemory(0, length), ct);
        }
    }
}

internal sealed class CityRecord
{
    [MapKey("city")] public AreaName? City { get; init; }
    [MapKey("subdivisions")] public List<AreaName>? Subdivisions { get; init; }
    [MapKey("country")] public AreaName? Country { get; init; }
    [MapKey("location")] public Coordinates? Location { get; init; }

    public sealed class AreaName
    {
        [MapKey("names")] public Dictionary<string, string>? Names { get; init; }
        [MapKey("iso_code")] public string? Code { get; init; }
        public string? Label => Names?.GetValueOrDefault("ru") ?? Names?.GetValueOrDefault("en");
    }

    public sealed class Coordinates
    {
        [MapKey("latitude")] public double? Latitude { get; init; }
        [MapKey("longitude")] public double? Longitude { get; init; }
        [MapKey("accuracy_radius")] public int? Radius { get; init; }
    }

    internal GeoArea? Area(bool dbip = false)
    {
        var name = City?.Label ?? Subdivisions?.FirstOrDefault()?.Label;
        if (string.IsNullOrWhiteSpace(name) || name.Length > 120 || name.Any(char.IsControl)
            || Location?.Latitude is not (>= -90 and <= 90) || Location.Longitude is not (>= -180 and <= 180)
            || (!dbip && Location.Radius is not (> 0 and <= 20000))) return null;
        if (Country?.Code is { Length: 2 } code && code.All(char.IsAsciiLetter)) name += ", " + code;
        return new("region", name, Math.Round(Location.Latitude.Value, 1),
            Math.Round(Location.Longitude.Value, 1), dbip ? null : Math.Max(25, Location.Radius!.Value + 8),
            dbip ? "dbip" : null);
    }
}
