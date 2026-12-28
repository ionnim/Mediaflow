namespace Mediaflow.Optimizer;

// Only used while inspecting a local source. Neither Path nor Root are sent to clients.
public sealed record Asset(string ItemId, string Title, string LibraryId, string Library, string Kind,
    string Path, long? SizeBytes, string? Container, string? VideoCodec, int? Width, int? Height,
    long? Bitrate, double? DurationSeconds, bool? HasLocalTrailer, string? OriginalLanguage,
    string? Hdr, int? ExternalSubtitleCount = null, string? Root = null);

public sealed record Advice(string Category, string Message, string Detail, string Confidence);
public sealed record TrackInfo(string? Language, string? Codec, int? Channels, int? Bitrate, string[] Flags);
public sealed record DubbingInfo(string Language, string State, int? Position, int[] DefaultPositions);
public sealed record MediaDetails(string? Hdr, long? Bitrate, double? DurationSeconds, bool? HasLocalTrailer,
    int? ExternalSubtitles, TrackInfo[]? Audio, TrackInfo[]? Subtitles);
public sealed record AnalysisResult(string? Container, string? VideoCodec, int? Width, int? Height,
    List<Advice> Findings, string? Summary = null, MediaDetails? Media = null, DubbingInfo? Dubbing = null);

internal sealed record Finding(string Id, string ItemId, string Title, string Library, string Kind,
    string FileName, long? SizeBytes, string? Container, string? VideoCodec, int? Width, int? Height,
    string Category, string Message, string Detail, string Confidence, bool Dismissed = false,
    MediaDetails? Media = null, DubbingInfo? Dubbing = null);
public sealed record FolderSelection(string LibraryId, string RootId, string Relative);
// Omitted fields from the first client keep the current restrictions. Explicit [] and
// 1/0 clear folder and range restrictions, respectively.
public sealed record LibrarySelection(string[] Ids, string[] KeepLanguages, FolderSelection[]? Folders = null,
    int? StartAt = null, int? Limit = null, bool? TrailersOnly = null, string? DubLanguage = null,
    bool? SkipChecked = null)
{
    // Older versions saved the languages in alphabetical order, not preference order.
    internal string DefaultLanguage => KeepLanguages.FirstOrDefault(c => c is "rus" or "ru") ?? KeepLanguages[0];
    internal string TargetLanguage => DubLanguage ?? DefaultLanguage;
}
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

public sealed record TrailerProfile(string Codec, string Quality, string Device, bool PreferCopy = true, bool CpuFallback = false,
    // Preserve the serialized legacy profile (including its skip-history hash). Null means SSIM plus VMAF if available.
    [property: System.Text.Json.Serialization.JsonIgnore(Condition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull)]
    string? Metrics = null);
public sealed record TrailerChoice(TrailerProfile Profile, int[] Audio, int[] Subtitles, string AudioMode, bool CopyVideo = false);
public sealed record TrailerRules(TrailerProfile Profile, string[] AudioLanguages, string[] SubtitleLanguages,
    string AudioPolicy, string SubtitlePolicy, string UnknownAudio, string AudioMode, bool PreferDub = false,
    bool ProtectSpecial = true, bool KeepForced = true, bool KeepUnknownSubs = true, bool CopyMatching = true,
    bool AllowPlayback = false);
public sealed record BatchRequest(string RunId, bool All, string[] Ids, string? Dubbing, TrailerRules Rules, string? Plan = null);
public sealed record QueueAction(string Id, string Action);
public sealed record TrailerRequest(string Id, TrailerChoice? Choice = null, string? Plan = null, bool AllowPlayback = false);
public sealed record TrailerAction(string Id, string Action, string? Confirmation = null);
internal class TrailerError(string message) : Exception(message);
internal sealed class TrailerSkipped(string message) : TrailerError(message);
internal sealed class TrailerResourceError(string message) : TrailerError(message);
