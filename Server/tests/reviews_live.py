"""Fresh loopback instance only. Called by live.py after configuring synthetic libraries."""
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


def run(call, admin, viewer, movies, series, enhanced=True):
    """Measure equivalent results through HTTP, including Jellyfin auth, current ACLs and JSON."""
    admin_id = uuid.UUID(call("GET", "/Users/Me", admin)["Id"]).hex
    viewer_id = uuid.UUID(call("GET", "/Users/Me", viewer)["Id"]).hex
    movie_id, series_id = [uuid.UUID(x).hex for x in (movies[1], series[0])]
    def put(item, token, rating, text, revision=None, expected=200):
        return call("PUT", f"{BASE}/items/{item}", token,
                    {"rating": rating, "content": text, "expectedRevision": revision}, expected)
    def rows(item, token):
        return call("GET", f"{BASE}/items/{item}", token)["reviews"]
    def own(item):
        return next(r for r in rows(item, viewer) if r["userId"] == viewer_id)
    def batch(ids, token):
        return call("GET", BASE + "/ratings?" + urlencode({"ids": ",".join(ids)}), token)["ratings"]

    put(series_id, viewer, 2.5, "Text A")
    original = own(series_id)
    put(series_id, viewer, 4.5, "Text B", original["revision"])
    put(series_id, viewer, 1, "Stale edit", original["revision"], 409)
    put(movie_id, admin, 4, "Admin review")
    put(movie_id, viewer, 3.5, "Viewer review")
    assert batch([movie_id, series_id], admin)[movie_id] == {"average": 3.75, "count": 2, "personal": 4}
    # Author privacy must affect text, aggregate and feed together. Restore directory policy.
    admin_policy = call("GET", "/Users/Me", admin)["Policy"]
    try:
        for hidden, count in [(True, 1), (False, 2)]:
            call("POST", f"/Users/{admin_id}/Policy", admin, {**admin_policy, "IsHidden": hidden}, 204)
            assert len(rows(movie_id, viewer)) == count
            assert batch([movie_id], viewer)[movie_id]["count"] == count
            authors = {r["userId"] for r in call("GET", BASE + "/activity", viewer)["items"] if r["item"]["id"] == movie_id}
            assert (admin_id in authors) == (not hidden)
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
    call("DELETE", f"{BASE}/items/{movie_id}?expectedRevision=" + own(movie_id)["revision"], viewer)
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
