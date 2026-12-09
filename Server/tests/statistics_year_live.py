"""Verify the annual API and artwork on a disposable Jellyfin with controlled SQLite history."""
from datetime import datetime, timedelta, timezone
import sqlite3
import statistics
import subprocess
from time import perf_counter
from urllib.parse import urlencode
from uuid import uuid4

BASE = "/Mediaflow/v1/statistics"
ROUTE = BASE + "/self/analytics/year"
DAY = 86_400_000


def create_poster(root, ffmpeg):
    movie, = (root / "movies").glob("Fixture 00*")
    subprocess.run([ffmpeg, "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i", "color=c=purple:s=360x540",
                    "-frames:v", "1", str(movie / "poster.jpg")], check=True)


def play(db, viewer, item, start):
    end = start + 10_000
    session = db.execute("""
        INSERT INTO mf_sessions(transport,viewer,item,started,last_seen,state,source,source_zone)
        VALUES('year-fixture',?,?,?,?,'stopped','jellyfin.start','UTC')
        """, (viewer, item, start, end)).lastrowid
    event = db.execute("""
        INSERT INTO mf_events(session,stamp,kind,paused,position_ms,runtime_ms,source_id)
        VALUES(?,?,'start',0,0,10000,'fixture-edition')
        """, (session, start)).lastrowid
    db.execute("INSERT INTO mf_intervals VALUES(?,?,?,'active',?,0,10000)", (session, start, end, event))
    db.execute("""
        INSERT INTO mf_events(session,stamp,kind,paused,position_ms,runtime_ms,source_id)
        VALUES(?,?,'stop',0,10000,10000,'fixture-edition')
        """, (session, end))


