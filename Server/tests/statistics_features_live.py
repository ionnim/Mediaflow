"""Verify discovery, fixed anonymous periods and current visibility over the HTTP API."""
import datetime as dt
import sqlite3
import time
import uuid

BASE = "/Mediaflow/v1/statistics"


def verify_saved_copies(client, admin, viewer, movie, hidden, password, wait):
    """Runs with the release's loopback fixture on both supported Jellyfin ABIs."""
    write = BASE + "/self/downloads/completed"
    read = BASE + "/admin/downloads/completed"
    call = client.call
    app = type(client)(client.port, "Mediaflow")
    actor, uid = app.login("Fixture-viewer", password, device_id="saved-copies")
    original = call("GET", "/Users/Me", viewer)["Policy"]
    stamp = int(time.time() * 1000) - 1000
    body = {"copyId": str(uuid.uuid4()), "itemId": str(uuid.UUID(movie)), "bytes": 200, "completedUtcMs": stamp}
    call("GET", read, expected=401)
    call("GET", read, viewer, expected=403)
    call("GET", read + "?beforeStamp=1", admin, expected=400)
    call("POST", write, body=body, expected=401)
    call("POST", write, viewer, body, expected=403)
    assert not call("GET", read, admin)["rows"]
    try:
        def downloads(enabled):
            call("POST", f"/Users/{uid}/Policy", admin, {**original, "EnableContentDownloading": enabled}, 204)
        downloads(False)
        app.call("POST", write, actor, body, expected=403)
        downloads(True)
        app.call("POST", write, actor, {**body, "itemId": str(uuid.UUID(hidden))}, expected=404)
        app.call("POST", write, actor, {**body, "bytes": 0}, expected=400)
        app.call("POST", write, actor, body, expected=204)
        app.call("POST", write, actor, body, expected=204)
        app.call("POST", write, actor, {**body, "bytes": 201}, expected=409)
        row, = call("GET", read, admin)["rows"]
        assert row["userId"] == uuid.UUID(uid).hex and row["itemId"] == uuid.UUID(movie).hex
        assert row["client"] == "Mediaflow" and row["deliveredBytes"] == 200 and row["stamp"] == stamp
        assert not call("GET", read + f"?until={stamp}", admin)["rows"]
        app.call("POST", write, actor, {**body, "copyId": str(uuid.uuid4())}, expected=204)
        newer, older = call("GET", read + f"?from={stamp}", admin)["rows"]
        assert older == row and newer["id"] > row["id"]
        cursor = f"?beforeStamp={stamp}&beforeId={newer['id']}"
        assert call("GET", read + cursor, admin)["rows"] == [older]
    finally:
        call("POST", f"/Users/{uid}/Policy", admin, original, 204)

    report = BASE + "/admin/library/analytics?summaryOnly=true"
    call("GET", report, viewer, expected=403)
    call("GET", BASE + "/admin/library/coverage", viewer, expected=403)
    task = next(t for t in call("GET", "/ScheduledTasks", admin) if t.get("Key") == "MediaflowInventoryV1")
    call("POST", "/ScheduledTasks/Running/" + task["Id"], admin, expected=204)
    wait(lambda: call("GET", report, admin)["status"] == "available")
    summary = call("GET", report, admin)
    totals = summary["totals"]
    assert (totals["items"], totals["movies"], totals["episodes"], totals["series"]) == (18, 17, 1, 1)
    assert sum(r["fileVersions"] for r in summary["quality"]) == totals["fileVersions"]
    assert sum(r["itemsWithoutSources"] for r in summary["libraries"]) == totals["itemsWithoutSources"]
    assert not {"recent", "coverage", "days", "stale", "forecast"}.intersection(summary)
    personal = BASE + "/self/library/coverage"
    own = call("GET", personal + "?coverageOnly=true", viewer)
    assert own["coverage"] == call("GET", personal, viewer)["coverage"] and not own["genres"]
    assert {r["kind"]: r["denominator"] for r in own["coverage"]} == {"Movie": 16, "Series": 1}
    all_profiles = call("GET", BASE + "/admin/library/coverage", admin)
    assert {r["kind"]: r["denominator"] for r in all_profiles["coverage"]} == {"Movie": 17, "Series": 1}
    print("Confirmed copies, ownership, access, retries, pagination, library summary and coverage passed.", flush=True)


