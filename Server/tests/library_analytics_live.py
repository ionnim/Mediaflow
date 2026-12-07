"""Validate the scheduled inventory, viewer scope and forecast on the disposable Jellyfin fixture."""
import sqlite3

BASE = "/Mediaflow/v1/statistics"
DAY = 86_400_000


def run(call, admin, viewer, allow, data):
    analytics = BASE + "/admin/library/analytics"
    personal = BASE + "/self/library/coverage"
    call("GET", analytics, viewer, expected=403)
    call("GET", BASE + "/admin/library/coverage", viewer, expected=403)
    call("GET", personal, expected=401)
    call("GET", analytics + "?staleDays=0", admin, expected=400)
    result = call("GET", analytics, admin)
    assert result["status"] == "available" and not result["capped"], result.get("status")
    assert result["totals"]["items"] == 18, result["totals"]
    assert {r["name"]: r["items"] for r in result["libraries"]} == {"movies": 16, "shows": 1, "private": 1}
    assert result["totals"]["knownSizes"] > 0 and result["totals"]["knownBytes"] > 0
    assert sum(r["fileVersions"] for r in result["quality"]) == result["totals"]["fileVersions"]
    assert any(r["sourceVideoCodec"] == "h264" for r in result["quality"])
    assert result["genres"] and all(0 < r["catalogFraction"] <= 1 for r in result["genres"])
    assert len(result["recent"]) == 18 and result["duplicates"] == []
    assert result["stale"]["status"] == "insufficientCoverage"
    assert result["forecast"]["knownCatalogBytes"]["status"] == "insufficientDailySamples"

    def coverage():
        body = call("GET", personal, viewer)
        assert not {"libraries", "days", "quality", "duplicates", "totals"}.intersection(body)
        return {r["kind"]: r for r in body["coverage"]}
    assert coverage()["Movie"]["denominator"] == 16 and coverage()["Series"]["denominator"] == 1
    try:
        allow(["private"])
        assert coverage()["Movie"]["denominator"] == 1 and coverage()["Series"]["denominator"] == 0
        allow(["movies", "shows"], ["fixture-parental"])
        assert coverage()["Movie"]["denominator"] == 15
    finally:
        allow(["movies", "shows"])
    viewer_id = call("GET", "/Users/Me", viewer)["Id"]
    episodes = call("GET", "/Items?Recursive=true&IncludeItemTypes=Episode", viewer)["Items"]
    wanted = episodes[0]["Id"]
    call("POST", f"/Users/{viewer_id}/PlayedItems/{wanted}", viewer)
    assert coverage()["Series"]["completed"] == 1
    server = call("GET", BASE + "/admin/library/coverage", admin)
    counts = {r["kind"]: r for r in server["coverage"]}
    assert counts["Movie"]["denominator"] == 17 and counts["Series"]["completed"] == 1
    assert server["progressSource"] == "jellyfinEnabledProfiles"
    call("DELETE", f"/Users/{viewer_id}/PlayedItems/{wanted}", viewer)
    assert coverage()["Series"]["completed"] == 0

    # Synthetic longitudinal measurements, inserted only in this freshly generated fixture.
    # Teardown restores the real sample and window, including on assertion failure.
    [database] = (data / "data" / "mediaflow").glob("*/mediaflow.db")
    snapshot = result["capturedUtcMs"]
    historical = [snapshot - k * DAY for k in range(1, 8)]
    window = snapshot - 32 * DAY
    with sqlite3.connect(database) as db:
        db.execute("PRAGMA foreign_keys=ON")
        previous = db.execute("SELECT volume,capacity,available FROM mf_catalog_runs WHERE snapshot=?", (snapshot,)).fetchone()
        db.execute("UPDATE mf_catalog_runs SET volume='test',capacity=1000000,available=500000 WHERE snapshot=?", (snapshot,))
        for k, stamp in enumerate(historical, 1):
            db.execute("INSERT INTO mf_snapshots VALUES(?,?,0)", (stamp, stamp + 100))
            db.execute("INSERT INTO mf_catalog_runs VALUES(?,'test',1000000,?)", (stamp, 500000 + 1000 * k))
        # A newly upgraded collector can start less than 15 s before this snapshot.
        # Join the synthetic history to its first checkpoint without inventing a restart gap.
        db.execute("""INSERT INTO mf_collection_windows
            SELECT ?,max(?,coalesce(max(started),0)) FROM mf_collection_windows WHERE started<=?""",
            (window, snapshot - 15000, snapshot))
    try:
        # Query the real controller without a period parameter.
        evidence = call("GET", analytics, admin)
        available = evidence["forecast"]["availableVolumeBytes"]
        assert available["status"] == "available" and available["samples"] == 8
        assert abs(available["slopeBytesPerDay"] + 1000) < .001
        assert available["lowerBytes"] <= 493000 <= available["upperBytes"]
        assert evidence["stale"]["status"] == "available"
        with sqlite3.connect(database) as db:
            db.execute("UPDATE mf_collection_windows SET observed_until=? WHERE started=?", (snapshot - DAY, window))
            db.execute("UPDATE mf_catalog_runs SET volume='different' WHERE snapshot=?", (historical[1],))
        evidence = call("GET", analytics, admin)
        assert evidence["forecast"]["availableVolumeBytes"]["status"] == "insufficientDailySamples"
        assert evidence["stale"]["status"] == "insufficientCoverage"
    finally:
        with sqlite3.connect(database) as db:
            db.execute("PRAGMA foreign_keys=ON")
            db.executemany("DELETE FROM mf_snapshots WHERE id=?", [(i,) for i in historical])
            db.execute("UPDATE mf_catalog_runs SET volume=?,capacity=?,available=? WHERE snapshot=?", (*previous, snapshot))
            db.execute("DELETE FROM mf_collection_windows WHERE started=?", (window,))
    print("Library analytics: 18 items, three libraries, viewer ACL and episode coverage, eight-day projection and gaps passed.", flush=True)
