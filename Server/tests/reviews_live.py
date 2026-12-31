"""Fresh loopback instance only. Called by live.py after configuring synthetic libraries."""
from contextlib import closing
import json
import sqlite3
import statistics
import time
import uuid
from pathlib import Path
from urllib.parse import urlencode

BASE = "/Mediaflow/v1/reviews"


def seed_enhanced(data_dir, movies, series, admin_id, viewer_id):
    """Populate ONLY the fresh instance's Enhanced JSON. First two movies are reserved for ACL/CRUD."""
    root = Path(data_dir) / "plugins" / "configurations" / "Jellyfin.Plugin.JellyfinEnhanced"
    root.mkdir(exist_ok=True, parents=True)
    target = root / "reviews.json"
    if target.exists():
        raise ValueError("Test requires a fresh Enhanced review store.")
    records = {}
    users = [uuid.UUID(x).hex for x in (viewer_id, admin_id)]
    for i in range(2, 2050):
        for author, rating in zip(users, [3.5, 4.5]):
            row = dict(UserId=author, MediaType="movie", TmdbId=str(1000+i), Content="Synthetic review",
                       Rating=rating, CreatedAt="2026-01-03T11:00:00Z", UpdatedAt="2026-01-04T11:00:00Z")
            records[f"{author}:movie:{1000+i}"] = row
    target.write_text(json.dumps({"Reviews": records}))
    # Seed the SAME stale titles into SQLite. Native rows for accessible titles are written
    # later via authenticated PUT; the two stores have the same total at benchmark time.
    db_path, = Path(data_dir).glob("**/mediaflow/*/mediaflow.db")
    schema = Path(__file__).resolve().parents[1] / "Mediaflow" / "Reviews" / "reviews.sql"
    with sqlite3.connect(db_path) as db:
        db.executescript(schema.read_text())
        for i in range(len(movies), 2050):
            item = uuid.UUID(int=0x10000000 + i).hex
            for author, rating in zip(users, [3.5, 4.5]):
                db.execute("""
                    INSERT INTO mf_reviews(item_id,author_id,content,rating,created_at,updated_at,updated_ms,
                        revision,shared,in_feed,source) VALUES (?,?,?,?,'2026-01-03T11:00:00Z',
                        '2026-01-04T11:00:00Z',1767524400000,?,1,1,'mediaflow')""",
                    (item, author, "Synthetic review", rating, uuid.uuid4().hex))


def verify_upgrade(call, admin, viewer, movies, data, restart):
    database, = data.glob("**/mediaflow/*/mediaflow.db")
    item_path = BASE + "/items/" + movies[0]
    capabilities = "/Mediaflow/v1/capabilities"

    def schema():
        with closing(sqlite3.connect(database.as_uri() + "?mode=ro", uri=True)) as db:
            return db.execute("PRAGMA table_info(mf_reviews)").fetchall()

    def tasks():
        return {row["Key"] for row in call("GET", "/ScheduledTasks", admin)
                if row.get("Key", "").lower().startswith("mediaflow")}

    def review():
        row, = call("GET", item_path, admin)["reviews"]
        return row

    features = set(call("GET", capabilities, viewer)["features"])
    assert "reviewSpoilers" not in features
    call("PUT", item_path, viewer, {"rating": 3.5, "content": "Existing review without a spoiler flag"})
    old_review = review()
    before_schema, before_tasks = schema(), tasks()
    assert all(column[1] != "is_spoiler" for column in before_schema)

    batch = movies[2:]
    for item in batch:
        call("PUT", BASE + "/items/" + item, admin, {"rating": 4.5})
        call("PUT", BASE + "/items/" + item, viewer, {"rating": 3.5})
    batch_path = BASE + "/ratings?" + urlencode({"ids": ",".join(batch)})
    restart(upgrade=False)
    old_ratings = call("GET", batch_path, viewer)
    benchmark(call, admin, movies, False, [1, len(batch)], "before spoiler upgrade")

    restart()
    assert set(call("GET", capabilities, viewer)["features"]) >= features | {"reviewSpoilers", "reviewReactions", "reviewFeed"}
    assert tasks() == before_tasks
    migrated_schema = schema()
    assert migrated_schema[:-1] == before_schema
    assert migrated_schema[-1][1:] == ("is_spoiler", "INTEGER", 1, "0", 0)
    assert review() == {**old_review, "isSpoiler": False, "reactions": {"likes": 0, "dislikes": 0, "mine": 0}}
    assert call("GET", batch_path, viewer) == old_ratings
    benchmark(call, admin, movies, False, [1, len(batch)], "after spoiler upgrade")

    body = {"rating": 3.5, "content": "Updated review with a spoiler", "expectedRevision": old_review["revision"]}
    call("PUT", item_path, viewer, {**body, "isSpoiler": True})
    marked = review()
    assert marked["content"] == body["content"] and marked["isSpoiler"] is True
    restart()
    assert review() == marked and schema() == migrated_schema
    call("PUT", item_path, viewer, {**body, "expectedRevision": marked["revision"], "content": ""})
    assert review()["isSpoiler"] is False
    assert call("GET", batch_path, viewer) == old_ratings
    print("Spoiler upgrade: existing reviews, rating batches, scheduled tasks, migration and restart verified.", flush=True)


