#!/usr/bin/env python3
"""Measure paginated metadata index HTTP reads on a new Jellyfin with synthetic .disc catalog entries."""
import argparse
import contextlib
import http.client
import json
import math
import os
from pathlib import Path
import secrets
import shutil
import signal
import socket
import sqlite3
import statistics
import subprocess
import tempfile
import threading
import time
from urllib.parse import urlencode

from live import Client


def make_movies(root, count):
    # Jellyfin recognizes .disc as a real catalog placeholder. Its native scanner reads the NFO.
    # No ffprobe jobs, external URLs, media payloads or direct edits to Jellyfin's database.
    for folder in ("public", "private"):
        (root / folder).mkdir()
    for i in range(count):
        folder = root / ("private" if i % 4 == 0 else "public")
        title = f"Catalog fixture {i:05d}"
        (folder / f"{title} (2021).disc").touch()
        (folder / f"{title} (2021).nfo").write_text(
            f"<movie><title>{title}</title><year>2021</year><genre>Drama</genre>"
            f"<plot>A fictional archivist follows the story of collection {i}.</plot>"
            f"<uniqueid type=\"Tmdb\">{700000 + i}</uniqueid></movie>")


def native_catalog(data, count):
    # Independent reference, read from Jellyfin's scanned catalog. Limit it to the generated titles.
    path = data / "data" / "jellyfin.db"
    with contextlib.closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)) as db:
        rows = db.execute("SELECT Id,Name FROM BaseItems WHERE Type=?", ("MediaBrowser.Controller.Entities.Movies.Movie",))
        ids = {int(name.rsplit(" ", 1)[1]): key.replace("-", "").lower() for key, name in rows}
    assert ids.keys() == set(range(count)) and len(set(ids.values())) == count
    return ids


def check_native(call, token, catalog, visible):
    # Resolve exact native GUIDs to verify the folder policy on both shelves.
    for i in [0, 1, len(catalog)-2, len(catalog)-1]:
        key = catalog[i]
        row = call("GET", "/Items/" + key, token, expected=200 if key in visible else 404)
        if row is not None:
            assert row["Id"].replace("-", "").lower() == key



