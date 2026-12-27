"""Exercise the Mediaflow administrator controls with a disposable Jellyfin and receiver."""

import base64
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import json
import secrets
import socket
from threading import Barrier
import time
from urllib.parse import urlencode
from uuid import uuid4

from statistics_v1_live import FixturePlayback, TICKS, poll


ROOT = "/Mediaflow/v1/statistics/admin/live"
COMMANDS = ROOT + "/command"


@contextmanager
def receiver(client, token):
    device = client.devices[token]
    auth = f'MediaBrowser Client="Fixture", Device="Fixture", DeviceId="{device}", Version="1", Token="{token}"'
    key = base64.b64encode(secrets.token_bytes(16)).decode()
    with socket.create_connection(("127.0.0.1", client.port), timeout=8) as sock, sock.makefile("rb") as stream:
        sock.sendall(f"GET /socket HTTP/1.1\r\nHost: localhost\r\nAuthorization: {auth}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                     f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n".encode())
        status = stream.readline().split()[1:2]
        assert status == [b"101"], f"Fixture WebSocket upgrade failed with HTTP status {status}"
        for line in stream:
            if line == b"\r\n":
                break

        def await_event(kind):
            while True:
                header = stream.read(2)
                assert len(header) == 2, "Fixture WebSocket closed"
                opcode, size = header[0] & 15, header[1] & 127
                if size in (126, 127):
                    size = int.from_bytes(stream.read(2 if size == 126 else 8), "big")
                frame = stream.read(size)
                if opcode == 1:
                    payload = json.loads(frame)
                    if payload.get("MessageType") == kind:
                        return payload["Data"]

        yield await_event


