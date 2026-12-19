"""Exercise Jellyfin's playback reporter with real session tokens on the isolated fixture."""
import time
import uuid


def run(call, admin, viewer, movies, request=None):
    prefix = "/Mediaflow/v1/statistics"
    item = movies[0].replace("-", "").lower()

    def field(row, name):
        return next(v for k, v in row.items() if k.lower() == name.lower())

    def wait_row(token, mode, wanted):
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            rows = call("GET", f"{prefix}/{mode}", token)["rows"]
            if any(wanted(r) for r in rows):
                return next(r for r in rows if wanted(r))
            time.sleep(0.1)
        raise AssertionError(f"Missing observation in {mode}")

    call("GET", prefix + "/admin/history", viewer, expected=403)
    call("GET", prefix + "/self/history", expected=401)
    for token in [viewer, admin]:
        actor = field(call("GET", "/Users/Me", token), "id").replace("-", "").lower()
        body = {"ItemId": item, "MediaSourceId": item, "PlaySessionId": uuid.uuid4().hex,
                "PlayMethod": "DirectPlay", "CanSeek": True, "PositionTicks": 0}
        call("POST", "/Sessions/Playing", token, body, expected=204)
        live = wait_row(admin, "admin/live", lambda r: r["userId"] == actor and r["itemId"] == item)
        if "title" in live:
            assert live["title"] and live["userName"] and "transport" not in live
        for pos, paused in [(0.2, True), (7.0, False)]:
            time.sleep(0.15)
            body.update(PositionTicks=int(pos * 10000000), IsPaused=paused)
            call("POST", "/Sessions/Playing/Progress", token, body, expected=204)
        time.sleep(0.15)
        call("POST", "/Sessions/Playing/Stopped", token,
             {"ItemId": item, "MediaSourceId": item, "PlaySessionId": body["PlaySessionId"],
              "PositionTicks": 72000000}, expected=204)
        row = wait_row(token, "self/history", lambda r: r["sessionId"] == live["sessionId"] and r["state"] == "stopped")
        assert 0 < row["activeMs"] < row["lastObservedUtcMs"] - row["startedUtcMs"]
        assert row["source"] == "jellyfin.start"
        assert all(r["userId"] == actor for r in call("GET", prefix + "/self/history", token)["rows"])
    board = call("GET", prefix + "/self/leaderboard", viewer)["rows"]
    assert sum(r.get("isYou", False) for r in board) == 1
    assert any(set(r) == {"rank", "hours"} for r in board)
    assert all(set(r) <= {"rank", "hours", "isYou"} for r in board)
    totals = call("GET", prefix + "/admin/summary", admin)
    assert totals["concurrency"]["peakConcurrentStreams"] >= 1
    assert totals["stream"]["measuredBytes"] is None

    tasks = call("GET", "/ScheduledTasks", admin)
    task = next(t for t in tasks if t.get("Key") == "MediaflowInventoryV1")
    call("POST", "/ScheduledTasks/Running/" + task["Id"], admin, expected=204)
    snapshot = wait_row(admin, "admin/library", lambda r: r["items"] >= len(movies))
    assert snapshot["fileVersions"] >= len(movies)

    if request:
        connection, result = request("GET", "/Items/" + item + "/Download", admin, headers={"Range": "bytes=0-31"})
        try:
            assert result.status == 206 and len(result.read()) == 32
        finally:
            connection.close()
        entry = wait_row(admin, "admin/downloads", lambda r: r["itemId"] == item)
        assert entry["stage"] == "request" and entry["transferredBytes"] is None and entry["confirmedCompleted"] is None
