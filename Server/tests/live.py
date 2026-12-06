#!/usr/bin/env python3
"""Start a new loopback-only Jellyfin. All paths, library entries and accounts are disposable."""
import argparse
import contextlib
import hashlib
import http.client
import json
import os
from pathlib import Path
import secrets
import shutil
import signal
import socket
import subprocess
import tempfile
import time
from urllib.parse import urlencode

import index_live
import statistics_live
import statistics_v1_live
import reviews_live


def wait(check, timeout=100):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if result := check():
            return result
        time.sleep(0.3)
    raise RuntimeError("Timed out waiting for fixture")


def fixtures(root, ffmpeg):
    video = root / "pattern.mp4"
    subprocess.run([ffmpeg, "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i", "color=s=128x72:r=5",
                    "-t", "12", "-c:v", "libx264", str(video)], check=True)
    for i in range(17):
        folder = root / ("movies" if i < 16 else "private") / f"Fixture {i:02} (2020)"
        folder.mkdir(parents=True)
        os.link(video, folder / f"{folder.name}.mp4")
        (folder / f"{folder.name}.nfo").write_text(f'<movie><title>Fixture {i:02}</title><year>2020</year>'
            f'{index_live.nfo(i) if i < 16 else "<genre>Drama</genre>"}'
            f'{"<tag>fixture-parental</tag>" if i == 0 else ""}'
            f'<uniqueid type="Tmdb" default="true">{1000+i}</uniqueid></movie>' )
    series = root / "shows" / "Fixture Series (2020)"
    season = series / "Season 01"
    season.mkdir(parents=True)
    os.link(video, season / "Fixture Series S01E01.mp4")
    (series / "tvshow.nfo").write_text('<tvshow><title>Fixture Series</title>'
        '<uniqueid type="Tmdb" default="true">2000</uniqueid></tvshow>')


class Client:
    def __init__(self, port):
        self.port = port
        self.devices = {}

    def request(self, method, path, token=None, body=None, headers=None):
        auth = f'MediaBrowser Client="Fixture", Device="Fixture", DeviceId="{self.devices.get(token, "setup")}", Version="1"'
        if token:
            auth += f', Token="{token}"'
        fields = {"Authorization": auth, **(headers or {})}
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
            fields["Content-Type"] = "application/json"
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=35)
        try:
            connection.request(method, path, body=body, headers=fields)
            return connection, connection.getresponse()
        except BaseException:
            connection.close()
            raise

    def call(self, method, path, token=None, body=None, expected=200):
        connection, response = self.request(method, path, token, body)
        try:
            assert response.status == expected, f"{method} {path.split('?')[0]} returned {response.status}, expected {expected}"
            raw = response.read()
            return json.loads(raw) if raw and expected < 400 else None
        finally:
            connection.close()

    def login(self, name, password, device_id=None):
        device_id = device_id or name
        self.devices[None] = device_id
        auth = self.call("POST", "/Users/AuthenticateByName", body={"Username": name, "Pw": password})
        self.devices[auth["AccessToken"]] = device_id
        return auth["AccessToken"], auth["User"]["Id"]


