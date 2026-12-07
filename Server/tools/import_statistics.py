"""Import supported backup projections into an initialized offline Mediaflow database copy."""
import argparse
import csv
from datetime import datetime
import sqlite3
import sys
import uuid
from pathlib import Path


def tracearr_bitrate_schema():
    bundled = Path(__file__).with_name("TracearrBitrateSchema.sql")
    if not bundled.is_file():
        bundled = bundled.parents[1] / "Mediaflow/Statistics/TracearrBitrateSchema.sql"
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
                yield str(key), uid(user), uid(item), start, utc_ms(start), None, ms, client, method, None
        finally:
            conn.close()
    else:
        with backup.open(newline="", encoding="utf-8") as file:
            table = csv.DictReader(file)
            expected = "source_server_id record_id user_id item_id started_at stopped_at duration_ms client method".split()
            if table.fieldnames not in (expected, expected + ["bitrate_kbps"]):
                raise ValueError("Unsupported Tracearr projection")
            for r in table:
                if uid(r["source_server_id"]) != origin:
                    raise ValueError("Cross-server row")
                duration = int(r["duration_ms"]) if r["duration_ms"] else None
                bitrate = int(r["bitrate_kbps"]) if r.get("bitrate_kbps") else 0
                if bitrate > 2_147_483_647:
                    raise ValueError("Invalid Tracearr bitrate")
                yield (uid(r["record_id"]), uid(r["user_id"]), uid(r["item_id"]), r["started_at"],
                       utc_ms(r["started_at"]), r["stopped_at"] or None,
                       duration if duration is not None and duration >= 0 else None,
                       r["client"] or None, r["method"] or None, bitrate if bitrate > 0 else None)


def migrate(source, backup, target, server, *, existing_only=False):
    origin = uid(server)
    # A backup of the initialized plugin database retains its server-specific parent directory.
    if target.name != "mediaflow.db" or target.parent.name.lower() != origin:
        raise ValueError("Target must be a copy in its original server-ID directory")
    db = sqlite3.connect(target.resolve().as_uri() + "?mode=rw", uri=True)
    added = repeated = bitrates_added = 0
    bitrate_schema_ready = False
    try:
        db.execute("PRAGMA foreign_keys=ON")
        with db:
            db.execute("BEGIN IMMEDIATE")
            for *record, bitrate in source_rows(source, backup, origin):
                row = (source, origin, *record)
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
                else:
                    raise ValueError("Conflicting source row; batch rolled back")
                if bitrate is not None:
                    if not bitrate_schema_ready:
                        if db.execute("SELECT 1 FROM sqlite_schema WHERE name='mf_import_tracearr_bitrate' AND type='table'").fetchone() is None:
                            db.execute(tracearr_bitrate_schema())
                        bitrate_schema_ready = True
                    stored = db.execute("""SELECT bitrate_kbps FROM mf_import_tracearr_bitrate
                        WHERE source=? AND origin_server=? AND origin_id=?""", row[:3]).fetchone()
                    if stored is None:
                        db.execute("""INSERT INTO mf_import_tracearr_bitrate(source,origin_server,origin_id,bitrate_kbps)
                            VALUES (?,?,?,?)""", (*row[:3], bitrate))
                        bitrates_added += 1
                    elif stored != (bitrate,):
                        raise ValueError("Conflicting Tracearr bitrate; batch rolled back")
    finally:
        db.close()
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