def run(client, admin, viewer, admin_id, viewer_id, movies, hidden, data, server_id, allow):
    call = client.call
    caps = call("GET", BASE + "/capabilities", viewer)
    assert "yearRecap" in caps["features"]
    call("GET", ROUTE, expected=401)
    call("POST", "/Auth/Keys?" + urlencode({"app": "annual fixture"}), admin, expected=204)
    key = next(entry["AccessToken"] for entry in call("GET", "/Auth/Keys", admin)["Items"]
               if entry["AppName"] == "annual fixture")
    call("GET", ROUTE, key, expected=403)
    now = datetime.now(timezone.utc)
    year = now.year - 1
    start = int(datetime(year, 1, 1, tzinfo=timezone.utc).timestamp() * 1000)
    until = int(datetime(year + 1, 1, 1, tzinfo=timezone.utc).timestamp() * 1000)
    route = f"{ROUTE}?year={year}"
    call("GET", f"{ROUTE}?year={now.year + 1}", viewer, expected=400)
    empty = call("GET", route, viewer)
    assert empty["facts"]["sessions"] == 0 and empty["tracearr"] is None and not any(m["coveredMs"] for m in empty["months"])

    database, = (data / "data" / "mediaflow").glob("*/mediaflow.db")
    with sqlite3.connect(database) as db:
        db.execute("DELETE FROM mf_retention")
        db.execute("INSERT INTO mf_collection_windows VALUES(?,?)", (start, until))
        play(db, admin_id.replace("-", "").lower(), movies[2], start + DAY)
        viewer_id = viewer_id.replace("-", "").lower()
        play(db, viewer_id, movies[0], start + DAY)
        play(db, viewer_id, movies[0], start + DAY + 5_000)
        play(db, viewer_id, movies[0], start + DAY + 20_000)
        play(db, viewer_id, hidden, start + DAY * 2)
        # Imported durations overlap a native viewing, span the old retention cutoff or are missing.
        origin = server_id.replace("-", "").lower()
        def historical(item, at, duration=None, *, source="tracearr", started_by=viewer_id, server=origin, ended=True):
            db.execute("INSERT INTO mf_import_history VALUES(?,?,?,?,?,NULL,?,?,?,'Fixture','DirectPlay')",
                       (source, server, uuid4().hex, started_by, item, at, "known stop" if ended else None, duration))
        historical(movies[0], start + DAY, 25_000)
        historical(movies[0], until - 100, 2_000)
        historical(movies[0], start + DAY + 2, 8_000, ended=False)
        historical(movies[0], start + DAY + 3)
        historical(hidden, start + DAY, 4_000)
        historical(movies[0], None, 4_000)
        historical(movies[0], until, 4_000)
        historical(movies[0], start + DAY, 4_000, server=uuid4().hex)
        historical(movies[2], start + DAY, 3_000, started_by=admin_id.replace("-", "").lower())
        historical(movies[0], start + DAY, 4_000, source="playbackReporting")
        earlier = int(datetime(year - 1, 1, 1, tzinfo=timezone.utc).timestamp() * 1000)
        historical(movies[1], earlier, None)

    personal = call("GET", route, viewer)
    assert personal["serverId"] == server_id and personal["timeZone"] == "UTC"
    assert (personal["fromUtcMs"], personal["untilUtcMs"]) == (start, until)
    assert sum(m["coveredMs"] for m in personal["months"]) == until - start
    assert sum(m["activeMs"] for m in personal["months"]) == 25_000
    assert personal["facts"] == dict(observedViews=3, sessions=3, confirmedViews=3, completedViews=3, movies=1, episodes=0)
    expected_import = dict(sessions=4, sessionsWithDuration=2, reportedWatchMs=27_000, movies=1, episodes=0)
    assert personal["tracearr"] == expected_import
    archive_only = call("GET", f"{ROUTE}?year={year - 1}", viewer)
    assert archive_only["facts"]["sessions"] == 0
    assert archive_only["tracearr"] == dict(sessions=1, sessionsWithDuration=0, reportedWatchMs=None, movies=1, episodes=0)
    assert personal["genres"] and all(g["titles"] == 1 for g in personal["genres"])
    assert personal["rewatch"] == dict(itemId=movies[0].lower(), name="Fixture 00", count=2, hasPoster=True)
    assert call("GET", route + "&userId=" + admin_id, viewer) == personal
    admin_report = call("GET", route, admin)
    assert admin_report["facts"]["confirmedViews"] == 1 and admin_report["rewatch"] is None
    assert admin_report["tracearr"] == dict(sessions=1, sessionsWithDuration=1, reportedWatchMs=3_000, movies=1, episodes=0)

    poster = f"{ROUTE}/poster/{movies[0]}"
    conn, response = client.request("GET", poster, viewer)
    try:
        assert response.status == 200 and response.getheader("Content-Type").startswith("image/")
        assert "no-store" in response.getheader("Cache-Control", "")
        assert len(response.read()) > 100
    finally:
        conn.close()
    call("GET", poster, expected=401)
    call("GET", poster, key, expected=403)
    call("GET", f"{ROUTE}/poster/{hidden}", viewer, expected=404)
    for libraries, tags in [(["shows"], []), (["movies", "shows"], ["fixture-parental"])]:
        allow(libraries, blocked_tags=tags)
        try:
            redacted = call("GET", route, viewer)
            assert redacted["facts"]["sessions"] == 0 and redacted["rewatch"] is None and not redacted["genres"]
            assert redacted["tracearr"] is None
            call("GET", poster, viewer, expected=404)
        finally:
            allow(["movies", "shows"])

    timing = []
    for _ in range(10):
        begin = perf_counter()
        assert call("GET", route, viewer)["facts"]["confirmedViews"] == 3
        timing.append((perf_counter() - begin) * 1000)
    with sqlite3.connect(database) as db:
        db.execute("INSERT INTO mf_retention VALUES (1,?)", (start + 90 * DAY,))
        db.execute("UPDATE mf_collection_windows SET observed_until=? WHERE started=?", (until - 10 * DAY, start))
    partial = call("GET", route, viewer)
    assert partial["facts"]["sessions"] == 0 and partial["rewatch"] is None
    assert partial["tracearr"] == expected_import
    assert partial["coverage"] == dict(coveredFromUtcMs=start + 90 * DAY, coveredUntilUtcMs=until - 10 * DAY)
    assert call("GET", f"{ROUTE}?year={now.year}", viewer)["untilUtcMs"] <= int(
        (datetime.now(timezone.utc) + timedelta(seconds=1)).timestamp() * 1000)
    print(f"Annual recap, separate Tracearr history, overlapping streams, repeat viewings, 401/403, ACLs, poster and retention passed. "
          f"Median {statistics.median(timing):.1f} ms on loopback ({len(timing)} requests).", flush=True)