def run(client, administrator, viewer, admin_id, movies):
    call = client.call
    official = "/Sessions"
    original_policy = call("GET", "/Users/Me", administrator)["Policy"]
    policy_path = f"/Users/{admin_id}/Policy"
    allowed_policy = {**original_policy, "EnableRemoteControlOfOtherUsers": True}
    call("POST", policy_path, administrator, allowed_policy, 204)
    call("POST", "/Auth/Keys?app=statistics-session-fixture", administrator, expected=204)
    api_key = next(entry["AccessToken"] for entry in call("GET", "/Auth/Keys", administrator)["Items"]
                   if entry["AppName"] == "statistics-session-fixture")

    def capabilities(commands, media_control=True):
        call("POST", official + "/Capabilities/Full", viewer, {
            "PlayableMediaTypes": ["Video"], "SupportsMediaControl": media_control, "SupportedCommands": commands
        }, 204)

    item = movies[0]
    now_playing = {"ItemId": item, "MediaSourceId": item, "PlaySessionId": uuid4().hex,
                   "PlaylistItemId": "fixture-queue-item", "PlayMethod": "DirectPlay", "CanSeek": True,
                   "PositionTicks": 0, "IsPaused": False}

    with receiver(client, viewer) as read_event:
        capabilities(["DisplayMessage"])
        origin = time.monotonic()
        call("POST", official + "/Playing", viewer, now_playing, 204)

        def target_from_jellyfin():
            return next((row for row in call("GET", official, administrator)
                         if (row.get("NowPlayingItem") or {}).get("Id", "").replace("-", "") == item
                         and row.get("SupportsMediaControl")), None)

        native = poll(target_from_jellyfin, "native session and WebSocket capabilities")
        details_path = ROOT + "/session?" + urlencode({"sessionId": native["Id"], "inspectStream": "true"})

        def details_with_observation():
            current = call("GET", details_path, administrator)
            return current if current.get("observation") else None

        initial = poll(details_with_observation, "current observation")
        assert initial["canControlPlayback"] and initial["canDisplayMessage"]
        assert initial["observation"]["startedUtcMs"] == initial["observation"]["observedSinceUtcMs"]
        assert initial["observation"]["activeMs"] is None
        assert initial["sourceContainer"] and initial.get("sample") is None
        assert "playKey" not in initial["observation"]
        assert "remoteEndpoint" not in initial and "deviceId" not in initial["target"]
        # A player reports continually. A single delayed report may legitimately be
        # recorded as an unknown interval by the 1x continuity rule.
        for _ in range(5):
            time.sleep(2.1)
            now_playing["PositionTicks"] = round((time.monotonic() - origin) * 10_000_000)
            call("POST", official + "/Playing/Progress", viewer, now_playing, 204)
            detail = poll(details_with_observation, "current observation after client progress")
            if (detail["observation"]["activeMs"] or 0) > 0:
                break
        else:
            raise AssertionError("Repeated real-time reports did not produce confirmed active time")
        assert detail["observation"]["id"] == initial["observation"]["id"]

        def body(command, **overrides):
            return {"target": detail["target"], "observationId": detail["observation"]["id"], "command": command, **overrides}

        call("GET", details_path, expected=401)
        call("GET", details_path, viewer, expected=403)
        call("GET", details_path, api_key, expected=403)
        call("POST", COMMANDS, None, body("Pause"), expected=401)
        call("POST", COMMANDS, viewer, body("Pause"), expected=403)
        call("POST", COMMANDS, api_key, body("Pause"), expected=403)
        call("POST", COMMANDS, administrator, body("Pause", observationId=None), expected=409)
        call("POST", COMMANDS, administrator, body("Pause", observationId=detail["observation"]["id"] + 1), expected=409)
        call("POST", COMMANDS, administrator, body("Stop", target={**detail["target"], "itemId": movies[1]}), expected=409)
        call("POST", COMMANDS, administrator, body("DisplayMessage", text="  "), expected=400)
        call("POST", COMMANDS, administrator, body("DisplayMessage", text="a" * 1025), expected=400)

        try:
            call("POST", policy_path, administrator, {**allowed_policy, "EnableRemoteControlOfOtherUsers": False}, 204)
            denied = call("GET", details_path, administrator)
            assert not (denied["canControlPlayback"] or denied["canDisplayMessage"])
            call("POST", COMMANDS, administrator, body("Pause"), expected=403)
            call("POST", COMMANDS, administrator, body("DisplayMessage", text="Fixture message"), expected=403)
        finally:
            call("POST", policy_path, administrator, allowed_policy, 204)

        capabilities(["DisplayMessage"], media_control=False)
        unsupported = call("GET", details_path, administrator)
        assert not (unsupported["canControlPlayback"] or unsupported["canDisplayMessage"])
        call("POST", COMMANDS, administrator, body("Pause"), expected=422)
        capabilities([])
        playback_only = call("GET", details_path, administrator)
        assert playback_only["canControlPlayback"] and not playback_only["canDisplayMessage"]
        call("POST", COMMANDS, administrator, body("DisplayMessage", text="Fixture message"), expected=422)
        capabilities(["DisplayMessage"])

        for command, paused in [("Pause", True), ("Unpause", False)]:
            call("POST", COMMANDS, administrator, body(command), expected=204)
            assert read_event("Playstate")["Command"] == command
            now_playing["IsPaused"] = paused
            call("POST", official + "/Playing/Progress", viewer, now_playing, 204)
            assert poll(target_from_jellyfin, "updated session")["PlayState"]["IsPaused"] == paused
            updated = poll(details_with_observation, "current observation after client progress")
            assert updated["observation"]["id"] == detail["observation"]["id"]

        message = "Сообщение для проверки ⏸️"
        call("POST", COMMANDS, administrator, body("DisplayMessage", text=f"  {message}  "), expected=204)
        shown = read_event("GeneralCommand")
        assert shown["Name"] == "DisplayMessage" and shown["Arguments"]["Text"] == message

        call("POST", COMMANDS, administrator, body("Stop"), expected=204)
        assert read_event("Playstate")["Command"] == "Stop"
        call("POST", official + "/Playing/Stopped", viewer, now_playing, 204)
        call("GET", details_path, administrator, expected=404)
        call("POST", COMMANDS, administrator, body("DisplayMessage", text="Fixture message"), expected=409)

        now_playing.update(PlaySessionId=uuid4().hex, PositionTicks=0)
        call("POST", official + "/Playing", viewer, now_playing, 204)

        def restarted_observation():
            current = details_with_observation()
            return current if current and current["observation"]["id"] != detail["observation"]["id"] else None

        restarted = poll(restarted_observation, "new observation for the restarted item")
        assert restarted["target"] == detail["target"]
        call("POST", COMMANDS, administrator, body("Stop"), expected=409)
        call("POST", COMMANDS, administrator, body("Pause", observationId=restarted["observation"]["id"]), expected=204)
        assert read_event("Playstate")["Command"] == "Pause"
        call("POST", official + "/Playing/Stopped", viewer, now_playing, 204)

        # Generate the actual output rather than mocking the FFmpeg report.
        now_playing.update(PlaySessionId=uuid4().hex, PlayMethod="Transcode", PositionTicks=0)
        query = urlencode(dict(MediaSourceId=item, PlaySessionId=now_playing["PlaySessionId"],
                               DeviceId=client.devices[viewer], VideoCodec="h264", AllowVideoStreamCopy="false",
                               MaxWidth=96, VideoBitRate=500000, SegmentContainer="ts", SegmentLength=3,
                               RuntimeTicks=600000000, ActualSegmentLengthTicks=30000000))
        connection, response = client.request("GET", f"/Videos/{item}/hls1/main/0.ts?" + query, viewer)
        try:
            assert response.status == 200 and response.read(), f"HLS output failed ({response.status})"
        finally:
            connection.close()
        call("POST", official + "/Playing", viewer, now_playing, 204)
        def encoded():
            current = details_with_observation()
            return current if current and current.get("sample") else None
        output = poll(encoded, "current HLS sample")
        sample = output["sample"]
        assert sample["container"] == "ts" and sample["video"]["width"] == 96
        assert sample["video"]["codec"] == "h264" and sample["video"]["framesPerSecond"] == 5
        assert sample["video"]["bitrate"] > 0 and sample["video"]["profile"]
        assert not call("GET", details_path.split("&")[0], administrator).get("sample")
        call("POST", official + "/Playing/Stopped", viewer, now_playing, 204)
        print("Verified actual HLS output, source container and opt-in inspection.", flush=True)

        now_playing.update(PlaySessionId=uuid4().hex, PlayMethod="DirectStream", PositionTicks=0)
        call("POST", official + "/Playing", viewer, now_playing, 204)
        def direct():
            current = details_with_observation()
            return current if current and current["observation"]["playbackMethod"] == "DirectStream" else None
        original = poll(direct, "direct stream")
        time.sleep(47)  # Two 15-second maintenance periods and the old 30-second cutoff.
        now_playing["PositionTicks"] = 470000000
        call("POST", official + "/Playing/Progress", viewer, now_playing, 204)
        resumed = poll(direct, "slow client progress")
        assert resumed["observation"]["id"] == original["observation"]["id"]
        assert not resumed["observation"]["activeMs"]
        def sparse_row():
            rows = call("GET", "/Mediaflow/v1/statistics/self/history/page", viewer)["rows"]
            return next((row for row in rows if row["id"] == str(original["observation"]["id"])
                         and row.get("positionTicks") == 470000000), None)
        sparse = poll(sparse_row, "sparse playback in personal history")
        assert sparse["activeSeconds"] == 0 and 45 <= sparse["estimatedSeconds"] <= 50
        assert sparse["isIncomplete"] and "userId" not in sparse
        call("POST", official + "/Playing/Stopped", viewer, now_playing, 204)
        print("Slow Direct Stream retained its session and estimated the 47-second gap separately.", flush=True)

    print("Active session: original start and active time, rights, stale and restarted playback guards, capability checks, and all four WebSocket commands passed.", flush=True)
    verify_tabs(client, administrator, viewer, movies[1:4])
    verify_concurrent_tabs(client, administrator, viewer, movies[4:6])


