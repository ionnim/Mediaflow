"""Exercise the Mediaflow SQLite writer lock inside live.py's disposable Jellyfin."""

import base64
from concurrent.futures import ThreadPoolExecutor
import contextlib
import json
import math
import secrets
import socket
import sqlite3
import threading
import time
from urllib.parse import urlencode

from statistics_v1_live import FixturePlayback, poll


@contextlib.contextmanager
def websocket(client, token, path="/socket"):
    key = base64.b64encode(secrets.token_bytes(16)).decode()
    device = client.devices[token]
    with socket.create_connection(("127.0.0.1", client.port), timeout=5) as sock, sock.makefile("rb") as frames:
        sock.sendall((f'GET {path} HTTP/1.1\r\nHost: localhost:{client.port}\r\n'
                      f'Authorization: MediaBrowser Client="Fixture", Device="Fixture", DeviceId="{device}", Version="1", Token="{token}"\r\n'
                      f'Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {key}\r\n\r\n').encode())
        assert frames.readline().split()[1] == b"101", "Authenticated fixture WebSocket upgrade failed"
        while frames.readline() not in (b"\r\n", b""):
            pass

        def ping():
            payload = secrets.token_bytes(4)
            mask = secrets.token_bytes(4)
            masked = bytes(a ^ b for a, b in zip(payload, mask))
            sock.sendall(bytes((0x89, 0x80 + len(payload))) + mask + masked)
            while True:
                header = frames.read(2)
                assert len(header) == 2, "Fixture WebSocket disconnected"
                opcode, length = header[0] & 15, header[1] & 127
                if length >= 126:
                    length = int.from_bytes(frames.read(2 if length == 126 else 8), "big")
                body = frames.read(length)
                assert opcode != 8 and len(body) == length, "Fixture WebSocket closed"
                if opcode == 10 and body == payload:
                    return

        def message():
            header = frames.read(2)
            assert len(header) == 2 and header[0] == 0x81 and header[1] < 126, "Expected short text frame"
            return frames.read(header[1]).decode()

        yield ping if path == "/socket" else message


def elapsed(operation):
    start = time.monotonic()
    result = operation()
    return (time.monotonic() - start) * 1000, result


def latency(samples):
    ordered = sorted(samples)
    return dict(requests=len(ordered), p95_ms=round(ordered[math.ceil(0.95 * len(ordered)) - 1], 2),
                max_ms=round(ordered[-1], 2), over_1s=sum(value > 1000 for value in ordered))


def media_range(client, playback):
    query = urlencode(dict(static="true", mediaSourceId=playback.item, playSessionId=playback.key))
    connection, result = client.request("GET", f"/Videos/{playback.item}/stream.mp4?{query}", playback.token,
                                        headers={"Range": "bytes=0-2047"})
    try:
        assert result.status == 206 and len(result.read()) == 2048
        return result.getheader("X-Mediaflow-Receipt")
    finally:
        connection.close()


def telemetry(client, tokens, movies, database, locked, assert_fixed, reports_per_device=73):
    plays = [FixturePlayback(client, token, item) for token, item in zip(tokens, movies)]

    def sql(statement, args=()):
        with contextlib.closing(sqlite3.connect(database, timeout=5)) as db:
            return db.execute(statement, args).fetchone()[0]

    for play in plays:
        play.report(0)
    for play in plays:
        poll(lambda: sql("SELECT count(*) FROM mf_sessions WHERE play_key=?", (play.key,)), "playback start")

    acquired = threading.Event()

    def hold():
        with contextlib.closing(sqlite3.connect(database, timeout=5)) as db:
            db.execute("BEGIN IMMEDIATE")
            acquired.set()
            time.sleep(8)
            db.rollback()

    def flood(play):
        return [elapsed(lambda: play.report(1 + i * 0.01, "Progress"))[0] for i in range(reports_per_device)]

    def health(pings):
        samples = []
        for _ in range(8):
            duration, _ = elapsed(lambda: client.call("GET", "/System/Info/Public"))
            samples.append(duration)
            for ping in pings:
                ping()
            time.sleep(.65)
        return latency(samples)

    with ThreadPoolExecutor(max_workers=11) as pool, contextlib.ExitStack() as stack:
        pings = [stack.enter_context(websocket(client, token)) for token in tokens[:2]]
        lock = pool.submit(hold) if locked else None
        if lock:
            assert acquired.wait(6), "Fixture SQLite lock was not acquired"
        probe = pool.submit(lambda: elapsed(lambda: media_range(client, plays[0])))
        connection = pool.submit(health, pings)
        samples = [pool.submit(flood, play) for play in plays]
        measures = latency([value for task in samples for value in task.result(timeout=30)])
        range_time, receipt = probe.result(timeout=30)
        health_stats = connection.result(timeout=30)
        if lock:
            lock.result(timeout=10)

    for play in plays:
        play.report(2, "Stopped")
    recovery = FixturePlayback(client, tokens[-1], movies[-1])
    recovery.report(0)
    recovery.report(1, "Stopped")
    poll(lambda: sql("SELECT count(*) FROM mf_sessions WHERE play_key=? AND state='stopped'", (recovery.key,)),
         "collector resumed after stress")
    names = ",".join("?" for _ in plays)
    keys = [play.key for play in plays]
    observed = sql(f"SELECT count(*) FROM mf_events WHERE kind='progress' AND session IN"
                   f" (SELECT id FROM mf_sessions WHERE play_key IN ({names}))", keys)
    gaps = sql(f"SELECT count(*) FROM mf_sessions WHERE state='writeGap' AND play_key IN ({names})", keys)
    total = len(plays) * reports_per_device
    if not locked or (assert_fixed and total <= 584):
        assert observed == total, "Collector lost fixture observations within its queue budget"
    if locked and assert_fixed:
        assert receipt and range_time < 900, "Range waited for the SQLite writer lock"
        assert measures["max_ms"] < 2500, "Playback progress waited for SQLite backpressure"
        assert observed == total or gaps > 0, "Queue loss was treated as uninterrupted playback"
    if receipt:
        poll(lambda: sql("SELECT count(*) FROM mf_delivery_receipts WHERE receipt=? AND play_session IS NOT NULL", (receipt,)),
             "video receipt linked and stored after SQLite stress")
    return dict(progress=measures, stored_progress=observed, sessions_with_write_gap=gaps,
                range_206_ms=round(range_time, 2), receipt_persisted=bool(receipt), ping=health_stats, websocket_round_trips=16)


