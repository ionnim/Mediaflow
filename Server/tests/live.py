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
import sqlite3
import subprocess
import tempfile
import time
import zipfile
from urllib.parse import urlencode

import index_live
import spotlight_live
import invitations_live
import library_analytics_live
import library_background_live
import models_live
import playback_analytics_live
import statistics_dashboard_live
import statistics_session_live
import statistics_live
import statistics_delivery_live
import statistics_v1_live
import statistics_features_live
import statistics_year_live
import reviews_live
import kinopoisk_live
import seerr_config_live
import reviews_sync_live
import stability_live


def wait(check, timeout=100):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if result := check():
            return result
        time.sleep(0.3)
    raise RuntimeError("Timed out waiting for fixture")


def fixtures(root, ffmpeg, extra_movies=0, etv=False):
    video = root / "pattern.mp4"
    subprocess.run([ffmpeg, "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i", "color=s=128x72:r=5",
                    "-t", "60", "-c:v", "libx264", "-threads", "1", str(video)], check=True)
    for i in range(17):
        folder = root / ("movies" if i < 16 else "private") / f"Fixture {i:02} (2020)"
        folder.mkdir(parents=True)
        os.link(video, folder / f"{folder.name}.mp4")
        (folder / f"{folder.name}.nfo").write_text(f'<movie><title>Fixture {i:02}</title><year>2020</year>'
            f'{"<rating>8.5</rating>" if etv and i != 15 else ""}'
            f'{index_live.nfo(i) if i < 16 else "<genre>Drama</genre>"}'
            f'{"<tag>fixture-parental</tag>" if i == 0 else ""}'
            f'<uniqueid type="Tmdb" default="true">{1000+i}</uniqueid></movie>' )
    for i in range(extra_movies):
        folder = root / "movies" / f"Fixture Catalog {i:03} (2020)"
        folder.mkdir()
        os.link(video, folder / f"{folder.name}.mp4")
        (folder / f"{folder.name}.nfo").write_text(f'<movie><title>Fixture Catalog {i:03}</title><year>2020</year>'
            f'<genre>Drama</genre><uniqueid type="Tmdb" default="true">{10000+i}</uniqueid></movie>')
    series = root / "shows" / "Fixture Series (2020)"
    season = series / "Season 01"
    season.mkdir(parents=True)
    os.link(video, season / "Fixture Series S01E01.mp4")
    (series / "tvshow.nfo").write_text('<tvshow><title>Fixture Series</title>'
        '<uniqueid type="Tmdb" default="true">2000</uniqueid></tvshow>')


class Client:
    def __init__(self, port, name="Fixture"):
        self.port = port
        self.name = name
        self.devices = {}
        self.forwarded_for = None

    def request(self, method, path, token=None, body=None, headers=None):
        auth = f'MediaBrowser Client="{self.name}", Device="Fixture", DeviceId="{self.devices.get(token, "setup")}", Version="1"'
        if token:
            auth += f', Token="{token}"'
        fields = {"Authorization": auth, **(headers or {})}
        if self.forwarded_for is not None:
            fields["X-Forwarded-For"] = self.forwarded_for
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