def verify_concurrent_tabs(client, administrator, viewer, items):
    """Two paused movies share a Jellyfin session, but have distinct play keys and positions."""
    personal = "/Mediaflow/v1/statistics/self/history/page"
    administrative = "/Mediaflow/v1/statistics/admin/history/page"
    tabs = [FixturePlayback(client, viewer, item) for item in items]
    positions = [5, 16]
    expected = {}

    def rows(path, token):
        return [r for r in client.call("GET", path, token)["rows"] if r["itemId"] in items]

    for tab, position in zip(tabs, positions):
        tab.report(position, paused=True)
        expected[tab.item] = tab.report(position, "Progress", paused=True)
    initial = poll(lambda: (r if len(r := rows(personal, viewer)) == 2 else None), "both paused movies")
    original = {r["itemId"]: r["id"] for r in initial}
    assert original.keys() == expected.keys()

    # Jellyfin can update its shared PlayState between reading a progress
    # request and delivering the event for the other tab.
    barrier = Barrier(2, timeout=10)

    def heartbeat(tab, position):
        for _ in range(10):
            time.sleep(0.12)
            barrier.wait()
            tab.report(position, "Progress", paused=True)

    with ThreadPoolExecutor(max_workers=2) as pool:
        list(pool.map(heartbeat, tabs, positions, timeout=30))

    # Check before a sequential Progress or Stop can overwrite a crossed report.
    poll(lambda: any(r.get("observedSeconds", 0) >= 1 for r in rows(personal, viewer)),
         "concurrent paused progress")
    for path, token in [(personal, viewer), (administrative, administrator)]:
        result = rows(path, token)
        assert len(result) == 2 and {r["itemId"]: r["id"] for r in result} == original
        for row in result:
            assert row["positionTicks"] == expected[row["itemId"]] and row["runtimeTicks"] == 60 * TICKS
            assert row["lastReportPaused"] and row["activeSeconds"] == 0 and not row.get("estimatedSeconds")
            if path == personal:
                assert "userId" not in row and "userName" not in row
            else:
                assert row.get("userId") and row.get("userName")
    client.call("GET", administrative, viewer, expected=403)
    for tab, position in zip(tabs, positions):
        tab.report(position, "Stopped")
    print("Concurrent paused tabs retained separate positions, runtimes and one card each for both roles.", flush=True)


