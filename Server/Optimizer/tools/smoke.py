#!/usr/bin/env python3
"""Install or upgrade Optimizer in a disposable loopback Jellyfin and test the app API."""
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
ALPHA = {"Alpha.mkv", "Alpha-trailer.mkv"}
GROUP = ALPHA | {"Beta.mkv"}
ALL_MOVIES = GROUP | {"Gamma.mkv", "Delta.mkv"}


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
    # Prefix siblings, a second physical root of the same library, and a separate library.
    for folder, title in [("Archive/Группа 1", "Alpha"), ("Archive/Группа 1", "Beta"),
                          ("Archive/Группа 10", "Gamma"), ("Extra", "Delta"), ("Excluded", "Hidden")]:
        directory = root / folder / title
        directory.mkdir(parents=True)
        (directory / (title + ".mkv")).write_bytes(sample.read_bytes())
        (directory / (title + ".nfo")).write_text(f"<movie><title>{title}</title><year>2025</year></movie>")
        if title == "Alpha":
            subtitle = root / "demo.srt"
            subtitle.write_text("1\n00:00:00,000 --> 00:00:01,000\nTest\n")
            subprocess.run([ffmpeg, "-nostdin", "-loglevel", "error", "-i", sample, "-i", subtitle,
                            "-map", "0:v", "-map", "0:a", "-map", "0:a", "-map", "1:s", "-map", "1:s",
                            "-c", "copy", "-metadata:s:a:1", "language=fra", "-metadata:s:s:0", "language=eng",
                            "-metadata:s:s:1", "language=fra", "-disposition:a:0", "default",
                            "-disposition:a:1", "0", "-disposition:s:0", "0", "-disposition:s:1", "forced",
                            directory / "Alpha-trailer.mkv"], check=True)
            (directory / "Alpha.ru.srt").write_text("1\n00:00:00,000 --> 00:00:01,000\nTest\n")
        if title == "Beta":
            subprocess.run([ffmpeg, "-nostdin", "-loglevel", "error", "-y", "-i", sample,
                            "-map", "0:v", "-map", "0:a", "-map", "0:a", "-c", "copy",
                            "-metadata:s:a:1", "language=rus", "-metadata:s:a:1", "title=Дубляж | not-for-report",
                            "-disposition:a:0", "default", "-disposition:a:1", "0", directory / "Beta.mkv"], check=True)


def snapshot(root):
    return {p.relative_to(root): (p.stat().st_mtime_ns, hashlib.sha256(p.read_bytes()).digest() if p.is_file() else None)
            for label in ["Archive", "Extra", "Excluded"] for p in (root / label).rglob("*")}


def register_libraries(call, root, admin):
    for label, paths in [("Movies", ["Archive", "Extra"]), ("Excluded", ["Excluded"])]:
        query = urlencode(dict(name=label, collectionType="movies", refreshLibrary="false"))
        call("POST", "/Library/VirtualFolders?" + query, admin, {"LibraryOptions": {
            "PathInfos": [{"Path": str(root / path)} for path in paths],
            "TypeOptions": [{"Type": "Movie", "MetadataFetchers": [], "ImageFetchers": []}],
            "EnableRealtimeMonitor": False, "EnableChapterImageExtraction": False}}, expected=204)
    call("POST", "/Library/Refresh", admin, expected=204)
    wait(lambda: len(call("GET", "/Items?Recursive=true&IncludeItemTypes=Movie", admin)["Items"]) == 5)
    wait(lambda: not any(t["Key"] == "RefreshLibrary" and t["State"] != "Idle"
                         for t in call("GET", "/ScheduledTasks", admin) if "Key" in t))


def selection_for(state):
    library = next(lib["id"] for lib in state["libraries"] if lib["name"] == "Movies")
    return {"ids": [library], "keepLanguages": ["fra", "rus"]}


def check_folders(call, root, admin, state, selection):
    movies, = [lib for lib in state["libraries"] if lib["name"] == "Movies"]
    excluded, = [lib for lib in state["libraries"] if lib["name"] == "Excluded"]
    assert len(movies["roots"]) == movies["rootCount"] == 2
    assert len(excluded["roots"]) == excluded["rootCount"] == 1
    assert all(r["name"] and "/" not in r["name"] and "\\" not in r["name"] for r in movies["roots"])
    root_id, = [r["id"] for r in movies["roots"] if r["name"].endswith("Archive")]
    location = dict(libraryId=movies["id"], rootId=root_id, relative="")

    def browse(expected=200, **values):
        query = urlencode({**location, **values})
        return call("GET", API + "/folders?" + query, admin, expected=expected)

    link = root / "Archive" / "link"
    link.symlink_to(root / "Excluded", target_is_directory=True)
    try:
        for offset, name in enumerate(["Группа 1", "Группа 10"]):
            page = browse(offset=offset, limit=1)
            assert page["rows"] == [{"name": name, "relative": name}] and page["hasMore"] == (offset == 0)
        match = browse(search=" пА 10 ", limit=1)
        assert match["rows"] == [{"name": "Группа 10", "relative": "Группа 10"}] and not match["hasMore"]
        assert browse(search="пА 10", offset=1)["rows"] == []
        assert browse(search="x" * 128)["rows"] == []
        browse(search="x" * 129, expected=400)
        assert browse(relative="Группа 1")["rows"] == [
            {"name": name, "relative": "Группа 1/" + name} for name in ("Alpha", "Beta")]
        for bad in [{"relative": p} for p in ("..", "../Excluded", "/Excluded", "a\\b", "link", "link/Hidden")] + [
                {"rootId": excluded["roots"][0]["id"]}]:
            browse(expected=400, **bad)
            call("POST", API + "/libraries", admin, {**selection, "folders": [{**location, **bad}]}, expected=400)
    finally:
        link.unlink()
    group = {**location, "relative": "Группа 1"}
    for bad in [{"startAt": 0}, {"limit": -1}, {"limit": 100001}, {"folders": [location, group]}]:
        call("POST", API + "/libraries", admin, {**selection, **bad}, expected=400)
    assert call("GET", API + "/status", admin)["revision"] == state["revision"]
    return group


def check_dashboard(client, admin, info):
    names = [f"MediaflowOptimizer-{info['version']}", info["name"]]
    pages = client.call("GET", "/web/ConfigurationPages", admin)
    assert set(names) <= {page["Name"] for page in pages}
    contents = []
    for name in names:
        route = "/web/ConfigurationPage?" + urlencode({"name": name})
        connection, response = client.request("GET", route, admin)
        try:
            assert response.status == 200 and "text/html" in response.getheader("Content-Type", "")
            html = response.read()
            assert all(key in html for key in (b"mfoResume", b"mfoDubState", b"mfoCategories", b"mfoScope",
                                               b"mfoTabOptimize", b"mfoJustTrailers", b"trailers/preview", b"trailers/start"))
            assert b"replaceAnyway" in html and "Всё равно заменить".encode() in html and "Оставить оригинал".encode() in html
            assert b"allowPlayback" in html and "Кодировать сейчас".encode() in html
            assert b"trailers/frame" in html and b"trailers/storage" in html and "Сравнить кадры".encode() in html
            assert b"mfoSkipChecked" in html and b"trailers/metrics" in html
            assert b"finishToken" in html and "УДАЛИТЬ".encode() not in html
            contents.append(html)
        finally:
            connection.close()
    assert contents[0] == contents[1]


