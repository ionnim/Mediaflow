"""Verify combined reports and an optional Caddy counter on a disposable Jellyfin."""
import contextlib
import json
import os
from pathlib import Path
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import uuid

from statistics_v1_live import FixturePlayback, poll

BASE = "/Mediaflow/v1/statistics"
TOOLS = Path(__file__).resolve().parents[1] / "tools"
DAY = 86_400_000


def historical_fixture(db, server, viewer, item, day):
    with sqlite3.connect(db) as conn:
        for offset, bitrate in [(-500, 8_000_000), (-250, None)]:
            start = day + offset
            session = conn.execute("""INSERT INTO mf_sessions
                (transport,viewer,item,client,started,last_seen,state,source,source_zone)
                VALUES(?,?,?,'Fixture new',?,?,'stopped','jellyfin.start','UTC')""",
                ("dashboard-" + str(offset), viewer, item, start, start + 1000)).lastrowid
            event = conn.execute("""INSERT INTO mf_events(session,stamp,kind,paused,position_ms,runtime_ms,method,bitrate)
                VALUES(?,?,'start',0,0,180000,'DirectPlay',?)""", (session, start, bitrate)).lastrowid
            conn.execute("INSERT INTO mf_intervals VALUES(?,?,?,'active',?,0,1000)",
                         (session, start, start + 1000, event))
        for origin, source, stamp, duration, method, bitrate in [
            (server, "tracearr", day - 300, 120_000, "copy", 8000),
            (server, "tracearr", day + 100, None, None, 8000),
            (server, "tracearr", day + 1000, 3600, "transcode", 4000),
            (uuid.uuid4().hex, "tracearr", day + 100, 9999, "transcode", 8000),
            (server, "playbackReporting", None, 10_000, "Transcode", None)]:
            key = uuid.uuid4().hex
            conn.execute("""INSERT INTO mf_import_history VALUES(?,?,?,?,?,NULL,?,NULL,?,'Fixture import',?)""",
                         (source, origin, key, viewer, item, stamp, duration, method))
            if bitrate is not None:
                conn.execute("INSERT INTO mf_import_tracearr_bitrate VALUES(?,?,?,?)", (source, origin, key, bitrate))


def seed_previous_import(call, admin, viewer, item, data, server):
    database, = data.glob("**/mediaflow/*/mediaflow.db")
    start = int(time.time() * 1000) - 14 * DAY
    with sqlite3.connect(database) as db:
        db.execute("""INSERT INTO mf_import_history VALUES('tracearr',?,?,?,?,NULL,?,NULL,60000,'Fixture old',NULL)""",
                   (server.replace("-", "").lower(), uuid.uuid4().hex, viewer.replace("-", "").lower(), item, start))
    bounds = f"?from={start - 1000}&until={start + 1000}"
    row, = call("GET", BASE + "/admin/imported" + bounds, admin)["rows"]
    assert row["source"] == "tracearr" and row["reportedDurationMs"] == 60000


@contextlib.contextmanager
def proxy(caddy, root, client):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    log = root / "delivery.jsonl"
    config = root / "Caddyfile"
    config.write_text(f"""
{{
    admin off
    auto_https off
}}
import "{TOOLS / 'mediaflow-delivery.caddy'}"
http://127.0.0.1:{port} {{
    import mediaflow_delivery_log "{log}"
    reverse_proxy 127.0.0.1:{client.port} {{
        import mediaflow_delivery_receipts
    }}
}}
""")
    p = subprocess.Popen([caddy, "run", "--config", str(config), "--adapter", "caddyfile"],
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            if p.poll() is not None:
                raise RuntimeError("The fixture Caddy proxy failed to start")
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=.15):
                    break
            except OSError:
                time.sleep(.15)
        else:
            raise RuntimeError("The fixture Caddy proxy did not start listening")
        proxied = type(client)(port)
        proxied.devices = client.devices
        yield proxied, log
    finally:
        if p.poll() is None:
            p.terminate()
        p.wait(timeout=8)


