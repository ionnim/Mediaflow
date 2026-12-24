using System.Globalization;
using System.Net.Http.Json;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Mediaflow.Plugin.Seerr;

internal static class ApiFields
{
    internal static JsonElement Field(this JsonElement value, string key) =>
        value.ValueKind == JsonValueKind.Object && value.TryGetProperty(key, out var item) ? item : default;
    internal static int? Number(this JsonElement value, string key) =>
        value.Field(key) is { ValueKind: JsonValueKind.Number } n && n.TryGetInt32(out int i) ? i : null;
    internal static string? Text(this JsonElement value, string key) =>
        value.Field(key) is { ValueKind: JsonValueKind.String } s ? s.GetString() : null;
    internal static bool On(this JsonElement value, string key) => value.Field(key).ValueKind == JsonValueKind.True;
    internal static IEnumerable<JsonElement> Items(this JsonElement value) =>
        value.ValueKind == JsonValueKind.Array ? value.EnumerateArray() : [];
    internal static IEnumerable<JsonElement> Items(this JsonElement value, string key) => value.Field(key).Items();
}

internal sealed record QueueLimit(int Limit, int? Remaining, int? Days)
{
    internal int Slots => Limit == 0 ? int.MaxValue : Remaining ?? 0;
    internal static QueueLimit? Parse(JsonElement json)
    {
        // Seerr omits undefined limit/remaining for an unconfigured quota. Its getQuota()
        // still returns used: 0 and restricted: false. An absent or broken quota is unknown.
        if (json.Field("limit").ValueKind == JsonValueKind.Undefined &&
            json.Field("remaining").ValueKind == JsonValueKind.Undefined &&
            json.Number("used") == 0 && json.Field("restricted").ValueKind == JsonValueKind.False)
            return new(0, null, json.Number("days"));
        if (json.Number("limit") is not int limit || limit < 0 || limit == 0 && json.On("restricted")) return null;
        int? rest = json.Number("remaining");
        if (limit > 0 && (rest is null or < 0 || rest > limit || json.On("restricted") && rest > 0)) return null;
        return new(limit, limit == 0 ? null : rest, json.Number("days"));
    }
}

internal sealed record QueueQuota(QueueLimit? Movie, QueueLimit? Tv)
{
    internal QueueLimit? For(string kind) => kind == "tv" ? Tv : Movie;
}

internal sealed record QueueIdentity(QueueOwner Owner, int UserId, int Permissions, bool Partial)
{
    internal bool Admin => (Permissions & 2) != 0;
    internal bool Allowed(string kind) => Admin || (Permissions & (32 | (kind == "tv" ? 524288 : 262144))) != 0;
}

internal sealed record SeerrReply(int Code, JsonElement Data, int Retry);
internal sealed record QueueTarget(string Address, string Key, Guid JellyfinId)
{
    public override string ToString() => "Mediaflow queue target";
}

internal sealed class QueueApi(HttpClient http, QueueTarget target, TimeProvider clock)
{
    static readonly JsonSerializerOptions Wire = new(JsonSerializerDefaults.Web)
        { DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull };

    // The administrative key is used only for the two server-side binding lookups.
    // No headers, cookies, addresses or error strings from the incoming request are relayed.
    async Task<SeerrReply> Call(string path, int? actor, CancellationToken ct, QueueSelection? post = null)
    {
        using var request = new HttpRequestMessage(post is null ? HttpMethod.Get : HttpMethod.Post,
            target.Address + "/api/v1/" + path);
        if (actor is not null || path != "settings/public") request.Headers.Add("X-API-Key", target.Key);
        if (actor is int id)
        {
            if (id <= 0) throw new QueueProblem("identity");
            request.Headers.Add("X-API-User", id.ToString(CultureInfo.InvariantCulture));
        }
        if (post is not null)
        {
            if (actor is null) throw new QueueProblem("identity");
            request.Content = JsonContent.Create(post, options: Wire);
        }

        try
        {
            using var response = await http.SendAsync(request, ct);
            var retry = response.Headers.RetryAfter;
            var delay = retry?.Delta ?? retry?.Date - clock.GetUtcNow();
            var seconds = (int)Math.Clamp(Math.Ceiling(delay?.TotalSeconds ?? 0), 0, int.MaxValue);
            JsonElement body = default;
            try { body = await response.Content.ReadFromJsonAsync<JsonElement>(ct); }
            catch (Exception ex) when (ex is JsonException or NotSupportedException) { }
            var status = (int)response.StatusCode;
            if (post is null && (status != 200 || body.ValueKind == JsonValueKind.Undefined))
                throw new QueueProblem(status switch
                {
                    401 => "identity", 403 => "permission", 404 => "notFound", _ => "offline"
                }, seconds);
            return new(status, body, seconds);
        }
        catch (Exception ex) when (ex is HttpRequestException or IOException or OperationCanceledException or FormatException)
        {
            throw new QueueProblem("offline");
        }
    }

