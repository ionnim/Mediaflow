using System.Collections.Concurrent;

namespace Mediaflow.Plugin.Seerr;

internal sealed record QueueRow(Guid Id, Guid CommandId, string MediaType, int MediaId, int[]? Seasons,
    QueueTitle Title, string State, string? Reason);
internal sealed record QueueSnapshot(string Binding, int SeerrUserId, long Version, long SentVersion,
    bool PartialRequestsEnabled, QueueQuota? Quota, QueueRow[] Entries, QueueEvent[] Events);

internal sealed class QueueEngine(QueueStore store, Func<Guid, QueueApi?> connect, TimeProvider clock,
    Func<Guid, QueueSelection, int>? libraryMatches = null)
{
    readonly ConcurrentDictionary<Guid, SemaphoreSlim> gates = new();
    long Now => clock.GetUtcNow().ToUnixTimeSeconds();
    SemaphoreSlim Gate(Guid viewer) => gates.GetOrAdd(viewer, _ => new(1, 1));
    QueueApi Connect(Guid viewer) => connect(viewer) ?? throw new QueueProblem("identity");

    static QueueSnapshot View(QueueIdentity actor, QueueState state, QueueQuota? quota) =>
        new(actor.Owner.Binding, actor.UserId, state.Version, state.SentVersion, actor.Partial, quota,
            state.Entries.Select(e => new QueueRow(e.Id, e.CommandId, e.Selection.MediaType, e.Selection.MediaId,
                e.Selection.Seasons, e.Title, e.State, e.Reason)).ToArray(), state.Events.ToArray());

    static async Task<QueueQuota?> Limits(QueueApi api, QueueIdentity actor, CancellationToken ct)
    {
        try { return await api.Quota(actor, ct); }
        catch (QueueProblem) { return null; }
    }

    internal async Task<QueueSnapshot> Read(Guid viewer, int userId, CancellationToken ct)
    {
        var api = Connect(viewer);
        var actor = await api.Identify(viewer, ct);
        if (actor.UserId != userId) throw new QueueProblem("identity");
        var quota = await Limits(api, actor, ct);
        var state = store.Read(actor.Owner);
        // Re-enable only the exact same verified binding after a temporary account suspension.
        if (state.Entries.Any(e => e.State != "attention")) store.Resume(actor.Owner, state.Version, Now + 60);
        return View(actor, state, quota);
    }

    internal async Task<QueueSnapshot> Apply(Guid viewer, int userId, QueueCommand cmd, CancellationToken ct)
    {
        if (cmd.CommandId == Guid.Empty || cmd.Action is not ("add" or "move" or "remove"))
            throw new QueueProblem("invalid");
        var gate = Gate(viewer);
        if (!await gate.WaitAsync(0, ct)) throw new QueueConflict();
        try
        {
            var api = Connect(viewer);
            var actor = await api.Identify(viewer, ct);
            if (actor.UserId != userId || actor.Owner.Binding != cmd.Binding) throw new QueueProblem("identity");
            var owner = actor.Owner;
            var state = store.Read(owner);
            if (store.Received(owner, cmd.CommandId))
                return View(actor, state, await Limits(api, actor, ct));
            if (cmd.Version != state.Version) throw new QueueConflict();
            if (cmd.Action == "add")
            {
                if (cmd.Requests is not { Length: > 0 }) throw new QueueProblem("invalid");
                foreach (var selection in cmd.Requests)
                {
                    if (selection == null || selection.MediaId <= 0 || selection.MediaType is not ("movie" or "tv") ||
                        (selection.MediaType == "movie" ? selection.Seasons != null :
                            selection.Seasons is not { Length: > 0 } || selection.Seasons.Any(n => n <= 0)))
                        throw new QueueProblem("invalid");
                    QueueMedia? media = null;
                    try
                    {
                        media = await api.Media(actor, selection, ct);
                        await Add(api, actor, state, cmd.CommandId, selection, media, ct);
                    }
                    catch (QueueProblem e) when (cmd.Requests.Length > 1 && e.Reason is not ("identity" or "offline"))
                    {
                        // Never persist an invalid routing override, even for an item that failed in a batch.
                        var rejected = new QueueSelection(selection.MediaType, selection.MediaId, selection.Seasons);
                        var title = media is { Blocked: false } ? media.Title : new QueueTitle("", null, null);
                        state.Finish(new(Guid.NewGuid(), cmd.CommandId, rejected, title, Now, []), e.Reason);
                    }
                }
            }
            else Edit(state, cmd);
            ct.ThrowIfCancellationRequested();
            store.Save(owner, state, Now, cmd.CommandId);
            // Once committed, a disconnected client is equivalent to closing the app.
            // A cancellation after the atomic send claim leaves a reconciliation job.
            if (cmd.Action == "add") await Drain(actor, state, ct);
            return View(actor, state, await Limits(api, actor, ct));
        }
        finally { gate.Release(); }
    }

    async Task Add(QueueApi api, QueueIdentity actor, QueueState state, Guid command, QueueSelection input,
        QueueMedia media, CancellationToken ct)
    {
        var selection = input with { Seasons = input.Seasons?.Distinct().Order().ToArray() };
        if (media.Blocked) throw new QueueProblem("blocked");
        var same = state.Entries.Where(e => e.Selection.MediaType == selection.MediaType &&
            e.Selection.MediaId == selection.MediaId).ToArray();
        if (selection.Seasons is { } numbers && !actor.Partial && !media.Needed.SetEquals(numbers))
            throw new QueueProblem("whole");
        IEnumerable<QueueSelection> requests = actor.Partial && selection.Seasons is { } seasons
            ? seasons.Select(n => selection with { Seasons = [n] }) : [selection];
        foreach (var part in requests)
        {
            if (same.Any(e => part.Seasons == null || e.Selection.Seasons!.Intersect(part.Seasons).Any())) continue;
            var row = new QueueEntry(Guid.NewGuid(), command, part, media.Title, Now, media.Previous);
            if (media.Existing(part.Seasons?.First(), null) is { } match)
            {
                state.Finish(row, match.Reason, match.Id, match.Status);
                continue;
            }
            var validated = await api.Validate(actor, part, media, ct);
            state.Entries.Add(row with { Selection = validated });
        }
    }

    static void Edit(QueueState state, QueueCommand cmd)
    {
        var row = state.Entries.SingleOrDefault(e => e.Id == cmd.ItemId);
        if (row is null || row.Locked) throw new QueueConflict();
        if (cmd.Action == "remove") { state.Entries.Remove(row); return; }
        var indices = state.Entries.Select((e, i) => (e, i))
            .Where(x => x.e.Selection.MediaType == row.Selection.MediaType && x.e.State != "attention")
            .Select(x => x.i).ToArray();
        if (cmd.Position is not int pos || pos < 1 || pos > indices.Length || row.State == "attention")
            throw new QueueConflict();
        var ordered = indices.Select(i => state.Entries[i]).ToList();
        ordered.Remove(row);
        ordered.Insert(pos - 1, row);
        for (int i = 0; i < indices.Length; i++)
        {
            if (state.Entries[indices[i]].Locked && state.Entries[indices[i]] != ordered[i]) throw new QueueConflict();
            state.Entries[indices[i]] = ordered[i];
        }
    }

    internal Task RunDue(CancellationToken ct) => Parallel.ForEachAsync(store.Due(Now),
        new ParallelOptions { CancellationToken = ct, MaxDegreeOfParallelism = 4 }, async (owner, token) =>
        {
            var gate = Gate(owner.Viewer);
            if (!await gate.WaitAsync(0, token)) return;
            try
            {
                var state = store.Read(owner);
                try
                {
                    var actor = await Connect(owner.Viewer).Identify(owner.Viewer, token);
                    if (actor.Owner != owner) throw new QueueProblem("identity");
                    await Drain(actor, state, token);
                }
                catch (QueueProblem e)
                {
                    // A changed installation or account never inherits an older binding.
                    if (e.Reason is "identity" or "notFound") store.Schedule(owner, state.Version, null);
                    else Backoff(owner, state, e.Retry);
                }
            }
            catch (QueueConflict) { }
            finally { gate.Release(); }
        });

    void Backoff(QueueOwner owner, QueueState state, int retry)
    {
        state.Failures = Math.Min(7, state.Failures + 1);
        store.Save(owner, state, Now + Math.Max(retry, 30 << state.Failures));
    }

    async Task Drain(QueueIdentity actor, QueueState state, CancellationToken ct)
    {
        var owner = actor.Owner;
        try
        {
            var api = Connect(owner.Viewer);
            var quota = await api.Quota(actor, ct);
            foreach (string kind in new[] { "tv", "movie" })
            {
                // Check the head, not every waiting title when no slot is free.
                while (state.Entries.FirstOrDefault(e => e.Selection.MediaType == kind && e.State != "attention") is { } row)
                {
                    ct.ThrowIfCancellationRequested();
                    if (row.RetryAt > Now) break;
                    try
                    {
                        var limit = quota.For(kind);
                        if (!row.Locked && limit == null) break;
                        var media = await api.Media(actor, row.Selection, ct);
                        if (media.Blocked) throw new QueueProblem("blocked");
                        if (Resolve(state, row, media)) { store.Save(owner, state, Now); continue; }
                        if (row.Locked)
                        {
                            Postpone(state, row, true, 0);
                            store.Save(owner, state, Now);
                            continue;
                        }
                        var found = libraryMatches?.Invoke(owner.Viewer, row.Selection) ?? 0;
                        if (found > 0)
                        {
                            if (found < row.Cost) throw new QueueProblem("partial");
                            state.Finish(row, "available");
                            store.Save(owner, state, Now);
                            continue;
                        }
                        if (limit!.Limit > 0 && row.Cost > limit.Limit) throw new QueueProblem("tooLarge");
                        if (limit.Slots < row.Cost) break;
                        var validated = await api.Validate(actor, row.Selection, media, ct);
                        // Re-read the binding and permissions immediately before claiming the POST.
                        api = Connect(owner.Viewer);
                        var current = await api.Identify(owner.Viewer, ct);
                        if (current.Owner != owner) throw new QueueProblem("identity");
                        if (!current.Allowed(kind)) throw new QueueProblem("permission");
                        if (current.Partial != actor.Partial || current.Permissions != actor.Permissions)
                            throw new QueueProblem("settings");
                        quota = await api.Quota(current, ct);
                        if (quota.For(kind) is not { } latest || latest.Slots < row.Cost) break;
                        row = row with { Selection = validated, State = "sending", Reason = null };
                        state.Replace(row);
                        store.Save(owner, state, Now);
                        var response = await api.Submit(current, row.Selection, ct);
                        if (response.Code == 403)
                        {
                            var message = response.Data.Text("message") ?? "";
                            if (message.Contains("quota", StringComparison.OrdinalIgnoreCase))
                            {
                                state.Replace(row with { State = "waiting", Reason = "quota" });
                                store.Save(owner, state, Now);
                                break;
                            }
                            throw new QueueProblem(message.Contains("block", StringComparison.OrdinalIgnoreCase)
                                ? "blocked" : "permission");
                        }
                        if (response.Code == 429)
                        {
                            Postpone(state, row, false, response.Retry);
                        }
                        else if (response.Code is 400 or 401 or 404 or 422)
                            throw new QueueProblem("rejected");
                        else if (response.Code is 200 or 201 && Confirmed(response, row, actor.UserId))
                            state.Finish(row, "sent", response.Data.Number("id"), response.Data.Number("status"));
                        else if (response.Retry > 0 || !Resolve(state, row, await api.Media(current, row.Selection, ct)))
                            Postpone(state, row, true, response.Retry);
                        store.Save(owner, state, Now);
                        quota = await api.Quota(current, ct);
                    }
                    catch (QueueProblem error) when (error.Reason != "identity")
                    {
                        if (state.Entries.Any(e => e.Id == row.Id))
                        {
                            if (error.Reason == "offline") Postpone(state, row, row.Locked, error.Retry);
                            else state.Replace(row with { State = "attention", Reason = error.Reason });
                            store.Save(owner, state, Now);
                        }
                        else throw;
                    }
                }
            }
            if (state.Failures != 0) { state.Failures = 0; store.Save(owner, state, Now); }
            var active = state.Entries.Where(e => e.State != "attention").ToArray();
            store.Schedule(owner, state.Version, active.Length == 0 ? null : Math.Max(Now + 60, active.Min(e => e.RetryAt)));
        }
        catch (QueueProblem e)
        {
            if (e.Reason == "identity") store.Schedule(owner, state.Version, null);
            else Backoff(owner, state, e.Retry);
        }
    }

    static bool Confirmed(SeerrReply reply, QueueEntry item, int uid)
    {
        var r = reply.Data;
        return r.Number("id") > 0 && r.Number("status") is 1 or 2 or 5 && !r.On("is4k") &&
            r.Field("requestedBy").Number("id") == uid && r.Field("media").Number("tmdbId") == item.Selection.MediaId &&
            (item.Selection.Seasons is null || item.Selection.Seasons.All(n => QueueMedia.Includes(r, n)));
    }

    static bool Resolve(QueueState state, QueueEntry row, QueueMedia media)
    {
        var matches = row.Selection.Seasons?.Select(n => media.Existing(n, row.Previous)).ToArray()
            ?? [media.Existing(null, row.Previous)];
        if (matches.All(x => x == null)) return false;
        if (matches.Any(x => x == null) || matches.Distinct().Count() > 1)
        {
            state.Replace(row with { State = "attention", Reason = "partial" });
            return true;
        }
        var match = matches.First()!.Value;
        state.Finish(row, match.Reason, match.Id, match.Status);
        return true;
    }

    void Postpone(QueueState state, QueueEntry row, bool uncertain, int retry)
    {
        int count = Math.Min(7, row.Failures + 1);
        state.Replace(row with
        {
            State = uncertain ? count >= 4 ? "attention" : "checking" : "waiting",
            Reason = uncertain ? "uncertain" : "offline", Failures = count,
            RetryAt = Now + Math.Max(retry, 30 << count)
        });
    }
}
