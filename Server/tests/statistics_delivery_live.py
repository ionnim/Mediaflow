"""Verify authenticated origin, local map and an optional real nginx downstream counter."""
import contextlib
import json
import secrets
from urllib.parse import urlencode
from io import StringIO
import os
from pathlib import Path
import socket
import sqlite3
import struct
import subprocess
import sys
import tempfile
import time

from statistics_v1_live import FixturePlayback, poll

BASE = "/Mediaflow/v1/statistics"
IMPORT = Path(__file__).resolve().parents[1] / "tools/import_delivery.py"


def fixture_areas(root):
    sys.path.insert(0, str(IMPORT.parent))
    from build_geo_directory import build
    target = root / "areas.db"
    build(StringIO("network,kind,region,latitude,longitude,radius_km\n"
        "203.0.113.0/24,region,Fixture,48.1234,11.8789,30\n203.0.113.64/26,vpn,,,,\n"
        "2001:db8::/32,region,Fixture,48.1234,11.8789,30\n"), target)
    return target


def run_map(client, admin, viewer, item):
    linked = BASE + "/admin/map?includeTargets=true"
    database = BASE + "/admin/geoip"
    call = client.call
    status = call("GET", database, admin)
    assert status["external"] and status["ready"]
    call("POST", database + "/remove?revision=0", admin, expected=409)
    call("GET", linked, expected=401)
    call("GET", linked, viewer, expected=403)
    assert call("GET", linked, admin)["groups"] == []
    # This fixture is bound to loopback and trusts only loopback as its proxy.
    for peer, state in [("203.0.113.1", "region"), ("203.0.113.64", "vpn"), ("198.51.100.1", "unknown")]:
        origin = type(client)(client.port)
        origin.devices = client.devices
        origin.forwarded_for = peer
        play = FixturePlayback(origin, viewer, item)
        play.report(0)
        try:
            if state == "region":
                # Change the network before the admin opens the map. A paused client may send
                # no further telemetry, even while Jellyfin still lists it as actively playing.
                origin.forwarded_for = "203.0.113.64"
                play.report(1, "Progress", paused=True)
                time.sleep(32)
                current, = (s for s in call("GET", "/Sessions", admin) if s.get("NowPlayingItem"))
                assert current["PlayState"]["IsPaused"] and current["RemoteEndPoint"] == origin.forwarded_for
            result = client.call("GET", BASE + "/admin/map", admin)
            assert result["lookup"] == "localDatabase"
            group, = result["groups"]
            assert "targets" not in group
            snapshot = call("GET", linked, admin)
            assert snapshot["linked"] and snapshot["serverId"] and peer not in json.dumps(snapshot)
            area, = snapshot["groups"]
            target, = area["targets"]
            assert set(target) == {"sessionId", "userId", "itemId", "playlistItemId", "mediaSourceId", "liveStreamId"}
            details = call("GET", BASE + "/admin/live/session?" + urlencode({"sessionId": target["sessionId"]}), admin)
            assert details["target"] == target and details["area"]["state"] == state
            assert all(details["area"][k] == group[k] for k in details["area"])
            assert group["state"] == state and group["streams"] == group["viewers"] == 1
            if state == "region":
                assert (group["region"],group["latitude"],group["longitude"],group["radiusKm"]) == ("Fixture",48.1,11.9,38)
                play.report(1, "Progress", paused=False)
                resumed, = call("GET", linked, admin)["groups"]
                assert resumed["state"] == "region" and resumed["targets"] == [target]
                assert call("GET", BASE + "/admin/live/session?" + urlencode({"sessionId": target["sessionId"]}), admin)["area"] == details["area"]
            else:
                assert all(group[key] is None for key in ("region","latitude","longitude","radiusKm"))
        finally:
            play.report(1, "Stopped")
        # The next iteration replays the same item on the same connection from a different network.
        assert not call("GET", linked, admin)["groups"]
        assert call("GET", linked, admin)["groups"] == []
    password = secrets.token_urlsafe(24)
    call("POST", "/Users/New", admin, {"Name": "Map-viewer", "Password": password})
    sessions = []
    try:
        for token, address in [(viewer, "203.0.113.1"), (client.login("Map-viewer", password, "map-a")[0], "2001:db8::1"),
                               (client.login("Map-viewer", password, "map-b")[0], "203.0.113.3")]:
            origin = type(client)(client.port)
            origin.devices, origin.forwarded_for = client.devices, address
            stream = FixturePlayback(origin, token, item)
            stream.report(0)
            sessions.append(stream)
        group, = call("GET", linked, admin)["groups"]
        assert group["streams"] == len({t["sessionId"] for t in group["targets"]}) == 3
        assert group["viewers"] == len({t["userId"] for t in group["targets"]}) == 2
    finally:
        for stream in sessions:
            stream.report(1, "Stopped")
    print("Map: start location, long pause, network change, resume, stop, replay, VPN, unknown and shared viewer counts passed.", flush=True)


