"""Upgrade a disposable Jellyfin with historical reviews and Tracearr traffic."""

import csv
import json
from pathlib import Path
import sys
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

    def store_review(item_id, rating, content, revision=None):
        call("PUT", BASE + "/items/" + item_id, viewer,
             {"rating": rating, "content": content, "expectedRevision": revision})

    def delete_review(item_id):
        review, = item(item_id)
        call("DELETE", BASE + "/items/" + item_id + "?expectedRevision=" + review["revision"], viewer)

    def run_sync(expect="Completed"):
        tasks = "/ScheduledTasks"
        task = lambda: next(t for t in call("GET", tasks, admin) if t.get("Key") == "MediaflowEnhancedReviewsV1")
        def idle():
            value = task()
            return value if value["State"] == "Idle" else None
        ready = wait(idle, timeout=15)
        assert {t["Type"] for t in ready["Triggers"]} >= {"IntervalTrigger", "StartupTrigger"}
        previous = (ready.get("LastExecutionResult") or {}).get("EndTimeUtc")
        call("POST", f"{tasks}/Running/{ready['Id']}", viewer, expected=403)
        call("POST", f"{tasks}/Running/{ready['Id']}", admin, expected=204)

        def ended():
            finished = task()
            result = finished.get("LastExecutionResult") or {}
            return result.get("Status") if finished["State"] == "Idle" and result.get("EndTimeUtc") != previous else None

        assert wait(ended, timeout=15) == expect

    def set_source(kind, tmdb, title, rating):
        if enhanced:
            call("POST", f"/JellyfinEnhanced/reviews/{kind}/{tmdb}", viewer, {"content": title, "rating": rating})
        else:
            content = json.loads(source.read_text())
            key, record = row(author_viewer, kind, tmdb, title, rating)
            content["Reviews"][key] = record
            source.write_text(json.dumps(content))

    save_policy(True, hide_hidden=False)
    old = dict([row(author_viewer, "movie", "1000", "", 3.5),
                row(author_admin, "tv", "2000", "  Старый отзыв\n  ", None),
                row(author_viewer, "movie", "1004", "Deleted locally before upgrading", 4)])
    if upgrading:
        # Existing rows were imported by the old offline tool. Moderation must survive the upgrade.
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
    source.write_text(json.dumps({"Reviews": {**old, **dict([never_imported, missing])}}))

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

    restart(offline)
    wait(lambda: item(movies[2]), timeout=20)  # Startup trigger, without an administrative request.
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
    # A Mediaflow-native review by the same author still follows the Mediaflow rule.
    call("POST", f"/Users/{author_admin}/Policy", admin, {**admin_policy, "IsHidden": True}, 204)
    call("PUT", BASE + "/items/" + movies[3], admin,
         {"rating": 5, "content": "Native review by hidden author", "expectedRevision": None})
    scope = BASE + "/ratings?" + urlencode({"ids": ",".join([movies[2], movies[3]])})
    def author_visibility(show_enhanced):
        assert bool(item(movies[2])) == show_enhanced and item(movies[3]) == []
        scores = call("GET", scope, viewer)["ratings"]
        assert scores[movies[2]] == ({"count": 1, "average": 4, "personal": None} if show_enhanced else None)
        assert scores[movies[3]] is None
        activity = {record["item"]["id"] for record in call("GET", BASE + "/activity", viewer)["items"]}
        assert (movies[2] in activity) == show_enhanced and movies[3] not in activity

    if enhanced:
        assert len(call("GET", "/JellyfinEnhanced/reviews/movie/1002", viewer)["reviews"]) == 1
    author_visibility(True)
    allow(["shows"])
    call("GET", BASE + "/items/" + movies[2], viewer, expected=404)
    assert movies[2] not in call("GET", scope, viewer)["ratings"]
    allow(["movies", "shows"])
    save_policy(True)
    run_sync()
    author_visibility(False)
    call("POST", f"/Users/{author_admin}/Policy", admin, {**admin_policy, "IsHidden": False}, 204)

    # Import new Enhanced data, acknowledge upstream edits, and preserve writes made in Mediaflow.
    store_review(movies[1], 5, "Created in Mediaflow")
    set_source("movie", "1001", "Conflicting Enhanced review", 1)
    set_source("movie", "1000", "Edited in Enhanced", 4.5)
    set_source("tv", "2000", "New review from Enhanced", 4)
    run_sync()
    imported, = item(movies[0])
    assert imported["rating"] == 4.5 and imported["content"] == "Edited in Enhanced" and imported["createdAt"] == STAMP
    native, = item(movies[1])
    assert native["source"] == "mediaflow" and native["rating"] == 5
    batch = call("GET", BASE + "/ratings?" + urlencode({"ids": ",".join([movies[0], movies[1], series])}), viewer)["ratings"]
    assert batch[series] == {"count": 1, "average": 4, "personal": 4}
    assert {movies[0], movies[1], series} <= {record["item"]["id"] for record in call("GET", BASE + "/activity", viewer)["items"]}
    assert {movies[0], movies[1], series} <= {record["id"] for record in call("GET", BASE + "/personal", viewer)["items"]}
    run_sync()
    assert item(movies[0]) == [imported]

    store_review(movies[0], 5, "My edit in Mediaflow", imported["revision"])
    set_source("movie", "1000", "Later Enhanced edit", 2.5)
    run_sync()
    assert item(movies[0])[0]["content"] == "My edit in Mediaflow"
    delete_review(movies[0])

    if enhanced:
        call("DELETE", "/JellyfinEnhanced/reviews/tv/2000", viewer)
    else:
        edited = json.loads(source.read_text())
        del edited["Reviews"][f"{author_viewer}:tv:2000"]
        source.write_text(json.dumps(edited))
    run_sync()
    assert item(movies[0]) == [] and item(series) == [old_series]
    original_bytes = source.read_bytes()
    source.write_bytes(b'{"Reviews":')
    run_sync("Failed")
    assert item(series) == [old_series]
    source.write_bytes(original_bytes)
    save_policy(False)
    run_sync()
    assert item(series) == [] and item(series, admin)[0]["content"] == old_series["content"]

    allow(["shows"])
    call("GET", BASE + "/items/" + movies[1], viewer, expected=404)
    allow(["movies", "shows"])
    restart()
    run_sync()
    assert item(movies[0]) == [] and item(movies[4]) == [] and item(movies[1]) == [native]
    print("Reviews: startup backfill, Enhanced create/edit/delete, native writes, author visibility, library access, invalid snapshots and restart verified.", flush=True)