def check_reports(call, admin, page):
    rows = page["rows"]
    assert sum(page["counts"].values()) == page["total"]
    for kind in ("video", "path", "trailer", "tracks", "disc", "probe"):
        matching = [r for r in rows if r["category"] == kind]
        for offset in (0, 1):
            filtered = call("GET", API + f"/findings?category={kind}&limit=1&offset={offset}", admin)
            assert filtered["total"] == len(matching) == page["counts"].get(kind, 0)
            assert filtered["rows"] == matching[offset:offset+1] and filtered["counts"] == page["counts"]
    for query in ("category=nonsense", "category=video&inventory=true", "dubbing=unknown", "inventory=true&dubbing=x"):
        call("GET", API + "/findings?" + query, admin, expected=400)
    for flag in ("present", "later"):
        found = call("GET", API + "/findings?inventory=true&dubbing=" + flag, admin)
        assert found["total"] == 1 and "not-for-report" not in json.dumps(found)
        dub, = found["rows"]
        assert dub["fileName"] == "Beta.mkv"
        assert dub["dubbing"] == dict(language="rus", state="later", position=2, defaultPositions=[1])
        assert [t["language"] for t in dub["media"]["audio"]] == ["eng", "rus"]
        assert dub["media"]["durationSeconds"] > 0 and dub["media"]["bitrate"] > 0
    absent = call("GET", API + "/findings?inventory=true&dubbing=absent", admin)
    assert {r["fileName"] for r in absent["rows"]} == ALL_MOVIES - {"Beta.mkv"}
    assert call("GET", API + "/findings?inventory=true&dubbing=unknown", admin)["total"] == 0


def check_trailers(call, admin, selection, group, full):
    def configure(**fields):
        body = {**selection, "trailersOnly": True, "folders": [group], "startAt": 1, "limit": 1, **fields}
        call("POST", API + "/libraries", admin, body, expected=204)
        return call("GET", API + "/status", admin)

    def run(state, expected):
        call("POST", API + "/scan?revision=" + state["revision"], admin, expected=204)
        wait(lambda: not call("GET", API + "/status", admin)["running"])
        status = call("GET", API + "/status", admin)
        assert status["phase"] == "completed" and status["trailersOnly"]
        assert status["scanned"] == status["processedTitles"] == len(expected)
        files = call("GET", API + "/findings?inventory=true", admin)
        assert {r["fileName"] for r in files["rows"]} == expected
        advice = call("GET", API + "/findings", admin)
        assert all(r["kind"] == "trailer" and r["category"] not in ("path", "video")
                   for r in advice["rows"] + files["rows"])
        return status

    call("POST", API + "/libraries", admin, {**selection, "dubLanguage": "eng"}, expected=400)
    limited = configure(dubLanguage="fra")
    assert limited["revision"] != full["revision"] and limited["dubLanguage"] == "fra" and not limited["updatedUtc"]
    call("POST", API + "/scan?revision=" + full["revision"], admin, expected=409)
    call("POST", API + "/libraries", admin, selection, expected=204)
    assert call("GET", API + "/status", admin)["revision"] == limited["revision"]
    run(limited, {"Alpha-trailer.mkv"})
    assert call("GET", API + "/findings?inventory=true", admin)["rows"][0]["dubbing"]["language"] == "fra"
    other = configure(dubLanguage="rus")
    assert not other["updatedUtc"]
    assert run(other, {"Alpha-trailer.mkv"})["reused"] == 1
    run(configure(startAt=2), set())
    run(configure(folders=[{**group, "relative": "Группа 1/Beta"}]), set())
    restored = configure(folders=[], trailersOnly=False, limit=0)
    assert restored["revision"] == full["revision"] and restored["runId"] == full["runId"]
    assert call("GET", API + "/findings?inventory=true", admin)["total"] == len(ALL_MOVIES)


def check_resume(client, admin, viewer, item, selection, prior):
    call = client.call
    password = secrets.token_urlsafe(24)
    call("POST", "/Users/New", admin, {"Name": "Fixture-admin2", "Password": password})
    other, user_id = client.login("Fixture-admin2", password)
    policy = call("GET", "/Users/Me", other)["Policy"]
    call("POST", f"/Users/{user_id}/Policy", admin, {**policy, "IsAdministrator": True}, expected=204)
    other, _ = client.login("Fixture-admin2", password, device_id="Fixture-admin2-promoted")

    def status():
        return call("GET", API + "/status", admin)

    def resume(run_id, expected, token=admin):
        call("POST", API + "/resume?" + urlencode({"runId": run_id}), token, expected=expected)

    def start_paused():
        call("POST", API + "/scan", admin, expected=204)
        wait(lambda: status()["paused"], timeout=10)
        state = status()
        assert state["running"] and state["phase"] == "paused" and state["currentLibrary"] == "Movies"
        assert state["canResume"] and not state["reducedLoad"] and re.fullmatch("[0-9a-fA-F]{32}", state["runId"])
        assert state["startedUtc"] and state["currentTitle"] is None
        assert state["indexedTitles"] == state["processedTitles"] == 0
        return state["runId"]

    def cancel(run_id, report):
        call("POST", API + "/cancel", admin, expected=204)
        wait(lambda: not status()["running"])
        state = status()
        assert state["phase"] == "cancelled" and not state["canResume"] and not state["reducedLoad"]
        assert call("GET", API + "/findings", admin)["runId"] == report["runId"]
        resume(run_id, 409)

    resume(prior["runId"], 409)
    playing = {"ItemId": item, "MediaSourceId": item, "PlaySessionId": secrets.token_hex(16),
               "PlayMethod": "DirectPlay", "CanSeek": True, "PositionTicks": 0}
    call("POST", "/Sessions/Playing", viewer, playing, expected=204)
    try:
        controls = call("GET", API + "/trailers", admin)
        assert controls["playing"]
        call("POST", API + "/trailers/profile", admin, controls["profile"], expected=409)
        run_id = start_paused()
        call("POST", API + "/scan", admin, expected=409)
        call("POST", API + "/libraries", admin, selection, expected=409)
        resume(run_id, 401, None)
        resume(run_id, 403, viewer)
        hidden = call("GET", API + "/status", other)
        assert hidden["busy"] and not hidden["running"] and not hidden["canResume"]
        assert hidden["runId"] != run_id
        resume(run_id, 409, other)
        call("POST", API + "/resume", admin, expected=400)
        for invalid in ("x" * 32, run_id[:-1], str(UUID(run_id))):
            resume(invalid, 400)
        resume(prior["runId"], 409)
        assert status()["paused"]

        started = time.monotonic()
        resume(run_id, 204)
        state = status()
        assert state["running"] and state["reducedLoad"] and not state["paused"] and not state["canResume"]
        assert state["runId"] == run_id and not call("GET", API + "/status", other)["reducedLoad"]
        resume(run_id, 409)
        # Wake the worker itself, not just the visible pause flag. The old sleep was 10 s.
        wait(lambda: status()["scanned"] > 0, timeout=6)
        first = time.monotonic() - started
        wait(lambda: not status()["running"], timeout=25)
        elapsed = time.monotonic() - started
        completed = status()
        assert completed["runId"] == run_id and completed["phase"] == "completed"
        assert not completed["canResume"] and not completed["reducedLoad"]
        assert completed["scanned"] == len(ALL_MOVIES) and elapsed >= 0.75 * (len(ALL_MOVIES) - 1)
        inventory = call("GET", API + "/findings?inventory=true", admin)
        assert inventory["runId"] == run_id and {r["fileName"] for r in inventory["rows"]} == ALL_MOVIES
        resume(run_id, 409)
        print(f"Reduced load: first file by {first:.2f}s, {len(ALL_MOVIES)} files by {elapsed:.2f}s", flush=True)

        # Playback is still active. Neither finishing nor cancelling carries the override forward.
        call("POST", "/Sessions/Playing/Progress", viewer, playing, expected=204)
        second = start_paused()
        resume(run_id, 409)
        resume(second, 204)
        assert status()["reducedLoad"]
        cancel(second, completed)
        third = start_paused()
        resume(second, 409)
        cancel(third, completed)
        return completed
    finally:
        call("POST", "/Sessions/Playing/Stopped", viewer, playing, expected=204)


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


