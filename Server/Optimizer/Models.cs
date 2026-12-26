namespace Mediaflow.Optimizer;

// Only used while inspecting a local source. Neither Path nor Root are sent to clients.
public sealed record Asset(string ItemId, string Title, string LibraryId, string Library, string Kind,
    string Path, long? SizeBytes, string? Container, string? VideoCodec, int? Width, int? Height,
    long? Bitrate, double? DurationSeconds, bool? HasLocalTrailer, string? OriginalLanguage,
    string? Hdr, int? ExternalSubtitleCount = null, string? Root = null);

public sealed record Advice(string Category, string Message, string Detail, string Confidence);
public sealed record AnalysisResult(string? Container, string? VideoCodec, int? Width, int? Height,
    List<Advice> Findings, string? Summary = null);

internal sealed record Finding(string Id, string ItemId, string Title, string Library, string Kind,
    string FileName, long? SizeBytes, string? Container, string? VideoCodec, int? Width, int? Height,
    string Category, string Message, string Detail, string Confidence, bool Dismissed = false);
public sealed record LibrarySelection(string[] Ids, string[] KeepLanguages);
internal sealed record Snapshot(string RunId, string Scope, DateTimeOffset? UpdatedUtc, int Scanned,
    int Reused, int Skipped, int IssueCount);
internal sealed record Session(string RunId, string Owner, CancellationTokenSource Cancellation)
{
    internal int Scanned;
    internal int Reused;
    internal int Skipped;
    internal bool Paused;
}