def verify_social(client, admin, viewer, author, movie, series, episodes, allow):
    call = client.call
    features = set(call("GET", "/Mediaflow/v1/capabilities", viewer)["features"])
    assert features >= {"reviewReactions", "reviewSummary", "reviewFeed", "reviewFinale", "reviewUpdates"}
    who = call("GET", "/Users/Me", author)
    author_id = uuid.UUID(who["Id"]).hex
    title = f"{BASE}/items/{series}"
    film = f"{BASE}/items/{movie}"
    reaction = f"{title}/authors/{author_id}/reaction"
    finale = title + "/last-available?episodeId="
    assert call("GET", finale + episodes[1], viewer) == {"isLastAvailable": False}
    assert call("GET", finale + episodes[2], viewer) == {"isLastAvailable": True}
    call("GET", finale + movie, viewer, expected=404)

    def own(path, token):
        page = call("GET", path + "?includeOwn=true&limit=0", token)
        assert page["reviews"] == [] and page["nextCursor"] is None
        return page["ownReview"]

    def feed(**params):
        return call("GET", BASE + "/activity?" + urlencode(params), viewer)

    def vote(token, revision, value, status=200):
        # A supplied userId must never choose the reacting profile.
        return call("PUT", reaction, token, {"value": value, "userId": author_id, "expectedRevision": revision}, status)

    assert own(title, viewer) is None
    connection, response = client.request("GET", BASE + "/updates?itemId=" + series, viewer,
                                          headers={"Accept": "text/event-stream"})
    try:
        assert response.status == 200 and response.getheader("Content-Type").startswith("text/event-stream")
        assert response.readline() == b"data: ready\n" and response.readline() == b"\n"
        call("PUT", title, author, {"content": "Text only"})
        assert response.readline() == b"data: refresh\n" and response.readline() == b"\n"
    finally:
        response.close()
        connection.close()
    print("Review event stream received the scoped update.", flush=True)
    first = own(title, author)["revision"]
    call("PUT", film, viewer, {"rating": 5})
    call("PUT", title, viewer, {"rating": 0.5, "content": "Another review"})
    preview = call("GET", title + "?includeOwn=true&limit=1", author)
    assert preview["ownReview"]["revision"] == first and len(preview["reviews"]) == 1
    assert preview["reviews"][0]["userId"] != author_id and preview["nextCursor"]
    assert len(feed(mine="true")["items"]) == 2
    assert len(feed(type="movie")["items"]) == 1
    assert not feed(type="movie", withText="true")["items"]
    assert len(feed(type="tv", withText="true", mine="true")["items"]) == 1
    assert len(feed(q=who["Name"].upper())["items"]) == 1
    assert len(feed(q="fixture series")["items"]) == 2
    for query in ("order=bad", "type=episode", "cursor=bad", "delta=true&known=bad", "limit=201"):
        call("GET", f"{BASE}/activity?{query}", viewer, expected=400)
    for order, ratings in [("high", [5, 0.5, None]), ("low", [0.5, 5, None]), ("recent", [0.5, 5, None])]:
        page = feed(order=order, limit=1)
        for rating in ratings:
            row, = page["items"]
            assert row["rating"] == rating
            page = feed(order=order, limit=1, cursor=page["nextCursor"])
        assert not page["items"] and page["nextCursor"] is None

    snapshot = feed(delta="true")
    assert [r["stamp"] for r in snapshot["items"]] == snapshot["order"]
    known = ",".join(snapshot["order"])
    assert feed(delta="true", known=known) == {**snapshot, "items": []}
    vote(author, first, 1, 403)
    vote(viewer, first, 2, 400)
    vote(viewer, first, None, 400)
    for _ in range(2):
        assert vote(viewer, first, 1) == {"likes": 1, "dislikes": 0, "mine": 1}
    assert vote(admin, first, -1) == {"likes": 1, "dislikes": 1, "mine": -1}
    assert own(title, author)["reactions"] == {"likes": 1, "dislikes": 1, "mine": 0}
    changed = feed(delta="true", known=known)
    update, = changed["items"]
    assert update["revision"] == first and update["reactions"] == {"likes": 1, "dislikes": 1, "mine": 1}
    assert len(changed["order"]) == 3 and update["stamp"] not in snapshot["order"]
    assert vote(viewer, first, -1) == {"likes": 0, "dislikes": 2, "mine": -1}
    assert vote(viewer, first, 0) == {"likes": 0, "dislikes": 1, "mine": 0}
    call("PUT", title, author, {"content": "Revised", "expectedRevision": first})
    vote(viewer, first, 1, 409)
    revised = own(title, author)
    assert revised["reactions"]["dislikes"] == 1
    current = feed(delta="true")
    try:
        allow(["movies"])
        vote(viewer, revised["revision"], 1, 404)
        call("GET", finale + episodes[2], viewer, expected=404)
        restricted = feed(delta="true", known=",".join(current["order"]))
        assert not restricted["items"] and len(restricted["order"]) == 1
    finally:
        allow(["movies", "shows"])
    call("DELETE", title + "?expectedRevision=" + revised["revision"], author)
    vote(viewer, revised["revision"], 1, 404)
    call("PUT", title, author, {"content": "New review"})
    assert own(title, author)["reactions"] == {"likes": 0, "dislikes": 0, "mine": 0}
    for path, token in [(title, author), (title, viewer), (film, viewer)]:
        call("DELETE", path + "?expectedRevision=" + own(path, token)["revision"], token)
    assert not feed(delta="true", known=known)["order"]
    print("Reviews: profile isolation, reactions, keyset filters, delta refresh and episode boundaries passed.", flush=True)