def check_encoding(client, admin, viewer, root, selection):
    call = client.call
    base = API + "/trailers"
    def post(path, body, expected=200):
        return call("POST", base + "/" + path, admin, body, expected=expected)

    def status():
        return call("GET", base, admin)

    settings = call("GET", base + "/storage", admin)
    assert not settings.get("frames") and not settings.get("copies")
    default_frames = Path(settings["framePath"])
    assert "mediaflow-optimizer" in default_frames.parts and "Archive" not in default_frames.parts
    call("GET", base + "/storage", viewer, expected=403)
    call("POST", base + "/storage", viewer, {}, expected=403)
    post("storage", {"frames": str(root / "Excluded")}, 409)
    post("storage", {"frames": "../relative"}, 409)
    post("storage", {"copies": str(root / "not-mounted")}, 409)
    alias = root / "alias"
    alias.symlink_to(root / "Archive", target_is_directory=True)
    post("storage", {"copies": str(alias)}, 409)
    alias.unlink()
    assert settings == call("GET", base + "/storage", admin)
    state = status()
    assert state["profile"]["codec"] == "h264" and state["profile"]["device"] == "cpu"
    profile = {**state["profile"], "quality": "compact"}
    post("profile", {**profile, "device": "/tmp/not-allowed"}, 409)
    post("profile?save=true", profile)
    rows = call("GET", API + "/findings?inventory=true", admin)["rows"]
    movie = next(r for r in rows if r["kind"] == "movie")
    post("preview", {"id": movie["id"]}, 409)
    item = next(r for r in rows if r["kind"] == "trailer")
    assert call("GET", API + "/findings?inventory=true&trailersOnly=true", admin)["rows"] == [item]
    request = {"id": item["id"]}
    draft = post("preview", request)
    assert draft["choice"]["profile"] == profile and str(root) not in json.dumps(draft)
    assert len(draft["media"]["subtitles"]) == len(draft["media"]["audio"]) == 2
    choice = {**draft["choice"], "audio": [2], "subtitles": [4]}
    for bad in [[], [0], [1, 1], [4]]:
        post("preview", {**request, "choice": {**choice, "audio": bad}}, 409)
    request["choice"] = choice
    plan = post("preview", request)
    post("start", {**request, "plan": draft["plan"]}, 409)
    path = root / "Archive/Группа 1/Alpha/Alpha-trailer.mkv"
    original = path.read_bytes()
    def prepare():
        job = post("start", {**request, "plan": plan["plan"]})
        wait(lambda: not status()["busy"])
        row = status()["jobs"][0]
        assert row["id"] == job["id"] and row["state"] == "ready", (row["state"], row["error"])
        assert original == path.read_bytes() and str(root) not in json.dumps(row)
        return job

    job = prepare()
    part = next(path.parent.glob(".mfo-*.part"))
    valid = part.read_bytes()
    def compare(job, folder):
        action = {"id": job["id"], "action": "compare"}
        result = post("action", action)
        assert result["total"] == 40 and result["positions"] == [4, 12, 20, 28, 36]
        assert result == post("action", action) and str(root) not in json.dumps(result)
        sub = folder / ("pair-" + result["key"])
        assert len(list(sub.glob("*.png"))) == 10 and not list(path.parent.glob("*.png"))
        url = base + "/frame?" + urlencode(dict(id=job["id"], key=result["key"]))
        call("GET", url+"&index=0", viewer, expected=403)
        call("GET", url+"&index=5", admin, expected=400)
        for i in range(5):
            for after in ("true", "false"):
                conn, response = client.request("GET", url+f"&index={i}&after={after}", admin)
                try:
                    assert response.status == 200 and response.getheader("Content-Type") == "image/png"
                    assert "no-store" in response.getheader("Cache-Control", "")
                    name = ("after-" if after == "true" else "before-") + str(i+1) + ".png"
                    raw = response.read()
                    assert raw.startswith(b"\x89PNG") and raw == (sub / name).read_bytes()
                finally:
                    conn.close()
        return url+"&index=0", sub

    url, folder = compare(job, default_frames)
    (folder / "before-1.png").write_bytes(b"not an image")
    call("GET", url, admin, expected=404)
    url, folder = compare(job, default_frames)
    part.write_bytes(valid[:-1])
    post("action", {**job, "action": "compare"}, 409)
    post("action", {**job, "action": "replace"}, 409)
    assert original == path.read_bytes()
    part.write_bytes(valid)
    post("action", {**job, "action": "discard"})
    assert not list(path.parent.glob(".mfo-*")) and not folder.exists()
    call("GET", url, admin, expected=404)
    frames, copies = root / "Кадры 100%", root / "Обработка"
    frames.mkdir()
    copies.mkdir()
    options = post("storage", {"frames": str(frames), "copies": str(copies)})
    assert frames in Path(options["framePath"]).parents and copies in Path(options["copyPath"]).parents
    post("start", {**request, "plan": plan["plan"]}, 409)
    plan = post("preview", request)
    assert plan["separateStorage"]
    job = prepare()
    assert status()["jobs"][0]["separateStorage"] and not list(path.parent.glob(".mfo-*"))
    part, = Path(options["copyPath"]).glob("*.part")
    url, folder = compare(job, Path(options["framePath"]))
    assert post("storage", {}) == settings
    call("POST", API + "/libraries", admin, {**selection, "ids": []}, expected=204)
    post("action", {**job, "action": "replace"}, 409)
    call("POST", API + "/libraries", admin, selection, expected=204)
    path.write_bytes(original + b"x")
    post("action", {**job, "action": "compare"}, 409)
    post("action", {**job, "action": "replace"}, 409)
    path.write_bytes(original)
    assert post("action", {**job, "action": "replace"})["state"] == "applied"
    assert original != path.read_bytes() and (path.parent / status()["jobs"][0]["backup"]).read_bytes() == original
    assert not folder.exists() and not part.exists() and not list(path.parent.glob("*.stage"))
    call("GET", url, admin, expected=404)
    post("action", {**job, "action": "compare"}, 409)
    print("PASS 5 frame pairs, authenticated PNG, cache repair, custom storage, staged replacement and cleanup.", flush=True)
    post("action", {**job, "action": "replace"}, 409)
    post("action", {**job, "action": "finish"}, 409)
    return job