def run(call, admin, viewer, allow):
    viewer_features = call("GET", BASE + "/capabilities", viewer)
    admin_features = call("GET", BASE + "/capabilities", admin)
    assert viewer_features["statisticsVersion"] == admin_features["statisticsVersion"] == 4
    own = set(viewer_features["features"])
    assert {"activity", "compatibility", "titles", "marathons", "libraryCoverage", "leaderboard", "delivery", "dashboardTraffic"} <= own
    assert {"liveMap", "libraryAnalytics", "users", "downloadRequests", "dashboardHistory"} <= set(admin_features["features"]) - own
    assert viewer_features["leaderboardPeriods"] == ["7d", "30d", "365d", "all"]

    route = BASE + "/self/leaderboard"
    call("GET", route, expected=401)
    for query in ("period=1h", "from=0&until=1234", "userId=other", "period=7d&period=30d"):
        call("GET", route + "?" + query, viewer, expected=400)
    for period in viewer_features["leaderboardPeriods"]:
        board = call("GET", route + "?period=" + period, viewer)
        assert board["period"] == period and board["coverage"] == "observedActiveIntervals"
        assert board["collection"]["firstWindowUtcMs"] <= board["collection"]["lastCheckUtcMs"]
        end = dt.datetime.fromtimestamp(board["untilUtcMs"] / 1000, tz=dt.timezone.utc)
        assert (end.hour, end.minute, end.second) == (0, 0, 0)
        if period == "all":
            assert board["fromUtcMs"] == 0
        else:
            assert board["untilUtcMs"] - board["fromUtcMs"] == int(period[:-1]) * 86_400_000
        assert sum(row.get("isYou", False) for row in board["rows"]) == 1
        assert all(set(row) == {"rank", "hours"} for row in board["rows"] if "isYou" not in row)

    allow(["shows"])
    try:
        assert not call("GET", route, viewer)["rows"], "Ranking cache reused revoked movie access"
    finally:
        allow(["movies", "shows"])
    assert call("GET", route, viewer)["rows"]
    print("Statistics discovery, four fixed ranking periods, anonymous rows and current access passed.", flush=True)


def verify_legacy_interval(call, viewer, data):
    """0.1 stored some active intervals without position evidence. Never bill this time."""
    database, = (data / "data" / "mediaflow").glob("*/mediaflow.db")
    viewer_id = call("GET", "/Users/Me", viewer)["Id"].replace("-", "").lower()
    start = int(time.time() * 1000) - 86_400_000
    with sqlite3.connect(database) as db:
        db.execute("PRAGMA foreign_keys=ON")
        item, = db.execute("SELECT item FROM mf_sessions WHERE viewer=? LIMIT 1", (viewer_id,)).fetchone()
        session = db.execute("""INSERT INTO mf_sessions
            (transport,viewer,item,started,last_seen,state,source,source_zone)
            VALUES('legacy-test',?,?,?,?,'stopped','jellyfin.start','UTC')""",
            (viewer_id, item, start, start + 10_000)).lastrowid
        event = db.execute("""INSERT INTO mf_events(session,stamp,kind,paused,bitrate)
            VALUES(?,?,'start',0,8000000)""", (session, start)).lastrowid
        db.execute("INSERT INTO mf_intervals VALUES(?,?,?,'active',?,NULL,NULL)",
                   (session, start, start + 10_000, event))
    try:
        query = f"?from={start}&until={start + 10_001}"
        old_history, = call("GET", BASE + "/self/history" + query, viewer)["rows"]
        summary = call("GET", BASE + "/self/summary" + query, viewer)
        assert old_history["activeMs"] == summary["stream"]["activeStreamMs"] == 0
        assert old_history["unknownMs"] == summary["stream"]["unknownGapMs"] == 10_000
        assert summary["stream"]["estimatedBytes"] is None and summary["concurrency"]["peakConcurrentStreams"] == 0
        activity = call("GET", BASE + "/self/analytics/activity" + query, viewer)["rows"]
        assert sum(row["activeStreamMs"] for row in activity) == 0
    finally:
        with sqlite3.connect(database) as db:
            db.execute("PRAGMA foreign_keys=ON")
            db.execute("DELETE FROM mf_sessions WHERE id=?", (session,))
