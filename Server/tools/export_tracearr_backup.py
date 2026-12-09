"""Export Mediaflow's projection from a Tracearr backup or a read-only database snapshot."""

import argparse
from collections import Counter
import csv
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
import uuid
from zipfile import BadZipFile, ZipFile, is_zipfile

from transfer_tracearr import TransferError, export_history, find_database


def postgres_error(stderr):
    # PostgreSQL may put session contents in CONTEXT and passwords in failing SQL. Report known error
    # classes from the diagnostic line while discarding all SQL, table rows, paths and identifiers.
    for line in stderr.decode(encoding="utf-8", errors="replace").splitlines():
        match = re.search(r"(?:error|fatal):\s+(.+)", line, re.I)
        if not match:
            continue
        error = match[1].lower()
        for pattern, description in (
            (r"unsupported version .* in file header", "This pg_restore is older than the archive format."),
            (r"out of shared memory|out of memory|could not resize shared memory", "The temporary server ran out of memory or shared locks."),
            (r"no space left on device|disk full", "The Docker disk is full."),
            (r"permission denied.*input file|could not open input file.*permission denied", "The temporary server could not read its archive file."),
            (r"unexpected end of (?:file|input)|could not read from input file|corrupt|decompression failed", "PostgreSQL could not read the complete archive."),
            (r"extension .* is not available|could not open extension control file|version .* of extension .* is not available|extension .* has no installation script", "The backup needs a PostgreSQL extension version absent from the local Docker image."),
            (r"(unrecognized configuration parameter|invalid value for parameter).*", "The temporary PostgreSQL image rejected a setting used by the backup."),
            (r"role .* does not exist", "The backup contains a database role absent from the temporary server."),
            (r"invalid memory alloc request|compressed data mode|could not (?:decompress|read) compressed|only option not supported", "TimescaleDB could not load a hypertable or a compressed chunk."),
            (r"duplicate key value|already exists", "PostgreSQL found a conflicting object or row while restoring."),
            (r"invalid byte sequence|character .* has no equivalent", "The archive includes data incompatible with the database encoding."),
            (r"copy failed for table|missing data for column|extra data after last expected column", "An archived table failed to load into PostgreSQL."),
        ):
            if re.search(pattern, error):
                return description
    return "The database restore failed before a session projection could be exported."


def docker(args, step, *, timeout=60, stdin=None, describe_pg=False):
    result = subprocess.run(["docker", *args], stdin=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)
    if result.returncode:
        detail = f" {postgres_error(result.stderr)}" if describe_pg else ""
        raise TransferError(step + detail)
    return result.stdout


def unpack_backup(backup, target):
    if is_zipfile(backup):
        with ZipFile(backup) as source:
            if source.namelist().count("database.dump") != 1 or source.namelist().count("metadata.json") > 1:
                raise TransferError("Expected one database.dump in the Tracearr backup ZIP.")
            metadata = {}
            if "metadata.json" in source.namelist():
                entry = source.getinfo("metadata.json")
                if entry.file_size > 64 * 1024:
                    raise TransferError("Unexpected Tracearr backup metadata size.")
                metadata = json.loads(source.read(entry))
            with source.open("database.dump") as dump, target.open("wb") as output:
                shutil.copyfileobj(dump, output, length=1024 * 1024)
            return metadata.get("timescaledbVersion") or metadata.get("timescaleVersion") or metadata.get("timescaleDbVersion")
    shutil.copyfile(backup, target)
    return None


def local_image(container, image):
    command = ["image", "inspect", "--format", "{{.Id}}", image] if image else [
        "container", "inspect", "--format", "{{.Image}}", container]
    value = docker(command, "Tracearr's local database image was not found. Specify the locally installed image.").decode().strip()
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", value):
        raise TransferError("Unexpected ID for the local Tracearr database image.")
    return value


def wait_for_postgres(container, role):
    until = time.monotonic() + 90
    while time.monotonic() < until:
        # The init container's temporary PostgreSQL listens on a Unix socket only.
        result = subprocess.run(["docker", "exec", container, "pg_isready", "-h", "127.0.0.1", "-U", role],
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10)
        if result.returncode == 0:
            return
        time.sleep(1)
    raise TransferError("The isolated PostgreSQL copy did not start.")


