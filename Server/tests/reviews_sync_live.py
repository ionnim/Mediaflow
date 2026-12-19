"""Exercise event-driven review updates and upgrades on a disposable Jellyfin."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import csv
import json
from pathlib import Path
import re
import sqlite3
import sys
import time
import uuid
import xml.etree.ElementTree as ET
from urllib.parse import urlencode

TOOLS = Path(__file__).resolve().parents[1] / "tools"
sys.path.insert(0, str(TOOLS))
from import_enhanced import import_copy
from import_statistics import migrate

BASE = "/Mediaflow/v1/reviews"
STAMP = "2026-01-03T11:00:00Z"
STOP = "2026-01-03T11:05:00Z"


def run(client, admin, viewer, movies, series, data, server, allow, restart, upgrading, enhanced, wait):
    call = client.call
    origin = uuid.UUID(server).hex
    author_admin = uuid.UUID(call("GET", "/Users/Me", admin)["Id"]).hex
    author_viewer = uuid.UUID(call("GET", "/Users/Me", viewer)["Id"]).hex
    admin_policy = call("GET", "/Users/Me", admin)["Policy"]
    call("POST", f"/Users/{author_admin}/Policy", admin, {**admin_policy, "IsHidden": False}, 204)
    database, = data.glob("**/mediaflow/*/mediaflow.db")
    settings = data / "plugins/configurations/Jellyfin.Plugin.JellyfinEnhanced.xml"
    source = settings.with_suffix("") / "reviews.json"
    source.parent.mkdir(parents=True, exist_ok=True)

    def save_policy(shared, hide_hidden=True):
        tree = ET.parse(settings) if settings.exists() else ET.ElementTree(ET.Element("PluginConfiguration"))
        values = {"ShowUserReviews": shared, "ActivityFeedEnabled": True,
                  "ActivityFeedShowReviewed": True, "ActivityFeedOwnOnlyForNonAdmins": False,
                  "HideReviewsFromHiddenUsers": hide_hidden, "HideReviewsFromDisabledUsers": True}
        for field, value in values.items():
            entry = tree.getroot().find(field)
            if entry is None:
                entry = ET.SubElement(tree.getroot(), field)
            entry.text = str(value).lower()
        tree.write(settings, encoding="utf-8")

    def row(author, kind, tmdb, content, rating):
        key = f"{author}:{kind}:{tmdb}"
        return key, dict(UserId=author, MediaType=kind, TmdbId=tmdb, Content=content,
                         Rating=rating, CreatedAt=STAMP, UpdatedAt=STAMP)

    def item(item_id, token=viewer):
        return call("GET", BASE + "/items/" + item_id, token)["reviews"]

    def store_review(item_id, rating, content, revision=None, *, spoiler=None):
        payload = {"rating": rating, "content": content, "expectedRevision": revision}
        if spoiler is not None:
            payload["isSpoiler"] = spoiler
        call("PUT", BASE + "/items/" + item_id, viewer, payload)

    def delete_review(item_id, revision=None):
        if revision is None:
            review, = item(item_id)
            revision = review["revision"]
        call("DELETE", BASE + "/items/" + item_id + "?expectedRevision=" + revision, viewer)

    def stored(item_id, author=author_viewer):
        with closing(sqlite3.connect(database.as_uri() + "?mode=ro", uri=True)) as connection:
            if not connection.execute("SELECT 1 FROM sqlite_master WHERE name='mf_reviews'").fetchone():
                return None
            return connection.execute("SELECT content,rating,revision,shared,source FROM mf_reviews "
                                      "WHERE item_id=? AND author_id=?", (item_id, author)).fetchone()

    def set_fixture_source(kind, tmdb, title, rating):
        content = json.loads(source.read_text())
        key, record = row(author_viewer, kind, tmdb, title, rating)
        content["Reviews"][key] = record
        temporary = source.with_suffix(".tmp")
        temporary.write_text(json.dumps(content))
        temporary.replace(source)

    def set_source(kind, tmdb, title, rating):
        if enhanced:
            call("POST", f"/JellyfinEnhanced/reviews/{kind}/{tmdb}", viewer, {"content": title, "rating": rating})
        else:
            set_fixture_source(kind, tmdb, title, rating)

    old = dict([row(author_viewer, "movie", "1000", "", 3.5),
                row(author_admin, "tv", "2000", "  Старый отзыв\n  ", None),
                row(author_viewer, "movie", "1004", "Deleted locally before upgrading", 4)])
    if upgrading:
        # Existing rows were imported by the old offline tool. Moderation must survive the upgrade.
        previous_task = next((t for t in call("GET", "/ScheduledTasks", admin)
                              if t.get("Key") == "MediaflowEnhancedReviewsV1"), None)
        if previous_task:
            triggers = [{"Type": "StartupTrigger"}, {"Type": "IntervalTrigger", "IntervalTicks": 3_000_000_000}]
            call("POST", f"/ScheduledTasks/{previous_task['Id']}/Triggers", admin, triggers, expected=204)
        assert item(movies[0]) == []
        initial = data / "reviews-before.json"
        initial.write_text(json.dumps({"Reviews": old}))
        mapping = data / "reviews-mapping.json"
        mapping.write_text(json.dumps({"serverId": origin, "verifiedUserIds": [author_admin, author_viewer],
            "verifiedItems": {"movie:1000": movies[0], "movie:1004": movies[4], "tv:2000": series},
            "audience": "shared", "sharedFeed": True}))
        assert import_copy(database, initial, mapping, apply=True)["copied"] == 3
        delete_review(movies[4])
    else:
        old.pop(f"{author_viewer}:movie:1004")
    never_imported = row(author_admin, "movie", "1002", "Present only in Enhanced before upgrade", 4)
    missing = row(author_admin, "movie", "999999999", "Unavailable fixture", 4)

    history = data / "tracearr-old.csv"
    projection = "source_server_id record_id user_id item_id started_at stopped_at duration_ms client method".split()
    trace = [origin, uuid.uuid4().hex, author_viewer, movies[0], STAMP, STOP, 120_000, "Fixture", "copy"]
    with history.open("w", newline="") as handle:
        csv.writer(handle).writerows([projection, trace])
    assert migrate("tracearr", history, database, origin) == (1, 0, 0)
    with history.open("w", newline="") as handle:
        csv.writer(handle).writerows([projection + ["bitrate_kbps"], trace + [8000]])

    def offline():
        assert migrate("tracearr", history, database, origin, existing_only=True) == (0, 1, 1)
        assert migrate("tracearr", history, database, origin, existing_only=True) == (0, 1, 0)
        save_policy(True, hide_hidden=False)
        source.write_text(json.dumps({"Reviews": {**old, **dict([never_imported, missing])}}))

    restart(offline)
    assert not any(t.get("Key") == "MediaflowEnhancedReviewsV1" for t in call("GET", "/ScheduledTasks", admin))
    call("GET", BASE + "/items/" + movies[2], expected=401)
    call("GET", BASE + "/ratings?ids=invalid", viewer, expected=400)
    call("PUT", BASE + "/items/" + movies[2], viewer, {"rating": 0}, expected=400)
    call("DELETE", BASE + "/items/" + movies[2] + "?expectedRevision=unrelated", viewer, expected=409)
    time.sleep(0.5)
    assert stored(movies[2], author_admin) is None, "Startup or a rejected request imported Enhanced reviews"

    # Hold the only SQLite writer slot. A synchronous reconcile would wait for the busy timeout,
    # while WAL readers can still return their current response. Wait for the worker using SQLite
    # afterwards so a second HTTP request cannot hide a missing trigger on the first read.
    with closing(sqlite3.connect(database)) as connection:
        connection.execute("BEGIN IMMEDIATE")
        started = time.monotonic()
        assert item(movies[2]) == []
        with ThreadPoolExecutor(max_workers=8) as pool:
            assert list(pool.map(item, [movies[2]] * 8)) == [[]] * 8
        elapsed = time.monotonic() - started
        assert elapsed < 4, "Review reads waited for the SQLite writer"
        connection.rollback()
    print(f"Reviews: cold read and 8 concurrent reads returned the cached snapshot in {elapsed * 1000:.0f} ms total with SQLite writer held.", flush=True)
    wait(lambda: stored(movies[2], author_admin), timeout=20)
    assert item(movies[2])[0]["content"] == "Present only in Enhanced before upgrade"
    original, = item(movies[0])
    assert original["rating"] == 3.5 and original["content"] == "" and original["source"] == "jellyfinEnhanced"
    old_series, = item(series)
    assert old_series["content"] == "  Старый отзыв\n  " and old_series["rating"] is None and old_series["createdAt"] == STAMP
    assert item(movies[4]) == []

    traffic = call("GET", "/Mediaflow/v1/statistics/self/dashboard/traffic?from=0", viewer)["data"]
    assert traffic["meterEnabled"] is False and traffic["totals"]["measuredBytes"] is None
    assert traffic["totals"]["tracearrEstimatedBytes"] == 120_000_000 and traffic["totals"]["tracearrSessions"] == 1
    print("Upgrade: existing Tracearr session gained 120,000,000 estimated bytes without Caddy or a duplicate.", flush=True)

    # Enhanced can show reviews by a hidden author even though Jellyfin omits that author from its login screen.
    # The same author's public Mediaflow review stays visible regardless of either setting.
    call("POST", f"/Users/{author_admin}/Policy", admin, {**admin_policy, "IsHidden": True}, 204)
    call("PUT", BASE + "/items/" + movies[3], admin,
         {"rating": 5, "content": "Native review by hidden author", "expectedRevision": None})
    scope = BASE + "/ratings?" + urlencode({"ids": ",".join([movies[2], movies[3]])})
    def author_visibility(show_enhanced):
        assert bool(item(movies[2])) == show_enhanced and len(item(movies[3])) == 1
        scores = call("GET", scope, viewer)["ratings"]
        assert scores[movies[2]] == ({"count": 1, "average": 4, "personal": None} if show_enhanced else None)
        assert scores[movies[3]] == {"count": 1, "average": 5, "personal": None}
        activity = {record["item"]["id"] for record in call("GET", BASE + "/activity", viewer)["items"]}
        assert (movies[2] in activity) == show_enhanced and movies[3] in activity

    if enhanced:
        assert len(call("GET", "/JellyfinEnhanced/reviews/movie/1002", viewer)["reviews"]) == 1
    author_visibility(True)
    allow(["shows"])
    call("GET", BASE + "/items/" + movies[2], viewer, expected=404)
    assert movies[2] not in call("GET", scope, viewer)["ratings"]
    allow(["movies", "shows"])
    with closing(sqlite3.connect(database)) as connection:
        connection.execute("BEGIN IMMEDIATE")
        save_policy(True)
        assert item(movies[2]) == [], "A newly restricted author leaked from the previous snapshot"
        assert item(movies[2], admin)[0]["content"] == "Present only in Enhanced before upgrade"
        connection.rollback()
    author_visibility(False)
    call("POST", f"/Users/{author_admin}/Policy", admin, {**admin_policy, "IsHidden": False}, 204)

    # Stage a disk change while Jellyfin is stopped. The native write should commit its own
    # review immediately and ask for Enhanced reconciliation without a read from Mediaflow.
    restart(lambda: set_fixture_source("movie", "1005", "Discovered after native save", 3))
    assert stored(movies[5]) is None
    store_review(movies[1], 5, "Created in Mediaflow", spoiler=True)
    assert stored(movies[1])[:2] == ("Created in Mediaflow", 5)
    wait(lambda: stored(movies[5]), timeout=20)

    # Actual writes through the running Enhanced API should wake Mediaflow without a review GET.
    # Raw file changes in the synthetic fixture need an explicit request.
    set_source("movie", "1001", "Conflicting Enhanced review", 1)
    set_source("movie", "1000", "Edited in Enhanced", 4.5)
    set_source("tv", "2000", "New review from Enhanced", 4)
    if not enhanced:
        time.sleep(0.5)
        assert stored(series) is None, "A raw source edit triggered unsolicited reconciliation"
        scores = call("GET", BASE + "/ratings?" + urlencode({"ids": series}), viewer)["ratings"]
        assert scores[series] is None
    wait(lambda: (stored(series) or (None,))[0] == "New review from Enhanced"
                 and (stored(movies[0]) or (None,))[0] == "Edited in Enhanced", timeout=20)
    imported, = item(movies[0])
    assert imported["rating"] == 4.5 and imported["content"] == "Edited in Enhanced" and imported["createdAt"] == STAMP
    assert imported["isSpoiler"] is False
    native, = item(movies[1])
    assert native["source"] == "mediaflow" and native["rating"] == 5 and native["isSpoiler"] is True
    batch = call("GET", BASE + "/ratings?" + urlencode({"ids": ",".join([movies[0], movies[1], series])}), viewer)["ratings"]
    assert batch[series] == {"count": 1, "average": 4, "personal": 4}
    assert {movies[0], movies[1], series} <= {record["item"]["id"] for record in call("GET", BASE + "/activity", viewer)["items"]}
    assert {movies[0], movies[1], series} <= {record["id"] for record in call("GET", BASE + "/personal", viewer)["items"]}
    assert item(movies[0]) == [imported]

    store_review(movies[0], 5, "My edit in Mediaflow", imported["revision"])
    set_source("movie", "1000", "Later Enhanced edit", 2.5)
    set_source("movie", "1005", "Edited in Enhanced after native save", 3.5)
    if not enhanced:
        call("GET", BASE + "/personal", viewer)
    wait(lambda: (stored(movies[5]) or (None,))[0] == "Edited in Enhanced after native save", timeout=20)
    assert stored(movies[0])[:2] == ("My edit in Mediaflow", 5)
    revision = stored(movies[0])[2]
    restart(lambda: set_fixture_source("movie", "1006", "Discovered after native delete", 3))
    assert stored(movies[6]) is None
    delete_review(movies[0], revision)
    assert stored(movies[0]) is None
    wait(lambda: stored(movies[6]), timeout=20)

    if enhanced:
        call("DELETE", "/JellyfinEnhanced/reviews/tv/2000", viewer)
    else:
        edited = json.loads(source.read_text())
        del edited["Reviews"][f"{author_viewer}:tv:2000"]
        source.write_text(json.dumps(edited))
        call("GET", BASE + "/activity", viewer)
    wait(lambda: stored(series) is None, timeout=20)
    assert item(movies[0]) == [] and item(series) == [old_series]
    failure = re.compile(rb'Enhanced review snapshot \("?Json(?:Reader)?Exception')
    def failed_json_reads():
        return sum(len(failure.findall(log.read_bytes())) for log in (data.parent / "logs").glob("*.log"))
    failures = failed_json_reads()
    original_bytes = source.read_bytes()
    source.write_bytes(b'{"Reviews":')
    assert item(series) == [old_series]
    wait(lambda: failed_json_reads() > failures, timeout=20)
    assert stored(series, author_admin) is not None
    assert item(series) == [old_series]
    source.write_bytes(original_bytes)
    with closing(sqlite3.connect(database)) as connection:
        connection.execute("BEGIN IMMEDIATE")
        save_policy(False)
        assert item(series) == [], "A previously shared Enhanced review leaked after sharing was removed"
        assert item(series, admin)[0]["content"] == old_series["content"]
        activity = {record["item"]["id"] for record in call("GET", BASE + "/activity", viewer)["items"]}
        assert series not in activity
        connection.rollback()
    wait(lambda: (stored(series, author_admin) or (None,) * 4)[3] == 0, timeout=20)
    assert item(series) == [] and item(series, admin)[0]["content"] == old_series["content"]

    allow(["shows"])
    call("GET", BASE + "/items/" + movies[1], viewer, expected=404)
    allow(["movies", "shows"])
    restart()
    assert item(movies[0]) == [] and item(movies[4]) == [] and item(movies[1]) == [native]
    print("Reviews: no schedule, immediate first read, request and mutation triggers, author visibility, library access, invalid snapshots and restart verified.", flush=True)
