namespace Mediaflow.Optimizer;

// The HTTP server may spend the entire shared shutdown budget closing connections.
// Begin draining at ApplicationStopping, even if StopAsync is called much later.
internal sealed class OptimizerShutdown(Func<Task> cancelWork, Action<Exception> lateFailure)
{
    private readonly Lazy<Task> completion = new(cancelWork);
    private CancellationTokenRegistration registration;

    internal void Register(CancellationToken stopping) =>
        registration = stopping.Register(() => { _ = completion.Value; });

    internal async Task WaitAsync(CancellationToken deadline)
    {
        registration.Unregister();
        var work = completion.Value;
        try
        {
            await work.WaitAsync(deadline).ConfigureAwait(false);
        }
        catch (OperationCanceledException ex) when (deadline.IsCancellationRequested && ex.CancellationToken == deadline)
        {
            // Preserve a worker failure racing the deadline. The host can stop waiting
            // while a file operation already past its commit point finishes cleanup.
            if (work.IsCompleted) await work.ConfigureAwait(false);
            else _ = ObserveAsync(work);
        }
    }

    private async Task ObserveAsync(Task work)
    {
        try { await work.ConfigureAwait(false); }
        catch (Exception ex) { lateFailure(ex); }
    }
}
