using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using Mediaflow.Plugin.Models;

namespace Mediaflow.Plugin.Index;

// The catalog carries the native runtime, never the weights. Keep it outside both
// the plugin installation (replaced on upgrade) and the device model mirror.
internal sealed record HarrierRuntime(string Worker, string Weights, ModelAsset Model)
{
    internal static ModelAsset Current => ModelMirror.Catalog["harrier"];
    internal static readonly ModelAsset Legacy = new("harrier", "Microsoft Harrier 270M", "GGUF · Q8_0",
        "sonalect/harrier-oss-v1-270m-GGUF", "61ef596dcd326bf442e6838fb958d9a9112f29ed",
        "harrier-oss-v1-270m-q8_0.gguf", 299746688,
        "8f568596ed2ca5a089fad916fc6c331c81df6b1a685319d2fb46dd693249fb8a", "MIT");

    internal static int Dimensions(ModelAsset model) => model == Legacy ? 640 : 1024;
    internal static string? CustomModel => Environment.GetEnvironmentVariable("MEDIAFLOW_HARRIER_MODEL");
    internal static string? CustomWorker => Environment.GetEnvironmentVariable("MEDIAFLOW_HARRIER_WORKER");
    private const string Exe = "mediaflow-harrier.exe";
    private const string BundleName = "Mediaflow.Plugin.Harrier.win-x64.zip";
    private static readonly string ProgramDirectory = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Mediaflow", "Harrier");
    private static string External(ModelAsset model) =>
        Path.Combine(ProgramDirectory, model == Legacy ? "b12939-v1" : "b12939-v2", Exe);
    internal static string Managed(string root) => Path.Combine(root, "harrier", Current.Sha256 + ".gguf");

    internal static ModelAsset StartupModel(string root, string? previous)
    {
        if (CustomModel is { } path)
        {
            try { return File.Exists(path) && new FileInfo(path).Length == Legacy.Bytes ? Legacy : Current; }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { return Current; }
        }
        // A cancelled or failed update can leave a verified file awaiting another probe.
        // Its presence alone must never retire a working legacy index.
        if (previous == Current.Sha256 && (File.Exists(Managed(root)) ||
            File.Exists(Path.Combine(root, "models", Current.Sha256)))) return Current;
        if (previous == Legacy.Sha256 && CustomWorker != null &&
            File.Exists(Path.Combine(root, "models", Legacy.Sha256))) return Legacy;
        if (OperatingSystem.IsWindows() && CustomWorker == null && File.Exists(External(Legacy))
            && !File.Exists(External(Current))) return Legacy;
        return Current;
    }

    internal static string? ExistingWorker(ModelAsset model) => CustomWorker ??
        (OperatingSystem.IsWindows() ? External(model) : null);

    internal static IEnumerable<string> Locations(string root, ModelMirror mirror, ModelAsset model)
    {
        if (CustomModel != null) { yield return CustomModel; yield break; }
        if (model == Current) yield return Managed(root);
        if (OperatingSystem.IsWindows()) yield return Path.Combine(ProgramDirectory, model.Sha256 + ".gguf");
        yield return mirror.PathFor(model);
    }

    internal static async Task<bool> Verified(string path, ModelAsset model, CancellationToken token)
    {
        if (!Path.IsPathFullyQualified(path) || !File.Exists(path)) return false;
        await using var stream = File.OpenRead(path);
        return stream.Length == model.Bytes &&
            Convert.ToHexStringLower(await SHA256.HashDataAsync(stream, token)) == model.Sha256;
    }

    internal static bool Bundled => OperatingSystem.IsWindows() && RuntimeInformation.OSArchitecture == Architecture.X64
        && typeof(HarrierRuntime).Assembly.GetManifestResourceInfo(BundleName) != null;

    internal static string PrepareWorker(string root)
    {
        if (CustomWorker is { } custom) return custom;
        if (!Bundled) return ExistingWorker(Current) ?? throw new PlatformNotSupportedException();
        using var source = typeof(HarrierRuntime).Assembly.GetManifestResourceStream(BundleName)!;
        var digest = Convert.ToHexStringLower(SHA256.HashData(source));
        source.Position = 0;
        using var package = new ZipArchive(source);
        var parent = Path.Combine(root, "harrier");
        Directory.CreateDirectory(parent);
        var target = Path.Combine(parent, "win-x64-" + digest[..16]);
        if (File.Exists(Path.Combine(target, Exe)) && Matches(package, target))
            return Path.Combine(target, Exe);

        // Stage on the destination volume so promotion is an atomic rename.
        var stage = Path.Combine(parent, ".stage-" + Guid.NewGuid().ToString("N"));
        try
        {
            Directory.CreateDirectory(stage);
            foreach (var entry in package.Entries)
            {
                if (entry.Name != entry.FullName || entry.Name is "" or "." or ".." ||
                    entry.Name.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0)
                    throw new InvalidDataException("Invalid bundled filename");
                entry.ExtractToFile(Path.Combine(stage, entry.Name));
            }
            if (!File.Exists(Path.Combine(stage, Exe)) || !Matches(package, stage))
                throw new InvalidDataException("Invalid bundled runtime");
            if (Directory.Exists(target))
                Directory.Move(target, target + ".invalid-" + Guid.NewGuid().ToString("N"));
            Directory.Move(stage, target);
            return Path.Combine(target, Exe);
        }
        finally { if (Directory.Exists(stage)) Directory.Delete(stage, true); }
    }

    private static bool Matches(ZipArchive package, string directory)
    {
        if (File.GetAttributes(directory).HasFlag(FileAttributes.ReparsePoint) ||
            Directory.EnumerateFileSystemEntries(directory).Count() != package.Entries.Count) return false;
        foreach (var entry in package.Entries)
        {
            var file = new FileInfo(Path.Combine(directory, entry.Name));
            if (!file.Exists || file.Length != entry.Length || file.Attributes.HasFlag(FileAttributes.ReparsePoint)) return false;
            using var archived = entry.Open();
            using var installed = file.OpenRead();
            if (!SHA256.HashData(archived).SequenceEqual(SHA256.HashData(installed))) return false;
        }
        return true;
    }
}