def verify_tabs(client, administrator, viewer, items):
    """Three paused players on the same connection report in changing order."""
    tabs = [FixturePlayback(client, viewer, item) for item in items]
    personal = "/Mediaflow/v1/statistics/self/history/page"
    administrative = "/Mediaflow/v1/statistics/admin/history/page"
    call = client.call
    before = call("GET", personal, viewer)
    tabs[0].report(0)
    time.sleep(2.2)
    tabs[0].report(2.2, "Progress", paused=True)
    for i in (1, 2):
        tabs[i].report(i, paused=True)
        tabs[i].report(i, "Progress", paused=True)
    def read_tabs():
        return [r for r in call("GET", personal, viewer)["rows"] if r["itemId"] in items]
    initial = poll(lambda: (rows if len(rows := read_tabs()) == 3 else None), "three tab starts")
    active = {r["itemId"]: r["activeSeconds"] for r in initial}
    for order in [(0, 2, 1), (2, 1, 0), (1, 0, 2)]:
        time.sleep(1.1)
        for i in order:
            tabs[i].report(2.2 if i == 0 else i, "Progress", paused=True)
    rows = poll(lambda: (r if (r := read_tabs()) and r[0]["itemId"] == items[2] and
                          r[0].get("observedSeconds", 0) >= 3 else None), "last paused report in history")
    assert len(rows) == 3 and {r["id"] for r in rows} == {r["id"] for r in initial}
    assert all(r["lastReportPaused"] and not r.get("estimatedSeconds") and "userId" not in r for r in rows)
    assert active == {r["itemId"]: r["activeSeconds"] for r in rows}
    assert call("GET", personal, viewer)["totalSessions"] == before["totalSessions"] + 3
    admin_page = call("GET", administrative + "?combined=true&limit=2", administrator)
    following = call("GET", administrative + "?combined=true&limit=2&cursor=" + admin_page["nextCursor"], administrator)
    first_three = admin_page["rows"] + following["rows"][:1]
    assert {r["id"] for r in first_three} == {r["id"] for r in rows}
    assert all(r.get("userId") for r in first_three)
    tabs[2].report(2, "Stopped")
    print("Three interleaved paused tabs retained three stable cards, active time and admin/self paging.", flush=True)

    # Keep one player open across several pauses, with a second tab occupying
    # the Jellyfin session between each pause and the next resume report.
    original = next(r for r in rows if r["itemId"] == items[0])

    def observed(ticks):
        return poll(lambda: next((r for r in read_tabs() if r["id"] == original["id"]
                                  and r.get("positionTicks") == ticks), None), "original player position")

    position = 2.2
    seconds = original["activeSeconds"]
    for _ in range(3):
        tabs[1].report(1, "Progress", paused=True)
        time.sleep(1.1)
        # A player need not report the exact held frame on resume.
        position += 0.4
        ticks = tabs[0].report(position, "Progress")
        resume_time = time.monotonic()
        resumed = observed(ticks)
        assert not resumed["lastReportPaused"] and resumed["activeSeconds"] == seconds
        # As in the session test above, a single delayed request can miss
        # the 1x tolerance. Require a real confirmed interval on every cycle.
        for _ in range(5):
            time.sleep(2.1)
            playing_position = position + time.monotonic() - resume_time
            playing = observed(tabs[0].report(playing_position, "Progress"))
            if playing["activeSeconds"] > seconds:
                break
        else:
            raise AssertionError("No confirmed movement after resuming the original player")
        position = playing_position
        # Wait for the pause flag as its position is the same as the last frame.
        tabs[0].report(position, "Progress", paused=True)
        held = poll(lambda: next((r for r in read_tabs() if r["id"] == original["id"]
                                 and r["lastReportPaused"]), None), "paused after confirmed movement")
        assert held["activeSeconds"] == playing["activeSeconds"]
        seconds = held["activeSeconds"]
        tabs[1].report(1, "Progress", paused=True)
        # A paused seek must not become a new card or contribute watch time.
        position += 1.5
        sought = observed(tabs[0].report(position, "Progress", paused=True))
        assert sought["activeSeconds"] == seconds and sought.get("estimatedSeconds") == held.get("estimatedSeconds")
        assert len(read_tabs()) == 3

    # Close in the background, then immediately reopen at the same position
    # with a reused play key. The foreground tab retains its own history.
    tabs[1].report(1, "Progress", paused=True)
    position += 0.05
    closed = observed(tabs[0].report(position, "Stopped"))
    assert closed["endedAt"] and closed["activeSeconds"] == seconds
    tabs[0].report(position)
    current = poll(lambda: (result if len(result := read_tabs()) == 4 else None), "reopened player")
    assert current[0]["id"] != original["id"] and current[0]["activeSeconds"] == 0
    assert {r["id"] for r in current[1:]} == {r["id"] for r in initial}
    assert call("GET", administrative, administrator)["totalSessions"] == admin_page["totalSessions"] + 1
    tabs[0].report(position, "Stopped")
    print("Three pause/seek/resume cycles retained one card. Background stop and immediate reopen created a new card.", flush=True)
