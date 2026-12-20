"""Exercise common broadcast times and per-request access checks on an isolated Jellyfin."""
import sqlite3
import time


def run(call, admin, viewer, uid, movies, hidden, allow, data, wait, restart):
    path = "/Mediaflow/v1/etv"
    call("GET", path, expected=401)
    call("GET", path + "?userId=" + uid, viewer, expected=400)
    database, = (data / "data" / "mediaflow").glob("*/mediaflow.db")

    def snapshot(token):
        response = call("GET", path, token)
        if not response["ready"] or not response["channels"]:
            return None
        assert abs(response["serverTimeMs"] - time.time() * 1000) < 15000
        assert response["serverId"].replace("-", "") == database.parent.name
        if token == viewer:
            assert response["viewerId"] == uid.replace("-", "")
        result = {}
        for channel in response["channels"]:
            assert set(channel) == {"number", "programs"}
            programs = channel["programs"]
            assert programs[0]["startMs"] <= response["serverTimeMs"]
            assert programs[-1]["endMs"] >= response["serverTimeMs"] + 7 * 86400000 - 15000
            previous = None
            for program in programs:
                assert set(program) == {"startMs", "endMs", "itemId"}
                assert previous is None or program["startMs"] == previous
                previous = program["endMs"]
                result[(channel["number"], program["startMs"], previous)] = program["itemId"]
        return result

    schedule = wait(lambda: snapshot(admin))
    items = set(schedule.values())
    assert hidden in items and movies[0] in items and movies[15] not in items
    assert any(k[0] == "10" for k in schedule)
    assert all(len({key[0] for key, value in schedule.items() if value == item}) <= 2 for item in items)

    def verify(current, blocked):
        # Exclude slots crossing the time window during a request or a server restart.
        now = int(time.time() * 1000)
        stable = {k: v for k, v in schedule.items() if k[2] > now and k[1] < now + 6 * 86400000}
        assert stable and all(k in current and current[k] == (None if v in blocked else v) for k, v in stable.items())
        assert not blocked.intersection(current.values())

    verify(snapshot(viewer), {hidden})
    allow(["movies", "shows"], ["fixture-parental"])
    verify(snapshot(viewer), {hidden, movies[0]})
    allow(["shows"])
    verify(snapshot(viewer), items)
    allow(["movies", "shows", "private"])
    verify(snapshot(viewer), set())
    allow(["movies", "shows"])
    restart()
    verify(wait(lambda: snapshot(viewer)), {hidden})
    verify(snapshot(admin), set())
    with sqlite3.connect(database) as db:
        end, = db.execute("SELECT MIN(last) FROM (SELECT MAX(end_ms) AS last FROM etv_programs GROUP BY channel)").fetchone()
        assert end > time.time() * 1000 + 7 * 86400000
    print("ETV passed: common seven-day guide, parental and folder permissions, redaction, restart.", flush=True)