def library_requests(client, tokens):
    paths = ["/Items?Recursive=true&IncludeItemTypes=Movie&Limit=24&EnableTotalRecordCount=false",
             "/Items?Recursive=true&IncludeItemTypes=Movie&SearchTerm=Fixture&Limit=24&EnableTotalRecordCount=false"]

    def query(token):
        return [(i % 2, elapsed(lambda: client.call("GET", paths[i % 2], token))[0]) for i in range(35)]

    with ThreadPoolExecutor(max_workers=8) as pool:
        samples = [pair for result in pool.map(query, tokens) for pair in result]
    return {name: latency([ms for category, ms in samples if category == index])
            for index, name in enumerate(("catalog", "search"))}


def index_requests(client, admin, viewer, movies, count, allow, assert_fixed):
    root = "/Mediaflow/v1/index"

    def read(**parameters):
        connection, result = client.request("GET", root + "?" + urlencode(parameters), viewer)
        try:
            assert result.status == 200
            data = result.read()
            return json.loads(data), len(data)
        finally:
            connection.close()

    poll(lambda: client.call("GET", root + "/status", admin)["movies"] >= count + 1, "index background scan", 25)

    def pages(validation=None):
        query = {"vectors": "false"}
        if validation:
            query["validation"] = validation
        page, size = read(**query)
        first = page
        pages_count = 1
        items = [row["item"] for row in page["rows"]]
        while page["next"]:
            page, data_size = read(vectors="false", revision=page["revision"], after=page["next"])
            pages_count += 1
            size += data_size
            items.extend(row["item"] for row in page["rows"])
        return first, items, pages_count, size

    initial, items, cold_pages, cold_size = pages()
    assert len(items) == count
    runs = [elapsed(lambda: pages(initial.get("validation"))) for _ in range(20)]
    if assert_fixed:
        warm_hits = sum(bool(result[0].get("unchanged")) and not result[1] and result[2] == 1 for _, result in runs)
        assert warm_hits == len(runs), f"Unchanged fixture index: {warm_hits}/{len(runs)} warm hits, validation={bool(initial.get('validation'))}"
        uid = initial["userId"]
        old = initial["validation"]
        client.call("POST", f"/Users/{uid}/FavoriteItems/{movies[0]}", viewer)
        page, changed, _, _ = pages(old)
        assert not page["unchanged"] and page["revision"] == initial["revision"]
        assert any(item["Id"] == movies[0] and item["UserData"]["IsFavorite"] is True for item in changed)
        allow(["movies", "shows"], blocked_tags=["fixture-parental"])
        page, restricted, _, _ = pages(page["validation"])
        assert page.get("validation") is None and not page["unchanged"]
        assert len(restricted) == count - 1 and movies[0] not in {item["Id"] for item in restricted}
        allow(["shows"])
        assert not pages(old)[1]
        allow(["movies", "shows"])
    return dict(items=count, cold_pages=cold_pages, cold_bytes=cold_size,
                warm_pages=sum(result[2] for _, result in runs) / len(runs),
                warm_bytes=round(sum(result[3] for _, result in runs) / len(runs)),
                warm_latency=latency([ms for ms, _ in runs]))


def run(client, admin, tokens, movies, count, data, version, allow):
    database, = data.glob("**/mediaflow/*/mediaflow.db")
    fixed = tuple(map(int, version.split("."))) >= (0, 5, 1, 0)
    outcomes = dict(version=version, native=library_requests(client, tokens))
    outcomes["unlocked"] = telemetry(client, tokens, movies, database, False, fixed)
    outcomes["locked_8s"] = telemetry(client, tokens, movies, database, True, fixed)
    if fixed:
        outcomes["burst_locked_8s"] = telemetry(client, tokens, movies, database, True, fixed, reports_per_device=160)
    outcomes["index"] = index_requests(client, admin, tokens[0], movies, count, allow, fixed)
    print(json.dumps(outcomes), flush=True)
