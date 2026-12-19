using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Mediaflow.Plugin.Statistics;
using Microsoft.AspNetCore.WebUtilities;
using Microsoft.Data.Sqlite;

namespace Mediaflow.Plugin.Invitations;

public sealed record InvitationPermissions(
    bool AllLibraries,
    Guid[]? LibraryIds,
    bool AllowDownloads,
    bool AllowTranscoding,
    bool AllowLiveTv);

internal sealed record Invitation(Guid Creator, InvitationPermissions Permissions, long ExpiresAt);

public sealed class InvitationStore
{
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);
    private readonly PluginDatabase _db;

    public InvitationStore(PluginDatabase db)
    {
        _db = db;
        using var connection = _db.Open();
        connection.Execute("""
            CREATE TABLE IF NOT EXISTS mf_invitations (
                token_hash BLOB PRIMARY KEY NOT NULL,
                creator TEXT NOT NULL,
                permissions TEXT NOT NULL,
                expires_at INTEGER NOT NULL,
                claimed INTEGER NOT NULL DEFAULT 0
            ) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS mf_invitations_expiry ON mf_invitations(expires_at);
            """);
    }

    internal (string Token, long ExpiresAt) Create(Guid creator, InvitationPermissions permissions)
    {
        var token = WebEncoders.Base64UrlEncode(RandomNumberGenerator.GetBytes(32));
        var now = DateTimeOffset.UtcNow;
        var expiry = now.AddHours(48).ToUnixTimeSeconds();
        using var connection = _db.Open();
        using var tx = connection.BeginTransaction();
        tx.Execute("DELETE FROM mf_invitations WHERE expires_at <= $now", ("now", now.ToUnixTimeSeconds()));
        tx.Execute("""
            INSERT INTO mf_invitations(token_hash, creator, permissions, expires_at)
            VALUES($hash, $creator, $permissions, $expiry)
            """, ("hash", Hash(token)), ("creator", creator.ToString("N")),
            ("permissions", JsonSerializer.Serialize(permissions, Json)), ("expiry", expiry));
        tx.Commit();
        return (token, expiry);
    }

    internal Invitation? Find(string token)
    {
        using var connection = _db.Open();
        using var command = connection.Command("""
            SELECT creator, permissions, expires_at FROM mf_invitations
            WHERE token_hash = $hash AND claimed = 0 AND expires_at > $now
            """, ("hash", Hash(token)), ("now", DateTimeOffset.UtcNow.ToUnixTimeSeconds()));
        return Read(command);
    }

    // The write and the availability check are one SQLite operation. Keep the claim if the
    // account insert may have committed even if Jellyfin or the client lost the response.
    internal Invitation? Claim(string token)
    {
        using var connection = _db.Open();
        using var command = connection.Command("""
            UPDATE mf_invitations SET claimed = 1
            WHERE token_hash = $hash AND claimed = 0 AND expires_at > $now
            RETURNING creator, permissions, expires_at
            """, ("hash", Hash(token)), ("now", DateTimeOffset.UtcNow.ToUnixTimeSeconds()));
        return Read(command);
    }

    internal void Release(string token)
    {
        using var connection = _db.Open();
        connection.Execute("UPDATE mf_invitations SET claimed = 0 WHERE token_hash = $hash",
            ("hash", Hash(token)));
    }

    internal static bool IsToken(string? token) =>
        token is { Length: 43 } && token.All(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '_');

    private static byte[] Hash(string token) => SHA256.HashData(Encoding.ASCII.GetBytes(token));

    private static Invitation? Read(SqliteCommand command)
    {
        using var reader = command.ExecuteReader();
        return reader.Read() ? new(Guid.Parse(reader.GetString(0)),
            JsonSerializer.Deserialize<InvitationPermissions>(reader.GetString(1), Json)!,
            reader.GetInt64(2)) : null;
    }
}