def measured_traffic(caddy, client, admin, viewer, item, database):
    call = client.call
    with tempfile.TemporaryDirectory(prefix="mediaflow-caddy-") as directory, proxy(caddy, Path(directory), client) as (c, log):
        sizes = []
        for token, count in [(viewer, 32), (viewer, 32), (admin, 16), (viewer, None)]:
            headers = {"X-Mediaflow-Receipt": "0" * 32}
            if count:
                headers["Range"] = f"bytes=0-{count - 1}"
            connection, response = c.request("GET", f"/Items/{item}/Download", token, headers=headers)
            try:
                size = len(response.read())
                assert response.status == (206 if count else 200) and (size == count if count else size > 0)
                assert not response.getheader("X-Mediaflow-Receipt")
                sizes.append(size)
            finally:
                connection.close()
        deadline = time.monotonic() + 8
        observed = []
        while time.monotonic() < deadline:
            if log.is_file():
                observed = [row for line in log.read_text().splitlines() if (row := json.loads(line)).get("mediaflow_receipt")]
            if len(observed) == 4:
                break
            time.sleep(.1)
        assert sorted(row["size"] for row in observed) == sorted(sizes)
        assert all("request" not in row and "resp_headers" not in row and "user_id" not in row for row in observed)
        receipts = [row["mediaflow_receipt"] for row in observed]
        def persisted():
            with contextlib.closing(sqlite3.connect(database)) as db:
                return db.execute("SELECT count(*) FROM mf_delivery_receipts WHERE receipt IN (?,?,?,?)",
                                  receipts).fetchone()[0] == 4
        poll(persisted, "background Caddy receipts")
        for key in ("recorded", "repeated"):
            result = subprocess.run([sys.executable, "-B", str(TOOLS / "import_delivery.py"), "--proxy", "caddy",
                                     str(database), str(log)], capture_output=True, check=True, text=True)
            assert json.loads(result.stdout)[key] == 4
        public = call("GET", BASE + "/self/dashboard/traffic", viewer)["data"]
        expected = sizes[0] + sizes[1] + sizes[3]
        assert public["totals"]["measuredBytes"] == expected and public["totals"]["measuredRequests"] == 3
        assert public["users"] is None and public["nextUser"] is None
        server = call("GET", BASE + "/admin/dashboard/traffic", admin)["data"]
        assert server["totals"]["measuredBytes"] == sum(sizes)
        assert sum(u["measuredBytes"] or 0 for u in server["users"]) == sum(sizes)
        saved = call("GET", BASE + "/self/delivery", viewer)["rows"]
        assert len([r for r in saved if r["stage"] == "measuredTransfer" and r["deviceConfirmed"] is None]) == 3
        print(f"Caddy: two 32-byte ranges, one 16-byte range and {sizes[3]}-byte file measured. Viewer scope and repeat verified.", flush=True)