@contextlib.contextmanager
def proxy(nginx, root, client):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    log = root / "counters.log"
    config = root / "nginx.conf"
    config.write_text(f"""
daemon off;
master_process off;
pid "{root}/proxy.pid";
error_log /dev/null;
events {{ worker_connections 64; }}
http {{
    map $upstream_http_x_mediaflow_receipt $metered {{ "" 0; default 1; }}
    map $request_completion $finished {{ OK 1; default 0; }}
    log_format meter 'v1 $upstream_http_x_mediaflow_receipt $body_bytes_sent $status $finished $request_time';
    access_log "{log}" meter if=$metered;
    server {{
        listen 127.0.0.1:{port};
        proxy_buffering off;
        proxy_hide_header X-Mediaflow-Receipt;
        proxy_set_header X-Mediaflow-Receipt "";
        location / {{ proxy_pass http://127.0.0.1:{client.port}; }}
        location /abort/ {{ proxy_buffering on; limit_rate 8k; proxy_ignore_headers X-Accel-Limit-Rate;
                           proxy_pass http://127.0.0.1:{client.port}/; }}
    }}
}}
""")
    p = subprocess.Popen([nginx, "-p", str(root), "-c", str(config)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if p.poll() is not None:
                raise RuntimeError("Local nginx could not start")
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=1):
                    break
            except OSError:
                time.sleep(.05)
        proxied = type(client)(port)
        proxied.devices = client.devices
        yield proxied, log
    finally:
        if p.poll() is None:
            p.terminate()
        p.wait(timeout=5)


def run(client, admin, viewer, movies, data, allow):
    call = client.call
    item = movies[0]
    url = f"/Items/{item}/Download"
    for path in ("/admin/map", "/admin/delivery"):
        call("GET", BASE + path, expected=401)
        call("GET", BASE + path, viewer, expected=403)
    play = FixturePlayback(client, viewer, item)
    play.report(0)
    try:
        groups = call("GET", BASE + "/admin/map", admin)["groups"]
        assert any(g["state"] == "local" and g["streams"] > 0 and g["viewers"] > 0 for g in groups), "Loopback playback missing"
        assert all(g["latitude"] is None and g["longitude"] is None for g in groups)
        assert all("userId" not in g and "address" not in g for g in groups)
        direct, response = client.request("GET", url, viewer,
            headers={"Range":"bytes=0-31", "X-Mediaflow-Receipt":"0"*32})
        try:
            assert response.status == 206 and len(response.read()) == 32
            receipt = response.getheader("X-Mediaflow-Receipt")
            assert receipt and receipt != "0"*32, "Origin must assign a fresh receipt"
        finally:
            direct.close()
        def direct_delivery():
            state = call("GET", BASE + "/self/delivery", viewer)
            return state if state["rows"] else None
        own = poll(direct_delivery, "background delivery receipt")
        assert own["enabled"] and own["rows"][0]["stage"] == "request"
        assert own["rows"][0]["rangeEnd"] == 31 and own["rows"][0]["transferredBytes"] is None
        nginx = os.environ.get("MEDIAFLOW_TEST_NGINX")
        if nginx:
            with tempfile.TemporaryDirectory() as temp, proxy(nginx, Path(temp), client) as (p, log):
                for token, options in [(viewer, {"Range":"bytes=0-31"}), (viewer, {"Range":"bytes=0-31"}),
                                       (admin, {"Range":"bytes=0-15"}), (viewer, {})]:
                    link, reply = p.request("GET", url, token, headers=options)
                    try:
                        assert not reply.getheader("X-Mediaflow-Receipt")
                        received = len(reply.read())
                        assert reply.status == (206 if options else 200) and received > 0
                    finally:
                        link.close()
                full_size = received
                # The normal 3 KiB sample fits inside a TCP send buffer. Temporarily append a valid
                # free-space box to this disposable, hardlinked movie to force an in-flight transfer.
                with (data.parent / "pattern.mp4").open("r+b") as fixture:
                    original = fixture.seek(0, os.SEEK_END)
                    padded = original + 8 * 1024 * 1024
                    try:
                        fixture.write(struct.pack(">I4s", padded-original, b"free"))
                        fixture.truncate(padded)
                        fixture.flush()
                        conn, reply = p.request("GET", "/abort" + url, viewer)
                        assert reply.status == 200 and int(reply.getheader("Content-Length")) == padded
                        assert len(reply.read(1)) == 1
                        tcp = reply.fp.raw._sock
                        tcp.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                        reply.close()
                        conn.close()
                    finally:
                        fixture.truncate(original)
                deadline = time.monotonic() + 8
                while time.monotonic() < deadline and len(log.read_bytes().splitlines()) < 5:
                    time.sleep(.1)
                assert len(log.read_bytes().splitlines()) == 5, "nginx did not observe five distinct deliveries"
                db, = data.glob("**/mediaflow/*/mediaflow.db")
                receipts = [line.split()[1].decode() for line in log.read_bytes().splitlines()]
                def persisted():
                    with contextlib.closing(sqlite3.connect(db)) as connection:
                        return connection.execute("SELECT count(*) FROM mf_delivery_receipts WHERE receipt IN (?,?,?,?,?)",
                                                  receipts).fetchone()[0] == 5
                poll(persisted, "background proxy receipts")
                for outcome in ("recorded", "repeated"):
                    import json
                    result = subprocess.run([sys.executable, "-B", str(IMPORT), str(db), str(log)],
                        capture_output=True, check=True, text=True)
                    assert json.loads(result.stdout)[outcome] == 5
                own = call("GET", BASE + "/self/delivery", viewer)
                measured = [r for r in own["rows"] if r["transferredBytes"] is not None]
                ranges = [r for r in measured if r["stage"] == "rangeSentByProxy"]
                partials = [r for r in measured if r["stage"] == "partialTransfer"]
                assert len(partials) == 1, [(r["stage"], r["transferredBytes"], r["responseLength"],
                                            r["downstreamStatus"], r["proxyRequestMs"]) for r in measured]
                partial = partials[0]
                assert len(ranges) == 2 and sum(r["transferredBytes"] for r in ranges) == 64
                assert len([r for r in measured if r["stage"] == "fullFileSentByProxy"]) == 1
                assert all(r["deviceConfirmed"] is None for r in measured)
                assert 0 < partial["transferredBytes"] < partial["resourceBytes"] == padded
                expected = full_size + 64 + partial["transferredBytes"]
                assert own["totals"]["measuredBytes"] == expected
                assert own["users"] is None and all("userId" not in r for r in own["rows"])
                server = call("GET", BASE + "/admin/delivery", admin)
                assert len(server["users"]) >= 2 and server["totals"]["measuredBytes"] == expected + 16
                summary = call("GET", BASE + "/self/summary", viewer)["stream"]
                assert summary["measuredBytes"] == expected and summary["deliveryMeter"]["measuredRequests"] == 4
                print(f"nginx delivery: repeated ranges 64 B, full {full_size} B, interrupted {partial['transferredBytes']} B; two users, replay idempotent.", flush=True)
        allow(["shows"])
        assert not call("GET", BASE + "/self/delivery", viewer)["rows"], "Revoked item leaked through delivery API"
    finally:
        allow(["movies", "shows"])
        play.report(1, "Stopped")
