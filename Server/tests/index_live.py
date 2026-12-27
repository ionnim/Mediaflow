"""Run only with the temporary localhost Jellyfin fixture that owns these movies."""
import base64
import math
import json
from pathlib import Path
from xml.sax.saxutils import escape
import os
import struct
import time


CONTROLS = json.loads(Path(__file__).with_name("index_moods.json").read_text())


def nfo(index):
    row = CONTROLS[index]
    return "".join("<genre>" + escape(g) + "</genre>" for g in row["genres"]) + "<plot>" + escape(row["overview"]) + "</plot>"


def run(call, admin, viewer, movies):
    prefix = "/Mediaflow/v1/index"
    known = {value.replace("-", "").lower() for value in movies}
    call("GET", prefix, expected=401)

    def poll():
        end = time.monotonic() + 120
        while time.monotonic() < end:
            page = call("GET", prefix + "?limit=128", viewer)
            rows = {r["item"]["Id"]: r for r in page["rows"]}
            if known == rows.keys() and all(rows[k]["item"].get("ProviderIds", {}).get("Tmdb")
                                             for k in known) and (not os.getenv("MEDIAFLOW_HARRIER_WORKER")
                                         or all(rows[k].get("vector") for k in known)
                                         and not call("GET", prefix + "/status", admin)["pending"]):
                return page, rows
            time.sleep(0.25)
        raise AssertionError("Synthetic library failed to converge")

    page, rows = poll()
    call("GET", prefix + "/status", viewer, expected=403)
    status = call("GET", prefix + "/status", admin)
    assert status["movies"] >= len(known) and status["movies"] == status["encoded"] + status["pending"] + status["overContext"]
    assert page["schema"] == 1 and page["dimensions"] == 1024
    expected = next(m for m in json.loads((Path(__file__).parents[1] / "Mediaflow/Models/catalog.json").read_text()) if m["id"] == "harrier")
    assert page["sha256"] == expected["sha256"]
    assert status["model"] == expected["name"] and status["format"] == expected["format"]
    assert status["dimensions"] == page["dimensions"]
    assert page["moodSchema"] == 2 and page["model"] == "harrier"
    for row in rows.values():
        assert row["item"]["Type"] == "Movie" and "UserData" in row["item"]
        assert len(row["moods"]) <= 2 and row["moodSource"] == "metadata-en-ru-es-v1"
        if row.get("vector"):
            values = struct.unpack("<1024f", base64.b64decode(row["vector"], validate=True))
            assert math.isclose(sum(v*v for v in values), 1.0, abs_tol=.005)

    hits = total = tp = fp = fn = 0
    for row in rows.values():
        idx = int(row["item"]["ProviderIds"]["Tmdb"]) - 1000
        expected, actual = set(CONTROLS[idx]["expected"]), set(row["moods"])
        hits += expected == actual
        total += 1
        tp += len(expected & actual)
        fp += len(actual - expected)
        fn += len(expected - actual)
    assert total == len(known) and hits >= 14 and fp <= 2
    print(f"Mood controls: {hits}/{total} exact, TP={tp}, FP={fp}, FN={fn}", flush=True)

    first = call("GET", prefix + "?limit=1&vectors=false", viewer)
    assert len(first["rows"]) == 1 and first["rows"][0].get("vector") is None
    item = first["rows"][0]["item"]["Id"]
    assert item == first["next"]
    second = call("GET", prefix + "?limit=1&after=" + item + "&revision=" + first["revision"], viewer)
    assert not second["rows"] or second["rows"][0]["item"]["Id"] > item

    route = f"{prefix}/{item}/moods"
    call("PUT", route, viewer, ["tense"], expected=403)
    call("PUT", route, admin, ["unsupported"], expected=400)
    call("PUT", route, admin, ["tense"], expected=204)
    call("GET", prefix + "?limit=1&after=" + item + "&revision=" + first["revision"], viewer, expected=409)
    changed = call("GET", prefix + "?limit=1", viewer)
    assert changed["rows"][0]["moods"] == ["tense"] and changed["rows"][0]["moodSource"] == "administrator"
    call("PUT", route, admin, ["tense"], expected=204)
    assert changed["revision"] == call("GET", prefix + "?limit=1", viewer)["revision"]
    call("DELETE", route, admin, expected=204)
    assert call("GET", prefix + "?limit=1", viewer)["rows"][0]["moodSource"] == "metadata-en-ru-es-v1"


