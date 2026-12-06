"""Import supported backup projections into an initialized offline Mediaflow database copy."""
import argparse
import csv
from datetime import datetime
import sqlite3
import sys
import uuid
from pathlib import Path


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
        dt = datetime.fromisoformat(raw.replace("Z", "+00:00"))
        return int(dt.timestamp() * 1000) if dt.utcoffset() is not None else None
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
                yield str(key), uid(user), uid(item), start, utc_ms(start), None, ms, client, method
        finally:
            conn.close()
    else:
        with backup.open(newline="", encoding="utf-8") as file:
            table = csv.DictReader(file)
            expected = "source_server_id record_id user_id item_id started_at stopped_at duration_ms client method".split()
            if table.fieldnames != expected:
                raise ValueError("Unsupported Tracearr projection")
            for r in table:
                if uid(r["source_server_id"]) != origin:
                    raise ValueError("Cross-server row")
                duration = int(r["duration_ms"]) if r["duration_ms"] else None
                yield (uid(r["record_id"]), uid(r["user_id"]), uid(r["item_id"]), r["started_at"],
                       utc_ms(r["started_at"]), r["stopped_at"] or None,
                       duration if duration is not None and duration >= 0 else None,
                       r["client"] or None, r["method"] or None)


def migrate(source, backup, target, server):
    origin = uid(server)
    # A backup of the initialized plugin database retains its server-specific parent directory.
    if target.name != "mediaflow.db" or target.parent.name.lower() != origin:
        raise ValueError("Target must be a copy in its original server-ID directory")
    db = sqlite3.connect(target.resolve().as_uri() + "?mode=rw", uri=True)
    added = repeated = 0
    try:
        with db:
            db.execute("BEGIN IMMEDIATE")
            for record in source_rows(source, backup, origin):
                row = (source, origin) + record
                existing = db.execute("""SELECT source,origin_server,origin_id,viewer,item,started_raw,
                    started_utc_ms,stopped_raw,duration_ms,client,method FROM mf_import_history
                    WHERE source=? AND origin_server=? AND origin_id=?""", row[:3]).fetchone()
                if existing == row:
                    repeated += 1
                elif existing is None:
                    db.execute("INSERT INTO mf_import_history VALUES (?,?,?,?,?,?,?,?,?,?,?)", row)
                    added += 1
                else:
                    raise ValueError("Conflicting source row; batch rolled back")
    finally:
        db.close()
    return added, repeated


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("source", choices=["playbackReporting", "tracearr"])
    cli.add_argument("backup", type=Path)
    cli.add_argument("target_copy", type=Path)
    cli.add_argument("source_server_id")
    args = cli.parse_args()
    try:
        inserted, duplicate = migrate(args.source, args.backup, args.target_copy, args.source_server_id)
    except (ValueError, TypeError, sqlite3.Error, OSError, csv.Error) as error:
        sys.exit(f"Import failed ({type(error).__name__}); batch rolled back.")
    print(f"Inserted {inserted}, already imported {duplicate}")
