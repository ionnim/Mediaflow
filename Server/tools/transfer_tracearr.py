#!/usr/bin/env python3
"""Verify and transfer all available Tracearr statistics for this Jellyfin server."""

import argparse
from contextlib import closing
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile

from import_statistics import NO_ID, migrate, uid


EXPORT_SQL = Path(__file__).with_name("export_tracearr_stats.sql")


class TransferError(Exception):
    """A message that can be shown without exposing source rows or credentials."""


def find_database(jellyfin_data, server_id):
    root = jellyfin_data.resolve(strict=True) / "data" / "mediaflow"
    if server_id:
        candidates = [root / uid(server_id) / "mediaflow.db"]
    else:
        candidates = list(root.glob("*/mediaflow.db"))
    if len(candidates) != 1 or not candidates[0].is_file():
        raise TransferError("Expected one initialized Mediaflow database. Specify --server-id if there are several.")
    target = candidates[0]
    return target, uid(target.parent.name)


def backup_database(source, destination):
    with closing(sqlite3.connect(source.resolve().as_uri() + "?mode=ro", uri=True, timeout=15)) as old:
        with closing(sqlite3.connect(destination, timeout=15)) as new:
            old.backup(new)
            if new.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
                raise TransferError("The SQLite copy did not pass quick_check")


def export_history(container, role, database, server_id, output):
    command = [
        "docker", "exec", "-i", "--env",
        "PGOPTIONS=-c default_transaction_read_only=on -c timezone=UTC -c statement_timeout=120000",
        container, "psql", "-X", "-q", "--no-password", "-U", role, "-d", database,
        "-v", "ON_ERROR_STOP=1", "-v", f"source_server_id={server_id}", "-f", "-",
    ]
    with EXPORT_SQL.open("rb") as sql, output.open("wb") as csv:
        result = subprocess.run(command, stdin=sql, stdout=csv, stderr=subprocess.PIPE, timeout=135)
    if result.returncode:
        raise TransferError("Tracearr export failed. Verify the database container and its schema.")


def require_stopped_jellyfin():
    if sys.platform != "win32":
        raise TransferError("Use --apply on the Windows host containing the original Jellyfin data")
    check = subprocess.run(
        ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command",
         "$s = Get-Service -Name JellyfinServer -ErrorAction Stop; "
         "if ($s.Status -ne 'Stopped') { exit 1 }"],
        capture_output=True, timeout=15,
    )
    if check.returncode:
        raise TransferError("Stop JellyfinServer before applying the migration")


def backup_before_write(target, origin, jellyfin_data, backup_dir, prefix):
    require_stopped_jellyfin()
    backup_root = backup_dir.resolve()
    if backup_root.is_relative_to(jellyfin_data.resolve()):
        raise TransferError("Keep the rollback copy outside the Jellyfin Data directory")
    backup_root.mkdir(parents=True, exist_ok=True)
    backup = Path(tempfile.mkdtemp(prefix=prefix, dir=backup_root)) / origin
    backup.mkdir()
    backup_database(target, backup / "mediaflow.db")
    print(f"Rollback copy: {backup}", flush=True)


