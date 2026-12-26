using System.Formats.Tar;
using System.IO.Compression;
using System.Net;
using System.Security.Cryptography;
using System.Text.Json;
using Mediaflow.Plugin.Statistics;

var folder = Directory.CreateTempSubdirectory("geo-");
try
{
    var file = Path.Combine(folder.FullName, "stage");
    var service = new Source();
    using var http = new HttpClient(service);
    var client = new GeoLiteDownload(http);
    var key = Guid.NewGuid().ToString("N");
    var result = await client.Check("42", key, null, file, default);
    if (!result.Changed || !File.ReadAllBytes(file).SequenceEqual(Source.Payload) || result.Modified != Source.Stamp)
        throw new Exception("Invalid archive contents");
    File.Delete(file);
    if ((await client.Check("42", key, result.Modified, file, default)).Changed || service.Gets != 2 || File.Exists(file))
        throw new Exception("Unchanged edition downloaded");
    service.BadChecksum = true;
    try { await client.Check("42", key, null, file, default); throw new Exception("Accepted a bad checksum"); }
    catch (InvalidDataException) { }
    service.BadRedirect = true;
    try { await client.Check("42", key, null, file, default); throw new Exception("Followed a foreign redirect"); }
    catch (HttpRequestException) { }
    try { await GeoLiteDownload.Copy(new MemoryStream(Source.Payload), Stream.Null, 1, default); throw new Exception("Ignored size limit"); }
    catch (InvalidDataException) { }
    if (folder.GetFiles().Length > 0) throw new Exception("Temporary files left");
    var record = new CityRecord { City = new() { Names = new() { ["en"] = "Example" } },
        Location = new() { Latitude = 15.34, Longitude = -21.01, Radius = 2 } };
    if (record.Area() != new GeoArea("region", "Example", 15.3, -21, 25) || new CityRecord().Area() != null)
        throw new Exception("Incorrect location precision");
    Console.WriteLine("GeoIP: update, unchanged, checksum, HTTPS redirect, credentials, size limit and rounding passed.");
    var ipSource = new CitySource();
    using var ipHttp = new HttpClient(ipSource);
    var dbip = new DbIpDownload(ipHttp);
    var city = await dbip.Check(null, file, default);
    if (!city.Changed || !File.ReadAllBytes(file).SequenceEqual(Source.Payload)) throw new Exception("City archive");
    File.Delete(file);
    if ((await dbip.Check(city.Digest, file, default)).Changed || ipSource.Archives != 1 || File.Exists(file))
        throw new Exception("Unchanged city file was downloaded again");
    record = new CityRecord { City = record.City, Location = new() { Latitude = 15.34, Longitude = -21.01 } };
    if (record.Area() != null || record.Area(true) != new GeoArea("region", "Example", 15.3, -21, null, "dbip"))
        throw new Exception("Unreported radius");
    foreach (var error in new[] { "host", "redirect", "checksum", "gzip" })
    {
        ipSource.Error = error;
        try { await dbip.Check(null, file, default); throw new Exception("Accepted invalid download " + error); }
        catch (Exception ex) when (ex is InvalidDataException or HttpRequestException) { }
        finally { File.Delete(file); }
    }
    if (folder.GetFiles().Length > 0) throw new Exception("City staging files left");
    await TestSettings(folder.FullName, key);
    Console.WriteLine("DB-IP: catalogue, file, checksum, no credentials, first start, switching, disabled and legacy settings passed.");
}
finally { folder.Delete(true); }

static async Task TestSettings(string root, string key)
{
    var path = Path.Combine(root, "geoip", "settings.json");
    static JsonElement Read(GeoDatabase db) => JsonSerializer.SerializeToElement(db.Status(), JsonSerializerOptions.Web);
    static async Task WaitIdle(GeoDatabase db)
    {
        for (var i = 0; i < 200; i++)
        {
            var status = Read(db);
            if (!status.GetProperty("busy").GetBoolean() && status.GetProperty("result").ValueKind == JsonValueKind.String) return;
            await Task.Delay(20);
        }
        throw new Exception("No automatic check");
    }
    var handler = new CitySource { Error = "redirect" };
    using (var db = new GeoDatabase(root, handler))
    {
        var first = Read(db);
        if (first.GetProperty("source").GetString() != "dbip" || !first.GetProperty("automatic").GetBoolean())
            throw new Exception("Wrong default");
        await db.StartAsync(default);
        await WaitIdle(db);
        if (handler.Checks != 1 || Read(db).GetProperty("result").GetString() != "network")
            throw new Exception("Missing automatic download");
        if (db.Configure(0, null, null, false, true, "other") != 400 ||
            db.Configure(0, null, null, false, true, "maxmind") != 400 ||
            db.Configure(0, "42", key, false, false, "maxmind") != 204 ||
            db.Configure(0, null, null, false, true, "dbip") != 409 ||
            db.Configure(1, null, null, false, true, "dbip") != 204) throw new Exception("Source switch");
        await WaitIdle(db);
        if (handler.Checks != 2 || !Read(db).GetProperty("hasKey").GetBoolean() || File.ReadAllText(path).Contains(key))
            throw new Exception("Key preservation");
        if (db.Configure(2, null, null, false, true, "off") != 204 || db.RequestCheck(3) != 400)
            throw new Exception("Turn off");
        await db.StopAsync(default);
    }
    using (var db = new GeoDatabase(root, new CitySource()))
    {
        if (Read(db).GetProperty("source").GetString() != "off" || db.Available || db.RequestCheck(3) != 400)
            throw new Exception("Disabled setting was lost");
    }
    var old = JsonSerializer.Deserialize<Dictionary<string, JsonElement>>(File.ReadAllText(path))!;
    old.Remove("Source");
    File.WriteAllText(path, JsonSerializer.Serialize(old));
    using (var db = new GeoDatabase(root, new CitySource()))
    {
        var info = Read(db);
        if (info.GetProperty("source").GetString() != "maxmind" || info.GetProperty("automatic").GetBoolean())
            throw new Exception("Old MaxMind settings lost");
        if (db.Configure(3, "42", null, false, false, "maxmind") != 204) throw new Exception("Key not retained");
    }
    File.WriteAllText(path, """{"Revision":4,"Automatic":false}""");
    using var manual = new GeoDatabase(root, new CitySource());
    if (manual.RequestCheck(4) != 400 || Read(manual).GetProperty("source").GetString() != "manual")
        throw new Exception("Manual setting lost");
}

