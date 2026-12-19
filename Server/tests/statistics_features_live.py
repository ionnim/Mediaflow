"""Verify discovery, fixed anonymous periods and current visibility over the HTTP API."""
import datetime as dt
import sqlite3
import time

BASE = "/Mediaflow/v1/statistics"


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
