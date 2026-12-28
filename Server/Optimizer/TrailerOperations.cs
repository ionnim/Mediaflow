using System.Security.Cryptography;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Entities.Movies;
using Microsoft.Extensions.Logging;
using JUser = Jellyfin.Database.Implementations.Entities.User;

namespace Mediaflow.Optimizer;

public sealed partial class OptimizerService
{
    private CancellationTokenSource? operation;
    private (string Owner, string Id)? runningTrailer;
    private volatile int percent;
    private volatile string phase = "";
    private const long MB = 1000000;
    private const long MaxTrailer = 512 * MB;
    private const long Reserve = 256 * MB;
    private const string Changed = "Файл, список трейлеров или область проверки изменились. Повторите проверку.";
    private const string DuringPlayback = "Идёт просмотр. Дождитесь его окончания или включите «Кодировать при просмотре» для создания копии.";
    private const string PlaybackBlocked = "На сервере идёт просмотр. Это действие доступно после его окончания.";
    internal const string FileProblem = "Не удалось выполнить операцию. Проверьте доступ службы к папке, свободное место и блокировку файла.";

    private static string SmartKey(string inventory, TrailerProfile profile, int[] audio, int[] subtitles,
        string audioMode, bool copy) => Store.Hash(new { inventory, profile, audio, subtitles, audioMode, copy, policy = 1 });

    private sealed record LocalTrailer(string Path, string Format, string? Range, long Size, string Target, string InventoryId)
    {
        public string Side(string id, string kind) => System.IO.Path.Combine(System.IO.Path.GetDirectoryName(Path)!,
            ".mfo-" + Guid.ParseExact(id, "N").ToString("N") + "." + kind);
    }

    private readonly SemaphoreSlim filterGate = new(1, 1);
    private (string Path, long Stamp, MetricSupport Support)? filterCache;

