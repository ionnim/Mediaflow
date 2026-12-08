#!/usr/bin/env python3
"""Join local proxy byte counters to receipts emitted by this Jellyfin instance."""
import argparse
import contextlib
import hashlib
from decimal import Decimal
import json
import os
from pathlib import Path
import re
import sqlite3
import sys
import time


LINE = re.compile(rb"v1 ([0-9a-f]{32}) ([0-9]{1,16}) ([0-9]{3}) ([01]) ([0-9]{1,8}(?:\.[0-9]{1,3})?)\n")
RECEIPT = re.compile(r"[0-9a-f]{32}")


def decode_counter(line, proxy):
    if proxy == "nginx":
        match = LINE.fullmatch(line)
        if not match:
            raise ValueError("Invalid delivery counter format")
        key, size, status, complete, seconds = match.groups()
        return key.decode(), int(size), int(status), int(complete), int(Decimal(seconds.decode()) * 1000)

    record = json.loads(line, parse_float=Decimal)
    if not isinstance(record, dict):
        raise ValueError("Invalid Caddy delivery counter")
    key = record.get("mediaflow_receipt")
    if key is None:
        return None
    size, status, duration = (record.get(field) for field in ("size", "status", "duration"))
    if (not isinstance(key, str) or not RECEIPT.fullmatch(key) or type(size) is not int
            or not 0 <= size < 10**16 or type(status) is not int or not 100 <= status <= 599
            or type(duration) not in (int, Decimal) or not Decimal(duration).is_finite()
            or not 0 <= duration < 10**8):
        raise ValueError("Invalid Caddy delivery counter fields")
    # Caddy's access counter measures body bytes. The entry does not certify response completion.
    return key, size, status, None, int(duration * 1000)


def apply_record(db, line, proxy="nginx", *, defer_missing=False):
    counter = decode_counter(line, proxy)
    if counter is None:
        return "ignored"
    return apply_counter(db, counter, defer_missing=defer_missing)


def apply_counter(db, counter, *, defer_missing=False):
    key, size, status, complete, ms = counter
    row = db.execute("""SELECT origin_status,measured_bytes,downstream_status,response_completed,elapsed_ms
        FROM mf_delivery_receipts WHERE receipt=?""", (key,)).fetchone()
    if row is None:
        if defer_missing:
            db.execute("""INSERT INTO mf_delivery_pending(receipt,bytes,status,complete,ms,expires)
                VALUES(?,?,?,?,?,CAST(strftime('%s','now') AS INTEGER)+86400)""", counter)
            return "deferred"
        return "unmatched"
    # A proxy-generated error document is not a measured media body. 499 records the client closing
    # the connection while the proxy was sending an already-identified successful media response.
    if status != row[0] and status != 499:
        return "unmatched"
    observation = (size, status, 0 if status == 499 else complete, ms)
    if row[1] is not None:
        return "repeated" if row[1:] == observation else "conflict"
    db.execute("""UPDATE mf_delivery_receipts SET measured_bytes=?,downstream_status=?,
        response_completed=?,elapsed_ms=? WHERE receipt=?""", (*observation, key))
    return "recorded"


def ingest(db, line, proxy="nginx"):
    with db:
        db.execute("BEGIN IMMEDIATE")
        return apply_record(db, line, proxy)


def anchor(file, offset):
    file.seek(max(0, offset - 128))
    digest = hashlib.sha256(file.read(min(offset, 128))).digest()
    file.seek(offset)
    return digest


def counter_limit(proxy):
    return 256 if proxy == "nginx" else 4096


def consume(db, file, stream, counts, proxy="nginx"):
    stat = os.fstat(file.fileno())
    # macOS APFS inode numbers can use all 64 bits. Keep the opaque file identity in text.
    key = (stream, f"{stat.st_dev}:{stat.st_ino}")
    prior = db.execute("SELECT offset,anchor FROM mf_delivery_log_offsets WHERE stream=? AND file=?", key).fetchone()
    offset = prior[0] if prior else 0
    if offset > stat.st_size or (prior and anchor(file, offset) != prior[1]):
        offset = 0
    file.seek(offset)
    limit = counter_limit(proxy)
    while True:
        batch = []
        end = file.tell()
        for _ in range(128):
            line = file.readline(limit)
            if not line.endswith(b"\n"):
                if len(line) < limit:
                    break  # Writer has yet to terminate its last record.
                while line and not line.endswith(b"\n"):
                    line = file.readline(4096)
                if not line:
                    break
                line = b"\n"  # Consume an invalid completed record without retaining its contents.
            batch.append(line)
            end = file.tell()
        if not batch:
            return
        applied = []
        with db:
            db.execute("BEGIN IMMEDIATE")
            for line in batch:
                try:
                    applied.append(apply_record(db, line, proxy, defer_missing=True))
                except ValueError:
                    applied.append("invalid")
            evicted = 0
            if "deferred" in applied:
                evicted = db.execute("""DELETE FROM mf_delivery_pending WHERE id <=
                    (SELECT id FROM mf_delivery_pending ORDER BY id DESC LIMIT 1 OFFSET 16384)""").rowcount
            db.execute("""INSERT OR REPLACE INTO mf_delivery_log_offsets(stream,file,offset,anchor,updated)
                VALUES(?,?,?,?,strftime('%s','now'))""", (*key, end, anchor(file, end)))
        counts["unmatched"] += evicted
        for outcome in applied:
            counts[outcome] += 1
        if len(batch) < 128:
            return


