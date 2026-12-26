#!/usr/bin/env python3
"""Install one Optimizer ZIP into a disposable loopback Jellyfin and test the app API."""
import argparse
import contextlib
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import socket
import subprocess
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import time
from threading import Thread
from uuid import UUID
import tempfile
from urllib.parse import quote, urlencode
from zipfile import ZipFile

API = "/MediaflowOptimizer/v1"
GUID = "8c73466f-94f2-4c06-a9a1-eb29a96b50d0"


def wait(check, timeout=100):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if result := check():
            return result
        time.sleep(0.3)
    raise RuntimeError("Timed out waiting for fixture")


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


@contextlib.contextmanager
def repository(args, info):
    """Replace only the feed URLs with a disposable server, checking the actual ZIP checksum."""
    entry, = json.loads(args.repository.read_text())
    version = entry["versions"][0]
    assert entry["guid"] == GUID and entry["name"] == info["name"]
    assert version["version"] == info["version"] and version["targetAbi"] == info["targetAbi"]
    assert version["sourceUrl"].endswith("/" + args.package.name)
    assert entry["imageUrl"].endswith("/" + info["imagePath"])
    data = args.package.read_bytes()
    assert hashlib.md5(data, usedforsecurity=False).hexdigest() == version["checksum"].lower()
    with ZipFile(args.package) as package:
        payloads = {"/package.zip": data, "/mediaflow.png": package.read(info["imagePath"])}

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path not in payloads:
                self.send_error(404)
                return
            body = payloads[self.path]
            self.send_response(200)
            self.send_header("Content-Type", "application/json" if self.path.endswith(".json") else "application/octet-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as httpd:
        base = f"http://127.0.0.1:{httpd.server_port}"
        version["sourceUrl"] = base + "/package.zip"
        entry["imageUrl"] = base + "/mediaflow.png"
        payloads["/manifest.json"] = json.dumps([entry]).encode()
        thread = Thread(target=httpd.serve_forever, daemon=True)
        thread.start()
        try:
            yield base + "/manifest.json"
        finally:
            httpd.shutdown()
            thread.join()


def install(source, root, guid):
    with ZipFile(source) as package:
        info = json.loads(package.read("meta.json"))
        assert info["guid"] == guid and package.testzip() is None
        assert info["name"] in ("Mediaflow", "Mediaflow Optimizer") and info["version"].replace(".", "").isdigit()
        folder = root / "data/plugins" / (info["name"] + "_" + info["version"])
        folder.mkdir(parents=True)
        # Only load the named plugin files, with no arbitrary paths from the ZIP.
        for name in ["meta.json", info["imagePath"], *info["assemblies"]]:
            assert Path(name).name == name and name not in ("", ".", "..")
            (folder / name).write_bytes(package.read(name))
        return info


def fixtures(root, ffmpeg):
    sample = root / "sample.mkv"
    subprocess.run([ffmpeg, "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i", "color=s=128x72:r=5",
                    "-f", "lavfi", "-i", "anullsrc=r=44100:cl=stereo", "-t", "8", "-c:v", "libx264",
                    "-threads", "1", "-c:a", "aac", "-metadata:s:a:0", "language=eng", sample], check=True)
    for folder, title in [("Movies", "Alpha"), ("Movies", "Beta"), ("Excluded", "Hidden")]:
        directory = root / folder / title
        directory.mkdir(parents=True)
        (directory / (title + ".mkv")).write_bytes(sample.read_bytes())
        (directory / (title + ".nfo")).write_text(f"<movie><title>{title}</title><year>2025</year></movie>")
        if title == "Alpha":
            (directory / "Alpha-trailer.mkv").write_bytes(sample.read_bytes())
            (directory / "Alpha.ru.srt").write_text("1\n00:00:00,000 --> 00:00:01,000\nTest\n")


def snapshot(root):
    return {p.relative_to(root): (p.stat().st_mtime_ns, hashlib.sha256(p.read_bytes()).digest() if p.is_file() else None)
            for label in ["Movies", "Excluded"] for p in (root / label).rglob("*")}


@contextlib.contextmanager
def server(args, root, client, info):
    env = {k: os.environ[k] for k in ("PATH", "SystemRoot", "WINDIR") if k in os.environ}
    env.update(HOME=str(root), XDG_DATA_HOME=str(root), XDG_CONFIG_HOME=str(root / "config"),
               DOTNET_PROCESSOR_COUNT="2", DOTNET_CLI_TELEMETRY_OPTOUT="1",
               HTTP_PROXY="http://127.0.0.1:1", HTTPS_PROXY="http://127.0.0.1:1", NO_PROXY="localhost,127.0.0.1")
    process = subprocess.Popen([args.jellyfin, "--datadir", root / "data", "--configdir", root / "config",
                                "--cachedir", root / "cache", "--logdir", root / "logs",
                                "--nowebclient", "--ffmpeg", args.ffmpeg], cwd=root, env=env,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def ready():
        if process.poll() is not None:
            raise RuntimeError(f"Fixture server exited with status {process.returncode}")
        try:
            state = client.call("GET", "/System/Info/Public")
            return state if "Version" in state else None
        except (OSError, AssertionError, http.client.HTTPException):
            return None

    try:
        state = wait(ready)
        assert state["Version"] == info["targetAbi"].removesuffix(".0")
        yield
    except Exception:
        # A failed fixture must never print paths, auth headers or entire host log lines.
        for log in (root / "logs").glob("*.log"):
            diagnostics = re.findall(r"\b[A-Za-z]+Exception\b|[Ii]nsufficient free space|[Nn]ot enough free space",
                                     log.read_text(encoding="utf-8", errors="replace"))
            if diagnostics:
                print("Jellyfin diagnostic types:", diagnostics[-10:], flush=True)
        raise
    finally:
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(15)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


def exercise(args, root):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    client = Client(port)
    call = client.call
    config = root / "config"
    config.mkdir()
    (config / "network.xml").write_text(
        f"<NetworkConfiguration><InternalHttpPort>{port}</InternalHttpPort>"
        "<LocalNetworkAddresses><string>127.0.0.1</string></LocalNetworkAddresses>"
        "<EnableIPv6>false</EnableIPv6><AutoDiscovery>false</AutoDiscovery>"
        "<EnableRemoteAccess>false</EnableRemoteAccess></NetworkConfiguration>")
    if args.repository:
        with ZipFile(args.package) as package:
            info = json.loads(package.read("meta.json"))
    else:
        info = install(args.package, root, GUID)
    assert info["guid"] == GUID and info["autoUpdate"]
    fixtures(root, args.ffmpeg)
    password = secrets.token_urlsafe(24)
    with server(args, root, client, info):
        call("GET", "/Startup/User")
        call("POST", "/Startup/User", body={"Name": "Fixture-admin", "Password": password}, expected=204)
        call("POST", "/Startup/Complete", expected=204)
        admin, _ = client.login("Fixture-admin", password)
        other = secrets.token_urlsafe(24)
        call("POST", "/Users/New", admin, {"Name": "Fixture-viewer", "Password": other})
        viewer, _ = client.login("Fixture-viewer", other)
        if args.repository:
            with repository(args, info) as url:
                call("POST", "/Repositories", admin, [{"Name": info["name"], "Url": url, "Enabled": True}], expected=204)
                name = quote(info["name"])
                package = call("GET", f"/Packages/{name}?assemblyGuid={GUID}", admin)
                assert UUID(package["guid"]) == UUID(GUID)
                query = urlencode(dict(assemblyGuid=GUID, version=info["version"], repositoryUrl=url))
                call("POST", f"/Packages/Installed/{name}?{query}", viewer, expected=403)
                call("POST", f"/Packages/Installed/{name}?{query}", admin, expected=204)
    with server(args, root, client, info):
        admin, _ = client.login("Fixture-admin", password)
        viewer, _ = client.login("Fixture-viewer", other)
        installed, = [p for p in call("GET", "/Plugins", admin) if UUID(p["Id"]) == UUID(GUID)]
        assert installed["Status"] == "Active" and installed["Version"] == info["version"]
        for method, route, body in [("GET", "/status", None), ("GET", "/findings", None),
                                    ("POST", "/scan", None), ("POST", "/cancel", None),
                                    ("POST", "/libraries", {"ids": [], "keepLanguages": ["eng"]})]:
            call(method, API + route, body=body, expected=401)
            call(method, API + route, viewer, body, expected=403)
        for label in ["Movies", "Excluded"]:
            query = urlencode(dict(name=label, collectionType="movies", paths=str(root / label), refreshLibrary="false"))
            call("POST", "/Library/VirtualFolders?" + query, admin, {"LibraryOptions": {
                "TypeOptions": [{"Type": "Movie", "MetadataFetchers": [], "ImageFetchers": []}],
                "EnableRealtimeMonitor": False, "EnableChapterImageExtraction": False}}, expected=204)
        call("POST", "/Library/Refresh", admin, expected=204)
        wait(lambda: len(call("GET", "/Items?Recursive=true&IncludeItemTypes=Movie", admin)["Items"]) == 3)
        wait(lambda: not any(t["Key"] == "RefreshLibrary" and t["State"] != "Idle"
                             for t in call("GET", "/ScheduledTasks", admin) if "Key" in t))
        state = call("GET", API + "/status", admin)
        assert state["apiVersion"] == 1 and state["version"] == info["version"] and state["readOnly"]
        assert state["probeAvailable"] and not any(lib["enabled"] for lib in state["libraries"])
        assert len(state["libraries"]) == 2
        library = next(lib["id"] for lib in state["libraries"] if lib["name"] == "Movies")
        selection = {"ids": [library], "keepLanguages": ["rus", "eng"]}
        call("POST", API + "/libraries", admin, selection, expected=204)
        before = snapshot(root)

        def scan():
            call("POST", API + "/scan", admin, expected=204)
            wait(lambda: not call("GET", API + "/status", admin)["running"])
            result = call("GET", API + "/status", admin)
            assert not result.get("error"), result.get("error")
            assert result["scanned"] >= 3 and result["updatedUtc"]
            return result

        scan()
        page = call("GET", API + "/findings?offset=0&limit=50&dismissed=false", admin)
        rows = page["rows"]
        assert len(rows) == page["total"] > 1
        assert all(r["library"] == "Movies" and not r["dismissed"] for r in rows)
        assert all(r["category"] != "probe" for r in rows)
        assert any(r["kind"] == "trailer" and r["category"] == "trailer" for r in rows)
        assert any(r["kind"] == "movie" and r["category"] == "path" for r in rows)
        assert all(r["videoCodec"] == "h264" and r["width"] == 128 and r["height"] == 72 for r in rows)
        assert str(root) not in json.dumps(page) and "Hidden" not in json.dumps(page)
        assert call("GET", API + "/findings?limit=1&offset=1", admin)["rows"] == rows[1:2]
        finding = API + "/findings/" + rows[0]["id"]
        call("POST", finding + "/dismiss", viewer, expected=403)
        call("POST", finding + "/dismiss", admin, expected=204)
        assert scan()["reused"] >= 3
        assert call("GET", API + "/findings?dismissed=true", admin)["total"] == 1
        assert snapshot(root) == before

    if args.mediaflow:
        main = install(args.mediaflow, root, "61d43891-8aa9-4225-ba91-a091eace7262")
        assert main["targetAbi"] == info["targetAbi"]
    with server(args, root, client, info):
        admin, _ = client.login("Fixture-admin", password)
        if args.mediaflow:
            assert "statistics" in call("GET", "/Mediaflow/v1/capabilities", admin)["features"]
        dismissed = call("GET", API + "/findings?dismissed=true", admin)
        assert dismissed["total"] == 1 and dismissed["rows"][0]["id"] == rows[0]["id"]
        call("POST", finding + "/restore", admin, expected=204)
        assert call("GET", API + "/findings", admin)["total"] == len(rows)
        call("POST", API + "/libraries", admin, {**selection, "ids": []}, expected=204)
        assert call("GET", API + "/findings", admin)["total"] == 0
    assert snapshot(root) == before
    print(f"PASS {info['targetAbi']} Optimizer {info['version']}, {len(rows)} findings, "
          f"401/403, library scope, probe, trailer, paging, repeat scan, restart, dismiss/restore, "
          f"media hashes & mtimes unchanged, catalog: {bool(args.repository)}, co-installed Mediaflow: {bool(args.mediaflow)}", flush=True)


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Enable Python assertions for the test")
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ["jellyfin", "ffmpeg", "package", "mediaflow", "repository"]:
        parser.add_argument("--" + name, type=lambda s: Path(s).resolve(strict=True), required=name not in ("mediaflow", "repository"))
    with tempfile.TemporaryDirectory(prefix="optimizer-test-") as directory:
        exercise(parser.parse_args(), Path(directory).resolve())
