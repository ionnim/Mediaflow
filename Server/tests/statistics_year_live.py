"""Verify the annual API and artwork on a disposable Jellyfin with controlled SQLite history."""
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
import json
import sqlite3
import statistics
import subprocess
from time import perf_counter, sleep
from urllib.parse import urlencode
from uuid import uuid4

BASE = "/Mediaflow/v1/statistics"
ROUTE = BASE + "/self/analytics/year"
DAY = 86_400_000
HOUR = 3_600_000


def probe_cache(client, admin, viewer, kind):
    # A cached current year preserves the same cutoff. This avoids inferring a
    # hit from a noisy wall-clock timing or exposing a production cache header.
    route = ROUTE + "?includeHighlights=true&timeZone=UTC"
    first = client.call("GET", route, viewer)
    for _ in range(3):
        sleep(0.01)
        again = client.call("GET", route, viewer)
        if first["untilUtcMs"] == again["untilUtcMs"]:
            assert first == again
            print(f"Recap cache hit for {kind} login, stable cutoff and identical response.", flush=True)
            return
        first = again
    sessions = client.call("GET", "/Sessions", admin)
    matches = sum(s.get("DeviceId") == client.devices[viewer] for s in sessions)
    print(f"No recap cache hit for {kind} login, {matches} sessions for device.", flush=True)


def add_credits(root):
    for i in [0, 1]:
        nfo, = (root / "movies").glob(f"Fixture {i:02}*/*.nfo")
        # A second role in one title must not beat a recurring lead. A performer
        # can also direct. Resolve the tie per role using the published name order.
        credits = ("<director>Recap Director</director><actor><name>Recap Actor</name><role>Lead</role></actor>"
                   "<director>Second Artist</director><actor><name>Second Artist</name><role>Guest</role></actor>"
                   f"<actor><name>Extra {i}</name><role>One</role></actor>"
                   f"<actor><name>Extra {i}</name><role>Two</role></actor>")
        nfo.write_text(nfo.read_text().replace("</movie>", credits + "</movie>"))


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


def highlights(client, route, token, baseline):
    """A closed year's optional aggregate must leave every published statistic unchanged."""
    assert "highlights" not in baseline
    result = client.call("GET", route + "&includeHighlights=true", token)
    extra = result.pop("highlights")
    assert result == baseline
    assert extra["version"] == 1
    assert extra["archiveSessions"] == (baseline["tracearr"] or {}).get("sessions", 0)
    return extra


def check_import_pages(call, viewer, allow, db_path, origin, viewer_id, movies, stamp):
    # A full block of rows becomes invisible between two permitted groups.
    # Filtering only the first 100 raw rows would incorrectly truncate this page.
    with sqlite3.connect(db_path) as db:
        db.executemany("""
            INSERT INTO mf_import_history VALUES('tracearr',?,?,?,?,NULL,?,NULL,NULL,NULL,NULL)
            """, ((origin, f"page-{n}", viewer_id, item, stamp + n)
                  for n, item in enumerate([movies[1]] * 103 + [movies[0]] * 113 + [movies[1]] * 2)))
    route = f"{BASE}/self/imported?from={stamp}&until={stamp + DAY}"
    assert len(call("GET", route, viewer)["rows"]) == 100
    try:
        allow(["movies", "shows"], blocked_tags=["fixture-parental"])
        first = call("GET", route, viewer)["rows"]
        assert len(first) == 100
        last = call("GET", route + "&before=" + str(first[-1]["cursor"]), viewer)["rows"]
        assert len(last) == 5
        assert all(r["itemId"] == movies[1] and r["userId"] == viewer_id for r in first + last)
        assert [r["startedUtcMs"] - stamp for r in first + last] == [217, 216, *range(102, -1, -1)]
        allow(["shows"])
        assert call("GET", route, viewer)["rows"] == []
    finally:
        allow(["movies", "shows"])