def restore_projection(dump, version, image, origin, output, role="tracearr"):
    name = "mediaflow-tracearr-copy-" + uuid.uuid4().hex[:12]
    database = "mediaflow_restore"
    docker(["run", "--detach", "--network", "none", "--name", name,
            "--env", "POSTGRES_HOST_AUTH_METHOD=trust", "--env", f"POSTGRES_USER={role}",
            image, "postgres", "-c", "max_locks_per_transaction=4096", "-c", "timescaledb.telemetry_level=off",
            "-c", "timescaledb.license=timescale", "-c", "timescaledb.max_tuples_decompressed_per_dml_transaction=0"],
           "Could not start the isolated PostgreSQL copy.")
    try:
        wait_for_postgres(name, role)
        base = ["exec", "--env", "LC_ALL=C", name]
        archive = "/tmp/mediaflow.dump"
        with dump.open("rb") as handle:
            # The process that will open the archive creates the file, regardless of Windows file modes.
            docker(["exec", "-i", name, "sh", "-c", "umask 077; cat > /tmp/mediaflow.dump"],
                   "Could not copy the archive into the disposable container.", timeout=600, stdin=handle, describe_pg=True)
        listing = docker([*base, "pg_restore", "--list", archive], "Could not read the Tracearr archive catalog.", describe_pg=True)
        docker([*base, "createdb", "--no-password", "-U", role, "--template=template0", database],
               "Could not create the disposable database.", describe_pg=True)

        def sql(statement):
            return docker([*base, "psql", "-XqwAt", "-v", "ON_ERROR_STOP=1", "-U", role, "-d", database,
                           "-c", statement], "Could not prepare or finalize the isolated copy.", describe_pg=True).decode().strip()

        dump_version = re.search(rb"^;\s*Dumped from database version:\s*(\d+)(?:\.\d+)?", listing, re.M)
        target_version = int(sql("SHOW server_version_num")) // 10000
        if dump_version and int(dump_version[1]) > target_version:
            raise TransferError(f"The backup is from PostgreSQL {int(dump_version[1])}, but the isolated image runs PostgreSQL {target_version}.")

        timescale = sql("SELECT default_version FROM pg_available_extensions WHERE name='timescaledb'")
        if version and not timescale:
            raise TransferError("The local PostgreSQL image lacks the TimescaleDB extension required by this backup.")
        if timescale:
            if version and not re.fullmatch(r"\d+\.\d+\.\d+", version):
                raise TransferError("Unsupported TimescaleDB version in the backup.")
            requested = f" VERSION '{version}'" if version else ""
            sql("CREATE EXTENSION timescaledb" + requested)
            sql("SELECT timescaledb_pre_restore()")
        # A failed restore is discarded with the entire container. Use per-command transactions so a
        # large Timescale archive does not hold all its relation locks until the end of the restore.
        docker([*base, "pg_restore", "--no-password", "--no-owner", "--no-acl", "--no-tablespaces", "--exit-on-error",
                "-U", role, "-d", database, archive], "Restore failed in the isolated copy.", timeout=900, describe_pg=True)
        if timescale:
            if version and version != timescale:
                sql("ALTER EXTENSION timescaledb UPDATE")
            sql("SELECT timescaledb_post_restore()")
        export_history(name, role, database, origin, output)
    finally:
        # This name is generated here and never identifies the live database.
        restoring_failed = sys.exc_info()[0] is not None
        try:
            docker(["rm", "-f", "-v", name], "Could not remove the disposable PostgreSQL container.")
        except (TransferError, OSError, subprocess.TimeoutExpired):
            if not restoring_failed:
                raise
            print(f"Could not remove disposable container {name}.", file=sys.stderr)


def run(args):
    _, origin = find_database(args.jellyfin_data, args.server_id)
    output = args.output.resolve()
    if output.exists():
        raise TransferError("Choose a new path for the temporary Tracearr CSV.")
    with tempfile.TemporaryDirectory(prefix="mediaflow-tracearr-restore-", dir=output.parent) as directory:
        work = Path(directory)
        csv_copy = work / "history.csv"
        if args.backup:
            image = local_image(args.container, args.image)
            dump = work / "database.dump"
            version = unpack_backup(args.backup, dump)
            with dump.open("rb") as handle:
                if handle.read(5) != b"PGDMP":
                    raise TransferError("Expected a Tracearr ZIP or a custom-format pg_dump archive.")
            restore_projection(dump, version, image, origin, csv_copy, role=args.pg_user)
        else:
            # COPY reads one PostgreSQL statement snapshot and exports just the requested fields.
            export_history(args.container, args.pg_user, args.pg_database, origin, csv_copy)
        with csv_copy.open(encoding="utf-8", newline="") as handle:
            counts = Counter(row.get("record_type", "session") for row in csv.DictReader(handle))
        if not counts:
            raise TransferError("No Tracearr records in this source match the Jellyfin server ID.")
        csv_copy.replace(output)
        source = "backup copy" if args.backup else "read-only snapshot"
        print(f"Tracearr {source}: {counts['session']} sessions, {counts['download']} downloads, "
              f"{counts['library']} library snapshots for this Jellyfin server.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--jellyfin-data", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--server-id")
    parser.add_argument("--backup", type=Path, help="Tracearr backup ZIP or custom-format pg_dump archive")
    parser.add_argument("--container", default="tracearr-db")
    parser.add_argument("--image", help="locally installed PostgreSQL/TimescaleDB image matching the backup")
    parser.add_argument("--pg-user", default="tracearr")
    parser.add_argument("--pg-database", default="tracearr")
    args = parser.parse_args()
    try:
        run(args)
    except TransferError as error:
        sys.exit(str(error))
    except (OSError, ValueError, TypeError, AttributeError, BadZipFile, subprocess.TimeoutExpired) as error:
        sys.exit(f"Tracearr backup export stopped ({type(error).__name__}).")


if __name__ == "__main__":
    main()
