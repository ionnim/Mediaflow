using System.Reflection;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.Extensions.Logging;

namespace Mediaflow.Plugin;

// Jellyfin 10.11 and 12.4 remove older versions by name. When a DLL is locked,
// the first failed removal writes Deleted. A second failure can remove meta.json
// without recreating it (ChangePluginState sees Deleted already). On the next
// boot the synthetic ID for "Mediaflow" sorts ahead of the actual plugin ID.
internal static class PluginUpdateGuard
{
    private const string Prefix = "Mediaflow_";
    private const string PluginName = "Mediaflow";
    private const int MaxManifestSize = 64 * 1024;

    internal static void Protect(string pluginsPath, Guid id, ILogger logger)
    {
        var assembly = typeof(MediaflowPlugin).Assembly;
        var current = assembly.GetName().Version;
        if (current is null) return;
        try
        {
            var root = new DirectoryInfo(pluginsPath);
            var active = new DirectoryInfo(Path.Combine(root.FullName, Prefix + current));
            if (!Regular(root) || !Regular(active) ||
                !string.Equals(active.FullName, Path.GetDirectoryName(assembly.Location),
                    OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal)) return;

            foreach (var folder in root.EnumerateDirectories(Prefix + "*", SearchOption.TopDirectoryOnly))
            {
                if (!Version.TryParse(folder.Name.AsSpan(Prefix.Length), out var old) ||
                    old >= current || old.Revision < 0 || folder.Name != Prefix + old) continue;
                try
                {
                    if (Regular(folder)) ProtectRetired(folder.FullName, old, id, logger);
                }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException
                    or InvalidOperationException or ArgumentException or BadImageFormatException)
                {
                    logger.LogWarning("Cannot protect retired Mediaflow {Version} during cleanup ({Reason}). Restart the Jellyfin service to release locked files.",
                        old, ex.GetType().Name);
                }
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException)
        {
            logger.LogWarning("Cannot check retired Mediaflow versions ({Reason})", ex.GetType().Name);
        }
    }

    private static bool Regular(FileSystemInfo entry) =>
        entry.Exists && (entry.Attributes & FileAttributes.ReparsePoint) == 0;

    private static void ProtectRetired(string directory, Version old, Guid id, ILogger logger)
    {
        var file = new FileInfo(Path.Combine(directory, "meta.json"));
        var exists = file.Exists;
        JsonObject manifest;
        if (exists)
        {
            if (!Regular(file) || file.Length is <= 0 or > MaxManifestSize) return;
            using var input = file.OpenRead();
            if (JsonNode.Parse(input) is not JsonObject saved ||
                saved["name"]?.GetValue<string>() != PluginName ||
                !Guid.TryParse(saved["guid"]?.GetValue<string>(), out var owner) || owner != id ||
                saved["version"]?.GetValue<string>() != old.ToString() ||
                saved["status"]?.GetValue<string>() != "Deleted") return;
            manifest = saved;
        }
        else
        {
            // A pre-fix installation may have just lost its manifest. Inspect
            // assembly metadata only. Never load or execute another plugin.
            var dll = new FileInfo(Path.Combine(directory, "Mediaflow.Plugin.dll"));
            if (file.LinkTarget is not null || !Regular(dll)) return;
            var identity = AssemblyName.GetAssemblyName(dll.FullName);
            if (identity.Name != "Mediaflow.Plugin" || identity.Version != old) return;
            manifest = new JsonObject
            {
                ["name"] = PluginName, ["guid"] = id.ToString(), ["version"] = old.ToString(),
                ["autoUpdate"] = false
            };
        }

        // Disabled never reactivates on its own. Jellyfin still removes this
        // older folder on the next boot. On failure it persists Deleted again.
        // Only replace the obsolete manifest, never move or delete DLLs.
        manifest["status"] = "Disabled";
        var temp = Path.Combine(directory, $".mediaflow-{Guid.NewGuid():N}.tmp");
        try
        {
            using (var output = new FileStream(temp, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                JsonSerializer.Serialize(output, manifest);
            File.Move(temp, file.FullName, overwrite: exists);
        }
        finally
        {
            File.Delete(temp);
        }
        logger.LogInformation("Protected retired Mediaflow {Version} until Jellyfin can remove the locked files", old);
    }
}
