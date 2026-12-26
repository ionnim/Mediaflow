using System.Net;
using System.Text.Json;
using MaxMind.Db;
using Microsoft.AspNetCore.DataProtection;
using Microsoft.Extensions.Hosting;

namespace Mediaflow.Plugin.Statistics;

// One directory per Jellyfin server, outside the versioned plugin installation. External SQLite
// directories are read-only and always take precedence, including their private VPN overlays.
public sealed class GeoDatabase : BackgroundService
{
    private sealed record Settings(string? Account = null, string? Secret = null, bool Automatic = false,
        DateTimeOffset? Checked = null, DateTimeOffset? Modified = null, string? Result = null,
        long Revision = 0);
    private readonly string directory;
    private readonly string file;
    private readonly string settingsFile;
    private readonly Lazy<IDataProtector> protector;
    private readonly object gate = new();
    private readonly SemaphoreSlim wake = new(0, 1);
    private readonly HttpClient http = new(new HttpClientHandler { AllowAutoRedirect = false, UseCookies = false });
    private Settings settings = new();
    private Reader? reader;
    private bool busy;
    private bool requested;
    private string? fault;
    private static readonly TimeSpan Interval = TimeSpan.FromDays(1);

    public GeoDatabase(PluginDatabase db)
    {
        directory = Path.Combine(db.DirectoryPath, "geoip");
        file = Path.Combine(directory, "city.mmdb");
        settingsFile = Path.Combine(directory, "settings.json");
        protector = new(() =>
        {
            var path = Path.Combine(directory, "keys");
            var keys = OperatingSystem.IsWindows() ? Directory.CreateDirectory(path)
                : Directory.CreateDirectory(path, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
            return DataProtectionProvider.Create(keys, options =>
            {
                options.SetApplicationName("Mediaflow.Jellyfin");
                if (OperatingSystem.IsWindows()) options.ProtectKeysWithDpapi();
            }).CreateProtector("Mediaflow.GeoLite2.Key.v1");
        });
        if (GeoDirectory.External) return;
        try
        {
            if (File.Exists(settingsFile))
                settings = JsonSerializer.Deserialize<Settings>(File.ReadAllBytes(settingsFile)) ?? throw new InvalidDataException();
        }
        catch (Exception) { fault = "storage"; }
        if (File.Exists(file))
        {
            try { reader = OpenCity(file); }
            catch (Exception) { fault = "invalid"; }
        }
    }

    private static Reader OpenCity(string path)
    {
        if (new FileInfo(path).Length is <= 0 or > GeoLiteDownload.Limit) throw new InvalidDataException();
        var candidate = new Reader(path);
        try
        {
            if (candidate.Metadata.DatabaseType != "GeoLite2-City" || candidate.Metadata.BinaryFormatMajorVersion != 2
                || candidate.Metadata.BuildDate > DateTime.UtcNow.AddDays(1)
                || !candidate.FindAll<CityRecord>().Take(2048).Any(entry => entry.Data.Area() != null))
                throw new InvalidDataException();
            return candidate;
        }
        catch { candidate.Dispose(); throw; }
    }

    internal bool Available
    {
        get
        {
            if (GeoDirectory.External) { using var db = GeoDirectory.Open(); return db != null; }
            lock (gate) return reader != null;
        }
    }

    internal GeoArea? Lookup(IPAddress address)
    {
        lock (gate)
        {
            try { return reader?.Find<CityRecord>(address)?.Area(); }
            catch (Exception) { fault = "invalid"; return null; }
        }
    }

    internal object Status()
    {
        lock (gate)
        {
            var external = GeoDirectory.External;
            var ready = Available;
            return new
            {
                external, ready, busy = busy || requested, settings.Revision,
                account = settings.Account, hasKey = settings.Secret != null, settings.Automatic,
                builtUtc = reader?.Metadata.BuildDate, checkedUtc = settings.Checked,
                nextUtc = settings.Automatic ? (settings.Checked + Interval ?? DateTimeOffset.UtcNow) : (DateTimeOffset?)null,
                result = fault ?? settings.Result, installed = !external && File.Exists(file)
            };
        }
    }

    private void Save(Settings value)
    {
        Directory.CreateDirectory(directory);
        var path = settingsFile + ".new";
        File.WriteAllBytes(path, JsonSerializer.SerializeToUtf8Bytes(value));
        File.Move(path, settingsFile, true);
        settings = value;
        fault = null;
    }

    internal int Configure(long revision, string? account, string? key, bool remove, bool automatic)
    {
        lock (gate)
        {
            if (GeoDirectory.External || busy || requested || revision != settings.Revision) return 409;
            account = account?.Trim();
            key = key?.Trim();
            if (string.IsNullOrEmpty(account)) account = null;
            if (remove) { account = null; automatic = false; }
            var secret = remove ? null : settings.Secret;
            if (account != null && (account.Length > 20 || !account.All(char.IsAsciiDigit))) return 400;
            if (!string.IsNullOrEmpty(key))
            {
                if (remove || account == null || key.Length > 512 || key.Any(c => c is < '!' or > '~')) return 400;
                secret = protector.Value.CreateProtector(account).Protect(key);
            }
            else if (!remove && account != settings.Account) return 400;
            if (automatic && secret == null) return 400;
            bool reset = secret != settings.Secret || (automatic && !settings.Automatic);
            Save(settings with { Account = account, Secret = secret, Automatic = automatic,
                Checked = reset ? null : settings.Checked, Result = reset ? null : settings.Result, Revision = revision + 1 });
            if (automatic && reset && wake.CurrentCount == 0) wake.Release();
            return 204;
        }
    }

    internal int RequestCheck(long revision)
    {
        lock (gate)
        {
            if (GeoDirectory.External || busy || requested || revision != settings.Revision) return 409;
            if (settings.Secret == null) return 400;
            requested = true;
            if (wake.CurrentCount == 0) wake.Release();
            return 202;
        }
    }

    internal int Remove(long revision)
    {
        lock (gate)
        {
            if (GeoDirectory.External || busy || requested || revision != settings.Revision) return 409;
            Save(settings with { Automatic = false, Modified = null, Checked = null, Result = null, Revision = revision + 1 });
            reader?.Dispose();
            reader = null;
            try { File.Delete(file); }
            finally { if (File.Exists(file)) reader = OpenCity(file); }
            return 204;
        }
    }

    private void Install(string staged)
    {
        // Check the candidate first. Windows requires releasing the previous mapping before rename.
        using (var test = OpenCity(staged)) { }
        lock (gate)
        {
            reader?.Dispose();
            reader = null;
            try { File.Move(staged, file, true); }
            finally { if (File.Exists(file)) reader = OpenCity(file); }
        }
    }

    internal async Task<int> Upload(long revision, Stream body, Func<bool> authorized, CancellationToken ct)
    {
        lock (gate)
        {
            if (GeoDirectory.External || busy || requested || revision != settings.Revision) return 409;
            busy = true;
        }
        var staged = file + ".new";
        try
        {
            Directory.CreateDirectory(directory);
            await using (var output = File.Create(staged)) await GeoLiteDownload.Copy(body, output, GeoLiteDownload.Limit, ct);
            ct.ThrowIfCancellationRequested();
            if (!authorized()) return 403;
            try { Install(staged); }
            catch (Exception ex) when (ex is not UnauthorizedAccessException) { return 400; }
            lock (gate) Save(settings with { Result = "uploaded", Modified = null, Checked = DateTimeOffset.UtcNow,
                Revision = revision + 1 });
            return 204;
        }
        finally { Finish(staged); }
    }

    private void Finish(string staged)
    {
        lock (gate)
        {
            busy = false;
            try { File.Delete(staged); }
            catch (Exception) { fault = "storage"; }
        }
    }

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        if (GeoDirectory.External) return;
        await Task.Yield();
        while (!stoppingToken.IsCancellationRequested)
        {
            bool run;
            lock (gate)
            {
                run = !busy && settings.Secret != null && (requested || (settings.Automatic &&
                    (settings.Checked == null || settings.Checked + Interval <= DateTimeOffset.UtcNow)));
                if (run) { busy = true; requested = false; }
            }
            if (run) await Update(stoppingToken);
            await wake.WaitAsync(TimeSpan.FromMinutes(10), stoppingToken);
        }
    }

