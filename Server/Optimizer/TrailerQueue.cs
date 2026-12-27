using Microsoft.Extensions.Logging;
using JUser = Jellyfin.Database.Implementations.Entities.User;

namespace Mediaflow.Optimizer;

public sealed partial class OptimizerService
{
    private readonly CancellationTokenSource queueStop = new();
    private readonly SemaphoreSlim queueWake = new(1, 1);
    private Task queueWorker = Task.CompletedTask;
    private QueueWork? processing;

    private static string Tracks(string? codec, TrackInfo[] audio, TrackInfo[] subtitles) =>
        Store.Hash(new { codec, audio, subtitles });

    internal object PlanBatch(JUser user, BatchRequest request, int offset, bool enqueue, CancellationToken token)
    {
        if (request.Ids == null || request.Ids.Any(id => id is not { Length: 64 } || !id.All(char.IsAsciiHexDigit))
            || request.Ids.Distinct().Count() != request.Ids.Length || (!request.All && request.Ids.Length == 0)
            || request.Dubbing is not (null or "present" or "later" or "absent" or "unknown" or "original")
            || offset < 0 || !Guid.TryParseExact(request.RunId, "N", out _))
            throw new TrailerError("Проверьте выбор трейлеров и фильтр.");
        var rules = TrailerSelection.Normalize(request.Rules);
        var scope = Current(user);
        var snapshot = store.Last(scope.Owner, scope.Revision);
        if (request.RunId != snapshot.RunId) throw new TrailerError(Changed);
        var locations = scope.Enabled.SelectMany(l => Locations(l, scope.Selection)).ToArray();
        var reserved = store.ReservedItems();
        var preset = SmartPreset.Find(rules.Profile);
        var previous = preset == null ? [] : store.SkippedPlans(scope.Owner);
        var selected = request.Ids.ToHashSet();
        // In 'all' mode the client submits only the excluded IDs. Filtering runs
        // over the complete committed inventory, independent of dashboard paging.
        var report = store.Page(scope.Owner, snapshot.RunId, null, true, false, 0, int.MaxValue, null, request.Dubbing, true);
        var copies = store.Storage().Copies;
        var clips = new List<QueuedClip>();
        var visible = new Dictionary<string, bool>();
        var preview = new List<object>();
        int total = 0;
        var reasons = new Dictionary<string, int>();
        var decisions = new List<(string Id, string Reason)>();
        foreach (var (subject, row) in report.Rows)
        {
            token.ThrowIfCancellationRequested();
            if (request.All == selected.Remove(row.Id)) continue;
            if (!visible.TryGetValue(subject, out var ok))
                visible[subject] = ok = Visible(subject, user, locations);
            if (!ok) continue;
            var audio = row.Media?.Audio ?? [];
            var subs = row.Media?.Subtitles ?? [];
            var plan = TrailerSelection.Choose(rules, audio, subs, row.VideoCodec);
            string? skip = row switch
            {
                _ when !reserved.Add(row.ItemId) => "Уже в очереди, есть готовая копия или резерв.",
                _ when Path.GetExtension(row.FileName).ToLowerInvariant() is not (".mkv" or ".mp4" or ".m4v") => "Контейнер не поддерживается.",
                { Media.Audio: null } or { Media.Subtitles: null } or { Media: null } => "Нет данных о потоках. Повторите проверку.",
                { Media.Hdr: not null } => "HDR или расширенный цветовой охват.",
                { SizeBytes: null or <= 0 or > MaxTrailer } or { Media.DurationSeconds: > 600 } => "Больше 10 минут или размер вне допустимого диапазона.",
                _ when preset != null && previous.Contains(SmartKey(row.Id, rules.Profile, plan.Audio, plan.Subtitles,
                    rules.AudioMode, plan.CopyVideo)) => SmartPreset.Known,
                _ => plan.Skip
            };
            decisions.Add((row.Id,skip ?? ""));
            if (skip == null)
                clips.Add(new(Guid.NewGuid().ToString("N"), subject, row.ItemId, row.Id, row.FileName, row.Title,
                    Tracks(row.VideoCodec, audio, subs), copies));
            else reasons[skip] = reasons.GetValueOrDefault(skip) + 1;
            if (total++ < offset || preview.Count >= 20) continue;
            static object[] Pick(TrackInfo[] tracks, int[] positions) => positions.Select(i => (object)new
                { number = i + 1, tracks[i].Language, tracks[i].Codec, tracks[i].Flags, tracks[i].Channels }).ToArray();
            preview.Add(new { row.Title, row.FileName, row.Id, row.SizeBytes, skip, plan.CopyVideo,
                audio = Pick(audio, plan.Audio), subtitles = Pick(subs, plan.Subtitles),
                audioCount = audio.Length, subtitleCount = subs.Length });
        }
        if (selected.Count != 0 || (!request.All && total != request.Ids.Length)) throw new TrailerError(Changed);
        var key = Store.Hash(new { scope.Owner, scope.Revision, request.RunId, rules, copies,
            decisions = decisions.Select(d => new { d.Id, d.Reason }) });
        if (!enqueue) return new { total, eligible = clips.Count, reasons, plan = key, separateStorage = copies != null, rows = preview };
        if (clips.Count == 0 || key != request.Plan) throw new TrailerError("Обновите предпросмотр очереди.");
        lock (gate)
        {
            if (stopping || active != null || (operation != null && processing == null))
                throw new TrailerError("Дождитесь завершения текущей операции.");
            Validate(scope);
            if (store.Storage().Copies != copies || store.Last(scope.Owner, scope.Revision).RunId != snapshot.RunId ||
                store.ReservedItems().Overlaps(clips.Select(c => c.Item))) throw new TrailerError(Changed);
            var id = store.Enqueue(scope.Owner, scope.Revision, rules, clips, token);
            if (queueWake.CurrentCount == 0) queueWake.Release();
            return new { id, count = clips.Count };
        }
    }

