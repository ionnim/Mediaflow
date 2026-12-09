"""Exercise the Mediaflow administrator controls with a disposable Jellyfin and receiver."""

import base64
from contextlib import contextmanager
import json
import secrets
import socket
import time
from urllib.parse import urlencode
from uuid import uuid4

from statistics_v1_live import poll


@contextmanager
def receiver(client, token):
    query = urlencode({"api_key": token, "deviceId": client.devices[token]})
    key = base64.b64encode(secrets.token_bytes(16)).decode()
    with socket.create_connection(("127.0.0.1", client.port), timeout=8) as sock, sock.makefile("rb") as stream:
        sock.sendall(f"GET /socket?{query} HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                     f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n".encode())
        assert stream.readline().split()[1:2] == [b"101"], "Fixture WebSocket upgrade failed"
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
    root = "/Mediaflow/v1/statistics/admin/live"
    original_policy = call("GET", "/Users/Me", administrator)["Policy"]
    policy_path = f"/Users/{admin_id}/Policy"
    allowed_policy = {**original_policy, "EnableRemoteControlOfOtherUsers": True}
    call("POST", policy_path, administrator, allowed_policy, 204)

    def capabilities(commands):
        call("POST", official + "/Capabilities/Full", viewer, {
            "PlayableMediaTypes": ["Video"], "SupportsMediaControl": True, "SupportedCommands": commands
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
        details_path = root + "/session?" + urlencode({"sessionId": native["Id"]})

        def details_with_observation():
            current = call("GET", details_path, administrator)
            return current if current.get("observation") else None

        initial = poll(details_with_observation, "current observation")
        assert initial["canControlPlayback"] and initial["canDisplayMessage"]
        assert initial["observation"]["startedUtcMs"] == initial["observation"]["observedSinceUtcMs"]
        assert initial["observation"]["activeMs"] is None
        assert "remoteEndpoint" not in initial and "deviceId" not in initial["target"]
        time.sleep(2.1)
        now_playing["PositionTicks"] = round((time.monotonic() - origin) * 10_000_000)
        call("POST", official + "/Playing/Progress", viewer, now_playing, 204)

        def active_time():
            current = details_with_observation()
            return current if current and (current["observation"]["activeMs"] or 0) > 0 else None

        detail = poll(active_time, "confirmed active time")
        assert detail["observation"]["id"] == initial["observation"]["id"]

        def body(command, **overrides):
            return {"target": detail["target"], "observationId": detail["observation"]["id"], "command": command, **overrides}

        commands = root + "/command"
        call("GET", details_path, expected=401)
        call("GET", details_path, viewer, expected=403)
        call("POST", commands, None, body("Pause"), expected=401)
        call("POST", commands, viewer, body("Pause"), expected=403)
        call("POST", commands, administrator, body("Pause", observationId=detail["observation"]["id"] + 1), expected=409)
        call("POST", commands, administrator, body("Stop", target={**detail["target"], "itemId": movies[1]}), expected=409)
        call("POST", commands, administrator, body("DisplayMessage", text="  "), expected=400)

        try:
            call("POST", policy_path, administrator, {**allowed_policy, "EnableRemoteControlOfOtherUsers": False}, 204)
            assert not call("GET", details_path, administrator)["canControlPlayback"]
            call("POST", commands, administrator, body("Pause"), expected=403)
        finally:
            call("POST", policy_path, administrator, allowed_policy, 204)

        capabilities([])
        assert not call("GET", details_path, administrator)["canDisplayMessage"]
        call("POST", commands, administrator, body("DisplayMessage", text="Fixture message"), expected=422)
        capabilities(["DisplayMessage"])

        for command, paused in [("Pause", True), ("Unpause", False)]:
            call("POST", commands, administrator, body(command), expected=204)
            assert read_event("Playstate")["Command"] == command
            now_playing["IsPaused"] = paused
            call("POST", official + "/Playing/Progress", viewer, now_playing, 204)
            assert poll(target_from_jellyfin, "updated session")["PlayState"]["IsPaused"] == paused

        call("POST", commands, administrator, body("DisplayMessage", text="  Fixture message  "), expected=204)
        shown = read_event("GeneralCommand")
        assert shown["Name"] == "DisplayMessage" and shown["Arguments"]["Text"] == "Fixture message"

        call("POST", commands, administrator, body("Stop"), expected=204)
        assert read_event("Playstate")["Command"] == "Stop"
        call("POST", official + "/Playing/Stopped", viewer, now_playing, 204)
        call("GET", details_path, administrator, expected=404)
        call("POST", commands, administrator, body("DisplayMessage", text="Fixture message"), expected=409)

    print("Active session: original start and active time, rights, changed target, capability checks, and all four WebSocket commands passed.", flush=True)