internal sealed class Source : HttpMessageHandler
{
    internal static readonly byte[] Payload = [1, 2, 3];
    internal static readonly DateTimeOffset Stamp = DateTimeOffset.FromUnixTimeSeconds(1500000000);
    private readonly byte[] archive;
    public bool BadChecksum, BadRedirect;
    public int Gets;

    public Source()
    {
        using var buffer = new MemoryStream();
        using (var zip = new GZipStream(buffer, CompressionMode.Compress, true))
        using (var writer = new TarWriter(zip))
            writer.WriteEntry(new PaxTarEntry(TarEntryType.RegularFile, "fixture/GeoLite2-City.mmdb")
                { DataStream = new MemoryStream(Payload) });
        archive = buffer.ToArray();
    }

    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
    {
        var url = request.RequestUri!;
        if (url.Host == "download.maxmind.com")
        {
            if (request.Headers.Authorization?.Scheme != "Basic" || url.Query.Contains("license"))
                throw new Exception("Unexpected authentication");
            if (request.Method == HttpMethod.Head)
            {
                var response = new HttpResponseMessage { Content = new ByteArrayContent([]) };
                response.Content.Headers.LastModified = Stamp;
                return Task.FromResult(response);
            }
            Gets++;
            var host = BadRedirect ? "example.invalid" : "mm-prod-geoip-databases.a2649acb697e2c09b632799562c076f2.r2.cloudflarestorage.com";
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.Redirect) {
                Headers = { Location = new Uri("https://" + host + "/" + url.Query) }
            });
        }
        if (request.Headers.Authorization != null || BadRedirect) throw new Exception("Unexpected redirected request");
        return Task.FromResult(new HttpResponseMessage {
            Content = url.Query.EndsWith(".sha256") ? new StringContent(
                Convert.ToHexString(SHA256.HashData(BadChecksum ? Payload : archive)) + "  fixture.tar.gz") : new ByteArrayContent(archive)
        });
    }
}

internal sealed class CitySource : HttpMessageHandler
{
    internal int Checks, Archives;
    internal string? Error;

    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
    {
        if (request.Headers.Authorization != null || request.Method != HttpMethod.Get) throw new Exception("Leaked credentials");
        const string file = "https://download.db-ip.com/free/dbip-city-lite-2024-01.mmdb.gz";
        var url = request.RequestUri!.AbsoluteUri;
        if (url == DbIpDownload.Catalogue)
        {
            Checks++;
            if (Error == "redirect") return Task.FromResult(new HttpResponseMessage(HttpStatusCode.Redirect));
            var hash = Convert.ToHexString(SHA1.HashData(Error == "checksum" ? new byte[1] : Source.Payload));
            var target = Error == "host" ? file.Replace("db-ip.com", "example.invalid") : file;
            return Task.FromResult(new HttpResponseMessage { Content = new StringContent(
                $"<dl><dt>SHA1SUM</dt><dd>ignored</dd></dl><dl><dt>SHA1SUM</dt><dd>{hash}</dd></dl><div><a href='{target}'>MMDB</a></div>") });
        }
        if (url != file || Error == "host") throw new Exception("Untrusted URL");
        Archives++;
        using var buffer = new MemoryStream();
        using (var zip = new GZipStream(buffer, CompressionMode.Compress, true)) zip.Write(Source.Payload);
        return Task.FromResult(new HttpResponseMessage {
            Content = new ByteArrayContent(Error == "gzip" ? Source.Payload : buffer.ToArray())
        });
    }
}

// Exercise the real hosted service with an isolated directory and no Jellyfin process.
namespace Mediaflow.Plugin.Statistics
{
    public sealed class PluginDatabase(string root) { public string DirectoryPath => root; }
    internal static class GeoDirectory
    {
        internal static bool External => false;
        internal static IDisposable? Open() => null;
    }
}