    internal object QueuePage(JUser user, string batch, int offset, bool reviewOnly)
    {
        var scope = Current(user);
        var locations = scope.Enabled.SelectMany(l => Locations(l, scope.Selection)).ToArray();
        var rows = store.QueuePage(scope.Owner, batch, offset, reviewOnly)
            .Where(x => Visible(x.Clip.Subject, user, locations))
            .Select(x => new { x.Clip.Id, x.Clip.Title, x.Clip.FileName, x.State, x.Note,
                job = x.Job is { State: "review" or "ready" } job ? JobStatus(job) : null }).ToArray();
        return new { rows };
    }

    internal object ControlQueue(JUser user, QueueAction action)
    {
        if (!Guid.TryParseExact(action.Id, "N", out _)) throw new TrailerError("Очередь недоступна.");
        lock (gate)
        {
            var scope = Current(user);
            bool changed = store.ChangeQueue(scope.Owner, action, scope.Revision);
            if (action.Action is "cancel" or "skip" && processing is { } current && current.Owner == scope.Owner &&
                (action.Action == "cancel" ? current.Batch : current.Clip.Id) == action.Id)
            {
                operation?.Cancel();
                changed = true;
            }
            if (!changed) throw new TrailerError("Состояние изменилось. Для продолжения верните исходный выбор медиатек и папок.");
            if (queueWake.CurrentCount == 0) queueWake.Release();
            return new { updated = true };
        }
    }