def incremental(root, call, admin, viewer):
    """Only alter the disposable Jellyfin library, never call a plugin rebuild endpoint."""
    route = "/Mediaflow/v1/index"
    enabled = bool(os.getenv("MEDIAFLOW_HARRIER_WORKER"))
    assert ("indexQuery" in call("GET", "/Mediaflow/v1/capabilities", viewer)["features"]) == enabled
    status = call("GET", route + "/status", admin)
    assert status["worker"] in (("ready", "encoding") if enabled else ("missingWorker",))
    request = {"text": "весёлый боевик о двух друзьях"}
    call("POST", route + "/query", None, request, expected=401)
    for bad in ("", "a" * 513, "one\ntwo"):
        call("POST", route + "/query", viewer, {"text": bad}, expected=400)
    reply = call("POST", route + "/query", viewer, request, expected=200 if enabled else 503)
    before = call("GET", route, viewer)
    if enabled:
        assert reply["sha256"] == before["sha256"]
        values = struct.unpack("<1024f", base64.b64decode(reply["vector"], validate=True))
        assert math.isclose(sum(v*v for v in values), 1.0, abs_tol=.005)
    old = {row["item"]["Id"]: row.get("vector") for row in before["rows"]}
    folder = root / "movies" / "New Fixture (2026)"
    folder.mkdir()
    video = folder / "New Fixture (2026).mp4"
    info = video.with_suffix(".nfo")
    os.link(root / "pattern.mp4", video)
    info.write_text("<movie><title>New Fixture</title><plot>Погоня за сокровищами.</plot>"
                    '<genre>Adventure</genre><uniqueid type="Tmdb" default="true">97001</uniqueid></movie>', encoding="utf-8")
    for adding in (True, False):
        if not adding:
            video.unlink()
            info.unlink()
        start = time.monotonic()
        call("POST", "/Library/Refresh", admin, expected=204)
        while time.monotonic() - start < 90:
            page = call("GET", route, viewer)
            rows = {r["item"]["Id"]: r for r in page["rows"]}
            added = rows.keys() - old.keys()
            if adding and len(added) == 1:
                row = rows[next(iter(added))]
                if row["item"].get("ProviderIds", {}).get("Tmdb") == "97001" and (not enabled or row.get("vector")):
                    assert page["revision"] != before["revision"]
                    break
            elif not adding and old.keys() == rows.keys():
                break
            time.sleep(.1)
        else:
            raise AssertionError("Library change not reflected in viewer index")
        assert all(rows[key].get("vector") == vector for key, vector in old.items())
        print(f"Library refresh to visible {'addition' if adding else 'removal'} (Harrier={enabled}): "
              f"{time.monotonic()-start:.2f}s, {len(old)} previous vectors unchanged.", flush=True)
        if adding and enabled:
            target = next(iter(added))
            previous = rows[target]["vector"]
            movie = call("GET", f"/Items/{target}", admin)
            movie["Overview"] = "Два пилота спасают пассажиров самолёта в горах."
            start = time.monotonic()
            call("POST", f"/Items/{target}", admin, movie, 204)
            while time.monotonic() - start < 60:
                updated = {r["item"]["Id"]: r for r in call("GET", route, viewer)["rows"]}
                entry = updated[target]
                if entry["item"].get("Overview") == movie["Overview"] and entry.get("vector"):
                    assert entry["vector"] != previous
                    assert all(updated[key].get("vector") == vector for key, vector in old.items())
                    print(f"Edited overview to updated vector: {time.monotonic()-start:.2f}s.", flush=True)
                    break
                time.sleep(.1)
            else:
                raise AssertionError("The edited film was not reindexed")


def interrupt_fixture(data, movies):
    """Simulate the worker losing its process between committed batches in this stopped test server."""
    import sqlite3
    import subprocess
    import sys

    [database] = (data / "data" / "mediaflow").glob("*/mediaflow.db")
    assert data.parent.name.startswith("mediaflow-live-")
    with sqlite3.connect(database) as db:
        count = db.execute("UPDATE idx_movie SET vector=NULL WHERE id=?", [movies[0]]).rowcount
        assert count == 1
    # Crash a writer after changing a title but before publishing its new generation.
    subprocess.run([sys.executable, "-c", """
import os, sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("UPDATE idx_movie SET item='invalid-incomplete-row' WHERE id=?", (sys.argv[2],))
os._exit(9)
""", str(database), movies[0]], check=False)
    with sqlite3.connect(database) as db:
        title, blob = db.execute("SELECT item,vector FROM idx_movie WHERE id=?", [movies[0]]).fetchone()
        assert json.loads(title)["Id"] == movies[0] and blob is None


def recover_and_remove(root, call, admin, viewer, movies):
    """Only touches generated fixture 00 after every consumer of its history/ratings has finished."""
    import sqlite3

    assert root.name.startswith("mediaflow-live-")
    target = movies[0]
    [database] = (root / "data" / "data" / "mediaflow").glob("*/mediaflow.db")

    def index():
        page = call("GET", "/Mediaflow/v1/index?limit=128", viewer)
        return {r["item"]["Id"]: r for r in page["rows"]}
    def wait(check):
        deadline = time.monotonic() + 120
        while time.monotonic() < deadline:
            if check():
                return
            time.sleep(.25)
        raise AssertionError("Fixture index did not converge")

    wait(lambda: target in index())
    if os.getenv("MEDIAFLOW_HARRIER_WORKER"):
        wait(lambda: index()[target].get("vector"))
    path = root / "movies" / "Fixture 00 (2020)"
    for name in ("Fixture 00 (2020).mp4", "Fixture 00 (2020).nfo"):
        (path / name).unlink()
    call("POST", "/Library/Refresh", admin, expected=204)
    wait(lambda: target not in index())
    def removed():
        with sqlite3.connect(database) as db:
            return not db.execute("SELECT 1 FROM idx_movie WHERE id=?", [target]).fetchone()
    wait(removed)
    print("Index recovery, actual movie removal and vector eviction passed.", flush=True)
