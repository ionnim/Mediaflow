using System.ComponentModel;
using System.Diagnostics;
using System.Text.Json;

namespace Mediaflow.Optimizer;

// Only inspect a file already authorized by the library scanner. Never pass a URI,
// a disc tree, a playlist, or a filename supplied by an HTTP client to ffprobe.
internal static class AnalysisProbe
{
    private const int OutputLimit = 256 * 1024;
    private const string Entries =
        "format=duration,bit_rate,format_name:stream=index,codec_type,codec_name,profile,width,height,channels,bit_rate,color_transfer,color_primaries,pix_fmt,nb_read_packets,duration" +
        ":stream_disposition=default,forced,original,comment,visual_impaired,hearing_impaired,attached_pic,dub" +
        ":stream_tags=language,title:stream_side_data=side_data_type,dv_profile,rpu_present_flag,el_present_flag,rotation";

    // Force the demuxer rather than letting a disguised playlist open more files.
    private static string? Demuxer(string path) => Path.GetExtension(path).ToLowerInvariant() switch
    {
        ".mkv" or ".webm" => "matroska",
        ".mov" or ".mp4" or ".m4v" or ".3gp" => "mov",
        ".ts" or ".m2ts" or ".mts" => "mpegts",
        ".mpg" or ".mpeg" or ".vob" => "mpeg",
        ".avi" => "avi",
        ".wmv" or ".asf" => "asf",
        ".flv" => "flv",
        ".ogv" => "ogg",
        _ => null
    };

    internal static async Task<JsonDocument?> ReadAsync(string? executable, string path, CancellationToken token,
        bool reducedLoad = false, string? trailerFormat = null)
    {
        token.ThrowIfCancellationRequested();
        if (executable is null || !Path.IsPathFullyQualified(executable) || !Path.IsPathFullyQualified(path)
            || (trailerFormat ?? Demuxer(path)) is not { } format
            || trailerFormat is not (null or "mov" or "matroska")) return null;

        var start = new ProcessStartInfo(executable)
        {
            UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true
        };
        // FFREPORT can silently enable file output, including full input paths.
        start.Environment.Remove("FFREPORT");
        if (trailerFormat != null) start.ArgumentList.Add("-count_packets");
        string[] args = ["-v", "quiet", "-protocol_whitelist", "file", "-max_alloc", "67108864",
            "-probesize", "8388608", "-analyzeduration", "5000000", "-max_streams", "128",
            "-threads", "1", "-f", format, "-show_entries", Entries, "-of", "json", "-i", path];
        foreach (var arg in args) start.ArgumentList.Add(arg);
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromSeconds(20));
        using var process = new Process { StartInfo = start };
        try
        {
            if (!process.Start()) return null;
            try
            {
                process.StandardInput.Close();
                using var registration = deadline.Token.Register(Stop);
                if (reducedLoad && (OperatingSystem.IsWindows() || OperatingSystem.IsLinux()))
                {
                    // Only adjust our own child. Some containers disallow changing priority.
                    try { process.PriorityClass = ProcessPriorityClass.BelowNormal; }
                    catch (Exception ex) when (ex is Win32Exception or InvalidOperationException or
                        NotSupportedException or UnauthorizedAccessException) { /* Scanner still limits I/O. */ }
                }
                var output = ReadBoundedAsync(process.StandardOutput.BaseStream, deadline.Token);
                var errors = ReadBoundedAsync(process.StandardError.BaseStream, deadline.Token);
                await Task.WhenAll(output, errors, process.WaitForExitAsync(deadline.Token)).ConfigureAwait(false);
                if (process.ExitCode != 0) return null;
                var json = JsonDocument.Parse(await output.ConfigureAwait(false), new JsonDocumentOptions { MaxDepth = 12 });
                if (json.RootElement.ValueKind == JsonValueKind.Object
                    && json.RootElement.TryGetProperty("streams", out var streams)
                    && streams.ValueKind == JsonValueKind.Array && streams.GetArrayLength() is > 0 and <= 128)
                    return json;
                json.Dispose();
                return null;
            }
            finally { Stop(); }
        }
        catch (OperationCanceledException) when (!token.IsCancellationRequested) { return null; }
        catch (Exception ex) when (ex is IOException or Win32Exception or InvalidOperationException or JsonException or UnauthorizedAccessException)
        {
            token.ThrowIfCancellationRequested();
            return null;
        }

        void Stop()
        {
            try { if (!process.HasExited) process.Kill(entireProcessTree: true); }
            catch (Exception ex) when (ex is InvalidOperationException or Win32Exception or NotSupportedException) { }
        }

        async Task<byte[]> ReadBoundedAsync(Stream stream, CancellationToken ct)
        {
            using var data = new MemoryStream();
            var buffer = new byte[8192];
            int count;
            while ((count = await stream.ReadAsync(buffer.AsMemory(), ct).ConfigureAwait(false)) != 0)
            {
                if (data.Length + count > OutputLimit)
                {
                    Stop();
                    throw new IOException("Probe output exceeded the limit.");
                }
                data.Write(buffer, 0, count);
            }
            return data.ToArray();
        }
    }
}
