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

    public async Task<int> Import(ModelAsset model, Stream source, long? contentLength, CancellationToken token)
    {
        if (contentLength.HasValue && contentLength != model.Bytes) return StatusCodes.Status422UnprocessableEntity;
        if (!await _writer.WaitAsync(0, token)) return StatusCodes.Status409Conflict;
        var path = PathFor(model);
        var partial = path + ".partial";
        try
        {
            if (Available(model)) return StatusCodes.Status204NoContent;
            var used = Directory.EnumerateFiles(_directory).Sum(file => new FileInfo(file).Length);
            var quota = MediaflowPlugin.Instance.Configuration.ModelQuotaBytes;
            const long reserve = 128L * 1024 * 1024;
            if (quota < model.Bytes || used > quota - model.Bytes ||
                new DriveInfo(_directory).AvailableFreeSpace < model.Bytes + reserve)
                return StatusCodes.Status507InsufficientStorage;
            using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            await using (var output = new FileStream(partial, FileMode.Create, FileAccess.Write, FileShare.None, 65536, true))
            {
                var buffer = new byte[128 * 1024];
                long total = 0;
                int read;
                while ((read = await source.ReadAsync(buffer, token)) > 0)
                {
                    total += read;
                    if (total > model.Bytes) return StatusCodes.Status413PayloadTooLarge;
                    hash.AppendData(buffer, 0, read);
                    await output.WriteAsync(buffer.AsMemory(0, read), token);
                }
                if (total != model.Bytes ||
                    !Convert.ToHexStringLower(hash.GetHashAndReset()).Equals(model.Sha256, StringComparison.Ordinal))
                    return StatusCodes.Status422UnprocessableEntity;
                output.Flush(true);
            }
            File.Move(partial, path, true);
            return StatusCodes.Status204NoContent;
        }
        catch (IOException) { return StatusCodes.Status507InsufficientStorage; }
        finally { try { File.Delete(partial); } finally { _writer.Release(); } }
    }

    public void Dispose()
    {
        _leases.Dispose();
        _writer.Dispose();
    }
}
