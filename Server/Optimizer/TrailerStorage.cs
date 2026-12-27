using System.Text.Json;

namespace Mediaflow.Optimizer;

public sealed record TrailerStorage(string? Frames = null, string? Copies = null);

public sealed partial class Store
{
    internal TrailerStorage Storage(TrailerStorage? settings = null)
    {
        using var c = Open();
        if (settings != null)
        {
            using var save = Command(c, "INSERT OR REPLACE INTO trailer_storage VALUES(1,$s)", null,
                ("s", JsonSerializer.Serialize(settings)));
            save.ExecuteNonQuery();
            return settings;
        }
        using var read = Command(c, "SELECT settings FROM trailer_storage WHERE id=1");
        return read.ExecuteScalar() is string json ? JsonSerializer.Deserialize<TrailerStorage>(json)! : new();
    }
}

public sealed partial class OptimizerService
{
    private const string StorageError = "Проверьте папку на сервере и права службы Jellyfin на чтение, создание и удаление файлов.";
    private string DefaultFrames => Path.Combine(store.WorkDirectory, "frames");

    internal object StorageStatus()
    {
        var settings = store.Storage();
        return new { settings.Frames, settings.Copies, defaultFrames = DefaultFrames,
            framePath = StoragePath(settings.Frames, true),
            copyPath = settings.Copies == null ? null : StoragePath(settings.Copies, false) };
    }

    private string StoragePath(string? root, bool frames) => root == null ? DefaultFrames :
        Path.Combine(root, "mediaflow-optimizer-" + Path.GetFileName(store.WorkDirectory), frames ? "frames" : "copies");

    private static string? StorageRoot(string? value)
    {
        if (string.IsNullOrWhiteSpace(value)) return null;
        value = value.Trim();
        if (value.Length > 1024 || !Path.IsPathFullyQualified(value) || value.Any(char.IsControl) ||
            value.Replace('\\','/').StartsWith("//", StringComparison.Ordinal) ||
            value.Split(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar).Any(p => p is "." or ".."))
            throw new TrailerError("Укажите полный локальный путь на сервере или точку подключения внутри контейнера.");
        var root = Path.TrimEndingDirectorySeparator(Path.GetFullPath(value));
        if (!UnderRoot(root, Path.GetPathRoot(root)!) || !Ready(root) ||
            !OperatingSystem.IsWindows() && new[] {"/dev","/sys","/proc"}.Any(p => UnderRoot(root, p, true)))
            throw new TrailerError("Выберите существующую папку без символических ссылок. Корень диска не подходит.");
        return root;
    }

    private static bool WithinLibrary(string folder, string location)
    {
        var root = Path.TrimEndingDirectorySeparator(Path.GetFullPath(location));
        var comparison = OperatingSystem.IsLinux() ? StringComparison.Ordinal : StringComparison.OrdinalIgnoreCase;
        return folder.Equals(root, comparison) || folder.StartsWith(
            Path.EndsInDirectorySeparator(root) ? root : root + Path.DirectorySeparatorChar, comparison);
    }

    // Only the settings endpoint accepts a server path. File names always come from the journal.
    private string StorageFolder(string? root, bool frames, bool create = false)
    {
        try
        {
            var parent = root == null ? store.WorkDirectory : StorageRoot(root)!;
            var folder = StoragePath(root, frames);
            if (frames && library.GetVirtualFolders().SelectMany(v => v.Locations ?? [])
                .Where(Path.IsPathFullyQualified).Any(p => WithinLibrary(folder, p)))
                throw new TrailerError("Для кадров выберите папку вне медиатек Jellyfin.");
            if (!Ready(parent)) throw new TrailerResourceError(StorageError);
            if (create || root == null)
            {
                foreach (var dir in new[] { Path.GetDirectoryName(folder)!, folder })
                {
                    if (!Directory.Exists(dir)) Directory.CreateDirectory(dir);
                    if (!Ready(dir)) throw new TrailerResourceError(StorageError);
                }
            }
            if (!Ready(folder)) throw new TrailerResourceError(StorageError);
            return folder;
        }
        catch (Exception ex) when (PathError(ex) || (!frames && ex is TrailerError)) { throw new TrailerResourceError(StorageError); }
    }

    private object SaveStorage(Scope scope, TrailerStorage value)
    {
        try
        {
            var settings = new TrailerStorage(StorageRoot(value.Frames), StorageRoot(value.Copies));
            Check(StorageFolder(settings.Frames, true, true));
            if (settings.Copies != null) Check(StorageFolder(settings.Copies, false, true));
            Validate(scope);
            store.Storage(settings);
            return StorageStatus();
        }
        catch (Exception ex) when (PathError(ex)) { throw new TrailerResourceError(StorageError); }

        static void Check(string directory)
        {
            var path = Path.Combine(directory, ".mfo-" + Guid.NewGuid().ToString("N") + ".check");
            using (var test = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None))
            {
                test.WriteByte(1);
                test.Flush(true);
            }
            File.Delete(path);
        }
    }

    private string PartPath(LocalTrailer file, TrailerJob job)
    {
        var beside = file.Side(job.Id, "part");
        return job.CopyDirectory == null ? beside :
            Path.Combine(StorageFolder(job.CopyDirectory, false), Path.GetFileName(beside));
    }

    private static async Task StageCopy(string source, string destination, CancellationToken token)
    {
        if (!Regular(source)) throw new TrailerError(Changed);
        await using var input = new FileStream(source, FileMode.Open, FileAccess.Read, FileShare.Read, 131072, true);
        if (input.Length is <= 0 or > MaxTrailer) throw new TrailerError(Changed);
        // FileMode.CreateNew is exclusive. Never remove an existing destination if creation fails.
        var stage = new FileStream(destination, FileMode.CreateNew, FileAccess.Write, FileShare.None, 131072, true);
        try
        {
            await using (stage)
            {
                await input.CopyToAsync(stage, 131072, token).ConfigureAwait(false);
                stage.Flush(true);
            }
        }
        catch
        {
            if (Exists(destination)) File.Delete(destination);
            throw;
        }
    }

    private void EncodingSpace(LocalTrailer file, string? copies)
    {
        if (copies == null) Space(file.Path, MaxTrailer + file.Size + Reserve);
        else
        {
            Space(StorageFolder(copies, false), MaxTrailer + Reserve);
            Space(file.Path, file.Size + Reserve);
        }
    }
}
