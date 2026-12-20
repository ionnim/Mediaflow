using Microsoft.AspNetCore.DataProtection;
using System.Security.Cryptography;

namespace Mediaflow.Plugin.Seerr;

// Keep the key ring in Jellyfin's persistent data, outside both the plugin package and its XML.
internal sealed class SeerrKeys(string dataPath)
{
    const string KeyFile = "MEDIAFLOW_SEERR_API_KEY_FILE";
    const string KeyVariable = "MEDIAFLOW_SEERR_API_KEY";
    readonly Lazy<IDataProtector> protector = new(() =>
    {
        var path = Path.Combine(dataPath, "mediaflow", "seerr-keys");
        var directory = OperatingSystem.IsWindows()
            ? Directory.CreateDirectory(path)
            : Directory.CreateDirectory(path, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        var provider = DataProtectionProvider.Create(directory, config =>
        {
            config.SetApplicationName("Mediaflow.Jellyfin");
            if (OperatingSystem.IsWindows()) config.ProtectKeysWithDpapi();
        });
        return provider.CreateProtector("Mediaflow.Seerr.ApiKey.v1");
    });

    internal static bool HasServiceKey =>
        !string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable(KeyFile)) ||
        !string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable(KeyVariable));

    static bool Valid(string? key) => key is { Length: > 0 and <= 4096 } && key.All(c => c is >= '!' and <= '~');

    internal string? Update(string? oldUrl, string? stored, string? url, string? input, bool remove)
    {
        var key = input?.Trim();
        if (string.IsNullOrEmpty(key))
        {
            if (remove || string.IsNullOrEmpty(stored)) return null;
            if (url != oldUrl)
                throw new ArgumentException("Replace or remove the saved Seerr key when changing the address.");
            return stored;
        }

        if (remove || url == null || !Valid(key))
            throw new ArgumentException("Check the Seerr address and key.");
        return protector.Value.CreateProtector(url).Protect(key);
    }

    // A configured but unreadable credential must not silently switch to a different one.
    internal string? Read(string? url, string? stored)
    {
        try
        {
            string? key;
            if (!string.IsNullOrEmpty(stored))
            {
                if (url == null) return null;
                key = protector.Value.CreateProtector(url).Unprotect(stored);
            }
            else if (Environment.GetEnvironmentVariable(KeyFile) is { } file && !string.IsNullOrWhiteSpace(file))
            {
                if (!Path.IsPathFullyQualified(file) || !File.Exists(file) || new FileInfo(file).Length > 4096) return null;
                key = File.ReadAllText(file).Trim();
            }
            else key = Environment.GetEnvironmentVariable(KeyVariable)?.Trim();
            return Valid(key) ? key : null;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException
                                      or CryptographicException or FormatException or InvalidOperationException)
        {
            return null;
        }
    }

    internal string Status(string? url, string? stored)
    {
        bool saved = !string.IsNullOrEmpty(stored);
        if (!saved && !HasServiceKey) return "none";
        if (Read(url, stored) == null) return saved ? "unreadable" : "serviceUnavailable";
        return saved ? "saved" : "service";
    }
}