def check_mirror(client, admin, viewer, model):
    base = "/Mediaflow/v1/models"
    call = client.call
    assert not call("GET", base, viewer)["models"]
    call("GET", base, expected=401)
    call("POST", base + "/harrier/lease", viewer, expected=404)
    call("PUT", base + "/harrier/file", viewer, b"example", 403)
    call("PUT", base + "/harrier/file", admin, b"example", 422)
    # The fixture has 400 MB of quota. The unused second catalog model must fail before reading its body.
    connection, result = client.request("PUT", base + "/ministral/file", admin,
        headers={"Content-Length": "2147023008", "Content-Type": "application/octet-stream"})
    try:
        assert result.status == 507
    finally:
        connection.close()
    if not model:
        return

    # Exercise SHA validation at the correct length with a single modified byte and bounded RAM.
    class Altered:
        def __init__(self, stream):
            self.stream = stream
            self.first = True

        def read(self, size):
            block = self.stream.read(size)
            if block and self.first:
                self.first = False
                return bytes([block[0] ^ 1]) + block[1:]
            return block

    with model.open("rb") as source:
        connection, result = client.request("PUT", base + "/harrier/file", admin, Altered(source),
            {"Content-Length": str(model.stat().st_size), "Content-Type": "application/octet-stream"})
        try:
            assert result.status == 422
        finally:
            connection.close()
    assert not call("GET", base, viewer)["models"]
    with model.open("rb") as source:
        connection, response = client.request("PUT", base + "/harrier/file", admin, source,
            {"Content-Length": str(model.stat().st_size), "Content-Type": "application/octet-stream"})
        try:
            assert response.status == 204, response.status
        finally:
            connection.close()
    info = call("GET", base, viewer)["models"][0]
    lease = call("POST", base + "/harrier/lease", viewer)
    assert info == lease["model"]
    head = {"Authorization": "Bearer " + lease["key"]}
    call("GET", base + "/harrier/file", expected=401)
    for path, authorization in [("/ministral/file", head["Authorization"]), ("/harrier/file", "Bearer invalid")]:
        connection, response = client.request("GET", base + path, headers={"Authorization": authorization})
        try:
            assert response.status == 401
        finally:
            connection.close()
    digest = hashlib.sha256()
    size = info["bytes"]
    for first, last in [(0, 100000), (100001, size - 1)]:
        connection, response = client.request("GET", base + "/harrier/file",
            headers={**head, "Range": f"bytes={first}-{last}"})
        try:
            assert response.status == 206 and response.getheader("Content-Range") == f"bytes {first}-{last}/{size}"
            while block := response.read(256 * 1024):
                digest.update(block)
        finally:
            connection.close()
    assert digest.hexdigest() == info["sha256"]
    print(f"Model: {size} bytes, two HTTP ranges, SHA-256 verified.", flush=True)