def check_upgrade(call, viewer, uid, movies, data, server_id, restart, version):
    """Compare the exact same 16 pages across the upgrade on a separate, closed year."""
    database, = (data / "data" / "mediaflow").glob("*/mediaflow.db")
    year = datetime.now(timezone.utc).year - 5
    start = int(datetime(year, 1, 1, tzinfo=timezone.utc).timestamp() * 1000)
    origin, viewer_id = (s.replace("-", "").lower() for s in (server_id, uid))
    count = 1_577
    with sqlite3.connect(database) as db:
        db.executemany("""
            INSERT INTO mf_import_history VALUES('tracearr',?,?,?,?,NULL,?,'ok',1000,NULL,NULL)
            """, ((origin, f"upgrade-{i}", viewer_id, movies[i % len(movies)], start + i) for i in range(count)))
    route = f"{ROUTE}?year={year}"
    old = call("GET", route + "&includeHighlights=true", viewer)
    old_details = old.pop("highlights", None)
    assert "spotlight" not in old and old["tracearr"]["sessions"] == count
    assert (old_details is None) == (version == "0.6.7.0")

    def pages():
        begin = perf_counter()
        rows = []
        cursor = ""
        for _ in range(16):
            batch = call("GET", f"{BASE}/self/imported?from={start}&until={old['untilUtcMs']}{cursor}", viewer)["rows"]
            rows.extend(batch)
            cursor = f"&before={batch[-1]['cursor']}"
        assert len(rows) == count
        return rows, (perf_counter() - begin) * 1000

    before, old_ms = pages()
    restart()
    assert call("GET", route, viewer) == old
    after, new_ms = pages()
    assert before == after
    begin = perf_counter()
    result = call("GET", route + "&includeHighlights=true", viewer)
    one_ms = (perf_counter() - begin) * 1000
    extra = result.pop("highlights")
    assert result == old and extra["archiveSessions"] == count and extra["movies"] == min(count, len(movies))
    assert old_details is None or old_details == extra
    print(f"Upgrade {version}, {count} starts, {extra['movies']} films. Identical 16 pages "
          f"{old_ms:.1f} -> {new_ms:.1f} ms, one annual request {one_ms:.1f} ms.", flush=True)


