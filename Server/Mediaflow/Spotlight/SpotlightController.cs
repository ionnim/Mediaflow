using System.Buffers.Binary;
using System.Text;
using MediaBrowser.Controller;
using MediaBrowser.Controller.Drawing;
using MediaBrowser.Controller.Dto;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Library;
using MediaBrowser.Model.Drawing;
using MediaBrowser.Model.Entities;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;

namespace Mediaflow.Plugin.Spotlight;

[Authorize, ApiController, Route("Mediaflow/v1/spotlight")]
public sealed class SpotlightController(SpotlightIndex index, ViewerAccess access, IServerApplicationHost host,
    ILibraryManager library, IImageProcessor images, IDtoService dtos) : ControllerBase
{
    // Report the running assembly, including on an empty delta after a plugin update.
    private static readonly string? PluginVersion = typeof(MediaflowPlugin).Assembly.GetName().Version?.ToString();
    private const int ImageBatchLimit = 96;

    [HttpGet("resolve"), ResponseCache(NoStore = true, Location = ResponseCacheLocation.None)]
    public async Task<IActionResult> Resolve(CancellationToken token, [FromQuery] string kind,
        [FromQuery] string? tmdb = null, [FromQuery] string? imdb = null, [FromQuery] string? tvdb = null)
    {
        var user = access.Current(User);
        if (user == null) return Forbid();
        static bool Numeric(string value) => value.Length is > 0 and <= 19 && value[0] != '0'
            && value.All(char.IsAsciiDigit) && long.TryParse(value, out _);
        if (kind is not ("movie" or "series") || (tmdb == null && imdb == null && tvdb == null)
            || Request.Query.Any(p => p.Key is not ("kind" or "tmdb" or "imdb" or "tvdb")
                || p.Value.Count != 1 || string.IsNullOrWhiteSpace(p.Value[0]))
            || (tmdb != null && !Numeric(tmdb)) || (tvdb != null && !Numeric(tvdb))
            || (imdb != null && (imdb.Length is < 9 or > 18 || !imdb.StartsWith("tt", StringComparison.Ordinal)
                || !imdb[2..].All(char.IsAsciiDigit) || imdb[2..].All(c => c == '0')))) return BadRequest();
        var snapshot = await index.Read(user, dtos, token);
        if (snapshot == null) return Conflict();
        // Union only. The client must still check conflicts against fresh Jellyfin DTOs
        // and must never silently pick the first of several editions.
        var candidates = new HashSet<Guid>();
        foreach (var (key, value) in new[] { ("tmdb", tmdb), ("imdb", imdb), ("tvdb", tvdb) })
            if (value != null)
                candidates.UnionWith(snapshot.Candidates(kind == "movie" ? "Movie" : "Series", key, value));
        if (candidates.Count > 64) return Conflict();
        var fresh = access.Current(User);
        if (fresh == null || fresh.Id != user.Id) return Forbid();
        var visible = access.VisibleIds(fresh, candidates);
        if (!index.IsCurrent(fresh, snapshot)) return Conflict();
        return Ok(new {
            schema = 1, serverId = host.SystemId, userId = fresh.Id.ToString("N"),
            ids = visible.Select(id => id.ToString("N")).ToArray()
        });
    }

    [HttpGet]
    public async Task<IActionResult> Get(CancellationToken token, [FromQuery] string? since = null,
        [FromQuery] string? revision = null, [FromQuery] int offset = 0, [FromQuery] int limit = 120)
    {
        var user = access.Current(User);
        if (user == null) return Forbid();
        if (limit is < 1 or > 120 || offset < 0 || since is { Length: not 64 }
            || revision is { Length: not 64 } || (offset > 0) != (revision != null)) return BadRequest();
        var snapshot = revision == null ? await index.Read(user, dtos, token) : index.Current(user, revision);
        if (snapshot == null) return Conflict();
        var baseline = since == snapshot.Current.Revision ? snapshot.Current
            : snapshot.Previous.FirstOrDefault(x => x.Revision == since);
        var changes = SpotlightIndex.Diff(snapshot, baseline);
        if (offset > changes.Length) return BadRequest();
        var page = changes.AsSpan(offset, Math.Min(limit, changes.Length - offset)).ToArray();
        var fresh = access.Current(User);
        if (fresh == null) return Forbid();
        if (!index.IsCurrent(fresh, snapshot)) return Conflict();
        return Ok(new {
            schema = 1, pluginVersion = PluginVersion, imageBatchLimit = ImageBatchLimit, groupedCast = true,
            serverId = host.SystemId, userId = user.Id.ToString("N"),
            revision = snapshot.Current.Revision, baseline = baseline?.Revision, offset, total = snapshot.Titles.Count,
            changeCount = changes.Length, items = page.Where(c => c.Row != null).Select(c => snapshot.Project(c.Row!)),
            removed = page.Where(c => c.Row == null).Select(c => c.Id.ToString("N"))
        });
    }

    public sealed record Batch(string Revision, Guid[] Ids);

    [HttpPost("images"), RequestSizeLimit(4096)]
    public async Task<IActionResult> Images([FromBody] Batch request, CancellationToken token)
    {
        var user = access.Current(User);
        if (user == null) return Forbid();
        if (request.Revision is not { Length: 64 } || request.Ids is not { Length: > 0 and <= ImageBatchLimit }
            || request.Ids.Any(id => id == Guid.Empty) || request.Ids.Distinct().Count() != request.Ids.Length)
            return BadRequest();
        if (!await index.ImageSlots.WaitAsync(TimeSpan.FromSeconds(2), token)) return StatusCode(429);
        try
        {
            var snapshot = index.Current(user, request.Revision);
            if (snapshot == null) return Conflict();
            // Person entities can outlive every visible title. The client cannot choose
            // a parent or a path. Each requested image needs a current, visible credit.
            var proofIds = request.Ids.Where(snapshot.Pictures.ContainsKey)
                .Select(id => snapshot.Pictures[id].Title).Distinct().ToArray();
            var allowed = access.VisibleItems(user, proofIds).DistinctBy(x => x.Id).ToDictionary(x => x.Id);
            var cast = new Dictionary<Guid, HashSet<Guid>>();
            if (allowed.Count != proofIds.Length) return Conflict();
            using var output = new MemoryStream();
            output.Write("MFS1"u8);
            var length = new byte[4];
            foreach (var id in request.Ids)
            {
                token.ThrowIfCancellationRequested();
                byte[] jpeg = [];
                if (snapshot.Pictures.TryGetValue(id, out var picture))
                {
                    var title = allowed[picture.Title];
                    var portrait = picture.Title != id;
                    if (portrait)
                    {
                        // PersonInfo.Id identifies a credit on some hosts, not the
                        // person entity returned by /Items. Resolve each cast once.
                        if (!cast.TryGetValue(title.Id, out var ids))
                        {
                            ids = library.GetPeople(title).Where(p => p.Type.ToString() is "Actor" or "GuestStar")
#if NET10_0_OR_GREATER
                                .Select(p => library.GetPersonId(p.Name)).ToHashSet();
#else
                                .Select(p => library.GetPerson(p.Name)?.Id ?? Guid.Empty).ToHashSet();
#endif
                            cast.Add(title.Id, ids);
                        }
                        if (!ids.Contains(id)) return Conflict();
                    }
                    var item = portrait ? library.GetItemById(id) as Person : title;
                    if (item != null && item.GetImageInfo(ImageType.Primary, 0) is { } info)
                    {
                        if (images.GetImageCacheTag(item, info) != picture.Tag) return Conflict();
                        jpeg = await Thumbnail(item, info, portrait, token);
                    }
                }
                output.Write(Encoding.ASCII.GetBytes(id.ToString("N")));
                BinaryPrimitives.WriteInt32BigEndian(length, jpeg.Length);
                output.Write(length);
                output.Write(jpeg);
            }
            var current = access.Current(User);
            if (current == null) return Forbid();
            if (!index.IsCurrent(current, snapshot) || !access.VisibleIds(current, proofIds).SetEquals(proofIds))
                return Conflict();
            return File(output.ToArray(), "application/octet-stream");
        }
        finally { index.ImageSlots.Release(); }
    }

    private async Task<byte[]> Thumbnail(BaseItem item, ItemImageInfo info, bool portrait, CancellationToken token)
    {
        try
        {
            var result = await images.ProcessImage(new ImageProcessingOptions {
                ItemId = item.Id, Item = item, Image = info, ImageIndex = 0,
                MaxWidth = portrait ? 96 : 128, MaxHeight = portrait ? 144 : 192,
                Quality = 70, SupportedOutputFormats = [ImageFormat.Jpg]
            });
            token.ThrowIfCancellationRequested();
            // A disabled encoder or a GIF can make Jellyfin return the original.
            if (result.MimeType != "image/jpeg" || result.Path == info.Path) return [];
            await using var file = System.IO.File.OpenRead(result.Path);
            if (file.Length is < 4 or > 65536) return [];
            var bytes = new byte[file.Length];
            await file.ReadExactlyAsync(bytes, token);
            return bytes;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException)
        {
            return []; // The other images in the batch can still be used.
        }
    }
}
