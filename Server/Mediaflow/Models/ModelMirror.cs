using System.Security.Cryptography;
using System.Text.Json;
using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.Caching.Memory;

namespace Mediaflow.Plugin.Models;

public sealed record ModelAsset(string Id, string Name, string Format, string Repository, string Version,
    string Filename, long Bytes, string Sha256, string License);

public sealed class ModelMirror : IDisposable
{
    private readonly string _directory;
    private readonly SemaphoreSlim _writer = new(1, 1);
    // Short-lived file permissions keep the Jellyfin account token out of URLSession resume data.
    private readonly MemoryCache _leases = new(new MemoryCacheOptions { SizeLimit = 1024 });
    private sealed record Lease(string Model, Guid Viewer);
    public static IReadOnlyDictionary<string, ModelAsset> Catalog { get; } = LoadCatalog();

    private static IReadOnlyDictionary<string, ModelAsset> LoadCatalog()
    {
        using var catalog = Resource("catalog.json");
        return JsonSerializer.Deserialize<ModelAsset[]>(catalog, new JsonSerializerOptions(JsonSerializerDefaults.Web))!
            .ToDictionary(model => model.Id);
    }

    public ModelMirror(PluginDatabase database)
    {
        _directory = Path.Combine(database.DirectoryPath, "models");
        Directory.CreateDirectory(_directory);
        foreach (var model in Catalog.Values) File.Delete(PathFor(model) + ".partial");
    }

    public static Stream Resource(string filename) =>
        typeof(ModelMirror).Assembly.GetManifestResourceStream("Mediaflow.Plugin.Models." + filename)!;

    internal static Stream LicenseFor(ModelAsset model)
    {
        using var notice = typeof(ModelMirror).Assembly.GetManifestResourceStream($"Mediaflow.Plugin.Models.{model.Id}.notice.txt");
        var license = Resource(model.License + ".txt");
        if (notice is null) return license;
        using (license)
        {
            var combined = new MemoryStream();
            notice.CopyTo(combined);
            combined.Write("\n\n"u8);
            license.CopyTo(combined);
            combined.Position = 0;
            return combined;
        }
    }
    public string PathFor(ModelAsset model) => Path.Combine(_directory, model.Sha256);
    public bool Available(ModelAsset model)
    {
        var file = new FileInfo(PathFor(model));
        return file.Exists && file.Length == model.Bytes;
    }

    public string Grant(ModelAsset model, Guid viewer)
    {
        var key = Convert.ToHexString(RandomNumberGenerator.GetBytes(32));
        _leases.Set(key, new Lease(model.Id, viewer), new MemoryCacheEntryOptions()
            .SetSize(1).SetAbsoluteExpiration(TimeSpan.FromHours(24)));
        return key;
    }

    public Guid? LeasedViewer(string key, string model) =>
        key.Length == 64 && _leases.TryGetValue(key, out Lease? lease) && lease?.Model == model ? lease.Viewer : null;

    internal long UsedBytes => new DirectoryInfo(_directory).EnumerateFiles()
        .Where(f => !f.Name.EndsWith(".partial", StringComparison.Ordinal)).Sum(f => f.Length);

    internal int Remove(ModelAsset model)
    {
        if (!_writer.Wait(0)) return StatusCodes.Status409Conflict;
        try
        {
            File.Delete(PathFor(model));
            return StatusCodes.Status204NoContent;
        }
        finally { _writer.Release(); }
    }

    public Task<int> Import(ModelAsset model, Stream source, long? contentLength, CancellationToken token) =>
        Write(model, source, contentLength, null, null, token);

    internal Task<int> Download(ModelAsset model, HttpClient client, Action<long> progress, CancellationToken token) =>
        Write(model, null, null, client, progress, token);

    // Direct downloads and legacy uploads share the writer, quota and atomic verification step.
    private async Task<int> Write(ModelAsset model, Stream? source, long? contentLength,
        HttpClient? client, Action<long>? progress, CancellationToken token)
    {
        if (contentLength.HasValue && contentLength != model.Bytes) return StatusCodes.Status422UnprocessableEntity;
        if (!await _writer.WaitAsync(0, token)) return StatusCodes.Status409Conflict;
        var path = PathFor(model);
        var partial = path + ".partial";
        try
        {
            if (Available(model)) return StatusCodes.Status204NoContent;
            var quota = MediaflowPlugin.Instance.Configuration.ModelQuotaBytes;
            const long reserve = 128L * 1024 * 1024;
            if (quota < model.Bytes || UsedBytes > quota - model.Bytes ||
                new DriveInfo(_directory).AvailableFreeSpace < model.Bytes + reserve)
                return StatusCodes.Status507InsufficientStorage;

            if (source != null) return await Store(model, source, path, null, token);

            return await DownloadVerified(model, client!, path, progress!, token);
        }
        catch (IOException) { return StatusCodes.Status507InsufficientStorage; }
        finally { try { File.Delete(partial); } finally { _writer.Release(); } }
    }

    // Harrier uses a private server directory and never consumes the device mirror quota.
    internal static async Task<int> DownloadVerified(ModelAsset model, HttpClient client, string path,
        Action<long> progress, CancellationToken token)
    {
        try
        {
            // The URL comes exclusively from the embedded catalog. No Jellyfin credentials or cookies.
            var url = $"https://huggingface.co/{model.Repository}/resolve/{model.Version}/{model.Filename}?download=true";
            using var response = await client.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, token);
            if (response.StatusCode != System.Net.HttpStatusCode.OK) return StatusCodes.Status502BadGateway;
            if (response.Content.Headers.ContentLength is long length && length != model.Bytes)
                return StatusCodes.Status422UnprocessableEntity;
            await using var stream = await response.Content.ReadAsStreamAsync(token);
            return await Store(model, stream, path, progress, token);
        }
        finally { File.Delete(path + ".partial"); }
    }

    private static Task<int> Store(ModelAsset model, Stream source, string path,
        Action<long>? progress, CancellationToken token) =>
        StoreVerified(model.Bytes, model.Sha256, source, path, progress, token);

    internal static async Task<int> StoreVerified(long bytes, string sha256, Stream source, string path,
        Action<long>? progress, CancellationToken token)
    {
        var partial = path + ".partial";
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
        await using (var output = new FileStream(partial, FileMode.CreateNew, FileAccess.Write, FileShare.None, 65536, true))
        {
            var buffer = new byte[128 * 1024];
            long total = 0;
            while (true)
            {
                int read;
                if (progress != null) timeout.CancelAfter(TimeSpan.FromMinutes(2));
                try { read = await source.ReadAsync(buffer, timeout.Token); }
                catch (IOException) when (progress != null) { return StatusCodes.Status502BadGateway; }
                if (read == 0) break;
                total += read;
                if (total > bytes) return StatusCodes.Status413PayloadTooLarge;
                hash.AppendData(buffer, 0, read);
                await output.WriteAsync(buffer.AsMemory(0, read), token);
                progress?.Invoke(total);
            }
            if (total != bytes ||
                !Convert.ToHexStringLower(hash.GetHashAndReset()).Equals(sha256, StringComparison.Ordinal))
                return StatusCodes.Status422UnprocessableEntity;
            output.Flush(true);
        }
        token.ThrowIfCancellationRequested();
        File.Move(partial, path, true);
        return StatusCodes.Status204NoContent;
    }

    public void Dispose()
    {
        _leases.Dispose();
        _writer.Dispose();
    }
}