def follow_once(db, path, proxy="nginx"):
    counts = dict(recorded=0, deferred=0, unmatched=0, repeated=0, conflict=0, invalid=0)
    if proxy == "caddy":
        counts["ignored"] = 0
    stream_name = str(path.resolve()) if proxy == "nginx" else "caddy:" + str(path.resolve())
    stream = hashlib.sha256(os.fsencode(stream_name)).hexdigest()
    db.execute("""CREATE TABLE IF NOT EXISTS mf_delivery_log_offsets(
        stream TEXT,file TEXT,offset INTEGER NOT NULL,anchor BLOB NOT NULL,updated INTEGER NOT NULL,
        PRIMARY KEY(stream,file)) WITHOUT ROWID""")
    db.execute("""CREATE TABLE IF NOT EXISTS mf_delivery_pending(
        id INTEGER PRIMARY KEY, receipt TEXT NOT NULL, bytes INTEGER NOT NULL, status INTEGER NOT NULL,
        complete INTEGER, ms INTEGER NOT NULL, expires INTEGER NOT NULL)""")
    expiry = "updated < CAST(strftime('%s','now') AS INTEGER)-7776000"
    pending_expiry = "expires < CAST(strftime('%s','now') AS INTEGER)"
    with db:
        if db.execute(f"SELECT 1 FROM mf_delivery_log_offsets WHERE {expiry} LIMIT 1").fetchone():
            db.execute(f"DELETE FROM mf_delivery_log_offsets WHERE {expiry}")
        if db.execute(f"SELECT 1 FROM mf_delivery_pending WHERE {pending_expiry} LIMIT 1").fetchone():
            counts["unmatched"] += db.execute(f"DELETE FROM mf_delivery_pending WHERE {pending_expiry}").rowcount
        ready = db.execute("""SELECT p.id,p.receipt,p.bytes,p.status,p.complete,p.ms FROM mf_delivery_pending p
            INNER JOIN mf_delivery_receipts r ON r.receipt=p.receipt ORDER BY p.id LIMIT 256""").fetchall()
        for id, *counter in ready:
            counts[apply_counter(db, counter)] += 1
            db.execute("DELETE FROM mf_delivery_pending WHERE id=?", (id,))
    # Keep reading renamed, uncompressed rotations: an old nginx worker can still append to them.
    rotations = re.compile(re.escape(path.name) + r"(?:[.-][0-9][0-9.-]*)?" if proxy == "nginx" else
        re.escape(path.stem) + r"-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}(?:\.[0-9]+)?(?:-size|-time)?"
        + re.escape(path.suffix))
    for candidate in sorted(path.parent.iterdir(), key=lambda p: p == path):
        if (candidate != path and not rotations.fullmatch(candidate.name)) or not candidate.is_file():
            continue
        try:
            file = candidate.open("rb")
        except FileNotFoundError:
            continue
        with file:
            consume(db, file, stream, counts, proxy)
    return counts


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("database", type=Path)
    parser.add_argument("counter_log", help="Local dedicated proxy log or - for a stream of complete records")
    parser.add_argument("--follow", action="store_true", help="Continuously read the dedicated file and numeric/date rotations")
    parser.add_argument("--proxy", choices=("nginx", "caddy"), default="nginx", help="Format of the trusted counter log")
    args = parser.parse_args()
    counts = dict(recorded=0, unmatched=0, repeated=0, conflict=0)
    if args.proxy == "caddy":
        counts["ignored"] = 0
    uri = args.database.resolve().as_uri() + "?mode=rw"
    if args.follow:
        if args.counter_log == "-":
            parser.error("--follow requires a file")
        retrying = False
        while True:
            try:
                # The server may appear after the follower or restore its database while stopped.
                with contextlib.closing(sqlite3.connect(uri, uri=True, timeout=15)) as db:
                    change = follow_once(db, Path(args.counter_log), args.proxy)
                if any(change.values()):
                    print(json.dumps(change), flush=True)
                retrying = False
            except (OSError, sqlite3.OperationalError):
                if not retrying:
                    print("Delivery source temporarily unavailable. Retrying.", file=sys.stderr, flush=True)
                retrying = True
            time.sleep(2)
    with contextlib.closing(sqlite3.connect(uri, uri=True, timeout=15)) as db:
        source = contextlib.nullcontext(sys.stdin.buffer) if args.counter_log == "-" else open(args.counter_log, "rb")
        with source as lines:
            while line := lines.readline(counter_limit(args.proxy)):
                if not line.endswith(b"\n"):
                    raise ValueError("Incomplete or oversized proxy counter")
                counts[ingest(db, line, args.proxy)] += 1
    print(json.dumps(counts))
    return int(bool(counts["conflict"]))


if __name__ == "__main__":
    sys.exit(main())