def run(call, admin, viewer, movies, series, enhanced=True, other_viewer=None):
    """Measure equivalent results through HTTP, including Jellyfin auth, current ACLs and JSON."""
    admin_id = uuid.UUID(call("GET", "/Users/Me", admin)["Id"]).hex
    viewer_id = uuid.UUID(call("GET", "/Users/Me", viewer)["Id"]).hex
    movie_id, series_id = [uuid.UUID(x).hex for x in (movies[1], series[0])]
    def put(item, token, rating, text, revision=None, expected=200, *, spoiler=None):
        payload = {"rating": rating, "content": text, "expectedRevision": revision}
        if spoiler is not None:
            payload["isSpoiler"] = spoiler
        return call("PUT", f"{BASE}/items/{item}", token, payload, expected)
    def rows(item, token):
        return call("GET", f"{BASE}/items/{item}", token)["reviews"]
    def own(item):
        return next(r for r in rows(item, viewer) if r["userId"] == viewer_id)
    def batch(ids, token):
        return call("GET", BASE + "/ratings?" + urlencode({"ids": ",".join(ids)}), token)["ratings"]

    if other_viewer:
        # Two ordinary profiles, just like a viewer and a newly invited author.
        author = call("GET", "/Users/Me", other_viewer)
        author_id = uuid.UUID(author["Id"]).hex
        policy = {**author["Policy"], "IsHidden": True}
        assert not policy["IsAdministrator"]
        call("POST", f"/Users/{author_id}/Policy", admin, policy, 204)
        put(movie_id, other_viewer, 3, "Viewer to viewer")
        before, = rows(movie_id, viewer)
        assert before["userId"] == author_id and before["rating"] == 3
        put(movie_id, other_viewer, 5, "Edited by author", before["revision"])
        after, = rows(movie_id, viewer)
        assert after["revision"] != before["revision"] and after["rating"] == 5
        assert batch([movie_id], viewer)[movie_id] == {"average": 5, "count": 1, "personal": None}
        assert any(r["revision"] == after["revision"] for r in call("GET", BASE + "/activity", viewer)["items"])
        delete = f"{BASE}/items/{movie_id}/authors/{author_id}?expectedRevision=" + after["revision"]
        call("DELETE", delete, viewer, expected=403)
        call("POST", f"/Users/{author_id}/Policy", admin, {**policy, "IsDisabled": True}, 204)
        assert not rows(movie_id, viewer) and batch([movie_id], viewer)[movie_id] is None
        assert not any(r["userId"] == author_id for r in call("GET", BASE + "/activity", viewer)["items"])
        call("DELETE", delete, admin)
        call("POST", f"/Users/{author_id}/Policy", admin, author["Policy"], 204)
        assert not rows(movie_id, viewer)
        print("Shared native review: two non-admin profiles, hidden login, update, disabled author and moderation passed.")

    put(series_id, viewer, 2.5, "Text A")
    original = own(series_id)
    put(series_id, viewer, 4.5, "Text B", original["revision"])
    put(series_id, viewer, 1, "Stale edit", original["revision"], 409)
    assert "reviewSpoilers" in call("GET", "/Mediaflow/v1/capabilities", viewer)["features"]
    put(movie_id, admin, 4, " ", expected=400, spoiler=True)
    put(movie_id, admin, 4, "Admin review", spoiler=True)
    put(movie_id, viewer, 3.5, "Viewer review")
    assert not own(movie_id)["isSpoiler"]
    assert batch([movie_id, series_id], admin)[movie_id] == {"average": 3.75, "count": 2, "personal": 4}
    # Jellyfin's login screen flag must not hide a published Mediaflow review.
    admin_policy = call("GET", "/Users/Me", admin)["Policy"]
    try:
        call("POST", f"/Users/{admin_id}/Policy", admin, {**admin_policy, "IsHidden": True}, 204)
        spoiler = next(r for r in rows(movie_id, viewer) if r["userId"] == admin_id)
        assert spoiler["isSpoiler"] and spoiler["content"] == "Admin review"
        activity = call("GET", BASE + "/activity", viewer)["items"]
        assert any(r["item"]["id"] == movie_id and r["userId"] == admin_id and r["isSpoiler"]
                   and r["revision"] == spoiler["revision"] for r in activity)
        put(movie_id, admin, 4, "Edited by an older client", spoiler["revision"])
        spoiler = next(r for r in rows(movie_id, viewer) if r["userId"] == admin_id)
        assert spoiler["isSpoiler"]
        put(movie_id, admin, 4, "Marked as regular", spoiler["revision"], spoiler=False)
        assert not next(r for r in rows(movie_id, viewer) if r["userId"] == admin_id)["isSpoiler"]
        for hidden in [True, False]:
            call("POST", f"/Users/{admin_id}/Policy", admin, {**admin_policy, "IsHidden": hidden}, 204)
            assert len(rows(movie_id, viewer)) == 2
            assert batch([movie_id], viewer)[movie_id] == {"average": 3.75, "count": 2, "personal": 3.5}
            authors = {r["userId"] for r in call("GET", BASE + "/activity", viewer)["items"] if r["item"]["id"] == movie_id}
            assert {admin_id, viewer_id} == authors
            assert len(rows(movie_id, admin)) == 2
    finally:
        call("POST", f"/Users/{admin_id}/Policy", admin, admin_policy, 204)
    personal = call("GET", BASE + "/personal?limit=1", viewer)
    assert len(personal["items"]) == 1 and personal["nextCursor"]
    second = call("GET", BASE + "/personal?" + urlencode({"cursor": personal["nextCursor"]}), viewer)
    mine = personal["items"] + second["items"]
    assert {movie_id, series_id}.issubset({r["id"] for r in mine})
    assert {movie_id, series_id}.issubset({r["item"]["id"] for r in call("GET", BASE + "/activity", viewer)["items"]})
    call("DELETE", f"{BASE}/items/{series_id}/authors/{viewer_id}?expectedRevision=" + original["revision"], viewer, expected=403)
    call("DELETE", f"{BASE}/items/{series_id}?expectedRevision=" + original["revision"], viewer, expected=409)
    call("DELETE", f"{BASE}/items/{series_id}?expectedRevision=" + own(series_id)["revision"], viewer)
    assert batch([series_id], viewer)[series_id] is None
    moderate = f"{BASE}/items/{movie_id}/authors/{viewer_id}?expectedRevision="
    call("DELETE", moderate + own(movie_id)["revision"], viewer, expected=403)
    call("DELETE", moderate + original["revision"], admin, expected=409)
    call("DELETE", moderate + own(movie_id)["revision"], admin)
    assert not any(r["item"]["id"] == movie_id and r["userId"] == viewer_id
                   for r in call("GET", BASE + "/activity", viewer)["items"])
    assert batch([movie_id], admin)[movie_id] == {"average": 4, "count": 1, "personal": 4}
    admin_row = rows(movie_id, admin)[0]
    assert admin_row["userId"] == admin_id
    call("DELETE", f"{BASE}/items/{movie_id}?expectedRevision=" + admin_row["revision"], admin)

    ids = [uuid.UUID(x).hex for x in movies[2:]]
    if not ids: return
    for item in ids:
        put(item, viewer, 3.5, "Synthetic review")
        put(item, admin, 4.5, "Synthetic review")
    benchmark(call, admin, movies, enhanced, [1, len(ids)], "after writes")


def benchmark(call, admin, movies, enhanced, sizes, condition, only=None):
    ids = [uuid.UUID(x).hex for x in movies[2:]]
    timings = {}
    for size in sizes:
        requested = ids[:size]
        paths = {"Mediaflow": BASE + "/ratings?" + urlencode({"ids": ",".join(requested)})}
        if enhanced:
            keys = ",".join(f"movie:{1002+i}" for i in range(size))
            paths["Enhanced"] = "/JellyfinEnhanced/reviews/ratings?" + urlencode({"keys": keys})
        for backend, path in paths.items():
            if only and backend != only:
                continue
            elapsed = []
            for _ in range(21):
                start = time.perf_counter_ns()
                ratings = call("GET", path, admin)["ratings"]
                elapsed.append((time.perf_counter_ns() - start) / 1e6)
                assert len(ratings) == size and all(v["average"] == 4 and v["count"] == 2 for v in ratings.values())
            timings[f"{backend}/{size}"] = dict(firstMs=round(elapsed[0], 2),
                warmMedianMs=round(statistics.median(elapsed[1:]), 2), warmP95Ms=round(sorted(elapsed[1:])[18], 2))
    print("Review HTTP milliseconds (" + condition + ") " + json.dumps(timings), flush=True)
