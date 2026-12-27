using System.IO.Compression;
using System.Security.Cryptography;
using Mediaflow.Plugin.Models;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;

namespace Mediaflow.Plugin.Index;

// CUDA is an optional, explicit administrator download. Use the same release as
// the bundled llama.dll. Only these four DLLs may enter the loader directory.
public sealed class HarrierCuda(LibraryIndexStore store, ILogger<HarrierCuda> log) : BackgroundService
{
    private sealed record FileSpec(string Name, long Bytes, string Sha256);
    private sealed record Package(FileSpec Archive, params FileSpec[] Files);
    private static readonly Package[] Packages = [
        new(new("llama-b12939-bin-win-cuda-13.5-x64.zip", 234604322,
                "5886cf4e6b2493620a437b1f0653401458d64c1e54d5c20c0e4e2d4cd9380696"),
            new FileSpec("ggml-cuda.dll", 225405952, "ff8a4a3e9640260704148aca9d78b734a317de8ed2135b977ca6c2d0b404887e")),
        new(new("cudart-llama-bin-win-cuda-13.5-x64.zip", 426314199,
                "c2bf4cc202bfbaaa7a0b75f5082457c3811326947bb216059b72839d844e9cba"),
            new("cublas64_13.dll", 55212656, "db5a1d5a0ed0ef126e005fc7449d3584353aaeb8739a18d716fe74be1254a3da"),
            new("cublasLt64_13.dll", 499102832, "ca478e1ea932f883ef4fc284f8f33d910079df4e77f9a2ec38d9b4387795f96f"),
            new("cudart64_13.dll", 551024, "16ab35d8150b6105b7e49da264d360db4ece090157ad48d226c1dc7254136008"))
    ];
    private static readonly FileSpec[] Libraries = Packages.SelectMany(p => p.Files).ToArray();
    private const string Release = "https://github.com/ggml-org/llama.cpp/releases/download/b12939/";
    private readonly string _target = Path.Combine(store.DirectoryPath, "harrier", "cuda-b12939-v1");
    private readonly object _gate = new();
    private readonly SemaphoreSlim _wake = new(0, 1);
    private CancellationTokenSource? _request;
    private static bool Supported => HarrierRuntime.Bundled && HarrierRuntime.CustomWorker == null;
    private volatile string _phase = Supported ? "checking" : "unsupported";
    internal string? DirectoryPath => _phase == "ready" ? _target : null;
    private long _received;

    internal object Status()
    {
        lock (_gate) return new {
            supported = Supported, phase = _phase, busy = _request != null || _phase == "checking",
            received = Interlocked.Read(ref _received), bytes = Packages.Sum(p => p.Archive.Bytes),
            installedBytes = Libraries.Sum(p => p.Bytes)
        };
    }

    internal bool Request()
    {
        lock (_gate)
        {
            if (!Supported || _request != null || _phase is "checking" or "ready") return false;
            _request = new();
            _phase = "downloading";
            Interlocked.Exchange(ref _received, 0);
            _wake.Release();
            return true;
        }
    }

    internal bool Cancel()
    {
        lock (_gate)
        {
            if (_request == null) return false;
            _request.Cancel();
            return true;
        }
    }

    private static bool Link(string path) => File.GetAttributes(path).HasFlag(FileAttributes.ReparsePoint);

    private static async Task<bool> Verified(string directory, CancellationToken token)
    {
        if (Link(directory) || Link(Path.GetDirectoryName(directory)!) ||
            Directory.EnumerateFileSystemEntries(directory).Count() != Libraries.Length) return false;
        foreach (var spec in Libraries)
        {
            var path = Path.Combine(directory, spec.Name);
            if (!File.Exists(path) || Link(path)) return false;
            await using var file = File.OpenRead(path);
            if (file.Length != spec.Bytes ||
                Convert.ToHexStringLower(await SHA256.HashDataAsync(file, token)) != spec.Sha256) return false;
        }
        return true;
    }

    protected override async Task ExecuteAsync(CancellationToken stopping)
    {
        if (!Supported) return;
        await Task.Yield();
        try
        {
            _phase = !Directory.Exists(_target) ? "idle" : await Verified(_target, stopping) ? "ready" : "integrity";
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { _phase = "storage"; }
        if (DirectoryPath != null) store.NotifyPending();
        while (!stopping.IsCancellationRequested)
        {
            await _wake.WaitAsync(stopping);
            using var cancel = CancellationTokenSource.CreateLinkedTokenSource(_request!.Token, stopping);
            string result;
            try { result = await Install(cancel.Token); }
            catch (OperationCanceledException) { result = cancel.IsCancellationRequested ? "cancelled" : "network"; }
            catch (Exception ex)
            {
                result = ex switch {
                    InvalidDataException => "integrity",
                    IOException or UnauthorizedAccessException => "storage",
                    _ => "network"
                };
                log.LogWarning("Harrier CUDA installation failed ({Type})", ex.GetType().Name);
            }
            lock (_gate)
            {
                _phase = result;
                _request.Dispose();
                _request = null;
            }
            if (result == "ready") store.NotifyPending();
        }
    }

    private async Task<string> Install(CancellationToken token)
    {
        var parent = Path.GetDirectoryName(_target)!;
        Directory.CreateDirectory(parent);
        if (Link(parent) || new DriveInfo(Path.GetPathRoot(parent)!).AvailableFreeSpace <
            Libraries.Sum(p => p.Bytes) + Packages.Max(p => p.Archive.Bytes) + 128_000_000) return "storage";
        var stage = Path.Combine(parent, ".cuda-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(stage);
        try
        {
            using var http = new HttpClient(new SocketsHttpHandler { UseCookies = false, ConnectTimeout = TimeSpan.FromSeconds(30) });
            long offset = 0;
            foreach (var package in Packages)
            {
                var spec = package.Archive;
                var zip = Path.Combine(stage, spec.Name);
                _phase = "downloading";
                using var response = await http.GetAsync(Release + spec.Name, HttpCompletionOption.ResponseHeadersRead, token);
                if (response.StatusCode != System.Net.HttpStatusCode.OK) return "network";
                await using var source = await response.Content.ReadAsStreamAsync(token);
                var code = await ModelMirror.StoreVerified(spec.Bytes, spec.Sha256, source, zip,
                    value => Interlocked.Exchange(ref _received, offset + value), token);
                if (code != 204) return code == 502 ? "network" : "integrity";
                offset += spec.Bytes;
                _phase = "verifying";
                using (var archive = ZipFile.OpenRead(zip))
                {
                    foreach (var dll in package.Files)
                    {
                        var entry = archive.GetEntry(dll.Name);
                        if (entry == null || entry.Length != dll.Bytes) return "integrity";
                        await using var input = entry.Open();
                        await using var output = new FileStream(Path.Combine(stage, dll.Name), FileMode.CreateNew, FileAccess.Write);
                        await input.CopyToAsync(output, token);
                    }
                }
                File.Delete(zip);
            }
            if (!await Verified(stage, token)) return "integrity";
            token.ThrowIfCancellationRequested();
            if (Directory.Exists(_target))
            {
                if (Link(_target)) return "storage";
                Directory.Move(_target, _target + ".invalid-" + Guid.NewGuid().ToString("N"));
            }
            Directory.Move(stage, _target);
            return "ready";
        }
        finally { if (Directory.Exists(stage)) Directory.Delete(stage, true); }
    }
}
