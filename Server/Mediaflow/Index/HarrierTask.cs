using Mediaflow.Plugin.Models;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;
using static Mediaflow.Plugin.Index.LibraryIndexStore;

namespace Mediaflow.Plugin.Index;

public sealed partial class HarrierTask(LibraryIndexStore store, ModelMirror mirror, HarrierCuda cuda, ILogger<HarrierTask> log) : BackgroundService
{
    private volatile HarrierRuntime? _runtime;
    internal volatile string State = "checking";
    private int _queryBusy;

    internal async Task<(byte[] Vector, string Sha256)?> QueryVector(string text, CancellationToken token)
    {
        var runtime = _runtime;
        if (runtime == null || Interlocked.Exchange(ref _queryBusy, 1) != 0) return null;
        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
            timeout.CancelAfter(TimeSpan.FromSeconds(4));
            var result = await Encode(runtime, [text], timeout.Token, query: true);
            return result[0].Length > 0 ? (result[0], runtime.Model.Sha256) : null;
        }
        catch (Exception ex) when (!token.IsCancellationRequested)
        {
            log.LogWarning("Harrier query failed ({Type})", ex.GetType().Name);
            return null;
        }
        finally
        {
            Volatile.Write(ref _queryBusy, 0);
            if (_cleanup == "waiting" && _runtime?.Model == HarrierRuntime.Current) store.NotifyPending();
        }
    }

    private async Task Initialize(CancellationToken token)
    {
        ModelAsset model;
        using (var c = store.Open()) model = Encoder(c);
        var exe = HarrierRuntime.Bundled
            ? HarrierRuntime.PrepareWorker(store.DirectoryPath) : HarrierRuntime.ExistingWorker(model);
        if (exe == null || !Path.IsPathFullyQualified(exe) || !File.Exists(exe))
        {
            State = "missingWorker";
            return;
        }
        State = "missingModel";
        foreach (var path in HarrierRuntime.Locations(store.DirectoryPath, mirror, model))
        {
            if (!File.Exists(path)) continue;
            State = "checking";
            if (await HarrierRuntime.Verified(path, model, token))
            {
                _runtime = new(exe, path, model);
                return;
            }
            State = "invalidModel";
        }
    }

    protected override async Task ExecuteAsync(CancellationToken token)
    {
        await Task.Yield();
        try
        {
            TryRemovePartial();
            await Initialize(token);
        }
        catch (Exception ex) when (!token.IsCancellationRequested)
        {
            State = "missingWorker";
            log.LogWarning("Harrier initialization failed ({Type})", ex.GetType().Name);
        }
        try { await ProcessQueue(token); }
        finally { EndQueue(); }
    }

    private async Task ProcessQueue(CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            try
            {
                // Only this loop writes embeddings or changes the active encoder.
                // Queries continue to use their immutable runtime during a download.
                if (PendingUpdate() is { } request)
                {
                    EndQueue();
                    await Install(request, token);
                    continue;
                }
                if (_runtime is not { } runtime)
                {
                    await store.WaitPending(token);
                    continue;
                }
                if (Volatile.Read(ref _probeRequested) != 0)
                {
                    await Probe(runtime, token);
                    continue;
                }
                var documents = new List<(string Id, string Text)>();
                using (var c = store.Open())
                using (var cmd = Query(c, "SELECT id,document FROM idx_movie WHERE vector IS NULL ORDER BY stamp DESC,id LIMIT 8"))
                using (var reader = cmd.ExecuteReader())
                    while (reader.Read()) documents.Add((reader.GetString(0), reader.GetString(1)));
                if (documents.Count == 0)
                {
                    EndQueue();
                    State = "ready";
                    await RetireLegacy(runtime, token);
                    await store.WaitPending(token);
                    continue;
                }

                State = "encoding";
                var vectors = await RunBatch(runtime, documents.Select(row => row.Text).ToArray(), token);
                if (vectors.Any(v => v.Length > 0)) _tested = true;
                using var db = store.Open();
                using var tx = db.BeginTransaction();
                int wrote = 0;
                for (var i = 0; i < documents.Count; i++)
                {
                    // A concurrent metadata edit invalidates this exact document.
                    using var update = Query(db, "UPDATE idx_movie SET vector=$v WHERE id=$id AND document=$d AND vector IS NULL", tx,
                        ("$v", vectors[i]), ("$id", documents[i].Id), ("$d", documents[i].Text));
                    wrote += update.ExecuteNonQuery();
                }
                if (wrote > 0) Bump(db, tx);
                tx.Commit();
            }
            catch (Exception ex) when (!token.IsCancellationRequested)
            {
                EndQueue();
                State = "retrying";
                log.LogWarning("Harrier worker failed ({Type}), retrying", ex.GetType().Name);
                await Task.Delay(TimeSpan.FromMinutes(1), token);
            }
        }
    }

    private static async Task<byte[][]> Encode(HarrierRuntime runtime, string[] texts, CancellationToken token, bool query = false)
    {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromMinutes(3));
        var ct = deadline.Token;
        using var worker = HarrierSession.StartProcess(runtime, query);
        using var kill = ct.Register(() => HarrierSession.StopProcess(worker));
        try
        {
            async Task Write()
            {
                foreach (var text in texts) await worker.StandardInput.WriteLineAsync(text.AsMemory(), ct);
                worker.StandardInput.Close();
            }
            async Task<byte[][]> Read()
            {
                var vectors = new byte[texts.Length][];
                for (var i = 0; i < vectors.Length; i++)
                    vectors[i] = await HarrierSession.ReadVector(worker.StandardOutput.BaseStream,
                        HarrierRuntime.Dimensions(runtime.Model), ct);
                if (await worker.StandardOutput.BaseStream.ReadAsync(new byte[1], ct) != 0)
                    throw new InvalidDataException("Unexpected embedding length");
                return vectors;
            }
            var output = Read();
            await Task.WhenAll(Write(), output, worker.WaitForExitAsync(ct));
            if (worker.ExitCode != 0) throw new IOException("Worker exited unsuccessfully");
            return await output;
        }
        finally
        {
            HarrierSession.StopProcess(worker);
        }
    }
}
