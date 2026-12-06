using System.Buffers.Binary;
using System.Diagnostics;
using System.Security.Cryptography;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;
using static Mediaflow.Plugin.Index.LibraryIndexStore;

namespace Mediaflow.Plugin.Index;

internal sealed class HarrierTask(LibraryIndexStore store, ILogger<HarrierTask> log) : BackgroundService
{
    protected override async Task ExecuteAsync(CancellationToken token)
    {
        await Task.Yield();
        var exe = Environment.GetEnvironmentVariable("MEDIAFLOW_HARRIER_WORKER");
        var weights = Environment.GetEnvironmentVariable("MEDIAFLOW_HARRIER_MODEL");
        if (string.IsNullOrEmpty(exe) || string.IsNullOrEmpty(weights)) return;
        try
        {
            if (!Path.IsPathFullyQualified(exe) || !Path.IsPathFullyQualified(weights)) return;
            await using var model = File.OpenRead(weights);
            if (model.Length != MovieDocument.HarrierAsset.Bytes || Convert.ToHexStringLower(await SHA256.HashDataAsync(model, token)) != MovieDocument.Harrier)
            {
                log.LogWarning("Harrier weights did not match the catalog");
                return;
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            log.LogWarning("Harrier weights unavailable");
            return;
        }

        while (!token.IsCancellationRequested)
        {
            try
            {
                var documents = new List<(string Id, string Text)>();
                using (var c = store.Open())
                using (var cmd = Query(c, "SELECT id,document FROM idx_movie WHERE vector IS NULL ORDER BY id LIMIT 32"))
                using (var reader = cmd.ExecuteReader())
                    while (reader.Read()) documents.Add((reader.GetString(0), reader.GetString(1)));
                if (documents.Count == 0)
                {
                    await Task.Delay(TimeSpan.FromSeconds(5), token);
                    continue;
                }

                var vectors = await Encode(exe, weights, documents.Select(row => row.Text).ToArray(), token);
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
                log.LogWarning("Harrier worker failed ({Type}), retrying", ex.GetType().Name);
                await Task.Delay(TimeSpan.FromMinutes(1), token);
            }
        }
    }

    private static async Task<byte[][]> Encode(string exe, string weights, string[] texts, CancellationToken token)
    {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromMinutes(3));
        var ct = deadline.Token;
        var start = new ProcessStartInfo(exe) { UseShellExecute = false, RedirectStandardInput = true, RedirectStandardOutput = true };
        start.ArgumentList.Add(weights);
        using var worker = Process.Start(start) ?? throw new IOException("Worker startup failed");
        using var kill = ct.Register(() => { try { worker.Kill(entireProcessTree: true); } catch (InvalidOperationException) { } });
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
                {
                    var bytes = new byte[4 * MovieDocument.Dimensions];
                    await worker.StandardOutput.BaseStream.ReadExactlyAsync(bytes, ct);
                    double sum = 0;
                    for (int j = 0; j < bytes.Length; j += 4)
                    {
                        var f = BinaryPrimitives.ReadSingleLittleEndian(bytes.AsSpan(j, 4));
                        sum += (double)f * f;
                    }
                    // A zero frame means the document exceeded the pinned model's context.
                    if (sum != 0 && !(sum is >= 0.995 and <= 1.005)) throw new InvalidDataException("Invalid embedding");
                    vectors[i] = sum == 0 ? [] : bytes;
                }
                return vectors;
            }
            var output = Read();
            await Task.WhenAll(Write(), output, worker.WaitForExitAsync(ct));
            if (worker.ExitCode != 0) throw new IOException("Worker exited unsuccessfully");
            return await output;
        }
        finally
        {
            if (!worker.HasExited) worker.Kill(entireProcessTree: true);
        }
    }
}
