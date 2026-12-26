using System.Formats.Tar;
using System.IO.Compression;
using System.Net;
using System.Security.Cryptography;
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
}
finally { folder.Delete(true); }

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