def check_smart(args, root, client, admin, viewer, sample):
    call = client.call
    base = API + "/trailers"
    folder = root / "Extra/Adaptive"
    folder.mkdir()
    (folder / "Adaptive.mkv").write_bytes(sample.read_bytes())
    path = folder / "Adaptive-trailer.mp4"
    # Two equal audio tracks make stream copy a viable alternative to changing codec.
    subprocess.run([args.ffmpeg, "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i", "color=s=640x360:r=24",
                    "-f", "lavfi", "-i", "sine=frequency=210:sample_rate=48000", "-t", "2", "-map", "0:v",
                    "-map", "1:a", "-map", "1:a", "-threads", "1", "-c:v", "libx264", "-b:v", "600k",
                    "-maxrate", "600k", "-minrate", "600k", "-bufsize", "128k", "-x264-params", "nal-hrd=cbr:filler=1",
                    "-c:a", "aac", "-b:a", "160k", "-ac", "2", "-metadata:s:a:0", "language=eng",
                    "-metadata:s:a:1", "language=fra", "-disposition:a:0", "default", "-disposition:a:1", "0", path], check=True)
    original = path.read_bytes()
    call("POST", "/Library/Refresh", admin, expected=204)
    wait(lambda: len(call("GET", "/Items?Recursive=true&IncludeItemTypes=Movie", admin)["Items"]) == 32)
    wait(lambda: not any(t["Key"] == "RefreshLibrary" and t["State"] != "Idle"
                         for t in call("GET", "/ScheduledTasks", admin) if "Key" in t))
    call("POST", API + "/scan", admin, expected=204)
    wait(lambda: not call("GET", API + "/status", admin)["running"])
    inventory = call("GET", API + "/findings?inventory=true&limit=100", admin)
    item = next(r["id"] for r in inventory["rows"] if r["fileName"] == path.name)
    tiny = next(r["id"] for r in inventory["rows"] if r["fileName"] == "DemoClip00-trailer.mkv")
    second = next(r["id"] for r in inventory["rows"] if r["fileName"] == "DemoClip01-trailer.mkv")
    solo = next(r["id"] for r in inventory["rows"] if r["fileName"] == "DemoClip02-trailer.mkv")

    def get():
        return call("GET", base, admin)

    def post(op, **fields):
        return call("POST", base + "/" + op, admin, fields)

    assert [p["target"] for p in get()["smart"]] == [15, 25, 40]
    profile = dict(codec="hevc", quality="optimal", device="cpu", preferCopy=False)
    choice = dict(profile=profile, audio=[1], subtitles=[], audioMode="copy")
    plan = post("preview", id=item, choice=choice)
    current_stamp = path.stat().st_mtime_ns
    filters = call("GET", base+"/metrics", admin)
    call("GET", base+"/metrics", viewer, expected=403)
    assert filters["ssim"]
    call("POST", base+"/profile?save=true", admin, {**profile, "metrics": "unknown"}, expected=409)
    if not filters["vmaf"]:
        call("POST", base+"/profile?save=true", admin, {**profile, "metrics": "vmaf"}, expected=409)
    post("profile?save=true", **{**profile, "metrics": "none"})
    assert get()["profile"]["metrics"] == "none"
    assert post("preview", id=item)["choice"]["profile"]["metrics"] == "none"
    for mode in ["none", "ssim"] + (["vmaf", "both"] if filters["vmaf"] else []):
        selected = {**choice, "profile": {**profile,"metrics":mode}}
        current = post("preview", id=item, choice=selected)
        assert current["plan"] != plan["plan"]
        call("POST", base+"/start", admin, dict(id=item, choice=selected, plan=plan["plan"]), expected=409)
        candidate = post("start", id=item, choice=selected, plan=current["plan"])["id"]
        wait(lambda: not get()["busy"])
        row = get()["jobs"][0]
        assert row["id"] == candidate and row["state"] in ("review","ready"), row.get("error")
        score = row["score"] or {}
        assert (score.get("mean") is not None) == (mode in ("ssim","both"))
        assert (score.get("vmaf") is not None) == (mode in ("vmaf","both"))
        if mode == "none":
            assert not score and row["attempt"]["number"] == 1
            assert len(post("action",id=candidate,action="compare")["positions"]) == 5
            if row["state"] == "ready":
                post("action", id=candidate, action="replace")
                post("action", id=candidate, action="restore")
                assert path.read_bytes() == original
                os.utime(path, ns=(current_stamp, current_stamp))
                continue
        post("action", id=candidate, action="discard")
    print("PASS metric selection, visual comparison with metrics off, VMAF filter available", filters["vmaf"], flush=True)
    budget = plan["budget"]
    assert budget["videoRate"] < budget["sourceVideoRate"] < 1000000 and budget["trackBytes"] > 0
    assert budget["limitBytes"] == len(original) * 9 // 10 and not budget["tryCopy"]
    for quality in ["careful", "economy"]:
        alternate = post("preview", id=item, choice={**choice, "profile": {**profile, "quality": quality}})
        assert alternate["budget"]["targetBytes"] != budget["targetBytes"]
    key = post("start", id=item, choice=choice, plan=plan["plan"])["id"]
    wait(lambda: not get()["busy"])
    job = get()["jobs"][0]
    assert job["id"] == key and job["state"] == "ready", (job["state"], job["error"])
    assert job["score"]["mean"] >= .985 and job["resultSize"] <= budget["limitBytes"]
    assert not job["attempt"]["copy"] and job["attempt"]["codec"] == "hevc"
    assert job["score"]["vmaf"] is None or job["score"]["vmaf"] >= 95
    assert not job.get("reviewToken")
    call("POST", base+"/action", admin, dict(id=key, action="replaceAnyway", confirmation=key), expected=409)
    post("action", id=key, action="discard")

    def decide(job):
        assert job["state"] == "review" and job["review"]["size"], (job["state"], job.get("error"))
        assert job["resultSize"] > job["size"] and job["reviewToken"]
        return dict(id=job["id"], action="replaceAnyway", confirmation=job["reviewToken"])

    def deny(**body):
        call("POST", base+"/action", admin, body, expected=409)

    # Permission belongs to this preview or this batch only. The main video
    # remains in playback while actual HEVC encoding and verification run.
    film = call("GET", "/Items?Recursive=true&IncludeItemTypes=Movie", admin)["Items"][0]["Id"]
    playing = dict(ItemId=film, MediaSourceId=film, PlaySessionId=secrets.token_hex(16),
                   PlayMethod="DirectPlay", CanSeek=True, PositionTicks=0)
    call("POST", "/Sessions/Playing", viewer, playing, expected=204)
    try:
        assert get()["playing"]
        start = dict(id=item, choice=choice, plan=plan["plan"])
        call("POST", base+"/start", admin, start, expected=409)
        call("POST", base+"/start", admin, {**start, "allowPlayback": True}, expected=409)
        reduced = post("preview", id=item, choice=choice, allowPlayback=True)
        assert reduced["playing"] and reduced["allowPlayback"] and reduced["plan"] != plan["plan"]
        body = {**start, "allowPlayback": True, "plan": reduced["plan"]}
        call("POST", base+"/start", viewer, body, expected=403)
        begin = time.monotonic()
        key = post("start", **body)["id"]
        wait(lambda: not get()["busy"])
        job = get()["jobs"][0]
        assert time.monotonic() - begin > 1.5 and job["id"] == key and job["reducedLoad"]
        assert get()["playing"] and job["state"] == "ready" and job["score"]["frames"] == 48, job["error"]
        deny(id=key, action="replace")
        post("action", id=key, action="discard")
        call("POST", base+"/start", admin, start, expected=409)
        playback_rules = dict(profile=profile, audioPolicy="any", audioLanguages=[], subtitleLanguages=[],
                              subtitlePolicy="any", unknownAudio="fallback", audioMode="copy")

        def enqueue(video, allow=False):
            batch = dict(all=False, ids=[video], runId=inventory["runId"],
                         rules={**playback_rules, "allowPlayback": allow})
            sign = post("batch", **batch)
            assert sign["eligible"] == 1
            call("POST", base+"/batch?enqueue=true", admin,
                 {**batch, "plan": sign["plan"], "rules": {**playback_rules, "allowPlayback": not allow}}, expected=409)
            return post("batch?enqueue=true", **batch, plan=sign["plan"])["id"]

        first = enqueue(tiny)
        second_batch = enqueue(item)
        assert all(b["waiting"] == 1 and not b["rules"]["allowPlayback"] for b in get()["batches"][:2])
        grant = dict(id=second_batch, action="allowPlayback")
        call("POST", base+"/queue", viewer, grant, expected=403)
        post("queue", id=second_batch, action="pause")
        call("POST", base+"/queue", admin, grant, expected=409)
        post("queue", id=second_batch, action="resume")
        post("queue", **grant)
        wait(lambda: not (get()["batches"][0]["waiting"] or get()["batches"][0]["running"]))
        last, blocked = get()["batches"][:2]
        assert last["id"] == second_batch and last["done"] == 1 and last["rules"]["allowPlayback"]
        assert blocked["id"] == first and blocked["waiting"] == 1 and get()["playing"]
        assert get()["jobs"][0]["reducedLoad"]
        post("action", id=get()["jobs"][0]["id"], action="discard")
        third = enqueue(item, True)
        wait(lambda: get()["batches"][0]["running"] == 1)
        post("queue", id=first, action="allowPlayback")
        post("queue", id=first, action="waitForIdle")
        assert not get()["batches"][2]["rules"]["allowPlayback"]
        post("queue", id=first, action="allowPlayback")
        post("queue", id=first, action="pause")
        assert not get()["batches"][2]["rules"]["allowPlayback"]
        post("queue", id=first, action="cancel")
        post("queue", id=third, action="cancel")
        wait(lambda: not get()["busy"])
        assert get()["batches"][0]["cancelled"] == 1 and get()["playing"]
        assert path.read_bytes() == original and not list(folder.glob(".mfo-*"))
        print("PASS scoped playback override, paced single and queued HEVC, playback swap guard, pause and cancel.", flush=True)
    finally:
        call("POST", "/Sessions/Playing/Stopped", viewer, playing, expected=204)

    # Even when the audio alone takes up the target size the administrator can
    # evaluate a complete copy. The two files stay bound to the exact decision.
    keep = {**choice, "audio": [1, 2], "subtitles": [3, 4]}
    draft = post("preview", id=solo, choice=keep)
    post("start", id=solo, choice=keep, plan=draft["plan"])
    wait(lambda: not get()["busy"])
    one = get()["jobs"][0]
    approve = decide(one)
    source = root / "Extra/DemoClip02/DemoClip02-trailer.mkv"
    before = source.read_bytes()
    call("POST", "/Sessions/Playing", viewer, playing, expected=204)
    try:
        deny(**approve)
    finally:
        call("POST", "/Sessions/Playing/Stopped", viewer, playing, expected=204)
    part = source.with_name(".mfo-" + one["id"] + ".part")
    candidate = part.read_bytes()
    deny(id=one["id"], action="replace")
    deny(id=one["id"], action="replaceAnyway")
    call("POST", base+"/action", viewer, approve, expected=403)
    part.write_bytes(candidate[:-1] + bytes([candidate[-1] ^ 1]))
    deny(**approve)
    part.write_bytes(candidate)
    assert source.read_bytes() == before and not list(source.parent.glob("*.original"))
    assert post("action", **approve)["state"] == "applied"
    assert source.read_bytes() == candidate and (source.parent / get()["jobs"][0]["backup"]).read_bytes() == before
    deny(**approve)
    post("action", id=one["id"], action="restore")
    assert source.read_bytes() == before and not list(source.parent.glob(".mfo-*"))

    rules = dict(profile=profile, audioPolicy="any", audioLanguages=[], subtitleLanguages=[],
                 subtitlePolicy="any", unknownAudio="fallback", audioMode="copy")
    req = dict(all=False, ids=[item, tiny, second], runId=inventory["runId"], rules=rules)

    def run(request):
        plan = post("batch", **request)
        assert plan["eligible"] == len(request["ids"]), plan["reasons"]
        post("batch?enqueue=true", **request, plan=plan["plan"])
        wait(lambda: not (get()["batches"][0]["waiting"] or get()["batches"][0]["running"]))
        return get()["batches"][0]

    unmeasured = run({**req, "ids":[tiny], "rules":{**rules, "profile":{**profile, "metrics":"none"}}})
    manual = get()["jobs"][0]
    assert unmeasured["review"] == 1 and manual["score"] is None and manual["review"]["size"]
    assert not manual["review"]["quality"] and manual["attempt"]["number"] == 1
    assert len(post("action",id=manual["id"],action="compare")["positions"]) == 5
    post("action", id=manual["id"], action="discard")
    print("PASS queue without metrics kept size warning, manual comparison and per-profile history.", flush=True)
    result = run(req)
    assert result["review"] == 2 and result["done"] == 1 and result["potentialBytes"] > 0, result
    jobs = get()["jobs"][:3]
    page = call("GET", base+"/queue?batch="+result["id"], admin)["rows"]
    a, b = [row["job"] for row in page if row["state"] == "review"]
    def pending():
        return call("GET", base+"/queue?batch="+result["id"]+"&reviewOnly=true", admin)["rows"]
    assert [r["id"] for r in pending()] == [a["id"], b["id"]]
    ready, = [row["job"] for row in page if row["state"] == "done"]
    assert ready["state"] == "ready" and str(root) not in json.dumps(page)
    for job in [a, ready]:
        assert len(post("action", id=job["id"], action="compare")["positions"]) == 5
    first, other = decide(a), decide(b)
    deny(**{**first, "confirmation": other["confirmation"]})
    deny(id=a["id"], action="replace", confirmation=first["confirmation"])
    assert not post("batch", **req)["eligible"]
    post("action", **first)
    assert get()["batches"][0]["review"] == 1 and get()["batches"][0]["done"] == 2
    assert [r["id"] for r in pending()] == [b["id"]]
    assert decide(next(j for j in get()["jobs"] if j["id"] == b["id"])) == other
    post("action", id=b["id"], action="discard")
    deny(**other)
    assert not pending()
    assert get()["batches"][0]["review"] == 0 and get()["batches"][0]["skipped"] == 1
    post("action", id=a["id"], action="restore")
    post("action", id=next(j["id"] for j in jobs if j["state"] == "ready"), action="discard")
    assert post("batch", **req)["eligible"] == 2
    assert post("batch", **{**req, "rules": {**rules, "profile": {**profile, "quality": "careful"}}})["eligible"] == 3
    print("PASS per-clip review, larger HEVC copies, admin, confirmation and file guards, batch isolation and exact undo.", flush=True)

    copy = {**req, "ids": [item], "rules": {**rules, "profile": {**profile, "preferCopy": True},
                                            "audioPolicy": "first", "audioLanguages": ["eng"]}}
    assert run(copy)["done"] == 1
    job = get()["jobs"][0]
    assert job["attempt"]["copy"] and job["attempt"]["codec"] == "h264" and job["score"] is None
    assert job["resultSize"] <= budget["limitBytes"] and path.read_bytes() == original
    post("action", id=job["id"], action="replace")
    assert path.read_bytes() != original
    post("action", id=job["id"], action="restore")
    assert path.read_bytes() == original and not list(folder.glob(".mfo-*"))
    print("PASS smart presets, stream budgets, measured savings, skip history, copy, swap and exact rollback.", flush=True)