def exercise(root, args, port):
    data = root / "data"
    config = root / "config"
    config.mkdir()
    manifest = Path(args.plugin).with_name("meta.json")
    plugin_info = json.loads(manifest.read_text())
    plugin_path = data / "plugins" / ("Mediaflow_" + plugin_info["version"])
    def install_current():
        plugin_path.mkdir(parents=True)
        shutil.copyfile(args.plugin, plugin_path / "Mediaflow.Plugin.dll")
        for assembly in plugin_info["assemblies"]:
            if assembly != "Mediaflow.Plugin.dll":
                shutil.copyfile(Path(args.plugin).with_name(assembly), plugin_path / assembly)
        shutil.copyfile(manifest, plugin_path / "meta.json")
        installed_hash = hashlib.sha256((plugin_path / "Mediaflow.Plugin.dll").read_bytes()).hexdigest()
        print(f"Installed fixture plugin {plugin_info['version']}, DLL SHA-256 {installed_hash}.", flush=True)
    previous_path = None
    if getattr(args, "previous_package", None):
        if args.area not in ("all", "reviews", "statistics-v3", "statistics-dashboard", "statistics-year", "statistics-session",
                             "reviews-sync", "invitations", "kinopoisk", "seerr-config", "index", "spotlight", "catalog"):
            raise ValueError("Use an area that exercises both the previous and current plugin")
        with zipfile.ZipFile(args.previous_package) as archive:
            previous = json.loads(archive.read("meta.json"))
            same_index_version = args.area == "index" and previous["version"] == plugin_info["version"] == "0.6.9.0"
            assert (args.area == "catalog" or same_index_version or previous["version"] in ("0.2.0.0", "0.3.0.0", "0.4.0.0", "0.4.1.0", "0.4.2.0", "0.4.2.1",
                                            "0.5.2.0", "0.5.3.0", "0.6.0.0", "0.6.1.0", "0.6.2.0")
                    or (args.area in ("spotlight", "index") and previous["version"] == "0.6.9.0")
                    or (args.area == "spotlight" and previous["version"] in ("0.6.10.0", "0.6.11.0"))
                    or (args.area == "statistics-year" and previous["version"] in ("0.6.7.0", "0.6.34.0"))
                    or (args.area in ("reviews", "reviews-sync") and previous["version"] == "0.6.3.0")
                    or (args.area == "kinopoisk" and previous["version"] in ("0.6.3.0", "0.6.4.0")))
            assert previous["guid"] == plugin_info["guid"]
            assert previous["targetAbi"] == plugin_info["targetAbi"] and (same_index_version or plugin_info["version"] != previous["version"])
            previous_path = data / "plugins" / ("Mediaflow_" + previous["version"])
            previous_path.mkdir(parents=True)
            for name in ("meta.json", *previous["assemblies"]):
                (previous_path / name).write_bytes(archive.read(name))
    elif args.area != "catalog":
        install_current()
    if args.enhanced:
        je = data / "plugins" / "Jellyfin Enhanced_12.18.0.0"
        je.mkdir()
        shutil.copyfile(args.enhanced, je / "Jellyfin.Plugin.JellyfinEnhanced.dll")
    pc = data / "plugins" / "configurations"
    pc.mkdir(parents=True)
    (pc / "Mediaflow.Plugin.xml").write_text('<Configuration><EnableModelMirror>true</EnableModelMirror>'
        f'<ModelQuotaBytes>{models_live.quota_for(args.model)}</ModelQuotaBytes><EnableEnhancedReviewSync>'
        + ('true' if args.area == 'reviews-sync' else 'false') + '</EnableEnhancedReviewSync></Configuration>')
    verify_map = args.area == "statistics-map"
    remote = ('<KnownProxies><string>127.0.0.1</string></KnownProxies><EnableRemoteAccess>true</EnableRemoteAccess>'
              if verify_map else '<EnableRemoteAccess>false</EnableRemoteAccess>')
    (config / "network.xml").write_text('<NetworkConfiguration><InternalHttpPort>' + str(port) +
        '</InternalHttpPort><LocalNetworkAddresses><string>127.0.0.1</string></LocalNetworkAddresses>'
        '<EnableIPv6>false</EnableIPv6><AutoDiscovery>false</AutoDiscovery>'
        + remote + '</NetworkConfiguration>')
    extra_movies = 175 if args.area == "stability" else 0
    if args.area == "statistics-year":
        extra_movies = int(os.getenv("MEDIAFLOW_TEST_YEAR_EXTRA_MOVIES", "0"))
    if args.area == "spotlight-benchmark":
        import spotlight_benchmark
        extra_movies = spotlight_benchmark.TITLES - 17
    fixtures(root, args.ffmpeg, extra_movies, etv=args.area in ("etv", "catalog"))
    if args.area == "reviews" and previous_path is None:
        season = root / "shows" / "Fixture Series (2020)" / "Season 02"
        season.mkdir()
        os.link(root / "pattern.mp4", season / "Fixture Series S02E01.mp4")
        for number in (1, 2):
            stem = f"Fixture Series S0{number}E01"
            nfo = season.parent / f"Season 0{number}" / f"{stem}.nfo"
            nfo.write_text(f"<episodedetails><title>{stem}</title><season>{number}</season>"
                           "<episode>1</episode></episodedetails>")
    if args.area == "spotlight-benchmark":
        statistics_year_live.create_poster(root, args.ffmpeg)
        spotlight_benchmark.seed(root)
    if args.area in ("kinopoisk", "statistics-kinopoisk"):
        kinopoisk_live.seed(root, args.ffmpeg, statistics_only=args.area == "statistics-kinopoisk")
    if args.area == "spotlight":
        statistics_year_live.create_poster(root, args.ffmpeg)
        spotlight_live.seed(root)
    if args.area == "statistics-year":
        statistics_year_live.create_poster(root, args.ffmpeg)
        statistics_year_live.add_credits(root)
    client = Client(port)
    call = client.call
    # Keep synthetic titles local even when a host plugin tries to look them up.
    env = {**os.environ, "XDG_DATA_HOME": str(root), "XDG_CONFIG_HOME": str(config),
           "HTTP_PROXY": "http://127.0.0.1:1", "HTTPS_PROXY": "http://127.0.0.1:1", "NO_PROXY": "localhost,127.0.0.1"}
    env.setdefault("DOTNET_PROCESSOR_COUNT", "2")
    # Never use the host's Seerr credentials in disposable servers.
    env.pop("MEDIAFLOW_SEERR_API_KEY", None)
    env.pop("MEDIAFLOW_SEERR_API_KEY_FILE", None)
    if args.area == "catalog" and args.repository.startswith("https://"):
        env["NO_PROXY"] += ",raw.githubusercontent.com,github.com,release-assets.githubusercontent.com,objects.githubusercontent.com"
    if verify_map:
        client.forwarded_for = "127.0.0.1"
        env["MEDIAFLOW_GEOIP_FILE"] = str(statistics_delivery_live.fixture_areas(root))
    verify_analytics = args.area == "statistics-v3" or (
        args.area == "all" and tuple(map(int, plugin_info["version"].split("."))) >= (0, 3, 0, 0)
    )
    if verify_analytics or args.area in ("statistics-dashboard", "stability"):
        env["MEDIAFLOW_DELIVERY_METER"] = "1" if verify_analytics or args.area == "stability" or os.getenv("MEDIAFLOW_TEST_CADDY") else "0"
    if args.area == "reviews-sync":
        env["MEDIAFLOW_DELIVERY_METER"] = "0"
    def start():
        environment = env.copy()
        if args.area == "index" and previous_path:
            environment.pop("MEDIAFLOW_HARRIER_WORKER", None)
            environment.pop("MEDIAFLOW_HARRIER_MODEL", None)
        return subprocess.Popen([args.jellyfin, "--datadir", str(data), "--configdir", str(config),
            "--cachedir", str(root / "cache"), "--logdir", str(root / "logs"), "--nowebclient",
            "--ffmpeg", args.ffmpeg], cwd=root, env=environment, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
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
    def restart(offline=None, *, upgrade=True):
        nonlocal process, previous_path
        stop(process)
        if offline:
            offline()
        if previous_path is not None and upgrade:
            previous_path.rename(root / "previous-package")
            install_current()
            previous_path = None
        process = start()
        wait(ready)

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
        if args.area == "catalog":
            import catalog_live
            catalog_live.run(client, admin, viewer, args.repository, plugin_info, plugin_path,
                             previous if previous_path else None, restart, wait, locked_upgrade=args.locked_upgrade)
            previous_path = None  # The catalog has already upgraded this installation.
            if args.locked_upgrade or tuple(map(int, plugin_info["version"].split("."))) < (0, 6, 13, 0):
                return
        verify_history = args.area in ("statistics-v1", "statistics-v3") or (
            args.area == "all" and tuple(map(int, plugin_info["version"].split("."))) >= (0, 2, 0, 0)
        )
        if verify_history:
            viewer_second, _ = client.login("Fixture-viewer", password, device_id="Fixture-second-device")
        verify_cross_user_reviews = args.area == "reviews" and previous_path is None
        if verify_history or verify_cross_user_reviews:
            other_password = secrets.token_urlsafe(24)
            call("POST", "/Users/New", admin, {"Name": "Fixture-other-viewer", "Password": other_password})
            other_viewer, _ = client.login("Fixture-other-viewer", other_password)
        call("GET", "/Mediaflow/v1/capabilities", expected=401)
        caps = call("GET", "/Mediaflow/v1/capabilities", viewer)
        assert caps["apiVersion"] == 1 and set(caps["features"]) >= {"models", "reviews", "index", "statistics"}
        if args.area == "seerr-config":
            if previous_path is not None:
                call("GET", seerr_config_live.DISCOVERY, viewer, expected=404)
                restart()
            seerr_config_live.run(client, admin, viewer, restart, pc / "Mediaflow.Plugin.xml")
            return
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
            if len(rows) != 17 + extra_movies or any("Tmdb" not in r.get("ProviderIds", {}) for r in rows):
                return None
            if args.area == "statistics-kinopoisk":
                identifiers = {v for r in rows for k, v in r["ProviderIds"].items() if k.casefold() == "kinopoisk"}
                if not {kinopoisk_live.identity(0), kinopoisk_live.identity(1)} <= identifiers:
                    return None
            return rows
        all_movies = wait(indexed_movies, timeout=360 if args.area == "spotlight-benchmark" else 100)
        all_movies.sort(key=lambda i: int(i["ProviderIds"]["Tmdb"]))
        movies = [i["Id"].replace("-", "") for i in all_movies[:16]]
        hidden = all_movies[-1]["Id"].replace("-", "")
        def indexed_series():
            rows = titles("Series", admin)
            return rows if rows and (args.area != 'kinopoisk' or len(rows) == 2) else None
        series = [i["Id"].replace("-", "") for i in wait(indexed_series)]
        libs = {row["Name"]:row["ItemId"] for row in call("GET", "/Library/VirtualFolders", admin)}
        policy = call("GET", "/Users/Me", viewer)["Policy"]
        def allow(names, blocked_tags=()):
            updated = {**policy, "EnableAllFolders": False, "EnabledFolders": [libs[k] for k in names], "IsHidden": False,
                       "BlockedTags": list(blocked_tags)}
            call("POST", f"/Users/{uid}/Policy", admin, updated, 204)
        allow(["movies", "shows"])
        assert len(titles("Movie", viewer)) == 16 + extra_movies
        if args.area in ("catalog", "spotlight") and tuple(map(int, plugin_info["version"].split("."))) >= (0, 6, 36, 0):
            spotlight_live.resolve_links(client, viewer, uid, movies, series, allow)
        if args.area in ("popular", "catalog"):
            import popular_live
            episode = wait(lambda: titles("Episode", admin))[0]["Id"].replace("-", "")
            popular_live.run(call, admin, viewer, aid, uid, movies, hidden, series[0], episode, allow, data)
            if "etv" not in caps["features"] and tuple(map(int, plugin_info["version"].split("."))) < (0, 6, 14, 0):
                return
        if args.area in ("etv", "catalog"):
            import etv_live
            assert "etv" in caps["features"]
            etv_live.run(call, admin, viewer, uid, movies, hidden, allow, data, wait, restart)
            return
        if args.area == "popular":
            return
        if args.enhanced and args.area in ("all", "reviews"):
            reviews_live.seed_enhanced(data, movies, series, aid, uid)
        profile_count = 3 if verify_history or verify_cross_user_reviews else 2
        print(f"Jellyfin {version}: {profile_count} fixture profiles, {17 + extra_movies} synthetic movies, {len(series)} series.", flush=True)
        if args.area == "spotlight-benchmark":
            spotlight_benchmark.run(client, admin, viewer, uid, root)
            return
        if args.area == "spotlight":
            if previous_path is not None:
                if previous["version"] in ("0.6.10.0", "0.6.11.0"):
                    assert "spotlight" in caps["features"]
                    prior = call("GET", "/Mediaflow/v1/spotlight", viewer)
                    assert prior["schema"] == 1 and "pluginVersion" not in prior
                    assert bool(prior.get("groupedCast")) == (previous["version"] == "0.6.11.0")
                else:
                    assert "spotlight" not in caps["features"]
                    call("GET", "/Mediaflow/v1/spotlight", viewer, expected=404)
                restart()
            spotlight_live.run(client, admin, viewer, uid, movies, series, hidden, allow, root, plugin_info["version"])
            return
        if args.area in ("kinopoisk", "statistics-kinopoisk"):
            if previous_path is not None:
                previous_caps = call("GET", "/Mediaflow/v1/capabilities", viewer)["features"]
                assert ("kinopoiskImport" in previous_caps) == (previous["version"] in (
                    "0.6.1.0", "0.6.2.0", "0.6.3.0", "0.6.4.0"))
                call("POST", f"{kinopoisk_live.ROUTE}/items", viewer, {"itemIds": [movies[1]]}, expected=404)
                restart()
            kinopoisk_live.run(client, admin, viewer, uid, movies, series, hidden, allow, data,
                               statistics_only=args.area == "statistics-kinopoisk")
            return
        if args.area == "statistics-session":
            if previous_path is not None:
                previous_status = 400 if previous["version"] in ("0.6.1.0", "0.6.2.0") else 404
                call("POST", statistics_session_live.COMMANDS, admin, {"command": "Unknown"}, expected=previous_status)
                restart()
            statistics_session_live.run(client, admin, viewer, aid, movies)
            return
        if args.area == "stability":
            tokens = [client.login("Fixture-viewer", password, device_id=f"Fixture-load-{i}")[0] for i in range(8)]
            stability_live.run(client, admin, tokens, movies, 16 + extra_movies, data, plugin_info["version"], allow)
            return
        if args.area == "invitations":
            if previous_path is not None:
                call("GET", "/Mediaflow/v1/invitations/options", admin, expected=404)
                restart()
            invitations_live.run(client, admin, viewer, libs, data, server["Id"], restart)
            return
        if args.area == "reviews-sync":
            reviews_sync_live.run(client, admin, viewer, movies, series[0], data, server["Id"], allow,
                                  restart, previous_path is not None, args.enhanced is not None, wait)
            return
        if args.area == "statistics-dashboard":
            previous_imports = 0
            if previous_path is not None:
                statistics_dashboard_live.seed_previous_import(call, admin, uid, movies[0], data, server["Id"])
                restart()
                previous_imports = 1
            statistics_dashboard_live.run(client, admin, viewer, movies[0], data, server["Id"], allow, previous_imports)
            return
        if args.area == "statistics-year":
            movies += [i["Id"].replace("-", "") for i in all_movies[17:]]
            hidden = all_movies[16]["Id"].replace("-", "")
            if previous_path is not None:
                if previous["version"] in ("0.6.7.0", "0.6.34.0"):
                    statistics_year_live.check_upgrade(call, viewer, uid, movies, data, server["Id"], restart,
                                                       previous["version"])
                else:
                    call("GET", statistics_year_live.ROUTE, viewer, expected=404)
                    restart()
                statistics_year_live.probe_cache(client, admin, viewer, "restored")
                viewer, _ = client.login("Fixture-viewer", password, device_id="Fixture-recap-relogin")
            statistics_year_live.probe_cache(client, admin, viewer, "fresh")
            statistics_year_live.run(client, admin, viewer, aid, uid, movies, hidden, data, server["Id"], allow)
            return
        if verify_map:
            statistics_delivery_live.run_map(client, admin, viewer, movies[0])
            if "completedDownloads" in caps["features"]:
                statistics_features_live.verify_saved_copies(client, admin, viewer, movies[0], hidden, password, wait)
                library_background_live.run(client, admin, viewer, allow)
                import statistics_calendar_live
                statistics_calendar_live.run(call, admin, viewer, uid, movies[0], data, server["Id"])
            return
        if verify_history:
            try:
                statistics_v1_live.run(client, admin, viewer, viewer_second, other_viewer, movies, server["Id"], restart, data)
            except AssertionError:
                # Expose only time deltas and states from this synthetic fixture. This helps
                # distinguish a lost observation from a slow client or a host clock jump.
                for database in data.glob("**/mediaflow/*/mediaflow.db"):
                    with sqlite3.connect(database) as db:
                        print("Fixture observations (session, relative ms, kind, paused, position ms, runtime ms):",
                              db.execute("""SELECT e.session,e.stamp-s.started,e.kind,e.paused,e.position_ms,e.runtime_ms
                                  FROM mf_events e JOIN mf_sessions s ON s.id=e.session ORDER BY e.id DESC LIMIT 16""").fetchall(),
                              flush=True)
                raise
            if args.area == "statistics-v1":
                return
        if args.area == "models":
            models_live.run(client, admin, viewer, args.model)
            return
        if args.area == "reviews":
            if previous_path is not None:
                reviews_live.verify_upgrade(call, admin, viewer, movies, data, restart)
            else:
                def two_episodes():
                    # The 12.4 slim DTO can omit ParentIndexNumber during indexing.
                    episodes = call("GET", "/Items?Recursive=true&IncludeItemTypes=Episode&Fields=Path", admin)["Items"]
                    result = {n: row["Id"] for n in (1, 2) for row in episodes
                              if f"S0{n}E01" in (row.get("Path", "") + row.get("Name", ""))}
                    return result if len(result) == 2 else None
                reviews_live.verify_social(client, admin, viewer, other_viewer, movies[0], series[0], wait(two_episodes), allow)
                reviews_live.run(call, admin, viewer, movies, series, enhanced=bool(args.enhanced), other_viewer=other_viewer)
            return
        if args.area == "index":
            if previous_path:
                wait(lambda: call("GET", "/Mediaflow/v1/index/status", admin)["pending"] >= len(movies))
                restart()
            index_live.run(call, admin, viewer, movies)
            index_live.incremental(root, call, admin, viewer)
            if os.getenv("MEDIAFLOW_HARRIER_WORKER"):
                restart(lambda: index_live.interrupt_fixture(data, movies))
                index_live.recover_and_remove(root, call, admin, viewer, movies)
            return
        statistics_live.run(call, admin, viewer, movies, request=client.request)
        if args.area == "statistics": return
        if verify_analytics:
            statistics_features_live.run(call, admin, viewer, allow)
            statistics_features_live.verify_legacy_interval(call, viewer, data)
            playback_analytics_live.run(call, admin, viewer, allow)
            library_analytics_live.run(call, admin, viewer, allow, data)
            library_background_live.run(client, admin, viewer, allow)
            statistics_delivery_live.run(client, admin, viewer, movies, data, allow)
            if args.area == "statistics-v3":
                playback_analytics_live.run_marathon(client, admin, viewer, allow, root, args.ffmpeg)
                return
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
        models_live.run(client, admin, viewer, args.model)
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
        if verify_analytics:
            playback_analytics_live.run_marathon(client, admin, viewer, allow, root, args.ffmpeg)
    finally:
        stop(process)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("jellyfin", "ffmpeg", "plugin"):
        parser.add_argument("--"+name, required=True, type=lambda s: str(Path(s).resolve(strict=True)))
    parser.add_argument("--enhanced", type=Path)
    parser.add_argument("--model", action="append", default=[], metavar="[ID=]GGUF",
                        help="Verify a real catalog file. Repeat per model. Legacy paths imply harrier.")
    parser.add_argument("--previous-package", type=Path, help="Start with an earlier ZIP, then upgrade the disposable server on restart")
    parser.add_argument("--repository", help="Local manifest file or public Mediaflow repository URL for the catalog test")
    parser.add_argument("--locked-upgrade", action="store_true", help="Keep old plugin DLLs locked through repeated catalog restarts")
    parser.add_argument("--area", choices=["all", "models", "reviews", "index", "spotlight", "spotlight-benchmark", "catalog", "statistics", "statistics-v1",
                                         "statistics-v3", "statistics-map", "statistics-kinopoisk", "statistics-dashboard", "statistics-year", "statistics-session", "reviews-sync",
                                         "invitations", "stability", "kinopoisk", "seerr-config", "popular", "etv"], default="all")
    args = parser.parse_args()
    if args.area == "catalog" and not args.repository:
        parser.error("--area catalog requires --repository")
    if args.locked_upgrade and (args.area != "catalog" or not args.previous_package):
        parser.error("--locked-upgrade requires --area catalog and --previous-package")
    try:
        args.model = models_live.files_from_arguments(args.model)
    except ValueError as error:
        parser.error(str(error))
    with tempfile.TemporaryDirectory(prefix="mediaflow-live-") as directory:
        with contextlib.closing(socket.socket()) as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        exercise(Path(directory), args, port)


if __name__ == "__main__":
    main()
