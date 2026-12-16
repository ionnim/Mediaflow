using System.Text.Json.Serialization;

namespace Mediaflow.Plugin.Imports;

[JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Disallow)]
public sealed record KinopoiskSelection(Guid PreviewId, string[]? Excluded, Dictionary<string, Guid>? Choices);

[JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Disallow)]
public sealed record KinopoiskCatalogRequest(string Key, bool Series, int TmdbId, int? TvdbId, string? ImdbId);

[JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Disallow)]
public sealed record KinopoiskUndoRequest(Guid ReceiptId);

public sealed record KinopoiskCandidate(Guid ItemId, int? TmdbId, bool Mark, bool Rate, string? WatchNote, string? RatingNote)
{
    public string? Name { get; init; }
    public int? Year { get; init; }
    public string[] Libraries { get; init; } = [];
}

public sealed record KinopoiskPreviewTitle(string Key, string? Title, string? OriginalTitle, int? Year, int? Rating,
    string? MatchNote, KinopoiskCandidate[] Candidates);

public sealed record KinopoiskPreview(Guid Id, int Rows, int Invalid, int Duplicates, KinopoiskPreviewTitle[] Titles)
{
    public bool CatalogMatching => true;
}

public sealed record KinopoiskUndoReceipt(Guid Id, byte[] Previous);

public sealed record KinopoiskUndoResult(int Unmarked, int RatingsRemoved, int Preserved, int Errors, Guid[] RestoredItemIds);

internal static class KinopoiskMode
{
    internal static bool Valid(string mode) => mode is "watched" or "watchedAndRatings" or "ratings";
    internal static bool Watches(string mode) => mode != "ratings";
    internal static bool Rates(string mode) => mode != "watched";
}