    private async Task Update(CancellationToken stoppingToken)
    {
        var staged = file + ".new";
        var modified = settings.Modified;
        string result;
        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(stoppingToken);
            timeout.CancelAfter(TimeSpan.FromMinutes(10));
            var account = settings.Account!;
            string key;
            try { key = protector.Value.CreateProtector(account).Unprotect(settings.Secret!); }
            catch (Exception) { throw new UnauthorizedAccessException(); }
            var update = await new GeoLiteDownload(http).Check(account, key, Available ? modified : null, staged, timeout.Token);
            if (update.Changed) Install(staged);
            modified = update.Modified;
            result = update.Changed ? "updated" : "current";
        }
        catch (Exception ex)
        {
            // HTTP exceptions can include a signed URI. Expose only a fixed status code.
            result = ex switch
            {
                UnauthorizedAccessException => "credentials",
                HttpRequestException or OperationCanceledException => "network",
                IOException => "storage",
                _ => "invalid"
            };
        }
        try
        {
            lock (gate)
            {
                if (!stoppingToken.IsCancellationRequested)
                    Save(settings with { Checked = DateTimeOffset.UtcNow, Modified = modified, Result = result });
            }
        }
        catch (Exception)
        {
            lock (gate) { fault = "storage"; settings = settings with { Checked = DateTimeOffset.UtcNow }; }
        }
        finally { Finish(staged); }
    }

    public override void Dispose()
    {
        base.Dispose();
        http.Dispose();
        lock (gate) { reader?.Dispose(); reader = null; }
    }
}
