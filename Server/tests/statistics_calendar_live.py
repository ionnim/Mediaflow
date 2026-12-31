"""Calendar and anonymous-ranking checks for the disposable Jellyfin CI fixture."""
import datetime as dt
import json
import sqlite3
import uuid
from urllib.parse import urlencode
from zoneinfo import ZoneInfo

BASE = "/Mediaflow/v1/statistics"
ZONE = "America/New_York"


def stamp(utc):
    return int(dt.datetime.fromisoformat(utc + "+00:00").timestamp() * 1000)


SPRING = stamp("2024-03-10T05:00")
NEXT = stamp("2024-03-11T04:00")
FALL = stamp("2024-11-03T05:30")


def seed(db, origin, viewer, movie):
    # One second per observation, including the two midnights bracketing a 23-hour day.
    for start in [SPRING - 500, stamp("2024-03-10T06:59:59"), stamp("2024-03-10T07:00"),
                  NEXT - 500, FALL, FALL + 3_600_000]:
        sid = db.execute("""INSERT INTO mf_sessions
            (transport,viewer,item,started,last_seen,state,source,source_zone)
            VALUES('calendar',?,?,?,?,'stopped','jellyfin.start','UTC')""",
            (viewer, movie, start, start + 1000)).lastrowid
        event = db.execute("""INSERT INTO mf_events(session,stamp,kind,paused,position_ms,runtime_ms,method,bitrate)
            VALUES(?,?,'start',0,0,180000,'DirectPlay',8000000)""", (sid, start)).lastrowid
        db.execute("INSERT INTO mf_intervals VALUES(?,?,?,'active',?,0,1000)", (sid, start, start + 1000, event))
    for start, quality in [(SPRING - 300, 1080), (SPRING + 100, "1080")]:
        key = uuid.uuid4().hex
        db.execute("""INSERT INTO mf_import_history VALUES('tracearr',?,?,?,?,NULL,?,NULL,60000,NULL,NULL)""",
                   (origin, key, viewer, movie, start))
        db.execute("INSERT INTO mf_import_tracearr_session VALUES('tracearr',?,?,?)",
                   (origin, key, json.dumps({"quality": quality})))


def run(call, admin, viewer, uid, movie, data, server):
    for token in (viewer, admin):
        assert "statisticsTimeZone" in call("GET", BASE + "/capabilities?featuresOnly=true", token)["features"]
    database, = data.glob("**/mediaflow/*/mediaflow.db")
    with sqlite3.connect(database) as db:
        seed(db, uuid.UUID(server).hex, uuid.UUID(uid).hex, uuid.UUID(movie).hex)

    activity = BASE + "/admin/dashboard/activity"
    personal = BASE + "/self/dashboard/traffic"
    board = BASE + "/self/leaderboard"
    for path in (board, personal):
        call("GET", path + "?timeZone=Bad%2FZone", viewer, expected=400)
        call("GET", path + "?timeZone=UTC&timeZone=UTC", viewer, expected=400)
    call("GET", board + "?timeZone=UTC&from=0", viewer, expected=400)
    call("GET", activity + "?timeZone=UTC", viewer, expected=403)
    bounds = f"?from={SPRING - 1000}&until={NEXT + 1000}"
    local = bounds + "&" + urlencode({"timeZone": ZONE})
    assert call("GET", activity + bounds, admin)["timeZone"] == "UTC"
    day = call("GET", activity + local, admin)
    assert day["timeZone"] == ZONE and day["bucket"] == "day"
    assert [r["key"] for r in day["data"]["starts"]] == ["2024-03-09", "2024-03-10"]
    assert day["data"]["qualities"] == [{"key": "1080", "observed": 0, "imported": 2}]
    assert {(r["weekday"], r["hour"]) for r in day["data"]["patterns"]} == {
        (6, 23), (0, 0), (0, 1), (0, 3), (0, 23)}
    repeated = call("GET", activity + f"?from={FALL}&until={FALL + 3601000}&timeZone=America%2FNew_York", admin)
    assert repeated["data"]["patterns"] == [{"weekday": 0, "hour": 1, "observed": 2, "imported": 0}]
    assert call("GET", BASE + "/admin/dashboard/users" + local, admin)["timeZone"] == ZONE
    for route, token in [(personal, viewer), (BASE + "/admin/dashboard/traffic", admin)]:
        traffic = call("GET", route + local, token)
        assert traffic["timeZone"] == ZONE and traffic["data"]["totals"]["activeStreamMs"] == 4000
        assert [(d["key"], d["activeStreamMs"]) for d in traffic["data"]["days"]] == [
            ("2024-03-09", 500), ("2024-03-10", 3000), ("2024-03-11", 500)]
        if token == viewer:
            assert traffic["data"]["users"] is None

    for name in (ZONE, "Europe/Moscow", "Asia/Qatar", "UTC"):
        page = call("GET", board + "?" + urlencode({"period": "7d", "combined": "true", "timeZone": name}), viewer)
        assert page["timeZone"] == name and page["period"] == "7d"
        start, end = [dt.datetime.fromtimestamp(page[key] / 1000, ZoneInfo(name)) for key in ("fromUtcMs", "untilUtcMs")]
        assert start.time() == end.time() == dt.time() and (end.date() - start.date()).days == 7
        assert all(set(r) <= {"rank", "hours", "isYou"} for r in page["rows"])
    print("Device time zones, DST, local traffic splits, quality keys and fixed ranking periods passed.", flush=True)