    internal async Task<MetricSupport> AvailableMetrics(CancellationToken token)
    {
        if (Tools().Encoder is not { } exe) return new(false, false);
        await filterGate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            long stamp = File.GetLastWriteTimeUtc(exe).Ticks;
            if (filterCache is { } cached && cached.Path == exe && cached.Stamp == stamp)
                return cached.Support;
            var filters = await TrailerEncoding.FiltersAsync(exe, token).ConfigureAwait(false);
            filterCache = (exe, stamp, filters);
            return filters;
        }
        finally { filterGate.Release(); }
    }

    private async Task<MetricSupport> Checks(TrailerProfile profile, CancellationToken token)
    {
        if (profile.Metrics == "none") return new(false, false);
        var available = await AvailableMetrics(token).ConfigureAwait(false);
        return available.Select(profile.Metrics);
    }

    private (string Encoder, string Probe) RequiredTools()
    {
        var tools = Tools();
        if (tools.Encoder == null || tools.Probe == null)
            throw new TrailerResourceError("Нужны FFmpeg и ffprobe из конфигурации Jellyfin.");
        return (tools.Encoder, tools.Probe);
    }

    // Only the latest inventory can authorize a new operation. Later actions use the
    // stored Jellyfin IDs and path hash, so a rescan cannot strand a verified backup.
    private LocalTrailer ResolveTrailer(Scope scope, string subject, string item, string? expectedTarget = null)
    {
        var user = Validate(scope);
        if (!Guid.TryParse(subject, out var guid) || library.GetItemById(guid) is not Movie movie ||
            movie.Id.ToString("N") == item || string.IsNullOrEmpty(movie.Path))
            throw new TrailerError(Changed);
        var trailer = Trailers(movie, user).SingleOrDefault(t => t.Id.ToString("N") == item);
        if (trailer is not IHasMediaSources media || string.IsNullOrEmpty(trailer.Path) ||
            media.GetMediaSources(false) is not [var source] || source.Protocol.ToString() != "File" ||
            source.Path != trailer.Path || !Path.IsPathFullyQualified(source.Path))
            throw new TrailerError(Changed);
        var path = Path.GetFullPath(source.Path);
        var parent = Path.GetFullPath(movie.Path);
        var name = Path.GetFileNameWithoutExtension(path);
        var directory = Path.GetDirectoryName(parent)!;
        var direct = UnderRoot(path, directory) && Path.GetDirectoryName(path) == directory;
        var nested = UnderRoot(path, directory) && Path.GetDirectoryName(Path.GetDirectoryName(path)) == directory &&
            string.Equals(Path.GetFileName(Path.GetDirectoryName(path)), "trailers", StringComparison.OrdinalIgnoreCase);
        if (path.Equals(parent, StringComparison.OrdinalIgnoreCase) || !(nested || (direct &&
            (name.EndsWith("-trailer", StringComparison.OrdinalIgnoreCase) || name.Equals("trailer", StringComparison.OrdinalIgnoreCase)))))
            throw new TrailerError("Для замены нужен связанный ролик с суффиксом -trailer или файл из папки trailers рядом с фильмом.");
        var format = Path.GetExtension(path).ToLowerInvariant() switch
        {
            ".mp4" or ".m4v" => "mov", ".mkv" => "matroska",
            _ => throw new TrailerError("Сейчас можно оптимизировать MP4, M4V и MKV с сохранением расширения.")
        };
        var target = Store.Hash(OperatingSystem.IsWindows() ? path.ToUpperInvariant() : path);
        if (expectedTarget != null && target != expectedTarget) throw new TrailerError(Changed);
        foreach (var root in scope.Enabled)
        {
            var locations = Locations(root, scope.Selection);
            if (!InScope(movie, locations, user) ||
                locations.FirstOrDefault(l => UnderRoot(path, l.Path) && UnderRoot(parent, l.Path)) is not { } location)
                continue;
            if (!Regular(path) || !Regular(parent) || !File.Exists(path) || !File.Exists(parent))
                throw new TrailerError(Changed);
            var file = new FileInfo(path);
            if (file.Length is <= 0 or > MaxTrailer) throw new TrailerError("Размер трейлера должен быть до 512 МБ.");
            var asset = Describe(trailer, movie, root, source, "trailer", path, location.Root, file.Length, null);
            var probe = Tools().Probe;
            var stamp = SourceStamp(asset, file.LastWriteTimeUtc.Ticks, source,
                probe == null ? 0 : File.GetLastWriteTimeUtc(probe).Ticks, scope.Selection, null);
            return new(path, format, asset.Hdr, file.Length, target,
                Store.Hash(new { stamp, Category = "inventory", Message = "Локальный трейлер" }));
        }
        throw new TrailerError("Выберите медиатеку и папку этого трейлера, затем повторите действие.");
    }

    private static async Task<string> Digest(string path, CancellationToken token)
    {
        if (!Regular(path)) throw new TrailerError(Changed);
        await using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 131072,
            FileOptions.SequentialScan | FileOptions.Asynchronous);
        if (file.Length is <= 0 or > MaxTrailer) throw new TrailerError(Changed);
        return Convert.ToHexString(await SHA256.HashDataAsync(file, token).ConfigureAwait(false));
    }

    private static void Space(string path, long needed)
    {
        // On Linux the filesystem can be a bind mount below the data directory.
        var drive = DriveInfo.GetDrives().Where(d => UnderRoot(path, d.Name, true))
            .OrderByDescending(d => d.Name.Length).FirstOrDefault();
        if (drive == null || !drive.IsReady || drive.AvailableFreeSpace < needed)
            throw new TrailerResourceError($"На рабочем диске нужно не менее {(needed + MB - 1) / MB} МБ свободного места.");
    }

    internal object TrailerStatus(JUser user, int offset)
    {
        var scope = Current(user);
        var locations = scope.Enabled.SelectMany(l => Locations(l, scope.Selection)).ToArray();
        var rows = store.TrailerJobs(scope.Owner, offset:offset);
        var batches = store.Batches(scope.Owner);
        var allowed = rows.Select(j => j.Subject).Distinct().Where(id => Visible(id, user, locations)).ToHashSet();
        lock (gate)
        {
            var jobs = rows.Take(12).Where(j => allowed.Contains(j.Subject)).Select(j => JobStatus(j,
                runningTrailer?.Id == j.Id ? percent : 0, runningTrailer?.Id == j.Id ? phase : "")).ToArray();
            return new { jobs, more = rows.Count > 12, batches, revision = scope.Revision,
                profile = store.Defaults(), devices = TrailerEncoding.Devices(), playing = Playing(),
                smart = SmartPreset.Presets, minimumSavings = SmartPreset.MinSavings, attempts = SmartPreset.MaxAttempts,
                busy = operation != null || active != null };
        }
    }

    private static object JobStatus(TrailerJob j, int percent = 0, string phase = "") => new
    {
        j.Id, j.State, j.FileName, j.Title, j.Choice, j.Created, j.Size, j.ResultSize, j.Error, j.Score, j.Budget, j.Attempt,
        j.Review, j.ReducedLoad, separateStorage = j.CopyDirectory != null, reviewToken = j.ReviewToken(), finishToken = j.FinishToken(), percent, phase,
        backup = j.State is "applied" or "applying" or "restoring" or "finishing" ? ".mfo-" + j.Id + ".original" : null
    };

    internal void CancelTrailer(JUser admin, string id)
    {
        lock (gate)
        {
            if (runningTrailer != (Owner(admin), id) || operation == null)
                throw new TrailerError("Задание уже завершено.");
            operation.Cancel();
        }
    }

    // A single lease covers preparation, execution and synchronous file actions.
    // Hosted-service shutdown also waits for a swap already past its commit point.
    internal async Task<object> TrailerOperation(JUser admin, TrailerProfile? profile, bool save,
        TrailerRequest? request, bool start, TrailerAction? action, CancellationToken abort, TrailerStorage? storage = null)
    {
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        CancellationTokenSource cancel;
        lock (gate)
        {
            if (active != null || stopping || operation != null) throw new TrailerError("Дождитесь окончания текущей операции.");
            operation = cancel = new CancellationTokenSource();
            worker = done.Task;
        }
        bool background = false;
        try
        {
            using var linked = CancellationTokenSource.CreateLinkedTokenSource(cancel.Token, abort);
            var token = linked.Token;
            var scope = Current(admin);
            if (storage != null) return SaveStorage(scope, storage);
            if (action != null) return await ApplyAsync(scope, action, token).ConfigureAwait(false);
            if (profile != null && Playing()) throw new TrailerError(PlaybackBlocked);
            if (start && request?.AllowPlayback != true && Playing()) throw new TrailerError(DuringPlayback);
            var tools = RequiredTools();
            if (profile != null)
            {
                TrailerEncoding.Validate(profile);
                if (profile.Metrics != null) await Checks(profile, token).ConfigureAwait(false);
                await TrailerEncoding.TestAsync(tools.Encoder, profile, token).ConfigureAwait(false);
                Validate(scope);
                if (save) store.Defaults(profile);
                return new { profile, encoder = TrailerEncoding.Encoder(profile) };
            }
            if (request == null || string.IsNullOrEmpty(request.Id)) throw new TrailerError(Changed);
            var report = store.Last(scope.Owner, scope.Revision);
            var page = store.Page(scope.Owner, report.RunId, request.Id, true, false, 0, 1);
            if (page.Rows is not [var entry] || entry.Row.Kind != "trailer") throw new TrailerError(Changed);
            var file = ResolveTrailer(scope, entry.Subject, entry.Row.ItemId);
            if (file.InventoryId != request.Id) throw new TrailerError(Changed);
            if (store.Reserved(file.Target) || store.ReservedItems().Contains(entry.Row.ItemId))
                throw new TrailerError("Для этого трейлера уже есть задание или резервная копия.");
            using var probe = await AnalysisProbe.ReadAsync(tools.Probe, file.Path, token, true, file.Format).ConfigureAwait(false);
            var media = Analyzer.TrailerStreams(probe, file.Range);
            var choice = request.Choice ?? new TrailerChoice(store.Defaults(), media.Audio.Select(t => t.Index).ToArray(),
                media.Subtitles.Select(t => t.Index).ToArray(), "copy");
            // If a server changed hardware, still allow the editor to open and choose another device.
            if (request.Choice != null || start) TrailerEncoding.Validate(choice, media);
            string? smartKey = null;
            SavingsPlan? budget = null;
            string? skip = null;
            if (request.Choice != null && SmartPreset.Find(choice.Profile) != null)
            {
                if (!choice.CopyVideo && choice.Profile.Metrics != null)
                    await Checks(choice.Profile, token).ConfigureAwait(false);
                static int[] Positions(TrailerTrack[] list, int[] ids) =>
                    ids.Select(id => Array.FindIndex(list, t => t.Index == id)).ToArray();
                smartKey = SmartKey(file.InventoryId, choice.Profile, Positions(media.Audio, choice.Audio),
                    Positions(media.Subtitles, choice.Subtitles), choice.AudioMode, choice.CopyVideo);
                if (choice.CopyVideo && choice.Audio.Length == media.Audio.Length &&
                    choice.Subtitles.Length == media.Subtitles.Length && (choice.AudioMode == "copy" || media.Audio.Length == 0))
                    skip = "Кодек и дорожки уже подходят. Для повторного сжатия отключите копирование видео.";
                else
                {
                    budget = await TrailerEncoding.BudgetAsync(tools.Probe, file.Path, file.Format, file.Size, media, choice, token)
                        .ConfigureAwait(false);
                }
                if (skip != null && start) throw new TrailerError(skip);
            }
            var expected = TrailerEncoding.OutputFlags(media, choice, file.Format);
            var original = await Digest(file.Path, token).ConfigureAwait(false);
            var copies = store.Storage().Copies;
            var plan = Store.Hash(new { scope.Owner, scope.Revision, report.RunId, copies, file.InventoryId, original, choice, media, budget, request.AllowPlayback });
            var (width, height) = TrailerEncoding.Dimensions(media, choice);
            var needed = MaxTrailer + (copies == null ? file.Size : 0) + Reserve;
            if (!start)
            {
                Validate(scope);
                if (request.Choice != null && skip == null) EncodingSpace(file, copies);
                return new { media, choice, file.Size, width, height, needed, separateStorage = copies != null, plan, budget, skip, playing = Playing(), request.AllowPlayback,
                    audioDefault = expected.Audio != media.Audio, subtitleDefault = expected.Subtitles != media.Subtitles,
                    encoder = choice.CopyVideo ? "Без перекодирования" : TrailerEncoding.Encoder(choice.Profile), fileName = entry.Row.FileName };
            }
            if (request.Choice == null || request.Plan != plan) throw new TrailerError("Обновите предпросмотр перед запуском.");
            EncodingSpace(file, copies);
            if (!request.AllowPlayback && Playing()) throw new TrailerError(DuringPlayback);
            Validate(scope);
            token.ThrowIfCancellationRequested();
            var job = new TrailerJob(Guid.NewGuid().ToString("N"), scope.Owner, entry.Subject, entry.Row.ItemId,
                file.Target, entry.Row.FileName, entry.Row.Title, choice, DateTimeOffset.UtcNow, original, file.Size,
                SmartKey: smartKey, Budget: budget, ReducedLoad: request.AllowPlayback, CopyDirectory: copies);
            store.SaveTrailer(job);
            lock (gate)
            {
                runningTrailer = (job.Owner, job.Id);
                percent = 0;
                phase = "testing";
            }
            background = true;
            _ = Task.Run(async () =>
            {
                try { await EncodeAsync(scope, job, file, expected, cancel.Token).ConfigureAwait(false); }
                catch (Exception ex) { log.LogError("Trailer journal unavailable ({Type})", ex.GetType().Name); }
                finally { Release(); }
            });
            return new { job.Id };
        }
        finally { if (!background) Release(); }

        void Release()
        {
            lock (gate)
            {
                operation = null;
                runningTrailer = null;
                cancel.Dispose();
                done.TrySetResult();
            }
        }
    }

    private static bool Exists(string path)
    {
        try
        {
            if (!Regular(path) || !File.Exists(path)) throw new TrailerError(Changed);
            return true;
        }
        catch (FileNotFoundException) { return false; }
    }

    // A missing encoder or exhausted disk affects the rest of a batch as well.
    // Report that reason to the queue only after safely cleaning up this attempt.
    private async Task<string?> EncodeAsync(Scope scope, TrailerJob job, LocalTrailer file, TrailerMedia media, CancellationToken token)
    {
        string part = "";
        bool started = false, playback = false, testing = false;
        var preset = SmartPreset.Find(job.Choice.Profile);
        QualityScore? score = null;
        using var run = CancellationTokenSource.CreateLinkedTokenSource(token);
        var ct = run.Token;
        try
        {
            part = PartPath(file, job);
            var tools = RequiredTools();
            if (!job.ReducedLoad && Playing()) throw new TrailerError(DuringPlayback);
            if (ResolveTrailer(scope, job.Subject, job.Item, job.Target).InventoryId != file.InventoryId ||
                Exists(part) || Exists(file.Side(job.Id, "original"))) throw new TrailerError(Changed);
            phase = "encoding";
            started = true;
            var work = EncodeAndCheck();
            try
            {
                while (!work.IsCompleted)
                {
                    if (await Task.WhenAny(work, Task.Delay(1500)).ConfigureAwait(false) == work) break;
                    if (!job.ReducedLoad && Playing()) { playback = true; run.Cancel(); break; }
                    Validate(scope);
                    Space(part, Reserve);
                }
            }
            finally
            {
                if (!work.IsCompleted) run.Cancel();
                try { await work.ConfigureAwait(false); }
                catch (OperationCanceledException) when (!token.IsCancellationRequested && !playback) { }
            }
            ct.ThrowIfCancellationRequested();
            var current = ResolveTrailer(scope, job.Subject, job.Item, job.Target);
            if (current.InventoryId != file.InventoryId || await Digest(file.Path, ct).ConfigureAwait(false) != job.Original)
                throw new TrailerError(Changed);
            var result = await work.ConfigureAwait(false);
            if (await Digest(part, ct).ConfigureAwait(false) != result) throw new TrailerError(Changed);
            var size = new FileInfo(part).Length;
            var review = preset?.Assess(job.Budget, job.Attempt, score, job.Size, size, job.Choice.Profile.Metrics);
            lock (gate)
            {
                ct.ThrowIfCancellationRequested();
                store.SaveTrailer(job with { State = review == null ? "ready" : "review", Review = review,
                    Result = result, ResultSize = size, Score = score });
            }
            return null;

            async Task<string> EncodeAndCheck()
            {
                if (preset != null) return await Optimize(preset).ConfigureAwait(false);
                if (!job.Choice.CopyVideo) await Test(job.Choice.Profile).ConfigureAwait(false);
                for (int attempt = 1; ; attempt++)
                {
                    var fingerprint = await Attempt(job.Choice, attempt).ConfigureAwait(false);
                    if (job.Choice.Profile.Quality != "visual" || job.Choice.CopyVideo) return fingerprint;
                    score = await Compare(attempt, new(true, false)).ConfigureAwait(false);
                    if (score.Passed) return fingerprint;
                    if (attempt == 2) throw new TrailerError("После двух попыток качество ниже порога. Сохранён исходный ролик.");
                    await ClearAttempt(fingerprint).ConfigureAwait(false);
                }
            }

            async Task Test(TrailerProfile profile)
            {
                phase = "testing";
                testing = true;
                await TrailerEncoding.TestAsync(tools.Encoder, profile, ct, job.ReducedLoad).ConfigureAwait(false);
                testing = false;
            }

            async Task ClearAttempt(string fingerprint)
            {
                if (await Digest(part, ct).ConfigureAwait(false) != fingerprint ||
                    await Digest(file.Path, ct).ConfigureAwait(false) != job.Original) throw new TrailerError(Changed);
                ResolveTrailer(scope, job.Subject, job.Item, job.Target);
                ct.ThrowIfCancellationRequested();
                File.Delete(part);
                EncodingSpace(file, job.CopyDirectory);
            }

            Task<QualityScore> Compare(int attempt, MetricSupport checks)
            {
                phase = "comparing";
                percent = 0;
                return TrailerEncoding.CompareAsync(tools.Encoder, file.Path, part, file.Format, media.Frames,
                    attempt, value => percent = value, ct, checks.Vmaf, job.ReducedLoad, checks.Ssim);
            }

            async Task<string> Optimize(SmartPreset policy)
            {
                phase = "measuring";
                var budget = job.Budget ?? await TrailerEncoding.BudgetAsync(tools.Probe, file.Path, file.Format, file.Size,
                    media, job.Choice, ct).ConfigureAwait(false);
                job = job with { Budget = budget };
                var selected = job.Choice.Profile;
                if (budget.TryCopy)
                {
                    var streamCopy = job.Choice with { CopyVideo = true, Profile = selected with { Codec = media.Codec } };
                    job = job with { Attempt = new(0, media.Codec, "", true, budget.SourceVideoRate) };
                    store.SaveTrailer(job);
                    var remux = await Attempt(streamCopy, 1).ConfigureAwait(false);
                    if (budget.CopyOnly || budget.Fits(new FileInfo(part).Length)) return remux;
                    await ClearAttempt(remux).ConfigureAwait(false);
                }
                // On heavily compressed clips, retained audio alone can exceed the
                // budget. Make one constant-quality candidate in the requested codec.
                int rate = budget.VideoRate < 16000 ? 0 : budget.VideoRate;
                var checks = await Checks(selected, ct).ConfigureAwait(false);
                bool fallback = selected.CpuFallback && selected.Device != "cpu" && selected.Codec == "hevc";
                var profile = selected;
                await Test(profile).ConfigureAwait(false);
                for (int number = 1; number <= SmartPreset.MaxAttempts; number++)
                {
                    ct.ThrowIfCancellationRequested();
                    score = null;
                    job = job with { Attempt = new(number, profile.Codec, profile.Device, false, rate) };
                    store.SaveTrailer(job);
                    var hash = await Attempt(job.Choice with { Profile = profile, CopyVideo = false }, number, rate).ConfigureAwait(false);
                    long bytes = new FileInfo(part).Length;
                    // Without a quality signal never chase a smaller file through unmeasured retries.
                    // Attempt already performed the full stream, frame-count and decode checks.
                    if (!checks.Ssim && !checks.Vmaf) return hash;
                    score = await Compare(number, checks).ConfigureAwait(false);
                    bool good = policy.Accept(score);
                    if (rate == 0 || (good && budget.Fits(bytes))) return hash;
                    int next = budget.NextRate(rate, bytes, good);
                    bool cpu = fallback && profile.Device != "cpu" && (next == 0 || number + 1 == SmartPreset.MaxAttempts);
                    if (number == SmartPreset.MaxAttempts || (!cpu && next == 0)) return hash;
                    await ClearAttempt(hash).ConfigureAwait(false);
                    if (cpu)
                    {
                        profile = selected with { Device = "cpu" };
                        await Test(profile).ConfigureAwait(false);
                    }
                    rate = next == 0 ? budget.VideoRate : next;
                }
                throw new InvalidOperationException();
            }

            async Task<string> Attempt(TrailerChoice choice, int attempt, int rate = 0)
            {
                percent = 0;
                phase = choice.CopyVideo ? "copying" : attempt == 1 ? "encoding" : "retry";
                await TrailerEncoding.EncodeAsync(tools.Encoder, file.Path, part, file.Format, media, choice, MaxTrailer,
                    seconds => percent = Math.Clamp((int)(seconds * 100 / media.Seconds), 0, 99), ct, attempt, rate, job.ReducedLoad).ConfigureAwait(false);
                phase = "verifying";
                if (!Regular(part) || new FileInfo(part).Length is <= 0 or >= MaxTrailer)
                    throw new TrailerError("Размер результата вне допустимых пределов.");
                var fingerprint = await Digest(part, ct).ConfigureAwait(false);
                using var output = await AnalysisProbe.ReadAsync(tools.Probe, part, ct, true, file.Format).ConfigureAwait(false);
                TrailerEncoding.Verify(media, Analyzer.TrailerStreams(output, null), choice);
                await TrailerEncoding.DecodeAsync(tools.Encoder, part, file.Format, ct, job.ReducedLoad).ConfigureAwait(false);
                return fingerprint;
            }
        }
        catch (Exception ex)
        {
            var message = playback ? DuringPlayback : token.IsCancellationRequested ? "Создание копии отменено."
                : ex is TrailerError known ? known.Message : FileProblem;
            log.LogInformation("Trailer preparation stopped ({Type})", ex.GetType().Name);
            var state = token.IsCancellationRequested ? "cancelled" :
                ex is TrailerSkipped && !playback ? "skipped" : "failed";
            try
            {
                if (started && Exists(part))
                {
                    ResolveTrailer(scope, job.Subject, job.Item, job.Target);
                    File.Delete(part);
                }
            }
            catch (Exception) { state = "interrupted"; }
            store.SaveTrailer(job with { State = state, Error = message, Score = score });
            return state == "failed" && (testing || ex is TrailerResourceError) ? message : null;
        }
    }

    private async Task<object> ApplyAsync(Scope scope, TrailerAction action, CancellationToken token)
    {
        var job = store.TrailerJobs(scope.Owner, action.Id).SingleOrDefault()
            ?? throw new TrailerError("Задание недоступно.");
        var file = ResolveTrailer(scope, job.Subject, job.Item, job.Target);
        var external = job.CopyDirectory != null;
        var part = job.State is "applied" or "restoring" or "finishing" ? "" : PartPath(file, job);
        var backup = file.Side(job.Id, "original");
        var stage = file.Side(job.Id, "stage");
        object Finish(string state)
        {
            bool pending = state is "ready" or "review";
            bool cleaned = pending || RemoveFrames(job.Comparison);
            store.SaveTrailer(job with { State = state, Comparison = cleaned && !pending ? null : job.Comparison });
            return new { state, cleanupWarning = !cleaned };
        }
        async Task Require(string path, string? hash)
        {
            if (hash == null || !Exists(path) || await Digest(path, token).ConfigureAwait(false) != hash)
                throw new TrailerError("Содержимое файла изменилось. Операция остановлена, проверьте файлы в папке трейлера.");
        }

        if (action.Action == "compare" && job.State is "ready" or "review")
        {
            await Require(file.Path, job.Original).ConfigureAwait(false);
            await Require(part, job.Result).ConfigureAwait(false);
            return await PrepareComparison(scope, file, part, job, token).ConfigureAwait(false);
        }
        if (action.Action == "discard" && job.State is "ready" or "review" or "interrupted")
        {
            if (Exists(backup)) throw new TrailerError(Changed);
            if (Exists(part))
            {
                if (job.State is "ready" or "review") await Require(part, job.Result).ConfigureAwait(false);
                Validate(scope);
                File.Delete(part);
            }
            return Finish("discarded");
        }
        if (action.Action == "finish" && job.State == "applied")
        {
            if (job.FinishToken() is not { } confirmation || action.Confirmation != confirmation)
                throw new TrailerError("Подтвердите удаление в карточке этой резервной копии.");
            await Require(backup, job.Original).ConfigureAwait(false);
            await Require(file.Path, job.Result).ConfigureAwait(false);
            ResolveTrailer(scope, job.Subject, job.Item, job.Target);
            if (Playing()) throw new TrailerError(PlaybackBlocked);
            token.ThrowIfCancellationRequested();
            store.SaveTrailer(job with { State = "finishing" });
            File.Delete(backup);
            return Finish("finished");
        }
        if (action.Action == "recover" && job.State is "applying" or "restoring" or "finishing")
        {
            // Recover only known hash pairs. A restart can never implicitly approve a replacement.
            var hash = await Digest(file.Path, token).ConfigureAwait(false);
            if (hash == job.Result && (job.State != "applying" || external || !Exists(part)))
            {
                if (job.State == "finishing" && !Exists(backup)) return Finish("finished");
                await Require(backup, job.Original).ConfigureAwait(false);
                if (external && job.State == "applying" && Exists(part))
                {
                    await Require(part, job.Result).ConfigureAwait(false);
                    File.Delete(part);
                }
                return Finish("applied");
            }
            if (hash != job.Original) throw new TrailerError(Changed);
            if (job.State == "restoring" && !Exists(backup)) return Finish("restored");
            await Require(part, job.Result).ConfigureAwait(false);
            if (external && Exists(stage))
            {
                await Require(stage, job.Result).ConfigureAwait(false);
                File.Delete(stage);
            }
            if (Exists(backup))
            {
                await Require(backup, job.Original).ConfigureAwait(false);
                // Only an identical, redundant copy made before the swap may be removed.
                await Require(file.Path, job.Original).ConfigureAwait(false);
                File.Delete(backup);
            }
            return Finish(job.Review == null ? "ready" : "review");
        }

        bool restoring = action.Action == "restore" && job.State == "applied";
        bool manual = action.Action == "replaceAnyway" && job.State == "review";
        if (manual && (job.ReviewToken() is not { } expected || action.Confirmation != expected))
            throw new TrailerError("Подтвердите замену именно этой копией в карточке трейлера.");
        if (!restoring && !manual && !(action.Action == "replace" && job.State == "ready"))
            throw new TrailerError("Состояние задания изменилось. Обновите список.");
        if (Playing()) throw new TrailerError(PlaybackBlocked);
        var incoming = restoring ? backup : part;
        var currentHash = restoring ? job.Result : job.Original;
        var incomingHash = restoring ? job.Original : job.Result;
        await Require(file.Path, currentHash).ConfigureAwait(false);
        await Require(incoming, incomingHash).ConfigureAwait(false);
        if (!restoring)
        {
            var size = new FileInfo(incoming).Length;
            var review = SmartPreset.Find(job.Choice.Profile)?.Assess(job.Budget, job.Attempt, job.Score, job.Size, size, job.Choice.Profile.Metrics);
            if (file.Size != job.Size || job.ResultSize != size || review != job.Review || manual != (review != null))
                throw new TrailerError("Результаты проверки изменились. Замена остановлена.");
            if (Exists(backup)) throw new TrailerError("Файл резервной копии уже существует.");
            if (external && Exists(stage)) throw new TrailerError(Changed);
            Space(file.Path, job.Size + (external ? size : 0) + Reserve);
        }
        if (new FileInfo(file.Path).IsReadOnly) throw new TrailerError("Трейлер доступен только для чтения.");
        ResolveTrailer(scope, job.Subject, job.Item, job.Target);
        token.ThrowIfCancellationRequested();
        store.SaveTrailer(job with { State = restoring ? "restoring" : "applying" });
        if (!restoring)
        {
            // A custom work directory may live on a different volume. Only stage after approval.
            if (external)
            {
                await StageCopy(part, stage, token).ConfigureAwait(false);
                incoming = stage;
                await Require(incoming, incomingHash).ConfigureAwait(false);
            }
            // Same directory, exclusive creation, no replacement of a pre-existing backup.
            File.Copy(file.Path, backup, false);
            await Require(backup, job.Original).ConfigureAwait(false);
            if (!OperatingSystem.IsWindows())
                File.SetUnixFileMode(incoming, File.GetUnixFileMode(file.Path) & (UnixFileMode)0x1ff);
        }
        await Require(incoming, incomingHash).ConfigureAwait(false);
        await Require(file.Path, currentHash).ConfigureAwait(false);
        ResolveTrailer(scope, job.Subject, job.Item, job.Target);
        if (Playing()) throw new TrailerError(PlaybackBlocked);
        token.ThrowIfCancellationRequested();
        // No delete-then-move fallback. After the atomic swap, finish the journal even if the client disconnected.
        File.Replace(incoming, file.Path, null);
        if (await Digest(file.Path, CancellationToken.None).ConfigureAwait(false) != incomingHash)
            throw new TrailerError("Проверьте файл трейлера и резервную копию перед продолжением.");
        if (external && !restoring)
        {
            // Keep the journal recoverable if cleanup is interrupted after the swap.
            if (await Digest(part, CancellationToken.None).ConfigureAwait(false) != job.Result) throw new TrailerError(Changed);
            File.Delete(part);
        }
        return Finish(restoring ? "restored" : "applied");
    }
}
