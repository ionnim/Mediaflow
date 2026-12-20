"""Verify the shared discovery shelf on a disposable two-profile Jellyfin."""
import sqlite3
import time

from statistics_year_live import play


def run(call, admin, viewer, aid, uid, movies, hidden, series, episode, allow, data):
    base = "/Mediaflow/v1/statistics/"
    path = base + "popular"
    call("GET", path, expected=401)
    for query in ("?from=1", "?userId=" + aid, "?sort=views"):
        call("GET", path + query, viewer, expected=400)
    for report in ("history", "analytics/titles", "analytics/users", "summary", "live"):
        call("GET", base + "admin/" + report, viewer, expected=403)

    database, = (data / "data" / "mediaflow").glob("*/mediaflow.db")
    now = int(time.time() * 1000)
    admin_id = aid.replace("-", "")
    with sqlite3.connect(database) as db:
        # A 10s movie, two viewings of the same episode, a hidden title and an expired play.
        play(db, admin_id, movies[0], now - 100_000)
        play(db, admin_id, episode, now - 80_000)
        play(db, uid.replace("-", ""), episode, now - 60_000)
        play(db, admin_id, hidden, now - 40_000)
        play(db, admin_id, movies[2], now - 31 * 86_400_000)
        play(db, admin_id, movies[3], now - 30_000)
        db.execute("UPDATE mf_intervals SET kind='paused' WHERE session=(SELECT max(id) FROM mf_sessions)")
        for i, (item, duration, origin) in enumerate([
            (movies[1], 15_000, database.parent.name), (hidden, 30_000, database.parent.name),
            (movies[2], 0, database.parent.name), (movies[3], 90_000, "other-server")
        ]):
            db.execute("""INSERT INTO mf_import_history
                          (source,origin_server,origin_id,viewer,item,started_utc_ms,duration_ms)
                          VALUES('tracearr',?,?,?,?,?,?)""",
                       (origin, str(i), admin_id, item, now - 200_000, duration))

    # Warm the shared time cache with the privileged account. The viewer must never see its full list.
    expected = [series, movies[1], movies[0]]
    assert call("GET", path, admin) == [hidden, *expected]
    assert call("GET", path, viewer) == expected
    allow(["movies"], ["fixture-parental"])
    assert call("GET", path, viewer) == [movies[1]]
    allow(["shows"])
    assert call("GET", path, viewer) == [series]
    allow(["movies", "shows"])
    assert call("GET", path, viewer) == expected
    assert call("GET", path, admin) == [hidden, *expected]
    call("GET", base + "admin/analytics/titles", viewer, expected=403)
    assert call("GET", "/Users/Me", viewer)["Policy"]["IsAdministrator"] is False
    print("Popular titles passed: time, repeats, episodes, archives, hidden folders, parental controls, "
          "policy changes, IDs only, administrative reports still protected.", flush=True)