def check_large_year(client, admin, viewer, db_path, origin, viewer_id, movies, year):
    # Separate year, including repeated episode plays. The payload must not grow with the number of sessions.
    episode, = client.call("GET", "/Items?Recursive=true&IncludeItemTypes=Episode", viewer)["Items"]
    episode_id = episode["Id"].replace("-", "").lower()
    series_id = episode["SeriesId"].replace("-", "").lower()
    subjects = [*movies, episode_id]
    january = datetime(year, 1, 1, tzinfo=timezone.utc)
    days = (january.replace(year=year + 1) - january).days
    start = int(january.timestamp() * 1000)
    count = max(100_000, days * len(subjects))
    with sqlite3.connect(db_path) as db:
        db.executemany("""
            INSERT INTO mf_import_history VALUES('tracearr',?,?,?,?,NULL,?,'ok',1000,NULL,NULL)
            """, ((origin, f"load-{i}", viewer_id, subjects[(i // days) % len(subjects)],
                   start + (i % days) * DAY + i // days) for i in range(count)))
    route = f"{ROUTE}?year={year}"
    baseline = client.call("GET", route, viewer)
    assert baseline["tracearr"] == dict(sessions=count, sessionsWithDuration=count, reportedWatchMs=count * 1000,
                                        movies=len(movies), episodes=1)

    def request(token):
        begin = perf_counter()
        conn, response = client.request("GET", route + "&includeHighlights=true", token)
        try:
            assert response.status == 200 and "no-store" in response.getheader("Cache-Control", "")
            body = response.read()
            return json.loads(body), len(body), (perf_counter() - begin) * 1000
        finally:
            conn.close()

    with ThreadPoolExecutor(max_workers=3) as pool:
        first, other, second = pool.map(request, [viewer, admin, viewer])
    assert first[0] == second[0]
    assert other[0]["tracearr"] is None and not (other[0].get("highlights") or {}).get("archiveSessions")
    result, size, elapsed = first
    extra = result.pop("highlights")
    assert result == baseline and size < 64 * 1024
    assert extra["version"] == 1 and extra["archiveSessions"] == count and extra["nativeStarts"] == 0
    assert extra["movies"] == len(movies) and extra["episodes"] == 1
    assert extra["daysWithStarts"] == days
    assert extra["busyDay"] == dict(dateUtcMs=start + (days - 1) * DAY, titles=len(subjects))
    assert extra["series"]["itemId"] == series_id and extra["series"]["count"] == 1
    months, weekdays, starts = [0] * 12, [0] * 7, Counter()
    for day in range(days):
        date = january + timedelta(days=day)
        n = count // days + int(day < count % days)
        months[date.month - 1] += n
        weekdays[date.weekday()] += n
    for i in range(0, count, days):
        starts[subjects[(i // days) % len(subjects)]] += min(days, count - i)
    leader = min(movies, key=lambda movie: (-starts[movie], movie))
    assert extra["months"] == months and extra["weekdays"] == weekdays
    assert extra["movie"]["itemId"] == leader and extra["movie"]["count"] == starts[leader]
    # Match the unlocalized genre sets the old client saw, including titles sharing genres.
    metadata = client.call("GET", "/Items?Recursive=true&IncludeItemTypes=Movie,Series&Fields=Genres", viewer)["Items"]
    assert len(metadata) == len(subjects)
    expected = Counter(tuple(sorted(item["Genres"])) for item in metadata if item.get("Genres"))
    groups = [(tuple(sorted(group["names"])), group["titles"]) for group in extra["genreGroups"] if group["names"]]
    assert sorted(groups) == sorted(expected.items())
    started = perf_counter()
    full = client.call("GET", route + "&includeHighlights=true&timeZone=UTC", viewer)
    full_ms = (perf_counter() - started) * 1000
    started = perf_counter()
    assert full == client.call("GET", route + "&includeHighlights=true&timeZone=UTC", viewer)
    repeat_ms = (perf_counter() - started) * 1000
    assert full["highlights"] == extra
    spot = full["spotlight"]
    assert spot["actor"] == dict(name="Recap Actor", titles=2)
    assert spot["director"] == dict(name="Recap Director", titles=2)
    assert spot["days"] == [-1] * days and spot["streak"] == 0
    assert spot["nightStarts"] == spot["totalStarts"] == count and spot["firstMovieUtcMs"] == start
    size_with_calendar = len(json.dumps(full, separators=(",", ":"), ensure_ascii=False).encode())
    assert size_with_calendar < 64 * 1024
    print(f"Recap with calendar and cast, {size_with_calendar} bytes. "
          f"First request {full_ms:.1f} ms, repeat {repeat_ms:.1f} ms.", flush=True)
    print(f"Annual recap, {count} imported starts, {len(subjects)} items, {days} days, {size} bytes. "
          f"Concurrent viewer requests {elapsed:.1f} / {second[2]:.1f} ms, separate administrator {other[2]:.1f} ms.",
          flush=True)


def check_spotlight(call, viewer, admin, key, viewer_id, admin_id, movies, hidden, database, allow, year):
    """Keep local-day, cache and request tests separate from the mixed legacy year."""
    january = datetime(year, 1, 1, tzinfo=timezone(timedelta(hours=3)))
    begin = int(january.timestamp() * 1000)
    end = int(january.replace(year=year + 1).timestamp() * 1000)
    route = f"{ROUTE}?year={year}&includeHighlights=true"
    local = route + "&timeZone=Europe%2FMoscow"
    requests = f"{ROUTE}/requests?year={year}&timeZone=Europe%2FMoscow"
    call("GET", local, expected=401)
    call("GET", local, key, expected=403)
    call("GET", route + "&timeZone=Unknown%2FZone", viewer, expected=400)
    first_year = call("GET", ROUTE + "?year=1970&includeHighlights=true&timeZone=Europe%2FMoscow", viewer)
    assert first_year["fromUtcMs"] == -3 * HOUR and first_year["spotlight"]["days"] == [0] * 365
    episode, = call("GET", "/Items?Recursive=true&IncludeItemTypes=Episode", viewer)["Items"]
    episode_id = episode["Id"].replace("-", "").lower()
    assert call("GET", local, viewer)["spotlight"]["totalStarts"] == 0
    with sqlite3.connect(database) as db:
        db.execute("INSERT INTO mf_collection_windows VALUES(?,?)", (begin, end))
        play(db, viewer_id, movies[0], begin + 1000)
        play(db, viewer_id, movies[1], begin + DAY + 6 * HOUR - 60000)
        play(db, viewer_id, movies[0], begin + 2 * DAY + 6 * HOUR)
        play(db, viewer_id, episode_id, begin + 2 * DAY + 22 * HOUR)
        play(db, viewer_id, hidden, begin + 100)
        play(db, admin_id, movies[2], begin + 300)
        stamp = january.isoformat()
        for item, author, stars, content, created in [
                (movies[0], viewer_id, 4, "private text", stamp), (movies[1], viewer_id, 5, "", stamp),
                (movies[2], viewer_id, 1, "old", january.replace(year=year - 1).isoformat()),
                (hidden, viewer_id, 1, "hidden", stamp), (movies[0], admin_id, 3, "", stamp)]:
            db.execute("""
                INSERT INTO mf_reviews(item_id,author_id,content,rating,created_at,updated_at,updated_ms,revision,shared,in_feed,source)
                VALUES(?,?,?,?,?,?,?,?,0,0,'mediaflow')
                """, (item, author, content, stars, created, stamp, begin, uuid4().hex))
    result = call("GET", local, viewer)
    assert result == call("GET", local + "&userId=" + admin_id, viewer)
    assert result["timeZone"] == "Europe/Moscow" and (result["fromUtcMs"], result["untilUtcMs"]) == (begin, end)
    assert result["highlights"]["busyDay"] == dict(dateUtcMs=begin + 2 * DAY, titles=2)
    assert sum(m["activeMs"] for m in result["months"]) == 40000
    spot = result["spotlight"]
    assert spot["firstMovieUtcMs"] == begin + 1000 and spot["firstMovie"]["itemId"] == movies[0]
    assert spot["posters"][0]["itemId"] == movies[0]
    assert (spot["totalStarts"], spot["nightStarts"], spot["streak"]) == (4, 3, 3)
    assert spot["days"] == [10_000, 10_000, 20_000] + [0] * ((end - begin) // DAY - 3)
    assert spot["director"] == dict(name="Recap Director", titles=2)
    assert spot["actor"] == dict(name="Recap Actor", titles=2)
    assert (spot["ratings"], spot["reviews"], spot["averageRating"]) == (2, 1, 4.5)
    assert "private text" not in json.dumps(result) and hidden not in json.dumps(result)
    other = call("GET", local, admin)["spotlight"]
    assert other["totalStarts"] == 1 and other["firstMovie"]["itemId"] == movies[2] and other["averageRating"] == 3
    utc = call("GET", route + "&timeZone=UTC", viewer)
    assert utc.pop("spotlight")["totalStarts"] == 3
    assert utc == call("GET", route, viewer)

    def request(tmdb, created=begin, seasons=None):
        return dict(tmdbId=tmdb, type="movie" if seasons is None else "tv", seasons=seasons, createdUtcMs=created)
    payload = dict(requests=[request(1000), request(1001, begin + 2 * DAY), request(2000, seasons=[1, 2]),
                             request(2000, seasons=[2]), request(1016)])
    call("POST", requests, None, payload, expected=401)
    call("POST", requests, key, payload, expected=403)
    call("POST", requests, viewer, dict(requests=[request(1000, begin - 1)]), expected=400)
    call("POST", requests, viewer, dict(requests=[request(1000)] * 1201), expected=400)
    assert call("POST", requests, viewer, payload)["watched"] == 2
    assert call("POST", requests, admin, payload)["watched"] == 0
    try:
        allow(["movies", "shows"], blocked_tags=["fixture-parental"])
        limited = call("GET", local, viewer)["spotlight"]
        assert not limited["actor"] and not limited["director"] and limited["ratings"] == 1
        assert not limited["reviews"] and movies[0] not in json.dumps(limited)
        assert call("POST", requests, viewer, payload)["watched"] == 1
        allow(["shows"])
        restricted = call("GET", local, viewer)["spotlight"]
        assert restricted["totalStarts"] == 1 and not restricted["firstMovie"] and not restricted["ratings"]
    finally:
        allow(["movies", "shows"])
    assert call("GET", local, viewer) == result
    # Same visible IDs and year, only data changed. A stale cache would still return four starts.
    with sqlite3.connect(database) as db:
        play(db, viewer_id, movies[1], begin + 3 * DAY + 8 * HOUR)
    latest = call("GET", local, viewer)["spotlight"]
    assert latest["totalStarts"] == 5 and latest["streak"] == 4
    assert call("POST", requests, viewer, payload)["watched"] == 3
    print("Local year, night starts, streak, cast, ratings, cache invalidation, personal request matches and ACLs passed.",
          flush=True)


def run(client, admin, viewer, admin_id, viewer_id, movies, hidden, data, server_id, allow):
    call = client.call
    caps = call("GET", BASE + "/capabilities", viewer)
    assert {"yearRecap", "yearRecapHighlights", "yearRecapSpotlight"} <= set(caps["features"])
    call("GET", ROUTE, expected=401)
    call("GET", ROUTE + "?includeHighlights=true", expected=401)
    call("POST", "/Auth/Keys?" + urlencode({"app": "annual fixture"}), admin, expected=204)
    key = next(entry["AccessToken"] for entry in call("GET", "/Auth/Keys", admin)["Items"]
               if entry["AppName"] == "annual fixture")
    call("GET", ROUTE, key, expected=403)
    call("GET", ROUTE + "?includeHighlights=true", key, expected=403)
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
            key = uuid4().hex
            db.execute("INSERT INTO mf_import_history VALUES(?,?,?,?,?,NULL,?,?,?,'Fixture','DirectPlay')",
                       (source, server, key, started_by, item, at, "known stop" if ended else None, duration))
            return key
        duplicate = historical(movies[0], start + DAY, 10_000)
        db.execute("""INSERT INTO mf_import_tracearr_session VALUES('tracearr',?,?,'{"session_key":"year-fixture"}')""",
                   (origin, duplicate))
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
    extra = highlights(client, route, viewer, personal)
    assert extra["nativeStarts"] == 3 and extra["daysWithStarts"] == 2
    assert extra["movies"] == 1 and extra["episodes"] == 0
    assert extra["movie"] == {**personal["rewatch"], "count": 7}
    assert extra["series"] is None and extra["busyDay"] is None
    assert extra["months"] == [6] + [0] * 10 + [1]
    weekdays = [0] * 7
    weekdays[datetime(year, 1, 2).weekday()] += 6
    weekdays[datetime(year, 12, 31).weekday()] += 1
    assert extra["weekdays"] == weekdays and extra["genreGroups"] == [dict(names=["Comedy"], titles=1)]
    assert highlights(client, route + "&userId=" + admin_id, viewer, personal) == extra
    imported = highlights(client, f"{ROUTE}?year={year - 1}", viewer, archive_only)
    assert imported["months"] == [1] + [0] * 11 and imported["nativeStarts"] == 0
    assert imported["movie"]["itemId"] == movies[1] and imported["movie"]["count"] == 1
    assert call("GET", route + "&userId=" + admin_id, viewer) == personal
    admin_report = call("GET", route, admin)
    assert admin_report["facts"]["confirmedViews"] == 1 and admin_report["rewatch"] is None
    assert admin_report["tracearr"] == dict(sessions=1, sessionsWithDuration=1, reportedWatchMs=3_000, movies=1, episodes=0)
    own = highlights(client, route, admin, admin_report)
    assert own["nativeStarts"] == 1 and own["movie"]["count"] == 2 and own["movie"]["itemId"] == movies[2]
    check_spotlight(call, viewer, admin, key, viewer_id, admin_id.replace("-", "").lower(),
                    movies, hidden, database, allow, year - 3)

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
            fast = call("GET", route + "&includeHighlights=true", viewer)
            assert not (fast.get("highlights") or {}).get("movie") and "Fixture 00" not in json.dumps(fast)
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
    # Native starts follow the same retention cutoff as the active intervals.
    # All four distinct archive starts are still in the year, including January.
    remaining_weekdays = weekdays.copy()
    remaining_weekdays[datetime(year, 1, 2).weekday()] -= 3
    retained = {**extra, "nativeStarts": 0, "movie": {**extra["movie"], "count": 4},
                "months": [3] + [0] * 10 + [1], "weekdays": remaining_weekdays}
    assert highlights(client, route, viewer, partial) == retained
    current = call("GET", route + "&includeHighlights=true&timeZone=UTC", viewer)
    assert current["highlights"] == retained and current["spotlight"]["totalStarts"] == 4
    assert partial["coverage"] == dict(coveredFromUtcMs=start + 90 * DAY, coveredUntilUtcMs=until - 10 * DAY)
    assert call("GET", f"{ROUTE}?year={now.year}", viewer)["untilUtcMs"] <= int(
        (datetime.now(timezone.utc) + timedelta(seconds=1)).timestamp() * 1000)
    print(f"Annual recap, separate Tracearr history, overlapping streams, repeat viewings, 401/403, ACLs, poster and retention passed. "
          f"Median {statistics.median(timing):.1f} ms on loopback ({len(timing)} requests).", flush=True)
    check_import_pages(call, viewer, allow, database, origin, viewer_id, movies, earlier + DAY)
    check_large_year(client, admin, viewer, database, origin, viewer_id, movies, year - 2)
