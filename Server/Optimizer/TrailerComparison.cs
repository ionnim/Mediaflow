using System.Security.Cryptography;
using JUser = Jellyfin.Database.Implementations.Entities.User;

namespace Mediaflow.Optimizer;

internal sealed record FrameSet(string Key, string? Root, int Width, int Height, int OutputWidth, int OutputHeight,
    int Total, int[] Positions, string[] Hashes)
{
    internal string Folder => "pair-" + Guid.ParseExact(Key, "N").ToString("N");
    internal string Name(int i) => (i < Positions.Length ? "before-" : "after-") + (1 + i % Positions.Length) + ".png";
    internal bool Complete => Hashes.Length == 2 * Positions.Length;
    internal object View() => new { Key, Width, Height, OutputWidth, OutputHeight, Total, Positions };
}

internal static partial class TrailerEncoding
{
    internal static Task CaptureAsync(string exe, string input, string format, string folder, int[] positions,
        bool after, CancellationToken token)
    {
        var args = Base(null, progress:false, reducedLoad:true);
        Input(args, input, format);
        // Select presentation-order frame numbers, never separate nearest keyframes or approximate seeks.
        var select = string.Join("+", positions.Select(n => $"eq(n\\,{n})"));
        args.AddRange(["-map","0:v:0","-an","-sn","-map_metadata","-1","-vf","select=" + select + ",format=rgb24",
            "-fps_mode","passthrough","-frames:v",positions.Length.ToString(),"-c:v","png","-threads:v","1",
            "-compression_level","3","-f","image2", after ? "after-%d.png" : "before-%d.png"]);
        return RunAsync(exe, args, 240, null, token, "FFmpeg не смог извлечь кадры для сравнения.", workDirectory:folder);
    }
}

public sealed partial class OptimizerService
{
    private const int FrameLimit = 56_000_000; // RGB24 at 4096 x 4096 plus PNG overhead.
    private const string FrameError = "Кадры недоступны. Откройте сравнение заново.";

    private static async Task<string> FrameHash(string path, CancellationToken token)
    {
        if (!Regular(path) || new FileInfo(path).Length is <= 8 or > FrameLimit) throw new TrailerError(FrameError);
        return await Digest(path, token).ConfigureAwait(false);
    }

    private bool RemoveFrames(FrameSet? set)
    {
        if (set == null) return true;
        try
        {
            var folder = Path.Combine(StoragePath(set.Root, true), set.Folder);
            if (!Regular(folder)) return false;
            for (int i = 0; i < set.Positions.Length * 2; i++)
            {
                var image = Path.Combine(folder, set.Name(i));
                if (Exists(image)) File.Delete(image);
            }
            // Never recurse into an administrator-selected directory or delete unrecognised files.
            Directory.Delete(folder, false);
            return true;
        }
        catch (DirectoryNotFoundException) { return true; }
        catch (Exception ex) when (PathError(ex) || ex is TrailerError) { return false; }
    }

    private async Task<object> PrepareComparison(Scope scope, LocalTrailer file, string part, TrailerJob job, CancellationToken token)
    {
        var root = store.Storage().Frames;
        var parent = StorageFolder(root, true);
        if (job.Comparison is { } old)
        {
            if (old.Complete && old.Root == root)
            {
                try
                {
                    bool ok = true;
                    for (int i = 0; i < old.Hashes.Length && ok; ++i)
                        ok = await FrameHash(Path.Combine(parent, old.Folder, old.Name(i)), token).ConfigureAwait(false) == old.Hashes[i];
                    if (ok) { Validate(scope); return old.View(); }
                }
                catch (Exception e) when (PathError(e) || e is TrailerError) { }
            }
            if (!RemoveFrames(old)) throw new TrailerError("Не удалось очистить предыдущие кадры. Проверьте прежнюю папку.");
        }

        var tools = RequiredTools();
        using var probe = await AnalysisProbe.ReadAsync(tools.Probe, file.Path, token, true, file.Format).ConfigureAwait(false);
        var media = Analyzer.TrailerStreams(probe, file.Range);
        var (width, height) = TrailerEncoding.Dimensions(media, job.Choice);
        var positions = Enumerable.Range(0, 5).Select(i => (2 * i + 1) * media.Frames / 10).Distinct().ToArray();
        var set = new FrameSet(Guid.NewGuid().ToString("N"), root, media.Width, media.Height, width, height, media.Frames, positions, []);
        Space(parent, Reserve + positions.Length * (4L * (media.Width * media.Height + width * height) + 65536));
        var folder = Path.Combine(parent, set.Folder);
        if (Path.Exists(folder)) throw new TrailerError(FrameError);
        store.SaveTrailer(job with { Comparison = set }); // A restart leaves a known, incomplete set for cleanup.
        try
        {
            Directory.CreateDirectory(folder);
            if (!Ready(folder)) throw new TrailerError(FrameError);
            await TrailerEncoding.CaptureAsync(tools.Encoder, file.Path, file.Format, folder, positions, false, token).ConfigureAwait(false);
            if (!Ready(folder)) throw new TrailerError(FrameError);
            Validate(scope);
            await TrailerEncoding.CaptureAsync(tools.Encoder, part, file.Format, folder, positions, true, token).ConfigureAwait(false);
            var hashes = new string[2 * positions.Length];
            for (int i = 0; i < hashes.Length; i++)
                hashes[i] = await FrameHash(Path.Combine(folder, set.Name(i)), token).ConfigureAwait(false);
            if (await Digest(file.Path, token).ConfigureAwait(false) != job.Original ||
                await Digest(part, token).ConfigureAwait(false) != job.Result) throw new TrailerError(Changed);
            ResolveTrailer(scope, job.Subject, job.Item, job.Target);
            set = set with { Hashes = hashes };
            store.SaveTrailer(job with { Comparison = set });
            return set.View();
        }
        catch
        {
            if (RemoveFrames(set)) store.SaveTrailer(job with { Comparison = null });
            throw;
        }
    }

    internal async Task<byte[]> ComparisonFrame(JUser admin, string id, string key, int index, bool after, CancellationToken token)
    {
        var scope = Current(admin);
        var job = store.TrailerJobs(scope.Owner, id).SingleOrDefault();
        if (job is not { State: "ready" or "review", Comparison: { Complete: true } set } ||
            key != set.Key || index < 0 || index >= set.Positions.Length) throw new TrailerError(FrameError);
        ResolveTrailer(scope, job.Subject, job.Item, job.Target);
        int i = index + (after ? set.Positions.Length : 0);
        var folder = Path.Combine(StorageFolder(set.Root, true), set.Folder);
        var path = Path.Combine(folder, set.Name(i));
        if (!Regular(path)) throw new TrailerError(FrameError);
        await using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 65536, true);
        if (stream.Length is <= 8 or > FrameLimit) throw new TrailerError(FrameError);
        var image = new byte[(int)stream.Length];
        await stream.ReadExactlyAsync(image, token).ConfigureAwait(false);
        if (Convert.ToHexString(SHA256.HashData(image)) != set.Hashes[i] ||
            !image.AsSpan(0,8).SequenceEqual(new byte[] { 137,80,78,71,13,10,26,10 })) throw new TrailerError(FrameError);
        Validate(scope);
        return image;
    }
}