    internal async Task<QueueIdentity> Identify(Guid viewer, CancellationToken ct)
    {
        var settings = (await Call("settings/public", null, ct)).Data;
        var installation = settings.Text("plexClientIdentifier");
        if (string.IsNullOrWhiteSpace(installation) ||
            settings.Field("partialRequestsEnabled").ValueKind is not (JsonValueKind.True or JsonValueKind.False))
            throw new QueueProblem("identity");
        var server = (await Call("settings/jellyfin", null, ct)).Data;
        if (!Guid.TryParse(server.Text("serverId"), out var linked) || linked != target.JellyfinId || linked == Guid.Empty)
            throw new QueueProblem("identity");
        var user = (await Call($"user/jellyfin/{viewer:N}", null, ct)).Data;
        if (user.Number("id") is not int uid || uid <= 0 || !Matches(user, viewer))
            throw new QueueProblem("identity");
        var me = (await Call("auth/me", uid, ct)).Data;
        if (me.Number("id") != uid || !Matches(me, viewer) || me.Number("permissions") is not int bits ||
            me.Text("createdAt") is not { Length: > 0 } created || created != user.Text("createdAt"))
            throw new QueueProblem("identity");
        var key = $"{target.JellyfinId:N}\n{target.Address}\n{installation}\n{viewer:N}\n{uid}\n{created}";
        string binding = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(key)));
        return new(new(viewer, binding), uid, bits, settings.On("partialRequestsEnabled"));
    }

    static bool Matches(JsonElement user, Guid viewer) =>
        Guid.TryParse(user.Text("jellyfinUserId"), out var bound) && bound == viewer &&
        !user.On("disabled") && !user.On("isDisabled") && user.Field("enabled").ValueKind != JsonValueKind.False;

    internal async Task<QueueQuota> Quota(QueueIdentity actor, CancellationToken ct)
    {
        var data = (await Call($"user/{actor.UserId}/quota", actor.UserId, ct)).Data;
        return new(QueueLimit.Parse(data.Field("movie")), QueueLimit.Parse(data.Field("tv")));
    }

    internal Task<SeerrReply> Submit(QueueIdentity actor, QueueSelection selection, CancellationToken ct) =>
        Call("request", actor.UserId, ct, selection);

    internal async Task<QueueMedia> Media(QueueIdentity actor, QueueSelection selection, CancellationToken ct)
    {
        if (!actor.Allowed(selection.MediaType)) throw new QueueProblem("permission");
        var data = (await Call($"{selection.MediaType}/{selection.MediaId}", actor.UserId, ct)).Data;
        if (data.Number("id") != selection.MediaId) throw new QueueProblem("offline");
        return new(data, selection.MediaType, actor.UserId);
    }

    internal async Task<QueueSelection> Validate(QueueIdentity actor, QueueSelection selection, QueueMedia media, CancellationToken ct)
    {
        if (selection.Seasons is { } seasons)
        {
            if (seasons.Any(n => !media.Seasons.Contains(n))) throw new QueueProblem("season");
            if (!actor.Partial && !media.Needed.SetEquals(seasons)) throw new QueueProblem("whole");
            foreach (int n in seasons)
            {
                var season = (await Call($"tv/{selection.MediaId}/season/{n}", actor.UserId, ct)).Data;
                if (season.Number("seasonNumber") != n || !season.Items("episodes").Any(e =>
                    e.Number("episodeNumber") > 0 && (e.Number("seasonNumber") ?? n) == n && Released(e.Text("airDate"))))
                    throw new QueueProblem("release");
            }
        }
        else if (!media.Dates.Any(Released)) throw new QueueProblem("release");

        // Older clients and previously queued requests can still specify a profile.
        // Omit it for non-admins so Seerr applies its routing rules at submission time.
        if (!actor.Admin && selection.ProfileId is not null) selection = selection with { ProfileId = null };
        if (selection.ServerId is null && selection.ProfileId is null && selection.LanguageProfileId is null
            && selection.Tags is null && selection.RootFolder is null) return selection;
        if (selection.RootFolder is not null && !actor.Admin) throw new QueueProblem("options");
        var path = "service/" + (selection.MediaType == "movie" ? "radarr" : "sonarr");
        var servers = (await Call(path, actor.UserId, ct)).Data.Items();
        var chosen = servers.FirstOrDefault(x => !x.On("is4k") &&
            (selection.ServerId is int sid ? x.Number("id") == sid : x.On("isDefault")));
        if (chosen.Number("id") is not int server) throw new QueueProblem("options");
        var config = (await Call($"{path}/{server}", actor.UserId, ct)).Data;
        if (config.Field("server").Number("id") != server || config.Field("server").On("is4k") ||
            selection.ProfileId is int profile && !config.Items("profiles").Any(v => v.Number("id") == profile) ||
            selection.LanguageProfileId is int lang && !config.Items("languageProfiles").Any(v => v.Number("id") == lang) ||
            selection.RootFolder is string root && !config.Items("rootFolders").Any(v => v.Text("path") == root) ||
            selection.Tags?.Any(tag => !config.Items("tags").Any(v => v.Number("id") == tag)) == true)
            throw new QueueProblem("options");
        return selection;
    }

    bool Released(string? value) => DateTimeOffset.TryParse(value, CultureInfo.InvariantCulture,
        DateTimeStyles.AssumeUniversal, out var date) && date <= clock.GetUtcNow();
}

