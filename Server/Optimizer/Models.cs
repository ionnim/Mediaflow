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
public sealed record FolderSelection(string LibraryId, string RootId, string Relative);
// Omitted fields from the first client keep the current restrictions. Explicit [] and
// 1/0 clear folder and range restrictions, respectively.
public sealed record LibrarySelection(string[] Ids, string[] KeepLanguages, FolderSelection[]? Folders = null,
    int? StartAt = null, int? Limit = null);
internal sealed record Snapshot(string RunId, string Scope, DateTimeOffset? UpdatedUtc, int Scanned,
    int Reused, int Skipped, int IssueCount, int? ProcessedTitles = null, DateTimeOffset? StartedUtc = null);
internal sealed record Session(string RunId, string Owner, CancellationTokenSource Cancellation)
{
    internal readonly DateTimeOffset StartedUtc = DateTimeOffset.UtcNow;
    internal volatile int Scanned;
    internal volatile int Reused;
    internal volatile int Skipped;
    // The playback override belongs to this run only. Pause transitions are serialized
    // with Resume and Cancel on OptimizerService.gate. Wake never outlives the worker.
    internal readonly SemaphoreSlim Wake = new(0, 1);
    internal bool Paused;
    internal volatile bool ReducedLoad;
    internal bool CanResume => Paused && !ReducedLoad && !Cancellation.IsCancellationRequested;
    internal volatile int IndexedTitles;
    internal volatile int ProcessedTitles;
    internal volatile int TotalTitles;
    internal volatile int IssueCount;
    internal volatile string Phase = "preparing";
    internal volatile string? CurrentLibrary;
    internal volatile string? CurrentTitle;
}