def sample_rss(pid):
    out = subprocess.run(["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True, check=True)
    return int(out.stdout.strip()) / 1024


def snapshot(client, token, expected, pid):
    revision = cursor = None
    ids, timings = set(), []
    received = 0
    rss = [sample_rss(pid)]
    end = threading.Event()

    def monitor():
        while not end.wait(.2):
            rss.append(sample_rss(pid))
    thread = threading.Thread(target=monitor)
    thread.start()
    start = time.monotonic()
    try:
        while True:
            params = dict(limit=128, vectors="false")
            if cursor:
                params.update(after=cursor, revision=revision)
            t = time.monotonic()
            con, res = client.request("GET", "/Mediaflow/v1/index?" + urlencode(params), token)
            try:
                assert res.status == 200, f"Index HTTP {res.status}"
                raw = res.read()
            finally:
                con.close()
            timings.append(1000 * (time.monotonic() - t))
            page = json.loads(raw)
            assert page["schema"] == 1 and page["dimensions"] == 640
            assert revision is None or revision == page["revision"], "Index changed during stable read"
            revision = page["revision"]
            chunk = [r["item"]["Id"] for r in page["rows"]]
            assert all(r.get("vector") is None for r in page["rows"])
            assert chunk == sorted(set(chunk)) and not ids.intersection(chunk)
            assert not cursor or not chunk or chunk[0] > cursor
            ids.update(chunk)
            if len(timings) % 20 == 0:
                print(f"Read {len(ids)}/{len(expected)} index rows", flush=True)
            received += len(raw)
            cursor = page["next"]
            if not cursor:
                break
        elapsed = time.monotonic() - start
    finally:
        end.set()
        thread.join()
    assert ids == expected, f"Missing {len(expected-ids)}, unexpected {len(ids-expected)}"
    rss.append(sample_rss(pid))
    return dict(items=len(ids), pages=len(timings), bytes=received, seconds=round(elapsed, 2),
                firstPageMs=round(timings[0], 1), medianPageMs=round(statistics.median(timings), 1),
                p95PageMs=round(sorted(timings)[math.ceil(.95*len(timings))-1], 1),
                rssStartMiB=round(rss[0], 1), rssSampledPeakMiB=round(max(rss), 1))


def exercise(args, root):
    make_movies(root, args.count)
    data, config = root / "data", root / "config"
    config.mkdir()
    metadata = json.loads(args.plugin.with_name("meta.json").read_text())
    version = metadata["version"]
    target = data / "plugins" / f"Mediaflow_{version}"
    target.mkdir(parents=True)
    for name in (*metadata["assemblies"], "meta.json"):
        shutil.copyfile(args.plugin.with_name(name), target / name)
    with contextlib.closing(socket.socket()) as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    (config / "network.xml").write_text(f"<NetworkConfiguration><InternalHttpPort>{port}</InternalHttpPort>"
        "<LocalNetworkAddresses><string>127.0.0.1</string></LocalNetworkAddresses>"
        "<EnableIPv6>false</EnableIPv6><AutoDiscovery>false</AutoDiscovery>"
        "<EnableRemoteAccess>false</EnableRemoteAccess></NetworkConfiguration>")
    env = {**os.environ, "XDG_DATA_HOME": str(root), "XDG_CONFIG_HOME": str(config),
           "HTTP_PROXY": "http://127.0.0.1:1", "HTTPS_PROXY": "http://127.0.0.1:1", "NO_PROXY": "127.0.0.1"}
    for key in ("MEDIAFLOW_HARRIER_WORKER", "MEDIAFLOW_HARRIER_MODEL"):
        env.pop(key, None)
    process = subprocess.Popen([args.jellyfin, "--datadir", data, "--configdir", config, "--cachedir", root/"cache",
                                "--logdir", root/"logs", "--nowebclient", "--ffmpeg", args.ffmpeg],
                               cwd=root, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    client = Client(port)
    call = client.call
    try:
        deadline = time.monotonic() + 100
        while True:
            try:
                info = call("GET", "/System/Info/Public")
                if info and info.get("Version") == "10.11.11":
                    break
            except (OSError, AssertionError, http.client.HTTPException):
                pass
            if process.poll() is not None or time.monotonic() >= deadline:
                raise RuntimeError("Fixture Jellyfin startup failed")
            time.sleep(.25)
        password = secrets.token_urlsafe(24)
        call("GET", "/Startup/User")
        call("POST", "/Startup/User", body={"Name": "Bench-admin", "Password": password}, expected=204)
        call("POST", "/Startup/Complete", expected=204)
        admin, _ = client.login("Bench-admin", password)
        password = secrets.token_urlsafe(24)
        call("POST", "/Users/New", admin, {"Name": "Bench-viewer", "Password": password})
        viewer, uid = client.login("Bench-viewer", password)
        for label in ("public", "private"):
            query = urlencode(dict(name=label, collectionType="movies", paths=str(root / label), refreshLibrary="false"))
            call("POST", "/Library/VirtualFolders?" + query, admin, {"LibraryOptions": {
                "TypeOptions": [{"Type": "Movie", "MetadataFetchers": [], "ImageFetchers": []}],
                "EnableChapterImageExtraction": False, "EnableRealtimeMonitor": False}}, 204)
        libs = {f["Name"]: f["ItemId"] for f in call("GET", "/Library/VirtualFolders", admin)}
        policy = call("GET", "/Users/Me", viewer)["Policy"]

        def allow(label):
            call("POST", f"/Users/{uid}/Policy", admin, {**policy, "EnableAllFolders": False,
                 "EnabledFolders": [libs[label]]}, expected=204)

        allow("public")
        start = time.monotonic()
        call("POST", "/Library/Refresh", admin, expected=204)
        # Observe only the disposable plugin's committed state; leave its HTTP read path unused until timed.
        deadline = start + 900
        last_report = 0
        count = 0
        while time.monotonic() < deadline:
            files = list((data / "data" / "mediaflow").glob("*/mediaflow.db"))
            if files:
                with contextlib.closing(sqlite3.connect(files[0].as_uri() + "?mode=ro", uri=True)) as db:
                    count = db.execute("""SELECT count(*) FROM idx_movie
                        WHERE json_extract(item,'$.Overview') LIKE 'A fictional archivist%'""").fetchone()[0]
            if count == args.count:
                break
            if time.monotonic() - last_report > 20:
                print(f"Jellyfin scanner and metadata index {count}/{args.count}", flush=True)
                last_report = time.monotonic()
            time.sleep(1)
        assert count == args.count, f"Index preparation stopped at {count}/{args.count}"
        print(f"Prepared {count} documents in {time.monotonic()-start:.1f} s", flush=True)
        catalog = native_catalog(data, args.count)
        all_ids = set(catalog.values())
        public = {key for ordinal, key in catalog.items() if ordinal % 4 != 0}
        check_native(call, admin, catalog, all_ids)
        check_native(call, viewer, catalog, public)
        for label, who, ids in [("admin first", admin, all_ids), ("admin repeat", admin, all_ids),
                                ("viewer public", viewer, public)]:
            print(label, json.dumps(snapshot(client, who, ids, process.pid)), flush=True)
        allow("private")
        private = all_ids - public
        check_native(call, viewer, catalog, private)
        print("viewer after ACL change", json.dumps(snapshot(client, viewer, private, process.pid)), flush=True)
    finally:
        if process.poll() is None:
            process.send_signal(signal.SIGTERM)
            try:
                process.wait(timeout=15)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    for key in ("jellyfin", "ffmpeg", "plugin"):
        cli.add_argument("--"+key, type=lambda s: Path(s).resolve(strict=True), required=True)
    cli.add_argument("--count", type=int, default=1200)
    args = cli.parse_args()
    if not 4 <= args.count <= 10000:
        cli.error("--count supports 4 through 10000")
    with tempfile.TemporaryDirectory(prefix="mediaflow-catalog-benchmark-") as work:
        exercise(args, Path(work))
