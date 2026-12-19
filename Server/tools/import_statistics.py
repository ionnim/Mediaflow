"""Import supported backup projections into an initialized offline Mediaflow database copy."""
import argparse
import csv
from datetime import datetime
import json
import re
import sqlite3
import sys
import uuid
from pathlib import Path


NO_ID = uuid.UUID(int=0).hex
TRACEARR_COLUMNS = "source_server_id record_id user_id item_id started_at stopped_at duration_ms client method".split()


def tracearr_schema(name):
    bundled = Path(__file__).with_name(name)
    if not bundled.is_file():
        bundled = bundled.parents[1] / "Mediaflow" / "Statistics" / name
    return bundled.read_text(encoding="utf-8")


def uid(value):
    parsed = uuid.UUID(str(value))
    if not parsed.int:
        raise ValueError("Empty identifier")
    return parsed.hex


def utc_ms(raw):
    # Playback Reporting often stores a local date without an offset. Keep its original spelling.
    if not isinstance(raw, str):
        return None
    try:
        value = raw.removesuffix("Z") + "+00:00" if raw.endswith("Z") else raw
        # PostgreSQL prints +00; Python 3.9 requires the explicit minutes.
        offset = re.search(r"([+-]\d{2})(\d{2})?$", value) if len(value) > 10 else None
        if offset:
            value = value[:offset.start()] + offset[1] + ":" + (offset[2] or "00")
        value = re.sub(r"(?<=:\d{2})\.(\d{1,5})(?=[+-]|$)", lambda m: "." + m[1].ljust(6, "0"), value)
        dt = datetime.fromisoformat(value)
        return int(dt.timestamp() * 1000) if dt.utcoffset() is not None else None
    except (ValueError, TypeError):
        return None


def optional_id(value):
    try:
        return uid(value)
    except (ValueError, TypeError):
        return None


def source_rows(source, backup, origin):
    if source == "playbackReporting":
        conn = sqlite3.connect(backup.resolve().as_uri() + "?mode=ro", uri=True)
        try:
            for key, user, item, start, duration, client, method in conn.execute("""
                SELECT rowid, UserId, ItemId, DateCreated, PlayDuration, ClientName, PlaybackMethod
                FROM PlaybackActivity ORDER BY rowid
            """):
                ms = duration * 1000 if type(duration) is int and duration >= 0 else None
                yield "session", (str(key), uid(user), uid(item), start, utc_ms(start), None, ms, client, method), None, None
        finally:
            conn.close()
    else:
        with backup.open(newline="", encoding="utf-8") as file:
            table = csv.DictReader(file)
            expected = TRACEARR_COLUMNS + ["bitrate_kbps"]
            if table.fieldnames not in (TRACEARR_COLUMNS, expected, expected + ["record_type", "facts"]):
                raise ValueError("Unsupported Tracearr projection")
            for r in table:
                if uid(r["source_server_id"]) != origin:
                    raise ValueError("Cross-server row")
                if None in r or any(value is None for value in r.values()):
                    raise ValueError("Incomplete Tracearr projection")
                kind = r.get("record_type", "session")
                facts = json.loads(r["facts"]) if "facts" in r else None
                if "facts" in r and not isinstance(facts, dict):
                    raise ValueError("Expected a Tracearr statistics object")
                key = uid(r["record_id"])
                viewer, item = optional_id(r["user_id"]), optional_id(r["item_id"])
                start = utc_ms(r["started_at"])
                if kind == "download":
                    end = utc_ms(r["stopped_at"])
                    if start is None or end is None or end < start:
                        raise ValueError("Invalid Tracearr download timestamps")
                    yield kind, (key, viewer, item or NO_ID, start, end), None, facts
                    continue
                if kind == "library":
                    if start is None or not (1 <= len(r["item_id"]) <= 100):
                        raise ValueError("Invalid Tracearr library snapshot")
                    yield kind, (key, r["item_id"], start), None, facts
                    continue
                if kind != "session":
                    raise ValueError("Unsupported Tracearr record type")
                duration = int(r["duration_ms"]) if r["duration_ms"] else None
                if duration is not None and duration < 0:
                    duration = None
                stop = r["stopped_at"] or None
                if (ended_ms := utc_ms(stop)) is not None:
                    facts = {**(facts or {}), "ended_utc_ms": ended_ms}
                if not stop and duration is not None:
                    # Preserve the source's provisional duration separately from final watch time.
                    facts = {**(facts or {}), "provisional_duration_ms": duration}
                    facts.pop("duration_ms", None)
                    duration = None
                bitrate = int(r["bitrate_kbps"]) if r.get("bitrate_kbps") else 0
                if bitrate > 2_147_483_647:
                    raise ValueError("Invalid Tracearr bitrate")
                yield kind, (key, viewer or NO_ID, item or NO_ID, r["started_at"],
                             start, stop, duration,
                             r["client"] or None, r["method"] or None), bitrate if bitrate > 0 else None, facts