def check_batch(args, root, client, info, password, other, selection):
    call = client.call
    base = API + "/trailers"
    original = root / "Archive/Группа 1/Alpha/Alpha-trailer.mkv"
    sample = root / "sample.mkv"
    for i in range(26):
        name = f"DemoClip{i:02}"
        folder = root / "Extra" / name
        folder.mkdir()
        (folder / (name + ".mkv")).write_bytes(sample.read_bytes())
        (folder / (name + "-trailer.mkv")).write_bytes(original.read_bytes())
    before = snapshot(root)
    with server(args, root, client, info):
        admin, _ = client.login("Fixture-admin", password)
        viewer, _ = client.login("Fixture-viewer", other)
        call("POST", "/Library/Refresh", admin, expected=204)
        wait(lambda: len(call("GET", "/Items?Recursive=true&IncludeItemTypes=Movie", admin)["Items"]) == 31)
        wait(lambda: not any(t["Key"] == "RefreshLibrary" and t["State"] != "Idle"
                             for t in call("GET", "/ScheduledTasks", admin) if "Key" in t))
        call("POST", API + "/libraries", admin, {**selection, "trailersOnly": True}, expected=204)
        call("POST", API + "/scan", admin, expected=204)
        wait(lambda: not call("GET", API + "/status", admin)["running"])
        inventory = call("GET", API + "/findings?inventory=true&limit=100", admin)
        assert inventory["total"] == 27
        ids = [row["id"] for row in inventory["rows"]]
        rules = dict(profile=dict(codec="hevc", quality="visual", device="cpu"), audioLanguages=["en"],
                     subtitleLanguages=["eng"], audioPolicy="first", subtitlePolicy="languages",
                     unknownAudio="fallback", audioMode="copy", keepForced=False)
        req = dict(all=True, ids=[], runId=inventory["runId"], rules=rules)
        def preview(body, expected=200):
            return call("POST", base + "/batch", admin, body, expected=expected)
        def submit(body, expected=200):
            return call("POST", base + "/batch?enqueue=true", admin, body, expected=expected)
        def queue(key, command):
            return call("POST", base + "/queue", admin, dict(id=key, action=command))
        def status():
            return call("GET", base, admin)["batches"][0]
        call("POST", base + "/batch", viewer, req, expected=403)
        preview({**req, "runId": "0"*32}, 409)
        preview({**req, "ids": [ids[0], ids[0]]}, 409)
        preview({**req, "rules": {**rules, "audioLanguages": ["invalid"]}}, 409)
        assert preview({**req, "ids": [ids[0]]})["eligible"] == 26
        assert preview({**req, "dubbing": "later"})["eligible"] == 0
        assert preview({**req, "rules": {**rules, "audioLanguages": ["rus"]}})["eligible"] == 0
        plan = preview(req)
        assert plan["eligible"] == 27 and len(plan["rows"]) == 20
        assert len(call("POST", base + "/batch?offset=20", admin, req)["rows"]) == 7
        assert all(len(row["audio"]) == len(row["subtitles"]) == 1 for row in plan["rows"])
        submit({**req, "plan": plan["plan"], "rules": {**rules, "audioMode": "aac"}}, 409)
        film = call("GET", "/Items?Recursive=true&IncludeItemTypes=Movie", admin)["Items"][0]["Id"]
        playing = {"ItemId": film, "MediaSourceId": film, "PlaySessionId": secrets.token_hex(16),
                   "PlayMethod": "DirectPlay", "CanSeek": True, "PositionTicks": 0}
        call("POST", "/Sessions/Playing", viewer, playing, expected=204)
        try:
            batch = submit({**req, "plan": plan["plan"]})
            assert batch["count"] == status()["waiting"] == 27
            assert preview(req)["eligible"] == 0
            submit({**req, "plan": plan["plan"]}, 409)
            page = call("GET", base + "/queue?batch=" + batch["id"] + "&offset=20", admin)
            assert len(page["rows"]) == 7 and str(root) not in json.dumps(page)
            queue(page["rows"][0]["id"], "skip")
            assert status()["waiting"] == 26
            queue(batch["id"], "cancel")
            assert status()["cancelled"] == 27
            manual = {**req, "all": False, "ids": [ids[0], ids[-1]]}
            work = root / "Queue copies"
            work.mkdir()
            config = call("POST", base + "/storage", admin, {"copies": str(work)})
            chosen = preview(manual)
            assert chosen["separateStorage"] and str(root) not in json.dumps(chosen)
            assert chosen["eligible"] == chosen["total"] == 2
            pending = submit({**manual, "plan": chosen["plan"]})
            queue(pending["id"], "pause")
            assert status()["paused"] and status()["waiting"] == 2
        finally:
            call("POST", "/Sessions/Playing/Stopped", viewer, playing, expected=204)
    with server(args, root, client, info):
        admin, _ = client.login("Fixture-admin", password)
        assert status()["paused"] and status()["waiting"] == 2
        assert call("GET", base + "/storage", admin) == config
        call("POST", base + "/storage", admin, {})
        queue(pending["id"], "resume")
        wait(lambda: status()["waiting"] + status()["running"] == 0)
        final = status()
        jobs = call("GET", base, admin)["jobs"][:2]
        assert final["done"] == 2, [(j["state"], j["error"]) for j in jobs]
        assert len(list(work.rglob("*.part"))) == 2 and snapshot(root) == before
        for j in jobs:
            assert j["separateStorage"]
            assert j["state"] == "ready" and j["score"]["mean"] >= 0.985 and j["score"]["frames"] > 0
            assert j["choice"]["audio"] == [1] and j["choice"]["subtitles"] == [3]
            call("POST", base + "/action", admin, dict(id=j["id"], action="discard"))
        assert not list(work.rglob("*.part"))
        print("PASS queued paths survived storage change and server restart.", flush=True)
        assert preview({**req, "rules": {**rules, "profile": {**rules["profile"], "codec": "h264"},
                        "audioPolicy": "any", "subtitlePolicy": "any"}})["eligible"] == 0
        repack = {**req, "all": False, "ids": [ids[2]], "rules": {**rules,
                  "profile": {**rules["profile"], "codec": "h264"}}}
        assert preview(repack)["rows"][0]["copyVideo"]
        submit({**repack, "plan": preview(repack)["plan"]})
        wait(lambda: status()["waiting"] + status()["running"] == 0)
        ready = call("GET", base, admin)["jobs"][0]
        assert ready["state"] == "ready" and ready["choice"]["copyVideo"], ready["error"]
        call("POST", base + "/action", admin, dict(id=ready["id"], action="discard"))
        check_smart(args, root, client, admin, viewer, sample)
    after = snapshot(root)
    after = {p: v for p, v in after.items() if p.parts[:2] != ("Extra", "Adaptive")}
    assert before.keys() == after.keys()
    assert all(after[p] == entry for p, entry in before.items() if entry[1])
    print("PASS trailer queue across 27 items, pause, restart, duplicate protection, cancellation, SSIM, remux and source safety.", flush=True)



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
    if args.previous:
        previous = install(args.previous, root, GUID)
        assert previous["targetAbi"] == info["targetAbi"] and previous["version"] != info["version"]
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
        if args.previous:
            register_libraries(call, root, admin)
            old = call("GET", API + "/status", admin)
            assert old["version"] == previous["version"]
            selection = selection_for(old)
            call("POST", API + "/libraries", admin, selection, expected=204)
            call("POST", API + "/scan", admin, expected=204)
            wait(lambda: not call("GET", API + "/status", admin)["running"])
            original = call("GET", API + "/findings", admin)
            assert original["total"] > 0
            structured = tuple(map(int, previous["version"].split("."))) >= (0, 1, 4, 0)
            if structured:
                old_inventory = call("GET", API + "/findings?inventory=true", admin)
                assert old_inventory["total"] == len(ALL_MOVIES)
                assert any(row["dubbing"]["state"] == "later" for row in old_inventory["rows"])
            if tuple(map(int, previous["version"].split("."))) >= (0, 3, 0, 0):
                movie = call("GET", "/Items?Recursive=true&IncludeItemTypes=Movie", admin)["Items"][0]["Id"]
                playing = {"ItemId": movie, "MediaSourceId": movie, "PlaySessionId": secrets.token_hex(16),
                           "PlayMethod": "DirectPlay", "CanSeek": True, "PositionTicks": 0}
                prefix = API + "/trailers"
                profile = dict(codec="h264", device="cpu", quality="visual")
                call("POST", prefix+"/profile?save=true", admin, profile)
                call("POST", "/Sessions/Playing", viewer, playing, expected=204)
                try:
                    old_rules = dict(profile=profile, audioPolicy="first", audioLanguages=["eng"], subtitleLanguages=[],
                                     subtitlePolicy="any", unknownAudio="fallback", audioMode="copy", copyMatching=True)
                    req = dict(all=True, ids=[], runId=old_inventory["runId"], rules=old_rules)
                    plan = call("POST", prefix+"/batch", admin, req)
                    assert plan["eligible"] == 1
                    prior = call("POST", prefix+"/batch?enqueue=true", admin, {**req, "plan": plan["plan"]})["id"]
                    call("POST", prefix+"/queue", admin, dict(id=prior, action="pause"))
                finally:
                    call("POST", "/Sessions/Playing/Stopped", viewer, playing, expected=204)
            call("POST", API + "/findings/" + original["rows"][0]["id"] + "/dismiss", admin, expected=204)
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
        installed, = [p for p in call("GET", "/Plugins", admin) if UUID(p["Id"]) == UUID(GUID) and p["Status"] == "Active"]
        assert installed["Version"] == info["version"]
        check_dashboard(client, admin, info)
        if args.previous and tuple(map(int, previous["version"].split("."))) >= (0, 3, 0, 0):
            controls = call("GET", prefix, admin)
            batch, = controls["batches"]
            assert batch["id"] == prior and batch["waiting"] == 1 and batch["paused"]
            assert controls["profile"]["quality"] == batch["rules"]["profile"]["quality"] == "visual"
            call("POST", prefix+"/queue", admin, dict(id=prior, action="resume"))
            wait(lambda: call("GET", prefix, admin)["batches"][0]["done"] == 1)
            job = call("GET", prefix, admin)["jobs"][0]
            assert job["choice"]["copyVideo"] and job["state"] == "ready"
            call("POST", prefix+"/action", admin, dict(id=job["id"], action="discard"))
            print(f"PASS {previous['version']} profile and paused queue survived catalog upgrade.", flush=True)
        for method, route, body in [("GET", "/status", None), ("GET", "/findings", None),
                                    ("GET", "/history", None), ("GET", "/folders?libraryId=0&rootId=0", None),
                                    ("POST", "/scan", None), ("POST", "/cancel", None),
                                    ("POST", "/libraries", {"ids": [], "keepLanguages": ["eng"]})]:
            call(method, API + route, body=body, expected=401)
            call(method, API + route, viewer, body, expected=403)
        if not args.previous:
            register_libraries(call, root, admin)
        state = call("GET", API + "/status", admin)
        assert state["apiVersion"] == 1 and state["version"] == info["version"] and state["readOnly"]
        assert not state["trailersOnly"] and state["dubLanguage"] == "rus"
        assert not state["canResume"] and not state["reducedLoad"]
        assert state["probeAvailable"] and len(state["libraries"]) == 2 and str(root) not in json.dumps(state)
        assert state["folders"] == [] and state["startAt"] == 1 and state["limit"] == 0
        if args.previous:
            assert [lib["id"] for lib in state["libraries"] if lib["enabled"]] == selection["ids"]
            assert state["keepLanguages"] == selection["keepLanguages"]
            old_page = call("GET", API + "/findings?dismissed=true", admin)
            assert old_page["runId"] == original["runId"] and old_page["total"] == 1
            assert old_page["rows"][0]["id"] == original["rows"][0]["id"]
            old_type = old_page["rows"][0]["category"]
            assert call("GET", API + "/findings?dismissed=true&category=" + old_type, admin)["total"] == 1
            # 0.1.4 introduced structured tracks. Check the original report before any new probe.
            if structured:
                current = call("GET", API + "/findings?inventory=true", admin)
                assert current["runId"] == old_inventory["runId"]
                def tracks(page):
                    return {row["id"]: (row["media"], row["dubbing"]) for row in page["rows"]}
                assert tracks(current) == tracks(old_inventory)
                assert call("GET", API + "/findings?inventory=true&dubbing=later", admin)["total"] == 1
            else:
                assert call("GET", API + "/findings?inventory=true&dubbing=unknown", admin)["total"] == len(ALL_MOVIES)
            call("POST", API + "/findings/" + old_page["rows"][0]["id"] + "/restore", admin, expected=204)
        else:
            assert state["phase"] == "idle" and not any(lib["enabled"] for lib in state["libraries"])
            selection = selection_for(state)
        group = check_folders(call, root, admin, state, selection)
        call("POST", API + "/libraries", admin, selection, expected=204)
        before = snapshot(root)
        call("GET", API + "/trailers", viewer, expected=403)
        call("POST", API + "/trailers/start", viewer, {"id": "0"*64}, expected=403)

        def scan(files=ALL_MOVIES):
            revision = call("GET", API + "/status", admin)["revision"]
            call("POST", API + "/scan?revision=" + revision, admin, expected=204)
            wait(lambda: not call("GET", API + "/status", admin)["running"])
            result = call("GET", API + "/status", admin)
            assert not result.get("error"), result.get("error")
            assert result["phase"] == "completed" and result["updatedUtc"] and result["startedUtc"]
            assert result["processedTitles"] == result["totalTitles"] == len(files - {"Alpha-trailer.mkv"})
            assert result["scanned"] == len(files)
            inventory = call("GET", API + "/findings?inventory=true", admin)
            assert inventory["total"] == len(files) and {r["fileName"] for r in inventory["rows"]} == files
            assert inventory["runId"] == result["runId"]
            report = call("GET", API + "/findings", admin)
            assert all(r["fileName"] in files and r["library"] == "Movies" for r in report["rows"])
            history = call("GET", API + "/history", admin)["rows"]
            assert history[0]["runId"] == result["runId"] and history[0]["processedTitles"] == result["processedTitles"]
            return result

        scan()
        page = call("GET", API + "/findings?offset=0&limit=50&dismissed=false", admin)
        rows = page["rows"]
        assert len(rows) == page["total"] > 1
        check_reports(call, admin, page)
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
        hidden = call("GET", API + "/findings?dismissed=true&category=" + rows[0]["category"], admin)
        assert hidden["total"] == 1 and hidden["counts"] == {rows[0]["category"]: 1}
        assert call("GET", API + "/status", admin)["skipChecked"]
        call("POST", API + "/libraries", admin, {**selection, "skipChecked": False}, expected=204)
        # A legacy client saving unrelated settings must leave the new preference alone.
        call("POST", API + "/libraries", admin, selection, expected=204)
        full = scan()
        assert not full["skipChecked"] and full["reused"] == 0
        call("POST", API + "/libraries", admin, {**selection, "skipChecked": True}, expected=204)
        assert call("GET", API+"/status", admin)["runId"] == full["runId"]
        modified = root / "Archive/Группа 1/Alpha/Alpha-trailer.mkv"
        stamp = modified.stat()
        try:
            os.utime(modified, ns=(stamp.st_atime_ns, stamp.st_mtime_ns - 60000000000))
            partial = scan()
            assert partial["reused"] == len(ALL_MOVIES)-1
        finally:
            os.utime(modified, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        repeated = scan()
        assert repeated["reused"] == len(ALL_MOVIES)
        print("PASS forced scan, one changed trailer, unchanged files reused, scope and inventory preserved.", flush=True)
        assert call("GET", API + "/findings?dismissed=true", admin)["total"] == 1
        movie = next(r["itemId"] for r in rows if r["kind"] == "movie")
        repeated = check_resume(client, admin, viewer, movie, selection, repeated)
        check_trailers(call, admin, selection, group, repeated)
        restricted = {**selection, "folders": [group], "startAt": 2, "limit": 1}
        call("POST", API + "/libraries", admin, restricted, expected=204)
        assert snapshot(root) == before

    if args.mediaflow:
        main = install(args.mediaflow, root, "61d43891-8aa9-4225-ba91-a091eace7262")
        assert main["targetAbi"] == info["targetAbi"]
    with server(args, root, client, info):
        admin, _ = client.login("Fixture-admin", password)
        if args.mediaflow:
            assert "statistics" in call("GET", "/Mediaflow/v1/capabilities", admin)["features"]
        persisted = call("GET", API + "/status", admin)
        assert not persisted["canResume"] and not persisted["reducedLoad"]
        assert all(persisted[k] == restricted[k] for k in ("folders", "startAt", "limit", "keepLanguages"))
        assert call("GET", API + "/findings?dismissed=true", admin)["total"] == 0
        call("POST", API + "/libraries", admin, {**selection, "folders": [], "startAt": 1, "limit": 0}, expected=204)
        dismissed = call("GET", API + "/findings?dismissed=true", admin)
        assert dismissed["total"] == 1 and dismissed["rows"][0]["id"] == rows[0]["id"]
        call("POST", finding + "/restore", admin, expected=204)
        assert call("GET", API + "/findings", admin)["total"] == len(rows)

        def restrict(folders, start=1, limit=0):
            body = {**selection, "folders": folders, "startAt": start, "limit": limit}
            call("POST", API + "/libraries", admin, body, expected=204)
            state = call("GET", API + "/status", admin)
            assert (state["folders"], state["startAt"], state["limit"]) == (folders, start, limit)
            return state

        restrict([group])
        call("POST", API + "/scan?revision=" + repeated["revision"], admin, expected=409)
        assert call("GET", API + "/findings", admin)["total"] == 0
        group_result = scan(GROUP)
        restrict([group], start=2, limit=1)
        # A legacy client toggling a library and editing languages must not widen its scope.
        call("POST", API + "/libraries", admin, {**selection, "ids": []}, expected=204)
        call("POST", API + "/libraries", admin, {**selection, "keepLanguages": ["eng"]}, expected=204)
        saved = call("GET", API + "/status", admin)
        assert saved["folders"] == [group] and saved["startAt"] == 2 and saved["limit"] == 1
        scan({"Beta.mkv"})
        restrict([{**group, "relative": "Группа 1/Alpha"}])
        scan(ALPHA)
        restrict([{**group, "relative": ""}])
        scan(GROUP | {"Gamma.mkv"})
        restrict([], limit=1)
        scan(ALPHA)
        restrict([], start=2, limit=1)
        scan({"Beta.mkv"})
        restrict([], start=5, limit=100000)
        scan(set())
        # A selected mount disappearing must never widen the scan to the whole library.
        with tempfile.TemporaryDirectory(dir=root / "Archive") as mount:
            restrict([{**group, "relative": Path(mount).name}])
        call("POST", API + "/scan", admin, expected=204)
        wait(lambda: not call("GET", API + "/status", admin)["running"])
        assert call("GET", API + "/status", admin)["phase"] == "failed"
        assert call("GET", API + "/findings?inventory=true", admin)["total"] == 0
        assert restrict([group])["runId"] == group_result["runId"]
        assert call("GET", API + "/findings?inventory=true", admin)["total"] == len(GROUP)
        assert restrict([])["runId"] == repeated["runId"]
        assert call("GET", API + "/findings", admin)["total"] == len(rows)
        assert snapshot(root) == before
        job = check_encoding(client, admin, viewer, root, selection)
    with server(args, root, client, info):
        admin, _ = client.login("Fixture-admin", password)
        assert call("GET", API + "/trailers", admin)["profile"]["quality"] == "compact"
        assert call("POST", API + "/trailers/action", admin, {**job, "action": "restore"})["state"] == "restored"
        path = root / "Archive/Группа 1/Alpha/Alpha-trailer.mkv"
        assert snapshot(root)[path.relative_to(root)][1] == before[path.relative_to(root)][1]
        assert not list(path.parent.glob(".mfo-*"))
        scan()
        item, = call("GET", API + "/findings?inventory=true&trailersOnly=true", admin)["rows"]
        draft = call("POST", API + "/trailers/preview", admin, {"id": item["id"]})
        fresh = call("POST", API + "/trailers/start", admin,
                     {"id": item["id"], "choice": draft["choice"], "plan": draft["plan"]})
        wait(lambda: not call("GET", API + "/trailers", admin)["busy"])
        def act(verb, expected=200, **extra):
            return call("POST", API + "/trailers/action", admin, {**fresh, "action": verb, **extra}, expected=expected)
        assert act("replace")["state"] == "applied"
        applied = call("GET", API + "/trailers", admin)["jobs"][0]
        token = applied["finishToken"]
        assert applied["id"] == fresh["id"] and token and not applied.get("reviewToken")
        act("finish", 409)
        act("finish", 409, confirmation="no")
        act("finish", 409, confirmation="УДАЛИТЬ")
        backup, = path.parent.glob(".mfo-*.original")
        assert hashlib.sha256(backup.read_bytes()).digest() == before[path.relative_to(root)][1]
        current = path.read_bytes()
        path.write_bytes(current + b"changed")
        act("finish", 409, confirmation=token)
        assert backup.exists()
        path.write_bytes(current)
        assert act("finish", confirmation=token)["state"] == "finished"
        act("finish", 409, confirmation=token)
        assert not call("GET", API + "/trailers", admin)["jobs"][0].get("finishToken")
        print("PASS per-job backup confirmation, hash guards and replay rejection.", flush=True)
        assert path.read_bytes() == current and not list(path.parent.glob(".mfo-*"))
        act("restore", 409)
        call("POST", API + "/libraries", admin, {**selection, "ids": []}, expected=204)
        assert call("GET", API + "/findings", admin)["total"] == 0
    after = snapshot(root)
    assert after.keys() == before.keys()
    for path, (mtime, digest) in before.items():
        if path.name != "Alpha-trailer.mkv":
            assert after[path][1] == digest
        if digest and path.name != "Alpha-trailer.mkv":
            assert after[path][0] == mtime
    if not args.previous:
        check_batch(args, root, client, info, password, other, selection)
    print(f"PASS {info['targetAbi']} Optimizer {info['version']}, {len(rows)} findings, "
          f"dashboard aliases, 401/403, roots, folder search, ranges, progress, owner-only resume, throttling, pause/cancel, "
          f"missing mount, scope history, "
          f"probe, categories, dubbing order/default, structured media, trailer-only scope, paging, repeat scan, "
          f"restart, dismiss/restore, upgrade: {previous['version'] if args.previous else 'clean install'}, "
          f"read-only scan, trailer profile, stream selection, preview, discard, hash/scope guards, swap, restart, exact restore and confirmed cleanup, "
          f"catalog: {bool(args.repository)}, co-installed Mediaflow: {bool(args.mediaflow)}", flush=True)


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Enable Python assertions for the test")
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ["jellyfin", "ffmpeg", "package", "mediaflow", "repository"]:
        parser.add_argument("--" + name, type=lambda s: Path(s).resolve(strict=True), required=name not in ("mediaflow", "repository"))
    parser.add_argument("--previous", type=lambda s: Path(s).resolve(strict=True),
                        help="Install an earlier ZIP, scan and dismiss before upgrading through --repository")
    options = parser.parse_args()
    if options.previous and not options.repository:
        parser.error("--previous requires --repository")
    with tempfile.TemporaryDirectory(prefix="optimizer-test-") as directory:
        exercise(options, Path(directory).resolve())