def run(client, admin, viewer, item, data, server, allow, previous_imports=0):
    call = client.call
    base = BASE + "/admin/dashboard/"
    for report in ("activity", "users", "traffic"):
        call("GET", base + report, expected=401)
        call("GET", base + report, viewer, expected=403)
    caps = call("GET", BASE + "/capabilities", admin)
    assert caps["statisticsVersion"] == 4 and {"dashboardHistory", "dashboardTraffic"} <= set(caps["features"])
    personal = call("GET", BASE + "/capabilities", viewer)
    assert "dashboardTraffic" in personal["features"] and "dashboardHistory" not in personal["features"]

    play = FixturePlayback(client, viewer, item)
    play.report(0)
    try:
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            recent = call("GET", base + "activity", admin)["data"]["sessionTotals"]
            if recent["observedSessions"] == 1:
                break
            time.sleep(.15)
        assert recent["observedSessions"] == 1 and recent["importedSessions"] == 0
    finally:
        play.report(0, "Stopped")

    viewer_id = call("GET", "/Users/Me", viewer)["Id"].replace("-", "").lower()
    database, = data.glob("**/mediaflow/*/mediaflow.db")
    day = (int(time.time() * 1000) // DAY - 1) * DAY
    historical_fixture(database, server.replace("-", "").lower(), viewer_id, item, day)
    bounds = f"?from={day - 1000}&until={day + 1000}"
    activity = call("GET", base + "activity" + bounds, admin)["data"]
    totals = activity["sessionTotals"]
    assert (totals["observedSessions"],totals["importedSessions"],totals["importedWithDuration"],totals["importedDurationMs"]) == (2,2,1,120_000)
    assert len(activity["starts"]) == 2 and sum(group["imported"] for group in activity["starts"]) == 2
    assert activity["playback"]["activeStreamMs"] == 2000 and activity["playback"]["peakConcurrentStreams"] == 2
    title, = activity["titles"]
    assert (title["observed"],title["imported"],title["viewers"]) == (2,2,1)
    assert activity["videoDecisions"] == [{"key": "copy", "imported": 1}]
    assert {x["key"]: (x["observed"], x["imported"]) for x in activity["methods"]} == {
        "DirectPlay": (2, 0), "DirectStream": (0, 1), None: (0, 1)
    }
    reporter = call("GET", base + "users" + bounds, admin)["data"]
    user, = reporter["rows"]
    assert user["userId"] == viewer_id and user["name"]
    assert user["activeProfileMs"] == 1250 and user["observedDirectPlay"] == 2 and user["importedDurationMs"] == 120_000
    assert user["measuredBytes"] is None and user["estimatedBytes"] == 1_000_000 and user["tracearrEstimatedBytes"] == 120_000_000
    assert not call("GET", base + "users" + bounds + "&afterUser=" + viewer_id, admin)["data"]["rows"]
    traffic = call("GET", base + "traffic" + bounds, admin)["data"]
    total = traffic["totals"]
    assert total["estimatedBytes"] == 1_000_000 and total["bitrateCoveredMs"] == 1000
    assert total["tracearrEstimatedBytes"] == 120_000_000
    assert total["tracearrSessionsWithEstimate"] == 1 and total["tracearrSessions"] == 2
    assert traffic["users"][0]["tracearrEstimatedBytes"] == 120_000_000
    assert [row["estimatedBytes"] for row in traffic["days"]] == [500_000,500_000]
    assert [row["tracearrEstimatedBytes"] for row in traffic["days"]] == [120_000_000, None]
    assert total["measuredBytes"] is None
    assert traffic["meterEnabled"] == bool(os.getenv("MEDIAFLOW_TEST_CADDY"))
    own = call("GET", BASE + "/self/dashboard/traffic" + bounds, viewer)["data"]
    assert own["totals"] == total and own["users"] is None
    assert call("GET", BASE + "/self/dashboard/traffic" + bounds, admin)["data"]["totals"]["tracearrEstimatedBytes"] is None
    allow(["shows"])
    try:
        hidden = call("GET", BASE + "/self/dashboard/traffic" + bounds, viewer)["data"]["totals"]
        assert hidden["estimatedBytes"] is None and hidden["tracearrEstimatedBytes"] is None and hidden["tracearrSessions"] == 0
    finally:
        allow(["movies", "shows"])
    all_time = call("GET", base + "activity?from=0&includeUndated=true", admin)
    assert all_time["bucket"] == "month" and all_time["data"]["sessionTotals"]["importedSessions"] == 4 + previous_imports
    assert all_time["data"]["sessionTotals"]["undatedImportedSessions"] == 1
    call("GET", base + "activity" + bounds + "&includeUndated=true", admin, expected=400)
    print("Dashboard: 1,000,000 estimated Jellyfin bytes and 120,000,000 estimated Tracearr bytes verified separately.", flush=True)
    print("Dashboard: real playback event, imported history, UTC bounds, concurrent streams, viewer intervals and traffic coverage passed.", flush=True)
    if previous_imports:
        print("Dashboard: imported history from the previous package survived the upgrade.", flush=True)
    if caddy := os.getenv("MEDIAFLOW_TEST_CADDY"):
        measured_traffic(caddy, client, admin, viewer, item, database)
