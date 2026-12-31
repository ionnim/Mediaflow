"""Verify the paged Mediaflow history API inside live.py's disposable Jellyfin."""

from contextlib import closing
import csv
import datetime as dt
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import time
import uuid
from urllib.parse import urlencode

PREFIX = "/Mediaflow/v1/statistics"
TICKS = 10_000_000


def since(timestamp):
    """Expect an explicitly zoned timestamp, without rounding away test precision."""
    # Jellyfin can omit trailing zeroes in fractional seconds. Python 3.9's
    # fromisoformat only accepts three or six digits, while %f accepts 1–6.
    format_string = "%Y-%m-%dT%H:%M:%S" + (".%f" if "." in timestamp else "") + "%z"
    parsed = dt.datetime.strptime(timestamp, format_string)
    assert parsed.utcoffset() == dt.timedelta(0), "Expected UTC statistics timestamp"
    return parsed


def poll(check, description, timeout=10):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if result := check():
            return result
        time.sleep(0.15)
    raise AssertionError(f"Timed out: {description}")


class FixturePlayback:
    """Act as a distinct Jellyfin client using its actual playback reporting routes."""

    def __init__(self, client, token, item):
        self.client = client
        self.token = token
        self.item = item
        self.key = uuid.uuid4().hex

    def report(self, position, state="", paused=False):
        suffix = "/" + state if state else ""
        report = {"ItemId": self.item, "MediaSourceId": self.item, "PlaySessionId": self.key,
                  "PositionTicks": round(position * 1000) * (TICKS // 1000)}
        if state != "Stopped":
            report.update(PlayMethod="DirectPlay", CanSeek=True, IsPaused=paused)
        self.client.call("POST", "/Sessions/Playing" + suffix, self.token, report, expected=204)
        return report["PositionTicks"]

    def fetch_media(self):
        query = urlencode({"static": "true", "mediaSourceId": self.item, "playSessionId": self.key})
        connection, response = self.client.request(
            "GET", f"/Videos/{self.item}/stream.mp4?{query}", self.token, headers={"Range": "bytes=0-31"}
        )
        try:
            assert response.status == 206 and len(response.read(33)) == 32, "Fixture media range failed"
        finally:
            connection.close()


def run(client, admin, viewer, viewer_on_second_device, other_viewer, movies, server_id, restart, data):
    call = client.call
    item = movies[0]
    admin_route = PREFIX + "/admin/history/page"
    self_route = PREFIX + "/self/history/page"
    caps_route = PREFIX + "/capabilities"

    def history(token, *, own=False, **query):
        route = self_route if own else admin_route
        return call("GET", route + ("?" + urlencode(query) if query else ""), token)

    def row(token, *, own=False, row_id=None, excluded=(), ready=lambda _: True, timeout=10):
        return poll(lambda: next((r for r in history(token, own=own)["rows"]
                                 if (row_id is None or r["id"] == row_id) and r["id"] not in excluded
                                 and ready(r)), None), "history row", timeout)

    def advance(playback, token, session_id, origin, position, target):
        # A player sends repeated reports. CPU or network scheduling can legitimately
        # turn a single report into an unknown interval under the 1x continuity rule.
        for _ in range(8):
            time.sleep(2.1)
            ticks = playback.report(position + time.monotonic() - origin, "Progress")
            observed = row(token, own=True, row_id=session_id, ready=lambda r: r["positionTicks"] == ticks)
            if observed["activeSeconds"] >= target:
                return ticks, observed
        raise AssertionError("Repeated real-time reports did not produce confirmed activity")

    def identity(token):
        user = call("GET", "/Users/Me", token)
        return user["Id"], user["Policy"]

    def key(value):
        return uuid.UUID(value).hex

    user_a, policy_a = identity(viewer)
    assert identity(viewer_on_second_device)[0] == user_a and not policy_a["IsAdministrator"]
    user_b, policy_b = identity(other_viewer)
    assert user_b != user_a and not policy_b["IsAdministrator"]
    for route in (caps_route, caps_route + "?featuresOnly=true", admin_route, self_route):
        call("GET", route, expected=401)
    for token in (viewer, viewer_on_second_device, other_viewer):
        call("GET", admin_route, token, expected=403)
    # This key is destroyed with the disposable server directory; it never goes in a path.
    key_name = "Mediaflow Statistics QA"
    call("POST", "/Auth/Keys?" + urlencode({"app": key_name}), admin, expected=204)
    keys = call("GET", "/Auth/Keys", admin)["Items"]
    api_key = next(entry["AccessToken"] for entry in keys if entry["AppName"] == key_name)
    call("GET", "/Auth/Keys", api_key)
    for route in (caps_route, admin_route, self_route):
        connection, response = client.request("GET", route, api_key)
        try:
            assert response.status in (401, 403), "A server API key must be refused by history endpoints"
        finally:
            connection.close()

    status = call("GET", caps_route, viewer)
    fast = call("GET", caps_route + "?featuresOnly=true", viewer)
    assert fast["features"] == status["features"] and "live" not in fast["features"]
    assert fast["coverage"]["asOf"] and not fast["coverage"].get("collectionStartedAt")
    assert status["apiVersion"] == 1 and key(status["serverId"]) == key(server_id)
    initial = status["coverage"]
    assert since(initial["collectionStartedAt"]) <= since(initial["asOf"])
    if retained_since := initial.get("retainedSince"):
        assert since(retained_since) <= since(initial["collectionStartedAt"]), "Fresh data starts at collection"
    assert initial.get("earliestRecordedAt") is None and initial.get("latestRecordedAt") is None
    empty = history(viewer, own=True)
    assert empty["rows"] == [] and empty["activeSeconds"] == empty["totalSessions"] == 0
    assert "sessionRewatches" in status["features"] and empty["rewatches"] == []
    call("POST", f"/Users/{user_a}/PlayedItems/{item}", viewer)
    marked = history(viewer, own=True, combined="true")
    assert marked["totalSessions"] == marked["activeSeconds"] == 0 and not marked["rewatches"]
    assert not history(admin)["rows"]
    call("DELETE", f"/Users/{user_a}/PlayedItems/{item}", viewer)
    print("Manual played flag left history and active time unchanged.", flush=True)

    # Independent connections on the same viewer, reporting overlapping real time.
    first = FixturePlayback(client, viewer, item)
    first.fetch_media()
    first.report(0)
    first_id = row(viewer, own=True)["id"]
    second = FixturePlayback(client, viewer_on_second_device, item)
    second.fetch_media()
    # Force the race in which reconciliation sees NowPlayingItem just before playback start.
    database, = (data / "data" / "mediaflow").glob("*/mediaflow.db")
    transport = next(s["Id"] for s in call("GET", "/Sessions", admin) if s["DeviceId"] == client.devices[viewer_on_second_device])
    with closing(sqlite3.connect(database)) as db, db:
        at = int(time.time() * 1000)
        placeholder = db.execute("""
            INSERT INTO mf_sessions(transport,viewer,item,client,started,last_seen,state,source,source_zone)
            VALUES(?,?,?,'Fixture',?,?,'observed','jellyfin.poll','UTC')
            """, (transport, key(user_a), item, at, at)).lastrowid
        db.execute("INSERT INTO mf_events(session,stamp,kind,source_id) VALUES(?,?,'poll',?)", (placeholder, at, item))
        db.execute("INSERT INTO mf_playback_views(session,view_id) VALUES(?,?)", (placeholder, placeholder))
    second.report(0)
    second_id = row(viewer, own=True, excluded=(first_id,), ready=lambda r: r["positionTicks"] is not None)["id"]
    assert second_id == str(placeholder), "A poll followed by start must keep a single row"
    # Warm both reporters before starting their clocks. The first request may include JIT
    # and media probing, which a real player would spend preparing the clip.
    first_origin = time.monotonic()
    first.report(0, "Progress")
    second_origin = time.monotonic()
    second.report(0, "Progress")
    # Keep both devices reporting together, including enough overlapping observations to
    # test aggregation independently of a single late HTTP request.
    for _ in range(8):
        time.sleep(2.1)
        first.report(time.monotonic() - first_origin, "Progress")
        second.report(time.monotonic() - second_origin, "Progress")
        if (row(viewer, own=True, row_id=first_id)["activeSeconds"] >= 3
                and row(viewer, own=True, row_id=second_id)["activeSeconds"] >= 3):
            break
    time.sleep(1.1)
    held_position = time.monotonic() - first_origin
    held_ticks = first.report(held_position, "Progress", paused=True)
    second.report(time.monotonic() - second_origin, "Progress")
    paused = row(viewer, own=True, row_id=first_id, ready=lambda r: r["positionTicks"] == held_ticks)
    assert paused["activeSeconds"] >= 3, "The interval immediately before pausing must count"
    time.sleep(2.4)
    second_stop = second.report(time.monotonic() - second_origin, "Stopped")
    row(viewer, own=True, row_id=second_id, ready=lambda r: r.get("endedAt") and
        r.get("positionTicks") == second_stop)
    assert row(viewer, own=True, row_id=first_id)["activeSeconds"] == paused["activeSeconds"]

    # An unpaused backwards seek changes the position; the skipped duration must not be added.
    first.report(6, "Progress", paused=True)
    resumed_at = time.monotonic()
    first.report(6, "Progress")
    _, before_seek = advance(first, viewer, first_id, resumed_at, 6, paused["activeSeconds"] + 1)
    assert before_seek["activeSeconds"] > paused["activeSeconds"], "Confirmed resume must add time"
    seek_at = time.monotonic()
    seek_ticks = first.report(2, "Progress")
    after_seek = row(viewer, own=True, row_id=first_id, ready=lambda r: r["positionTicks"] == seek_ticks)
    assert after_seek["activeSeconds"] == before_seek["activeSeconds"]
    advance(first, viewer, first_id, seek_at, 2, after_seek["activeSeconds"] + 2)
    first_stop = first.report(2 + time.monotonic() - seek_at, "Stopped")
    finished = row(viewer, own=True, row_id=first_id, ready=lambda r: r.get("endedAt") and
                   r.get("positionTicks") == first_stop)
    assert finished["activeSeconds"] >= after_seek["activeSeconds"] + 2
    assert key(finished["itemId"]) == key(item), "Finished row refers to a different item"
    assert finished["runtimeTicks"] and finished["runtimeTicks"] > first_stop, "Missing or invalid fixture runtime"
    assert finished["playMethod"] == "DirectPlay", "Finished row lost its observed Direct Play mode"
    assert finished["title"].startswith("Fixture"), "Finished row lost its catalog title"
    watched = history(viewer, own=True)
    assert {r["id"] for r in watched["rows"]} == {first_id, second_id}
    individual_seconds = [r["activeSeconds"] for r in watched["rows"]]
    assert max(individual_seconds) <= watched["activeSeconds"] < sum(individual_seconds)
    assert watched["totalSessions"] == 2
    first_page = history(viewer, own=True, limit=1)
    assert first_page["rewatches"] == [{"itemId": key(item), "sessions": 2}]
    assert not history(viewer, own=True, cursor=first_page["nextCursor"]).get("rewatches")
    assert not history(admin).get("rewatches") and not history(other_viewer, own=True)["rewatches"]
    print("Repeat session counts include only the current viewer, across all pages.", flush=True)

    resume = FixturePlayback(client, viewer, item)
    resume_position = first_stop / TICKS
    abandoned_at = time.monotonic()
    resume.report(resume_position)
    resume_id = row(viewer, own=True, excluded=(first_id, second_id))["id"]
    last_observed, open_row = advance(resume, viewer, resume_id, abandoned_at, resume_position, 2)
    assert open_row["activeSeconds"] >= 2 and open_row.get("endedAt") is None

    # A different profile contributes another duration, but receives only its own row.
    other = FixturePlayback(client, other_viewer, item)
    other.fetch_media()
    other_at = time.monotonic()
    other.report(0)
    other_id = row(other_viewer, own=True)["id"]
    time.sleep(2.2)
    other_stop = other.report(time.monotonic() - other_at, "Stopped")
    row(other_viewer, own=True, row_id=other_id, ready=lambda r: r.get("endedAt") and
        r.get("positionTicks") == other_stop)
    own_a, own_b = history(viewer, own=True), history(other_viewer, own=True)
    assert {r["id"] for r in own_a["rows"]} == {first_id, second_id, resume_id}
    assert {r["id"] for r in own_b["rows"]} == {other_id}
    assert all(r.get("userId") is None and r.get("userName") is None for r in own_a["rows"] + own_b["rows"])
    spoofed = self_route + "?" + urlencode({"userId": user_b})
    connection, response = client.request("GET", spoofed, viewer)
    try:
        if response.status == 200:
            assert other_id not in {r["id"] for r in json.loads(response.read())["rows"]}
        else:
            assert response.status in (400, 403), "Unexpected result for foreign user filter on self history"
    finally:
        connection.close()

    full = history(admin)
    assert full["totalSessions"] == 4
    assert {key(r["userId"]) for r in full["rows"]} == {key(user_a), key(user_b)}
    assert all(r["userName"] for r in full["rows"])
    # Totals floor seconds after aggregating; separately floored profile results may differ by one.
    assert own_a["activeSeconds"] + own_b["activeSeconds"] <= full["activeSeconds"] <= (
        own_a["activeSeconds"] + own_b["activeSeconds"] + 1
    )
    assert since(full["coverage"]["earliestRecordedAt"]) <= since(full["coverage"]["latestRecordedAt"])
    assert since(own_a["coverage"]["earliestRecordedAt"]) < since(own_b["coverage"]["earliestRecordedAt"])
    assert since(own_a["coverage"]["latestRecordedAt"]) < since(own_b["coverage"]["latestRecordedAt"])
    for token, own in ((viewer, own_a), (other_viewer, own_b)):
        caps = call("GET", caps_route, token)["coverage"]
        for field in ("earliestRecordedAt", "latestRecordedAt"):
            assert caps[field] == own["coverage"][field], "Capabilities must use viewer-scoped history bounds"
    missing = history(admin, search="a title absent from the fixture")
    assert not missing["rows"] and missing["totalSessions"] == 0
    filtered = history(admin, userId=user_a, client=finished["client"], method="DirectPlay", sort="oldest", limit=1)
    assert filtered["totalSessions"] == own_a["totalSessions"] and filtered["rows"][0]["id"] == first_id
    assert filtered["nextCursor"]
    continued = history(admin, userId=user_a, client=finished["client"], method="DirectPlay", sort="oldest",
                        limit=1, cursor=filtered["nextCursor"])
    assert continued["rows"][0]["id"] == second_id and continued["activeSeconds"] == filtered["activeSeconds"]
    with sqlite3.connect(database) as db:
        inside, = db.execute("""SELECT start FROM mf_intervals WHERE session=? AND kind='active'
            AND position_end IS NOT NULL AND finish-start>=1500 ORDER BY start LIMIT 1""", (first_id,)).fetchone()
    started = dt.datetime.fromtimestamp(inside / 1000, tz=dt.timezone.utc)
    clipped = history(admin, userId=user_a, **{"from": started.isoformat(),
                      "to": (started + dt.timedelta(seconds=1.5)).isoformat()})
    assert clipped["activeSeconds"] == 1, "The requested period must clip active intervals"

    # Exercise role changes while reusing the original user token.
    call("POST", f"/Users/{user_b}/Policy", admin, {**policy_b, "IsAdministrator": True}, expected=204)
    assert history(other_viewer)["totalSessions"] == full["totalSessions"]
    call("POST", f"/Users/{user_b}/Policy", admin, policy_b, expected=204)
    call("GET", admin_route, other_viewer, expected=403)
    assert {r["id"] for r in history(other_viewer, own=True)["rows"]} == {other_id}

    # Jellyfin's automatic ticks and session polls cannot stand in for the vanished client.
    later = row(viewer, own=True, row_id=resume_id)
    assert later["activeSeconds"] == open_row["activeSeconds"] and later["positionTicks"] == last_observed
    # A still-listed player gets two minutes for a delayed report, then expires even
    # when Jellyfin is still advancing the position on its own timer.
    interrupted = row(viewer, own=True, row_id=resume_id, ready=lambda r: r.get("endedAt"), timeout=145)
    assert interrupted["isIncomplete"] and interrupted["activeSeconds"] == open_row["activeSeconds"]
    print("Statistics API: real Jellyfin reports, pause, seek, resume, overlapping intervals, and missing stop passed.",
          flush=True)
    print("Statistics access: administrator, two isolated viewers, privilege revocation, unauthenticated and API key passed.",
          flush=True)

    before_restart = history(admin)
    admin_id, _ = identity(admin)
    libraries = call("GET", f"/Users/{admin_id}/Views", admin)["Items"]
    library_id = key(next(root for root in libraries if root.get("CollectionType") == "movies")["Id"])
    old_start = int((dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=400)).timestamp()) * 1000
    old_end = old_start + 3_000
    previous_cutoff = old_start - 30 * 86_400_000
    with closing(sqlite3.connect(database)) as db:
        original_cutoff = db.execute("SELECT deleted_before FROM mf_retention WHERE id=1").fetchone()

    def seed_retained_history():
        # Age one observation past the former cutoff and preserve a separate, earlier deletion watermark.
        with closing(sqlite3.connect(database)) as db, db:
            db.execute("INSERT OR REPLACE INTO mf_retention VALUES(1,?)", (previous_cutoff,))
            session = db.execute("""
                INSERT INTO mf_sessions(transport,viewer,item,started,last_seen,state,source,source_zone)
                VALUES('aged-fixture',?,?,?,?,'stopped','jellyfin.start','UTC')
                """, (key(user_a), item, old_start, old_end)).lastrowid
            event = db.execute("INSERT INTO mf_events(session,stamp,kind) VALUES(?,?,'start')",
                               (session, old_start)).lastrowid
            db.execute("INSERT INTO mf_intervals(session,start,finish,kind,event,position_start,position_end) VALUES(?,?,?,'active',?,0,3000)",
                       (session, old_start, old_end, event))
            db.execute("INSERT INTO mf_downloads VALUES(900000001,?,?,?)", (old_start, key(user_a), item))
            db.execute("INSERT INTO mf_snapshots VALUES(?,?,0)", (old_start, old_end))
            db.execute("""
                INSERT INTO mf_delivery_receipts(receipt,stamp,viewer,item,kind,origin_status,measured_bytes)
                VALUES('aged-fixture',?,?,?,'video',200,1024)
                """, (old_start, key(user_a), item))
        backup = data / "synthetic-tracearr.csv"
        with backup.open("w", newline="") as file:
            writer = csv.writer(file)
            writer.writerow("source_server_id record_id user_id item_id started_at stopped_at duration_ms client method bitrate_kbps record_type facts".split())
            origin = key(server_id)
            other_date = "2014-03-05T07:00:00Z"
            offline_date = "2012-01-02T03:04:05Z"
            overlap = dt.datetime.fromtimestamp(old_start / 1000, tz=dt.timezone.utc).isoformat()
            ends = dt.datetime.fromtimestamp(old_end / 1000, tz=dt.timezone.utc).isoformat()

            def source_row(kind, owner, media, start, end=None, duration=None, facts=None):
                session_columns = ["Fixture history", "copy", 4000] if kind == "session" else [None] * 3
                writer.writerow([origin, uuid.uuid4().hex, owner, media, start, end, duration,
                                 *session_columns, kind, json.dumps(facts or {})])

            source_row("session", user_a, item, offline_date, "2012-01-02T03:06:05Z", 120000,
                       {"progress_ms": 60000, "total_duration_ms": 120000, "source_video_height": 1080})
            source_row("session", user_b, item, other_date, "2014-03-05T07:01:00Z", 60000)
            source_row("session", user_a, item, overlap, ends, 3000, {"session_key": "aged-fixture"})
            source_row("session", user_a, "unmatched-fixture", "2011-01-01T00:00:00Z", "2011-01-01T00:01:00Z", 60000)
            source_row("download", user_a, item, offline_date, "2012-01-02T03:04:08Z", facts={"request_count": 2})
            source_row("library", None, library_id, offline_date, facts={"item_count": 9, "total_size": 1234})
        importer = Path(__file__).resolve().parents[1] / "tools" / "import_statistics.py"
        for _ in range(2):
            subprocess.run([sys.executable, "-B", str(importer), "tracearr", str(backup), str(database), key(server_id)],
                           check=True, capture_output=True, text=True)

    restart(seed_retained_history)
    def after_checkpoint():
        report = history(admin)
        if len(report["coverage"]["gaps"]) > len(before_restart["coverage"]["gaps"]):
            return report

    persisted = poll(after_checkpoint, "post-restart checkpoint")
    retained = next((r for r in persisted["rows"] if r["activeSeconds"] == 3
                     and since(r["startedAt"]).timestamp() * 1000 == old_start), None)
    assert retained is not None, "Aged playback must survive the first maintenance pass"
    assert {r["id"] for r in persisted["rows"]} == {r["id"] for r in before_restart["rows"]} | {retained["id"]}
    assert persisted["activeSeconds"] == before_restart["activeSeconds"] + 3
    assert persisted["coverage"]["collectionStartedAt"] == initial["collectionStartedAt"]
    assert since(persisted["coverage"]["retainedSince"]).timestamp() * 1000 == previous_cutoff
    gap = persisted["coverage"]["gaps"][-1]
    assert since(gap["start"]) < since(gap["end"]) <= since(persisted["coverage"]["asOf"])

    assert "combinedHistory" in call("GET", caps_route, viewer)["features"]
    combined = history(admin, combined="true", sort="oldest", limit=1)
    assert combined["totalSessions"] == persisted["totalSessions"] + 2 and combined["historicalSeconds"] == 180
    assert combined["activeSeconds"] == persisted["activeSeconds"]
    first, = combined["rows"]
    assert first["activeSeconds"] is None and first["reportedSeconds"] == 120 and first["positionTicks"] == 60000 * (TICKS // 1000)
    next_page = history(admin, combined="true", sort="oldest", limit=1, cursor=combined["nextCursor"])
    assert key(next_page["rows"][0]["userId"]) == key(user_b)
    own = history(viewer, own=True, combined="true", search="Fixture history")
    assert own["historicalSeconds"] == 120 and len(own["rows"]) == 1 and "userId" not in own["rows"][0]
    assert since(own["coverage"]["earliestRecordedAt"]).year == 2012
    assert history(viewer, own=True, combined="true", **{"from": "2013-01-01T00:00:00Z"})["historicalSeconds"] is None
    download_route = PREFIX + "/admin/downloads/history"
    library_route = PREFIX + "/admin/library/history"
    for route in (download_route, library_route):
        call("GET", route, viewer, expected=403)
    downloads = call("GET", download_route, admin)["rows"]
    assert any(download["requestCount"] == 2 and download["itemId"] == item for download in downloads)
    snapshots = call("GET", library_route, admin)["points"]
    assert any(snapshot["libraryId"] == library_id and snapshot["bytes"] == 1234 for snapshot in snapshots)
    board = call("GET", PREFIX + "/self/leaderboard?period=all&combined=true", viewer)
    assert board["coverage"] == "recordedViewingTime" and board["rows"][0]["isYou"] is True
    assert any(set(row) == {"rank", "hours"} and row["hours"] >= 1/60 for row in board["rows"])

    with closing(sqlite3.connect(database)) as db, db:
        assert db.execute("""
            SELECT (SELECT count(*) FROM mf_events WHERE session=?),
                   (SELECT count(*) FROM mf_downloads WHERE id=900000001),
                   (SELECT count(*) FROM mf_snapshots WHERE id=?),
                   (SELECT measured_bytes FROM mf_delivery_receipts WHERE receipt='aged-fixture')
            """, (retained["id"], old_start)).fetchone() == (1, 1, 1, 1024)
        # Remove fixture-only archive data for the remaining suites that share this disposable server.
        db.execute("PRAGMA foreign_keys=ON")
        db.execute("DELETE FROM mf_sessions WHERE id=?", (retained["id"],))
        db.execute("DELETE FROM mf_downloads WHERE id=900000001")
        db.execute("DELETE FROM mf_snapshots WHERE id=?", (old_start,))
        db.execute("DELETE FROM mf_delivery_receipts WHERE receipt='aged-fixture'")
        db.execute("DELETE FROM mf_import_history WHERE origin_server=? AND client='Fixture history'", (key(server_id),))
        db.execute("DELETE FROM mf_import_tracearr_download WHERE first_seen=1325473445000")
        db.execute("DELETE FROM mf_import_tracearr_library WHERE stamp=1325473445000")
        if original_cutoff is None:
            db.execute("DELETE FROM mf_retention WHERE id=1")
        else:
            db.execute("UPDATE mf_retention SET deleted_before=? WHERE id=1", original_cutoff)
    print("Statistics coverage: restart gap, historical watermark and 400-day-old playback, download, snapshot and receipt survived.", flush=True)
    print("Unified statistics: 2012 and 2014 sessions imported twice, prior overlap deduplicated, downloads, library snapshots, anonymous ranking and profile scope passed.", flush=True)
