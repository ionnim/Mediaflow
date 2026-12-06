using System.Diagnostics;
using System.Runtime.InteropServices;
using MediaBrowser.Common.Configuration;
using MediaBrowser.Common.Plugins;
using MediaBrowser.Model.Plugins;
using MediaBrowser.Model.Serialization;
using MediaBrowser.Controller;
using MediaBrowser.Controller.Plugins;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;

public sealed class ProbePlugin(IApplicationPaths paths, IXmlSerializer xml) : BasePlugin<BasePluginConfiguration>(paths, xml)
{
    public override string Name => "Mediaflow synthetic inference benchmark";
    public override Guid Id => Guid.Parse("96edc07e-8478-4387-a6ce-dc419453dad7");
}

public sealed class ProbeRegistration : IPluginServiceRegistrator
{
    public void RegisterServices(IServiceCollection services, IServerApplicationHost host)
        => services.AddHostedService<InferenceProbe>();
}

public sealed class InferenceProbe(IApplicationPaths paths) : BackgroundService
{
    [UnmanagedFunctionPointer(CallingConvention.Cdecl, CharSet = CharSet.Ansi)]
    private delegate int Run(string model, string input, string output);

    protected override async Task ExecuteAsync(CancellationToken token)
    {
        var mode = Environment.GetEnvironmentVariable("MEDIAFLOW_PROBE_MODE");
        if (mode is not ("in-process" or "worker")) return;
        var model = Environment.GetEnvironmentVariable("MEDIAFLOW_HARRIER_MODEL")!;
        var root = paths.CachePath;
        var input = Path.Combine(root, "fixture.txt");
        var output = Path.Combine(root, "vectors.bin");
        await File.WriteAllTextAsync(Path.Combine(root, "probe-ready"), "1", token);
        while (!File.Exists(Path.Combine(root, "begin"))) await Task.Delay(50, token);
        int result;
        if (mode == "in-process")
        {
            var handle = NativeLibrary.Load(Environment.GetEnvironmentVariable("MEDIAFLOW_PROBE_BRIDGE")!);
            var run = Marshal.GetDelegateForFunctionPointer<Run>(NativeLibrary.GetExport(handle, "run_harrier"));
            result = run(model, input, output);
            NativeLibrary.Free(handle);
        }
        else
        {
            var start = new ProcessStartInfo(Environment.GetEnvironmentVariable("MEDIAFLOW_HARRIER_WORKER")!)
            { UseShellExecute = false, RedirectStandardInput = true, RedirectStandardOutput = true };
            start.ArgumentList.Add(model);
            using var child = Process.Start(start)!;
            await using var target = File.Create(output);
            var read = child.StandardOutput.BaseStream.CopyToAsync(target, token);
            await child.StandardInput.WriteAsync((await File.ReadAllTextAsync(input, token)).AsMemory(), token);
            child.StandardInput.Close();
            await Task.WhenAll(read, child.WaitForExitAsync(token));
            result = child.ExitCode;
        }
        await File.WriteAllTextAsync(Path.Combine(root, "end"), result.ToString(), token);
    }
}