def merged_value(previous, incoming, missing=None):
    if incoming == missing or previous == incoming:
        return previous
    if previous == missing:
        return incoming
    raise ValueError("Conflicting source row; batch rolled back")


def merged_date(previous, incoming):
    if previous and incoming and utc_ms(previous) is not None and utc_ms(previous) == utc_ms(incoming):
        return previous
    return merged_value(previous, incoming)


def merge_tracearr_session(previous, incoming):
    viewer = merged_value(previous[3], incoming[3], NO_ID)
    item = merged_value(previous[4], incoming[4], NO_ID)
    start = merged_date(previous[5] or None, incoming[5] or None)
    started_ms = merged_value(previous[6], incoming[6])
    if not previous[7] and incoming[7]:
        # A completed export can correct provisional duration and decisions from an open session.
        outcome = (*incoming[7:9], incoming[9] or previous[9], incoming[10] or previous[10])
    elif previous[7] and incoming[7]:
        outcome = (merged_date(previous[7], incoming[7]),
                   *(merged_value(old, new) for old, new in zip(previous[8:], incoming[8:])))
    elif previous[7]:
        outcome = previous[7:]
    else:
        # A backup has no ordering for provisional progress. Keep it until it has an actual end.
        outcome = (None, *(old if old is not None else new for old, new in zip(previous[8:], incoming[8:])))
    return (*previous[:3], viewer, item, start, started_ms, *outcome)


def encode_facts(facts):
    return json.dumps(facts, sort_keys=True, separators=(",", ":"), ensure_ascii=False, allow_nan=False)


def merge_session_facts(db, row, incoming, previously_finished, incoming_finished):
    if previously_finished and not incoming_finished:
        return False
    old = db.execute("""SELECT facts FROM mf_import_tracearr_session
        WHERE source=? AND origin_server=? AND origin_id=?""", row[:3]).fetchone()
    known = json.loads(old[0]) if old else {}
    previous_seen = utc_ms(known.get("last_seen_at"))
    incoming_seen = utc_ms(incoming.get("last_seen_at"))
    newer = incoming_seen is not None and (previous_seen is None or incoming_seen > previous_seen)
    replace = incoming_finished and not previously_finished or incoming_finished == previously_finished and newer
    merged = {**known, **incoming} if replace else {**incoming, **known}
    value = encode_facts(merged)
    if not old or old[0] != value:
        db.execute("""INSERT INTO mf_import_tracearr_session VALUES (?,?,?,?)
            ON CONFLICT(source,origin_server,origin_id) DO UPDATE SET facts=excluded.facts""", (*row[:3], value))
        return True
    return False


def import_sidecar(db, kind, origin, record, facts):
    key = (origin, record[0])
    if kind == "download":
        viewer, item, first, last = record[1:]
        old = db.execute("""SELECT viewer,item,first_seen,last_seen,facts FROM mf_import_tracearr_download
            WHERE origin_server=? AND origin_id=?""", key).fetchone()
        if old:
            viewer = merged_value(old[0], viewer)
            item = merged_value(old[1], item, NO_ID)
            first = merged_value(old[2], first)
            known = json.loads(old[4])
            facts = {**known, **facts} if last > old[3] else {**facts, **known}
            last = max(last, old[3])
        new = (viewer, item, first, last, encode_facts(facts))
        if old != new:
            db.execute("""INSERT INTO mf_import_tracearr_download VALUES (?,?,?,?,?,?,?)
                ON CONFLICT(origin_server,origin_id) DO UPDATE SET viewer=excluded.viewer,item=excluded.item,
                last_seen=excluded.last_seen,facts=excluded.facts""", (*key, *new))
    else:
        library, stamp = record[1:]
        old = db.execute("""SELECT library,stamp,facts FROM mf_import_tracearr_library
            WHERE origin_server=? AND origin_id=?""", key).fetchone()
        if old:
            library = merged_value(old[0], library)
            stamp = merged_value(old[1], stamp)
            known = json.loads(old[2])
            facts = {**facts, **known}
        new = (library, stamp, encode_facts(facts))
        if old != new:
            db.execute("""INSERT INTO mf_import_tracearr_library VALUES (?,?,?,?,?)
                ON CONFLICT(origin_server,origin_id) DO UPDATE SET facts=excluded.facts""", (*key, *new))
    return "new" if old is None else "same" if old == new else "updated"