def exercise(root, args, port):
    data = root / "data"
    config = root / "config"
    config.mkdir()
    manifest = Path(args.plugin).with_name("meta.json")
    plugin_info = json.loads(manifest.read_text())
    plugin = data / "plugins" / ("Mediaflow_" + plugin_info["version"])
    plugin.mkdir(parents=True)
    shutil.copyfile(args.plugin, plugin / "Mediaflow.Plugin.dll")
    shutil.copyfile(manifest, plugin / "meta.json")
    if args.enhanced:
        je = data / "plugins" / "Jellyfin Enhanced_12.18.0.0"
        je.mkdir()
        shutil.copyfile(args.enhanced, je / "Jellyfin.Plugin.JellyfinEnhanced.dll")
    pc = data / "plugins" / "configurations"
    pc.mkdir()
    (pc / "Mediaflow.Plugin.xml").write_text('<Configuration><EnableModelMirror>true</EnableModelMirror><ModelQuotaBytes>400000000</ModelQuotaBytes></Configuration>')
    (config / "network.xml").write_text('<NetworkConfiguration><InternalHttpPort>' + str(port) +
        '</InternalHttpPort><LocalNetworkAddresses><string>127.0.0.1</string></LocalNetworkAddresses>'
        '<EnableIPv6>false</EnableIPv6><AutoDiscovery>false</AutoDiscovery>'
        '<EnableRemoteAccess>false</EnableRemoteAccess></NetworkConfiguration>')
    fixtures(root, args.ffmpeg)
    client = Client(port)
    call = client.call
    # Keep synthetic titles local even when a host plugin tries to look them up.
    env = {**os.environ, "XDG_DATA_HOME": str(root), "XDG_CONFIG_HOME": str(config),
           "HTTP_PROXY": "http://127.0.0.1:1", "HTTPS_PROXY": "http://127.0.0.1:1", "NO_PROXY": "localhost,127.0.0.1"}
    def start():
        return subprocess.Popen([args.jellyfin, "--datadir", str(data), "--configdir", str(config),
            "--cachedir", str(root / "cache"), "--logdir", str(root / "logs"), "--nowebclient",
            "--ffmpeg", args.ffmpeg], cwd=root, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    def stop(p):
        if p.poll() is None:
            p.send_signal(signal.SIGTERM)
            try:
                p.wait(10)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait()
    def ready():
        if process.poll() is not None:
            raise RuntimeError(f"Local Jellyfin exited with {process.returncode}")
        try:
            info = call("GET", "/System/Info/Public")
            return info if "Version" in info else None
        except (OSError, AssertionError, http.client.HTTPException):
            return False
    process = start()
    try:
        server = wait(ready)
        version = server["Version"]
        declared_abi = plugin_info["targetAbi"]
        assert declared_abi in ("10.11.11.0", "12.4.0.0") and version == declared_abi.removesuffix(".0"), version
        password = secrets.token_urlsafe(24)
        call("GET", "/Startup/User")
        call("POST", "/Startup/User", body={"Name": "Fixture-admin", "Password": password}, expected=204)
        call("POST", "/Startup/Complete", expected=204)
        admin, aid = client.login("Fixture-admin", password)
        password = secrets.token_urlsafe(24)
        call("POST", "/Users/New", admin, {"Name": "Fixture-viewer", "Password": password})
        viewer, uid = client.login("Fixture-viewer", password)
        verify_history = args.area == "statistics-v1" or (
            args.area == "all" and tuple(map(int, plugin_info["version"].split("."))) >= (0, 2, 0, 0)
        )
        if verify_history:
            viewer_second, _ = client.login("Fixture-viewer", password, device_id="Fixture-second-device")
            other_password = secrets.token_urlsafe(24)
            call("POST", "/Users/New", admin, {"Name": "Fixture-other-viewer", "Password": other_password})
            other_viewer, _ = client.login("Fixture-other-viewer", other_password)
        call("GET", "/Mediaflow/v1/capabilities", expected=401)
        caps = call("GET", "/Mediaflow/v1/capabilities", viewer)
        assert caps["apiVersion"] == 1 and set(caps["features"]) >= {"models", "reviews", "index", "statistics"}
        for label, kind in [("movies", "movies"), ("private", "movies"), ("shows", "tvshows")]:
            params = urlencode(dict(name=label, collectionType=kind, paths=str(root / label), refreshLibrary="false"))
            providers = [dict(Type=t, MetadataFetchers=[], ImageFetchers=[]) for t in ["Movie","Series","Season","Episode"]]
            call("POST", "/Library/VirtualFolders?" + params, admin, {"LibraryOptions": {
                "TypeOptions": providers, "EnableRealtimeMonitor": False, "EnableChapterImageExtraction": False}},
                expected=204)
        call("POST", "/Library/Refresh", admin, expected=204)
        def titles(kind, token):
            return call("GET", f"/Items?Recursive=true&IncludeItemTypes={kind}&Fields=ProviderIds&SortBy=SortName", token)["Items"]
        def indexed_movies():
            rows = titles("Movie", admin)
            return rows if len(rows) == 17 and all("Tmdb" in r.get("ProviderIds", {}) for r in rows) else None
        all_movies = wait(indexed_movies)
        all_movies.sort(key=lambda i: int(i["ProviderIds"]["Tmdb"]))
        movies = [i["Id"].replace("-", "") for i in all_movies[:16]]
        hidden = all_movies[-1]["Id"].replace("-", "")
        series = [i["Id"].replace("-", "") for i in wait(lambda: titles("Series", admin))]
        libs = {row["Name"]:row["ItemId"] for row in call("GET", "/Library/VirtualFolders", admin)}
        policy = call("GET", "/Users/Me", viewer)["Policy"]
        def allow(names, blocked_tags=()):
            updated = {**policy, "EnableAllFolders": False, "EnabledFolders": [libs[k] for k in names], "IsHidden": False,
                       "BlockedTags": list(blocked_tags)}
            call("POST", f"/Users/{uid}/Policy", admin, updated, 204)
        allow(["movies", "shows"])
        assert len(titles("Movie", viewer)) == 16
        if args.enhanced and args.area in ("all", "reviews"):
            reviews_live.seed_enhanced(data, movies, series, aid, uid)
        profile_count = 3 if verify_history else 2
        print(f"Jellyfin {version}: {profile_count} fixture profiles, 17 synthetic movies, one series.", flush=True)
        if verify_history:
            def restart():
                nonlocal process
                stop(process)
                process = start()
                wait(ready)

            statistics_v1_live.run(client, admin, viewer, viewer_second, other_viewer, movies, server["Id"], restart)
            if args.area == "statistics-v1":
                return
        if args.area == "models":
            check_mirror(client, admin, viewer, args.model)
            return
        if args.area == "reviews":
            reviews_live.run(call, admin, viewer, movies, series, enhanced=bool(args.enhanced))
            return
        if args.area == "index":
            index_live.run(call, admin, viewer, movies)
            return
        statistics_live.run(call, admin, viewer, movies, request=client.request)
        if args.area == "statistics": return
        print("Statistics playback, history, aggregate and authorization checks passed.", flush=True)
        reviews_live.run(call, admin, viewer, movies, series, enhanced=bool(args.enhanced))
        index_live.run(call, admin, viewer, movies)
        call("GET", "/Mediaflow/v1/reviews/items/" + hidden, viewer, expected=404)
        assert hidden not in call("GET", f"/Mediaflow/v1/reviews/ratings?ids={hidden}", viewer)["ratings"]
        first = call("GET", "/Mediaflow/v1/index?limit=1&vectors=false", viewer)
        allow(["movies", "shows"], blocked_tags=["fixture-parental"])
        prior_page = urlencode({"after": first["next"], "revision": first["revision"]})
        call("GET", "/Mediaflow/v1/index?" + prior_page, viewer, expected=409)
        assert len(titles("Movie", viewer)) == 15
        assert movies[0] not in call("GET", "/Mediaflow/v1/reviews/ratings?ids=" + movies[0], viewer)["ratings"]
        assert movies[0] not in {r["item"]["Id"] for r in call("GET", "/Mediaflow/v1/index?vectors=false", viewer)["rows"]}
        assert not call("GET", "/Mediaflow/v1/statistics/self/history", viewer)["rows"]
        allow(["shows"])
        assert len(titles("Movie", viewer)) == 0
        assert not call("GET", "/Mediaflow/v1/reviews/ratings?ids=" + movies[1], viewer)["ratings"]
        assert not call("GET", "/Mediaflow/v1/statistics/self/history", viewer)["rows"]
        assert not call("GET", "/Mediaflow/v1/index?vectors=false", viewer)["rows"]
        allow(["movies", "shows"])
        check_mirror(client, admin, viewer, args.model)
        stop(process)
        if os.getenv("MEDIAFLOW_HARRIER_WORKER"):
            index_live.interrupt_fixture(data, movies)
        batch_size = len(movies) - 2
        for size, source in [(1, "Enhanced"), (1, "Mediaflow"), (batch_size, "Mediaflow"), (batch_size, "Enhanced")]:
            if source == "Enhanced" and not args.enhanced:
                continue
            stop(process)
            process = start()
            wait(ready)
            reviews_live.benchmark(call, admin, movies, bool(args.enhanced), [size], "fresh process", only=source)
        assert call("GET", "/Mediaflow/v1/statistics/self/history", viewer)["rows"]
        assert call("GET", "/Mediaflow/v1/reviews/ratings?ids=" + movies[1], viewer)["ratings"]
        if args.model: assert call("GET", "/Mediaflow/v1/models", viewer)["models"]
        index_live.recover_and_remove(root, call, admin, viewer, movies)
        print("ACL changes, item removal and Jellyfin restart passed.", flush=True)
    finally:
        stop(process)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("jellyfin", "ffmpeg", "plugin"):
        parser.add_argument("--"+name, required=True, type=lambda s: str(Path(s).resolve(strict=True)))
    parser.add_argument("--enhanced", type=Path)
    parser.add_argument("--model", type=Path)
    parser.add_argument("--area", choices=["all", "models", "reviews", "index", "statistics", "statistics-v1"], default="all")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="mediaflow-live-") as directory:
        with contextlib.closing(socket.socket()) as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        exercise(Path(directory), args, port)


if __name__ == "__main__":
    main()