def archive_summary(database, origin):
    with closing(sqlite3.connect(database.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        sessions, unfinished, unlinked, first, last, months = db.execute("""
            SELECT count(*),count(*) FILTER(WHERE stopped_raw IS NULL),count(*) FILTER(WHERE viewer=? OR item=?),
                   min(date(started_utc_ms/1000.0,'unixepoch')),max(date(started_utc_ms/1000.0,'unixepoch')),
                   count(DISTINCT strftime('%Y-%m',started_utc_ms/1000.0,'unixepoch'))
            FROM mf_import_history WHERE source='tracearr' AND origin_server=?
            """, (NO_ID, NO_ID, origin)).fetchone()
        optional_counts = []
        for suffix, label in (("download", "downloads"), ("library", "library snapshots")):
            table = "mf_import_tracearr_" + suffix
            count = db.execute(f"SELECT count(*) FROM {table} WHERE origin_server=?", (origin,)).fetchone()[0] \
                if db.execute("SELECT 1 FROM sqlite_schema WHERE name=? AND type='table'", (table,)).fetchone() else 0
            optional_counts.append(f"{count} {label}")
    return (f"Tracearr archive: {sessions} sessions, {unfinished} without a stop, {unlinked} with unresolved IDs, "
            f"{', '.join(optional_counts)}. Session dates (UTC): {first or 'unknown'} to {last or 'unknown'}, "
            f"{months} calendar months with sessions.")


def extra_report(changes):
    entries = ", ".join(f"{entity}: {changes[kind + 'New']} new, {changes[kind + 'Updated']} updated, "
                        f"{changes[kind + 'Same']} already imported"
                        for entity, kind in (("downloads", "download"), ("library snapshots", "library")))
    return (f"Tracearr: {changes['sessionsUpdated']} session rows enriched, "
            f"{changes['sessionFactsUpdated']} session details written or enriched. {entries}.")


def run(args):
    target, origin = find_database(args.jellyfin_data, args.server_id)
    if args.backup_only:
        backup_before_write(target, origin, args.jellyfin_data, args.backup_dir, "before-mediaflow-db-")
        return
    with tempfile.TemporaryDirectory(prefix="mediaflow-tracearr-") as work:
        exported = Path(work) / "history.csv"
        if args.source_csv:
            shutil.copyfile(args.source_csv, exported)
        else:
            export_history(args.container, args.pg_user, args.pg_database, origin, exported)

        copy_dir = Path(work) / origin
        copy_dir.mkdir()
        copy = copy_dir / "mediaflow.db"
        backup_database(target, copy)
        initial = {}
        inserted, repeated, bitrates = migrate("tracearr", exported, copy, origin, existing_only=args.existing_only, changes=initial)
        total = inserted + repeated
        extra_count = sum(initial[kind + suffix] for kind in ("download", "library") for suffix in ("New", "Updated", "Same"))
        if total + extra_count == 0:
            raise TransferError("No eligible Tracearr sessions or snapshots matched the Mediaflow database")
        recheck = {}
        repeated_result = migrate("tracearr", exported, copy, origin, existing_only=args.existing_only, changes=recheck)
        if repeated_result != (0, total, 0) or sum(recheck[kind + "Same"] for kind in ("download", "library")) != extra_count \
                or any(value for key, value in recheck.items() if not key.endswith("Same")):
            raise TransferError("Verification of a repeated import failed")
        scope = "matching source sessions" if args.existing_only else "source sessions"
        print(f"Verified on a copy: {total} {scope}, {inserted} new, {repeated} already imported.")
        print(f"Tracearr bitrates added on the copy: {bitrates}.")
        print(extra_report(initial))
        print(archive_summary(copy, origin))

        if not args.apply:
            return
        backup_before_write(target, origin, args.jellyfin_data, args.backup_dir, "before-tracearr-")
        applied = {}
        inserted, repeated, bitrates = migrate("tracearr", exported, target, origin, existing_only=args.existing_only, changes=applied)
        print(f"Applied: {inserted} new, {repeated} already imported. Tracearr bitrates added: {bitrates}.")
        print(extra_report(applied))
        print(archive_summary(target, origin))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--jellyfin-data", type=Path, required=True, help="Jellyfin --datadir")
    parser.add_argument("--server-id", help="Jellyfin SystemId if more than one database is present")
    parser.add_argument("--source-csv", type=Path, help="Use a CSV produced by export_tracearr_stats.sql")
    parser.add_argument("--existing-only", action="store_true", help="enrich imported sessions without adding new ones")
    parser.add_argument("--container", default="tracearr-db")
    parser.add_argument("--pg-user", default="tracearr")
    parser.add_argument("--pg-database", default="tracearr")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--apply", action="store_true", help="Apply with JellyfinServer stopped on Windows")
    mode.add_argument("--backup-only", action="store_true", help="Back up Mediaflow with JellyfinServer stopped, without contacting Tracearr")
    parser.add_argument("--backup-dir", type=Path, help="Required with --apply or --backup-only. Must be outside Jellyfin Data")
    args = parser.parse_args()
    if (args.apply or args.backup_only) and args.backup_dir is None:
        parser.error("--apply and --backup-only require --backup-dir")
    try:
        run(args)
    except TransferError as error:
        sys.exit(str(error))
    except (OSError, ValueError, TypeError, sqlite3.Error, subprocess.TimeoutExpired) as error:
        sys.exit(f"Tracearr transfer stopped ({type(error).__name__}).")


if __name__ == "__main__":
    main()