def migrate(source, backup, target, server, *, existing_only=False, changes=None):
    origin = uid(server)
    # A backup of the initialized plugin database retains its server-specific parent directory.
    if target.name != "mediaflow.db" or target.parent.name.lower() != origin:
        raise ValueError("Target must be a copy in its original server-ID directory")
    db = sqlite3.connect(target.resolve().as_uri() + "?mode=rw", uri=True)
    added = repeated = bitrates_added = 0
    bitrate_schema_ready = False
    history_schema_ready = False
    detail = dict(sessionsUpdated=0, sessionFactsUpdated=0,
                  downloadNew=0, downloadUpdated=0, downloadSame=0, libraryNew=0, libraryUpdated=0, librarySame=0)
    try:
        db.execute("PRAGMA foreign_keys=ON")
        with db:
            db.execute("BEGIN IMMEDIATE")
            for kind, record, bitrate, facts in source_rows(source, backup, origin):
                if facts is not None and not history_schema_ready:
                    schema = tracearr_schema("TracearrHistorySchema.sql")
                    for statement in schema.split(";"):
                        if statement.strip():
                            db.execute(statement)
                    history_schema_ready = True
                if kind != "session":
                    if not existing_only:
                        change = import_sidecar(db, kind, origin, record, facts)
                        detail[kind + change.title()] += 1
                    continue
                row = (source, origin, *record)
                incoming_finished = bool(row[7])
                existing = db.execute("""SELECT source,origin_server,origin_id,viewer,item,started_raw,
                    started_utc_ms,stopped_raw,duration_ms,client,method FROM mf_import_history
                    WHERE source=? AND origin_server=? AND origin_id=?""", row[:3]).fetchone()
                if existing == row:
                    repeated += 1
                elif existing is None:
                    if existing_only:
                        continue
                    db.execute("INSERT INTO mf_import_history VALUES (?,?,?,?,?,?,?,?,?,?,?)", row)
                    added += 1
                elif source == "tracearr":
                    row = merge_tracearr_session(existing, row)
                    repeated += 1
                    if row != existing:
                        db.execute("""UPDATE mf_import_history SET viewer=?,item=?,started_raw=?,started_utc_ms=?,
                            stopped_raw=?,duration_ms=?,client=?,method=? WHERE source=? AND origin_server=? AND origin_id=?""",
                                   (*row[3:], *row[:3]))
                        detail["sessionsUpdated"] += 1
                else:
                    raise ValueError("Conflicting source row; batch rolled back")
                previously_finished = bool(existing and existing[7])
                if facts is not None and merge_session_facts(db, row, facts, previously_finished, incoming_finished):
                    detail["sessionFactsUpdated"] += 1
                if bitrate is not None and (incoming_finished or not previously_finished):
                    if not bitrate_schema_ready:
                        if db.execute("SELECT 1 FROM sqlite_schema WHERE name='mf_import_tracearr_bitrate' AND type='table'").fetchone() is None:
                            db.execute(tracearr_schema("TracearrBitrateSchema.sql"))
                        bitrate_schema_ready = True
                    stored = db.execute("""SELECT bitrate_kbps FROM mf_import_tracearr_bitrate
                        WHERE source=? AND origin_server=? AND origin_id=?""", row[:3]).fetchone()
                    if stored is None:
                        db.execute("""INSERT INTO mf_import_tracearr_bitrate(source,origin_server,origin_id,bitrate_kbps)
                            VALUES (?,?,?,?)""", (*row[:3], bitrate))
                        bitrates_added += 1
                    elif stored != (bitrate,) and previously_finished and incoming_finished:
                        raise ValueError("Conflicting Tracearr bitrate; batch rolled back")
                    elif stored != (bitrate,) and incoming_finished:
                        db.execute("""UPDATE mf_import_tracearr_bitrate SET bitrate_kbps=?
                            WHERE source=? AND origin_server=? AND origin_id=?""", (bitrate, *row[:3]))
                        detail["sessionFactsUpdated"] += 1
    finally:
        db.close()
    if changes is not None:
        changes.update(detail)
    return added, repeated, bitrates_added


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("source", choices=["playbackReporting", "tracearr"])
    cli.add_argument("backup", type=Path)
    cli.add_argument("target_copy", type=Path)
    cli.add_argument("source_server_id")
    cli.add_argument("--existing-only", action="store_true", help="only enrich sessions that have already been imported")
    args = cli.parse_args()
    try:
        inserted, duplicate, bitrates = migrate(args.source, args.backup, args.target_copy, args.source_server_id,
                                                existing_only=args.existing_only)
    except (ValueError, TypeError, sqlite3.Error, OSError, csv.Error) as error:
        sys.exit(f"Import failed ({type(error).__name__}); batch rolled back.")
    print(f"Inserted {inserted}, already imported {duplicate}. Tracearr bitrates added: {bitrates}.")
