"""Verify the paged Mediaflow history API inside live.py's disposable Jellyfin."""

import datetime as dt
import json
import sqlite3
import time
import uuid
from urllib.parse import urlencode

PREFIX = "/Mediaflow/v1/statistics"
TICKS = 10_000_000


def since(timestamp):
    """Expect an explicitly zoned timestamp, without rounding away test precision."""
    # Jellyfin can omit trailing zeroes in fractional seconds. Python 3.9's
    # fromisoformat only accepts three or six digits, while %f accepts 1–6.
    format_string = "%Y-%m-%dT%H:%M:%S" + (".%f" if "." in timestamp else "") + "%z"
    parsed = dt.datetime.strptime(timestamp, format_string)
    assert parsed.utcoffset() == dt.timedelta(0), "Expected UTC statistics timestamp"
    return parsed


def poll(check, description, timeout=10):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if result := check():
            return result
        time.sleep(0.15)
    raise AssertionError(f"Timed out: {description}")


class FixturePlayback:
    """Act as a distinct Jellyfin client using its actual playback reporting routes."""

    def __init__(self, client, token, item):
        self.client = client
        self.token = token
        self.item = item
        self.key = uuid.uuid4().hex

    def report(self, position, state="", paused=False):
        suffix = "/" + state if state else ""
        report = {"ItemId": self.item, "MediaSourceId": self.item, "PlaySessionId": self.key,
                  "PositionTicks": round(position * 1000) * (TICKS // 1000)}
        if state != "Stopped":
            report.update(PlayMethod="DirectPlay", CanSeek=True, IsPaused=paused)
        self.client.call("POST", "/Sessions/Playing" + suffix, self.token, report, expected=204)
        return report["PositionTicks"]

    def fetch_media(self):
        query = urlencode({"static": "true", "mediaSourceId": self.item, "playSessionId": self.key})
        connection, response = self.client.request(
            "GET", f"/Videos/{self.item}/stream.mp4?{query}", self.token, headers={"Range": "bytes=0-31"}
        )
        try:
            assert response.status == 206 and len(response.read(33)) == 32, "Fixture media range failed"
        finally:
            connection.close()


def run(client, admin, viewer, viewer_on_second_device, other_viewer, movies, server_id, restart, data):
    call = client.call
    item = movies[0]
    admin_route = PREFIX + "/admin/history/page"
    self_route = PREFIX + "/self/history/page"
    caps_route = PREFIX + "/capabilities"

    def history(token, *, own=False, **query):
        route = self_route if own else admin_route
        return call("GET", route + ("?" + urlencode(query) if query else ""), token)

    def row(token, *, own=False, row_id=None, excluded=(), ready=lambda _: True, timeout=10):
        return poll(lambda: next((r for r in history(token, own=own)["rows"]
                                 if (row_id is None or r["id"] == row_id) and r["id"] not in excluded
                                 and ready(r)), None), "history row", timeout)

    def advance(playback, token, session_id, origin, position, target):
        # A player sends repeated reports. CPU or network scheduling can legitimately
        # turn a single report into an unknown interval under the 1x continuity rule.
        for _ in range(8):
            time.sleep(2.1)
            ticks = playback.report(position + time.monotonic() - origin, "Progress")
            observed = row(token, own=True, row_id=session_id, ready=lambda r: r["positionTicks"] == ticks)
            if observed["activeSeconds"] >= target:
                return ticks, observed
        raise AssertionError("Repeated real-time reports did not produce confirmed activity")

    def identity(token):
        user = call("GET", "/Users/Me", token)
        return user["Id"], user["Policy"]

    def key(value):
        return uuid.UUID(value).hex

    user_a, policy_a = identity(viewer)
    assert identity(viewer_on_second_device)[0] == user_a and not policy_a["IsAdministrator"]
    user_b, policy_b = identity(other_viewer)
    assert user_b != user_a and not policy_b["IsAdministrator"]
    for route in (caps_route, admin_route, self_route):
        call("GET", route, expected=401)
    for token in (viewer, viewer_on_second_device, other_viewer):
        call("GET", admin_route, token, expected=403)
    # This key is destroyed with the disposable server directory; it never goes in a path.
    key_name = "Mediaflow Statistics QA"
    call("POST", "/Auth/Keys?" + urlencode({"app": key_name}), admin, expected=204)
    keys = call("GET", "/Auth/Keys", admin)["Items"]
    api_key = next(entry["AccessToken"] for entry in keys if entry["AppName"] == key_name)
    call("GET", "/Auth/Keys", api_key)
    for route in (caps_route, admin_route, self_route):
        connection, response = client.request("GET", route, api_key)
        try:
            assert response.status in (401, 403), "A server API key must be refused by history endpoints"
        finally:
            connection.close()

    status = call("GET", caps_route, viewer)
    assert status["apiVersion"] == 1 and key(status["serverId"]) == key(server_id)
    initial = status["coverage"]
    assert since(initial["collectionStartedAt"]) <= since(initial["asOf"])
    if retained_since := initial.get("retainedSince"):
        assert since(retained_since) <= since(initial["collectionStartedAt"]), "Fresh data starts at collection"
    assert initial.get("earliestRecordedAt") is None and initial.get("latestRecordedAt") is None
    empty = history(viewer, own=True)
    assert empty["rows"] == [] and empty["activeSeconds"] == empty["totalSessions"] == 0

    # Independent connections on the same viewer, reporting overlapping real time.
    first = FixturePlayback(client, viewer, item)
    first.fetch_media()
    first.report(0)
    first_id = row(viewer, own=True)["id"]
    second = FixturePlayback(client, viewer_on_second_device, item)
    second.fetch_media()
    second.report(0)
    second_id = row(viewer, own=True, excluded=(first_id,))["id"]
    # Warm both reporters before starting their clocks. The first request may include JIT
    # and media probing, which a real player would spend preparing the clip.
    first_origin = time.monotonic()
    first.report(0, "Progress")
    second_origin = time.monotonic()
    second.report(0, "Progress")
    # Keep both devices reporting together, including enough overlapping observations to
    # test aggregation independently of a single late HTTP request.
    for _ in range(8):
        time.sleep(2.1)
        first.report(time.monotonic() - first_origin, "Progress")
        second.report(time.monotonic() - second_origin, "Progress")
        if (row(viewer, own=True, row_id=first_id)["activeSeconds"] >= 3
                and row(viewer, own=True, row_id=second_id)["activeSeconds"] >= 3):
            break
    time.sleep(1.1)
    held_position = time.monotonic() - first_origin
    held_ticks = first.report(held_position, "Progress", paused=True)
    second.report(time.monotonic() - second_origin, "Progress")
    paused = row(viewer, own=True, row_id=first_id, ready=lambda r: r["positionTicks"] == held_ticks)
    assert paused["activeSeconds"] >= 3, "The interval immediately before pausing must count"
    time.sleep(2.4)
    second_stop = second.report(time.monotonic() - second_origin, "Stopped")
    row(viewer, own=True, row_id=second_id, ready=lambda r: r.get("endedAt") and
        r.get("positionTicks") == second_stop)
    assert row(viewer, own=True, row_id=first_id)["activeSeconds"] == paused["activeSeconds"]

    # An unpaused backwards seek changes the position; the skipped duration must not be added.
    first.report(6, "Progress", paused=True)
    resumed_at = time.monotonic()
    first.report(6, "Progress")
    _, before_seek = advance(first, viewer, first_id, resumed_at, 6, paused["activeSeconds"] + 1)
    assert before_seek["activeSeconds"] > paused["activeSeconds"], "Confirmed resume must add time"
    seek_at = time.monotonic()
    seek_ticks = first.report(2, "Progress")
    after_seek = row(viewer, own=True, row_id=first_id, ready=lambda r: r["positionTicks"] == seek_ticks)
    assert after_seek["activeSeconds"] == before_seek["activeSeconds"]
    advance(first, viewer, first_id, seek_at, 2, after_seek["activeSeconds"] + 2)
    first_stop = first.report(2 + time.monotonic() - seek_at, "Stopped")
    finished = row(viewer, own=True, row_id=first_id, ready=lambda r: r.get("endedAt") and
                   r.get("positionTicks") == first_stop)
    assert finished["activeSeconds"] >= after_seek["activeSeconds"] + 2
    assert key(finished["itemId"]) == key(item), "Finished row refers to a different item"
    assert finished["runtimeTicks"] and finished["runtimeTicks"] > first_stop, "Missing or invalid fixture runtime"
    assert finished["playMethod"] == "DirectPlay", "Finished row lost its observed Direct Play mode"
    assert finished["title"].startswith("Fixture"), "Finished row lost its catalog title"
    watched = history(viewer, own=True)
    assert {r["id"] for r in watched["rows"]} == {first_id, second_id}
    individual_seconds = [r["activeSeconds"] for r in watched["rows"]]
    assert max(individual_seconds) <= watched["activeSeconds"] < sum(individual_seconds)
    assert watched["totalSessions"] == 2

    resume = FixturePlayback(client, viewer, item)
    resume_position = first_stop / TICKS
    abandoned_at = time.monotonic()
    resume.report(resume_position)
    resume_id = row(viewer, own=True, excluded=(first_id, second_id))["id"]
    last_observed, open_row = advance(resume, viewer, resume_id, abandoned_at, resume_position, 2)
    assert open_row["activeSeconds"] >= 2 and open_row.get("endedAt") is None

    # A different profile contributes another duration, but receives only its own row.
    other = FixturePlayback(client, other_viewer, item)
    other.fetch_media()
    other_at = time.monotonic()
    other.report(0)
    other_id = row(other_viewer, own=True)["id"]
    time.sleep(2.2)
    other_stop = other.report(time.monotonic() - other_at, "Stopped")
    row(other_viewer, own=True, row_id=other_id, ready=lambda r: r.get("endedAt") and
        r.get("positionTicks") == other_stop)
    own_a, own_b = history(viewer, own=True), history(other_viewer, own=True)
    assert {r["id"] for r in own_a["rows"]} == {first_id, second_id, resume_id}
    assert {r["id"] for r in own_b["rows"]} == {other_id}
    assert all(r.get("userId") is None and r.get("userName") is None for r in own_a["rows"] + own_b["rows"])
    spoofed = self_route + "?" + urlencode({"userId": user_b})
    connection, response = client.request("GET", spoofed, viewer)
    try:
        if response.status == 200:
            assert other_id not in {r["id"] for r in json.loads(response.read())["rows"]}
        else:
            assert response.status in (400, 403), "Unexpected result for foreign user filter on self history"
    finally:
        connection.close()

    full = history(admin)
    assert full["totalSessions"] == 4
    assert {key(r["userId"]) for r in full["rows"]} == {key(user_a), key(user_b)}
    assert all(r["userName"] for r in full["rows"])
    # Totals floor seconds after aggregating; separately floored profile results may differ by one.
    assert own_a["activeSeconds"] + own_b["activeSeconds"] <= full["activeSeconds"] <= (
        own_a["activeSeconds"] + own_b["activeSeconds"] + 1
    )
    assert since(full["coverage"]["earliestRecordedAt"]) <= since(full["coverage"]["latestRecordedAt"])
    assert since(own_a["coverage"]["earliestRecordedAt"]) < since(own_b["coverage"]["earliestRecordedAt"])
    assert since(own_a["coverage"]["latestRecordedAt"]) < since(own_b["coverage"]["latestRecordedAt"])
    for token, own in ((viewer, own_a), (other_viewer, own_b)):
        caps = call("GET", caps_route, token)["coverage"]
        for field in ("earliestRecordedAt", "latestRecordedAt"):
            assert caps[field] == own["coverage"][field], "Capabilities must use viewer-scoped history bounds"
    missing = history(admin, search="a title absent from the fixture")
    assert not missing["rows"] and missing["totalSessions"] == 0
    filtered = history(admin, userId=user_a, client=finished["client"], method="DirectPlay", sort="oldest", limit=1)
    assert filtered["totalSessions"] == own_a["totalSessions"] and filtered["rows"][0]["id"] == first_id
    assert filtered["nextCursor"]
    continued = history(admin, userId=user_a, client=finished["client"], method="DirectPlay", sort="oldest",
                        limit=1, cursor=filtered["nextCursor"])
    assert continued["rows"][0]["id"] == second_id and continued["activeSeconds"] == filtered["activeSeconds"]
    database, = (data / "data" / "mediaflow").glob("*/mediaflow.db")
    with sqlite3.connect(database) as db:
        inside, = db.execute("""SELECT start FROM mf_intervals WHERE session=? AND kind='active'
            AND position_end IS NOT NULL AND finish-start>=1500 ORDER BY start LIMIT 1""", (first_id,)).fetchone()
    started = dt.datetime.fromtimestamp(inside / 1000, tz=dt.timezone.utc)
    clipped = history(admin, userId=user_a, **{"from": started.isoformat(),
                      "to": (started + dt.timedelta(seconds=1.5)).isoformat()})
    assert clipped["activeSeconds"] == 1, "The requested period must clip active intervals"

    # Exercise role changes while reusing the original user token.
    call("POST", f"/Users/{user_b}/Policy", admin, {**policy_b, "IsAdministrator": True}, expected=204)
    assert history(other_viewer)["totalSessions"] == full["totalSessions"]
    call("POST", f"/Users/{user_b}/Policy", admin, policy_b, expected=204)
    call("GET", admin_route, other_viewer, expected=403)
    assert {r["id"] for r in history(other_viewer, own=True)["rows"]} == {other_id}

    # Jellyfin's automatic ticks and session polls cannot stand in for the vanished client.
    later = row(viewer, own=True, row_id=resume_id)
    assert later["activeSeconds"] == open_row["activeSeconds"] and later["positionTicks"] == last_observed
    interrupted = row(viewer, own=True, row_id=resume_id, ready=lambda r: r.get("endedAt"), timeout=55)
    assert interrupted["isIncomplete"] and interrupted["activeSeconds"] == open_row["activeSeconds"]
    print("Statistics API: real Jellyfin reports, pause, seek, resume, overlapping intervals, and missing stop passed.",
          flush=True)
    print("Statistics access: administrator, two isolated viewers, privilege revocation, unauthenticated and API key passed.",
          flush=True)

    before_restart = history(admin)
    restart()
    persisted = history(admin)
    assert {r["id"] for r in persisted["rows"]} == {r["id"] for r in before_restart["rows"]}
    assert persisted["activeSeconds"] == before_restart["activeSeconds"]
    assert persisted["coverage"]["collectionStartedAt"] == initial["collectionStartedAt"]
    assert len(persisted["coverage"]["gaps"]) > len(before_restart["coverage"]["gaps"])
    gap = persisted["coverage"]["gaps"][-1]
    assert since(gap["start"]) < since(gap["end"]) <= since(persisted["coverage"]["asOf"])
    print("Statistics coverage: empty history, scoped bounds, period clipping, pagination and restart gap passed.", flush=True)