    private async Task ProcessQueue()
    {
        var token = queueStop.Token;
        while (!token.IsCancellationRequested)
        {
            try
            {
                await queueWake.WaitAsync(token).ConfigureAwait(false);
                while (!token.IsCancellationRequested)
                {
                    QueueWork? work = null;
                    CancellationTokenSource? cancel = null;
                    lock (gate)
                    {
                        if (stopping) return;
                        if (active == null && operation == null)
                        {
                            bool playing = Playing();
                            work = store.Claim(playing);
                            if (work == null && !playing) break;
                            if (work != null)
                            {
                                operation = cancel = new CancellationTokenSource();
                                processing = work;
                                runningTrailer = (work.Owner,work.Clip.Id);
                                phase = "preparing";
                                percent = 0;
                            }
                        }
                    }
                    if (work != null)
                    {
                        try { await RunClip(work, cancel!.Token).ConfigureAwait(false); }
                        finally
                        {
                            lock (gate)
                            {
                                runningTrailer = null;
                                processing = null;
                                operation = null;
                                cancel!.Dispose();
                            }
                        }
                    }
                    await Task.Delay(work == null || work.Rules.AllowPlayback ? 2500 : 800, token).ConfigureAwait(false);
                }
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { break; }
            catch (Exception ex)
            {
                log.LogWarning("Optimizer queue temporarily unavailable ({Type})", ex.GetType().Name);
                try { await Task.Delay(5000, token).ConfigureAwait(false); }
                catch (OperationCanceledException) { break; }
                lock (gate) { if (queueWake.CurrentCount == 0) queueWake.Release(); }
            }
        }
    }

    private async Task RunClip(QueueWork work, CancellationToken token)
    {
        var clip = work.Clip;
        string state = "failed";
        string? note = null, pause = null;
        try
        {
            token.ThrowIfCancellationRequested();
            var admin = Admin(users, Guid.Parse(work.Owner));
            if (admin == null || Current(admin) is not { } scope || scope.Revision != work.Scope)
            {
                state = "waiting";
                pause = "Изменились права или выбор медиатек. Верните исходные настройки проверки.";
                return;
            }
            var file = ResolveTrailer(scope, clip.Subject, clip.Item);
            if (file.InventoryId != clip.InventoryId || store.Reserved(file.Target)) throw new TrailerError(Changed);
            EncodingSpace(file, clip.CopyDirectory);
            var tools = RequiredTools();
            using var probe = await AnalysisProbe.ReadAsync(tools.Probe, file.Path, token, true, file.Format).ConfigureAwait(false);
            var media = Analyzer.TrailerStreams(probe, file.Range);
            var audio = media.Audio.Select(t => t.Info).ToArray();
            var subs = media.Subtitles.Select(t => t.Info).ToArray();
            if (Tracks(media.Codec, audio, subs) != clip.TrackHash) throw new TrailerError(Changed);
            var selection = TrailerSelection.Choose(work.Rules, audio, subs, media.Codec);
            if (selection.Skip != null) throw new TrailerError(selection.Skip);
            var choice = new TrailerChoice(work.Rules.Profile, selection.Audio.Select(i => media.Audio[i].Index).ToArray(),
                selection.Subtitles.Select(i => media.Subtitles[i].Index).ToArray(), work.Rules.AudioMode, selection.CopyVideo);
            TrailerEncoding.Validate(choice, media);
            var hash = await Digest(file.Path, token).ConfigureAwait(false);
            if (!work.Rules.AllowPlayback && Playing()) { state = "waiting"; return; }
            token.ThrowIfCancellationRequested();
            var key = SmartPreset.Find(choice.Profile) == null ? null :
                SmartKey(file.InventoryId, choice.Profile, selection.Audio, selection.Subtitles, choice.AudioMode, choice.CopyVideo);
            var job = new TrailerJob(clip.Id, work.Owner, clip.Subject, clip.Item, file.Target, clip.FileName, clip.Title,
                choice, DateTimeOffset.UtcNow, hash, file.Size, SmartKey: key, ReducedLoad: work.Rules.AllowPlayback, CopyDirectory: clip.CopyDirectory);
            store.SaveTrailer(job);
            phase = "testing";
            pause = await EncodeAsync(scope, job, file, TrailerEncoding.OutputFlags(media, choice, file.Format), token).ConfigureAwait(false);
            var result = store.TrailerJobs(work.Owner, job.Id).Single();
            state = result.State switch
            {
                "ready" => "done",
                "review" => "review",
                "skipped" => "skipped",
                "interrupted" => "failed",
                _ when pause != null || queueStop.IsCancellationRequested || result.Error == DuringPlayback => "waiting",
                "cancelled" => "cancelled",
                _ => "failed"
            };
            note = state is "failed" or "skipped" ? result.Error : null;
        }
        catch (OperationCanceledException) { state = queueStop.IsCancellationRequested ? "waiting" : "cancelled"; }
        catch (TrailerResourceError ex) { state = "waiting"; pause = ex.Message; }
        catch (TrailerError ex) { note = ex.Message; }
        catch (Exception ex)
        {
            note = FileProblem;
            log.LogWarning("Optimizer skipped trailer ({Type})", ex.GetType().Name);
        }
        finally
        {
            lock (gate)
            {
                if (state == "waiting" && token.IsCancellationRequested && !stopping) state = "cancelled";
                store.UpdateQueue(work, state, note, pause);
            }
        }
    }
}