internal sealed class QueueMedia(JsonElement data, string kind, int actor)
{
    JsonElement Info => data.Field("mediaInfo");
    internal QueueTitle Title => new(data.Text(kind == "tv" ? "name" : "title")
            ?? data.Text(kind == "tv" ? "originalName" : "originalTitle") ?? "",
        data.Text("posterPath"), data.Text(kind == "tv" ? "firstAirDate" : "releaseDate")?.Split('-')[0]);
    // Seerr passes through TMDB's snake_case release records even when the movie itself uses camelCase.
    internal IEnumerable<string?> Dates => data.Field("releases").Items("results")
        .SelectMany(region => region.Items("release_dates").Concat(region.Items("releaseDates")))
        .Where(d => d.Number("type") is 4 or 5)
        .Select(d => d.Text("release_date") ?? d.Text("releaseDate"));
    internal HashSet<int> Seasons => data.Items("seasons").Select(s => s.Number("seasonNumber") ?? 0).Where(n => n > 0).ToHashSet();
    internal HashSet<int> Needed => Seasons.Where(n => Existing(n) is null).ToHashSet();
    internal bool Blocked => Info.Number("status") == 6;
    internal int[] Previous => Requests.Where(x => x.Number("status") is 3 or 4 or 5)
        .Select(x => x.Number("id") ?? 0).ToArray();
    IEnumerable<JsonElement> Requests => Info.Items("requests").Where(x => !x.On("is4k"));

    internal static bool Includes(JsonElement request, int? season) => season is null ||
        request.Items("seasons").Any(x => x.Number("seasonNumber") == season);

    internal (string Reason, int? Id, int? Status)? Existing(int? season, int[]? previous = null)
    {
        foreach (var request in Requests.OrderByDescending(x => x.Number("id")))
        {
            if (!Includes(request, season) || request.Number("id") is not int id) continue;
            var status = request.Number("status");
            bool own = request.Field("requestedBy").Number("id") == actor;
            if (status is 1 or 2)
                return own ? ("existing", id, status) : ("requested", null, null);
            if (own && previous != null && !previous.Contains(id) && status is 3 or 4 or 5)
                return ("closed", id, status);
        }
        int? state = season is null ? Info.Number("status") :
            Info.Items("seasons").FirstOrDefault(s => s.Number("seasonNumber") == season).Number("status");
        if (state is 4 or 5 || kind == "tv" && Info.Number("status") == 5) return ("available", null, null);
        if (state is 2 or 3) return ("requested", null, null);
        return null;
    }
}
