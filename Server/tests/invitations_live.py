"""Verify invitations, native account creation, and Jellyfin access using only synthetic data."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import secrets
import sqlite3
import time
import uuid


ROOT = "/Mediaflow/v1/invitations"


def compact(value):
    return uuid.UUID(value).hex


def run(client, admin, viewer, libraries, data, server_id, restart):
    call = client.call
    valid_id = libraries["movies"]
    hidden_id = libraries["private"]
    permissions = {
        "allLibraries": False, "libraryIds": [valid_id], "allowDownloads": False,
        "allowTranscoding": False, "allowLiveTv": False,
        "isAdministrator": True, "enableContentDeletion": True,
    }

    def create(config=permissions):
        created = call("POST", ROOT, admin, config, expected=201)
        assert len(created["token"]) == 43
        assert 47.99 < (created["expiresAt"] - time.time()) / 3600 <= 48
        return created["token"]

    assert "invitations" in call("GET", "/Mediaflow/v1/capabilities", admin)["features"]
    assert "invitations" not in call("GET", "/Mediaflow/v1/capabilities", viewer)["features"]
    call("GET", ROOT + "/options", expected=401)
    call("GET", ROOT + "/options", viewer, expected=403)
    call("POST", ROOT, viewer, permissions, expected=403)
    call("POST", ROOT, body=permissions, expected=401)
    call("POST", "/Users/New", viewer, {"Name": "Rejected-viewer", "Password": secrets.token_urlsafe(16)}, expected=403)
    options = call("GET", ROOT + "/options", admin)
    assert compact(options["systemId"]) == compact(server_id)
    assert {row["name"]: compact(row["id"]) for row in options["libraries"]} == {
        name: compact(identifier) for name, identifier in libraries.items()
    }
    call("POST", ROOT, admin, {**permissions, "libraryIds": []}, expected=400)
    call("POST", ROOT, admin, {**permissions, "libraryIds": [str(uuid.uuid4())]}, expected=409)

    connection, result = client.request("GET", ROOT + "/open")
    try:
        assert result.status == 200 and result.getheader("Content-Type").startswith("text/html")
        assert "no-store" in result.getheader("Cache-Control") and "nonce-" in result.getheader("Content-Security-Policy")
        assert result.getheader("Referrer-Policy") == "no-referrer"
        assert b"mediaflow://invite?" in result.read()
    finally:
        connection.close()

    call("POST", ROOT + "/preview", body={"token": "malformed"}, expected=400)
    call("POST", ROOT + "/preview", body={"token": secrets.token_urlsafe(32)}, expected=410)
    expired = create()
    token = create()
    token_hash = hashlib.sha256(token.encode("ascii")).digest()
    with sqlite3.connect(data / "data" / "mediaflow" / compact(server_id) / "mediaflow.db") as database:
        assert database.execute("SELECT COUNT(*) FROM mf_invitations WHERE token_hash = ?", (token_hash,)).fetchone() == (1,)
        database.execute("UPDATE mf_invitations SET expires_at = 0 WHERE token_hash = ?",
                         (hashlib.sha256(expired.encode("ascii")).digest(),))

    restart()
    preview = call("POST", ROOT + "/preview", body={"token": token})
    assert compact(preview["systemId"]) == compact(server_id)
    assert set(preview) == {"systemId", "serverName", "expiresAt"}
    call("POST", ROOT + "/preview", body={"token": expired}, expected=410)

    password = secrets.token_urlsafe(24)
    credentials = {"token": token, "username": "Fixture-admin", "password": password}
    call("POST", ROOT + "/redeem", body={**credentials, "password": "short"}, expected=400)
    call("POST", ROOT + "/redeem", body=credentials, expected=409)
    call("POST", ROOT + "/preview", body={"token": token})
    call("POST", ROOT + "/redeem", body={**credentials, "token": expired}, expected=410)

    names = ("Fixture-invited", "Fixture-invited-alternate")

    def redeem(name):
        connection, result = client.request("POST", ROOT + "/redeem", body={**credentials, "username": name})
        try:
            response = json.loads(result.read()) if result.status == 201 else None
            return name, result.status, response
        finally:
            connection.close()

    with ThreadPoolExecutor(2) as pool:
        outcomes = list(pool.map(redeem, names))
    assert sorted(result[1] for result in outcomes) == [201, 410]
    username, _, result = next(row for row in outcomes if row[1] == 201)
    invited, user_id = client.login(username, password)
    assert compact(result["userId"]) == compact(user_id)
    call("POST", ROOT + "/preview", body={"token": token}, expected=410)
    call("POST", ROOT + "/redeem", body={**credentials, "username": "Fixture-replay"}, expected=410)
    call("GET", ROOT + "/options", invited, expected=403)
    policy = call("GET", "/Users/Me", invited)["Policy"]
    for grant in ("IsAdministrator", "EnableContentDeletion", "EnableAllFolders", "EnableContentDownloading",
                  "EnableLiveTvAccess", "EnableAudioPlaybackTranscoding", "EnableVideoPlaybackTranscoding"):
        assert policy[grant] is False, grant
    assert policy["EnableRemoteAccess"] and policy["EnableMediaPlayback"] and policy["IsHidden"]
    assert list(map(compact, policy["EnabledFolders"])) == [compact(valid_id)]
    visible = call("GET", f"/Users/{user_id}/Views", invited)["Items"]
    assert compact(valid_id) in {compact(item["Id"]) for item in visible}
    assert compact(hidden_id) not in {compact(item["Id"]) for item in visible}
    assert len(call("GET", "/Items?Recursive=true&IncludeItemTypes=Movie", invited)["Items"]) == 16

    all_token = create({"allLibraries": True, "libraryIds": [], "allowDownloads": True,
                        "allowTranscoding": True, "allowLiveTv": True})
    all_name = "Fixture-invited-all"
    call("POST", ROOT + "/redeem", body={**credentials, "token": all_token, "username": all_name}, expected=201)
    all_viewer, _ = client.login(all_name, password)
    all_policy = call("GET", "/Users/Me", all_viewer)["Policy"]
    for grant in ("EnableAllFolders", "EnableContentDownloading", "EnableLiveTvAccess",
                  "EnableAudioPlaybackTranscoding", "EnableVideoPlaybackTranscoding"):
        assert all_policy[grant] is True, grant
    assert len(call("GET", "/Items?Recursive=true&IncludeItemTypes=Movie", all_viewer)["Items"]) == 17
    print("Invitations: native manual creation, administrator and viewer gates, expiry and restart, "
          "concurrent single-use redemption, and enforced Jellyfin policies passed.", flush=True)
