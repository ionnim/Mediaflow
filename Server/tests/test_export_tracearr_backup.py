import json
from pathlib import Path
import sys
import tempfile
import unittest
from argparse import Namespace
from unittest.mock import patch
from zipfile import ZipFile

SERVER = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SERVER / "tools"))
import export_tracearr_backup as exporter


class TracearrBackupExportTests(unittest.TestCase):
    def test_reads_only_the_dump_and_metadata_from_the_zip(self):
        with tempfile.TemporaryDirectory() as work:
            path = Path(work)
            backup = path / "fixture.zip"
            target = path / "output.dump"
            with ZipFile(backup, "w") as archive:
                archive.writestr("database.dump", b"PGDMP test projection")
                archive.writestr("metadata.json", json.dumps({"timescaledbVersion": "2.25.0"}))
                archive.writestr("unrelated.txt", "not part of the restore")
            self.assertEqual(exporter.unpack_backup(backup, target), "2.25.0")
            self.assertEqual(target.read_bytes(), b"PGDMP test projection")
            self.assertFalse((path / "unrelated.txt").exists())
            (path / "other.zip").write_bytes(b"not a pg_dump")
            self.assertIsNone(exporter.unpack_backup(path / "other.zip", target))

    def test_restore_cleans_the_isolated_container_after_a_failure(self):
        commands = []

        def docker(args, error, **kwargs):
            commands.append(args)
            if "pg_restore" in args:
                if "--list" in args:
                    return b";     Dumped from database version: 18.1\n"
                raise exporter.TransferError(error)
            if args[-1] == "SHOW server_version_num":
                return b"180100"
            if args[-1].startswith("SELECT default_version"):
                return b"2.25.0"
            return b""

        with tempfile.TemporaryDirectory() as work, patch.object(exporter, "docker", side_effect=docker), \
             patch.object(exporter, "wait_for_postgres"), \
             patch.object(exporter, "export_history") as export:
            dump = Path(work) / "fixture.dump"
            dump.write_bytes(b"PGDMP test projection")
            with self.assertRaisesRegex(exporter.TransferError, "Restore failed in the isolated copy"):
                exporter.restore_projection(dump, "2.25.0", "sha256:" + "a" * 64, "1".zfill(32), Path("fixture.csv"))
        run = commands[0]
        name = run[run.index("--name") + 1]
        self.assertIn("--network", run)
        self.assertEqual(run[run.index("--network") + 1], "none")
        self.assertNotIn("-v", run)
        self.assertIn("max_locks_per_transaction=4096", run)
        self.assertIn("SELECT timescaledb_pre_restore()", [cmd[-1] for cmd in commands])
        restore = next(cmd for cmd in commands if "--exit-on-error" in cmd)
        self.assertNotIn("--single-transaction", restore)
        self.assertEqual(commands[-1], ["rm", "-f", "-v", name])
        export.assert_not_called()

    def test_running_database_exports_one_snapshot_without_restoring_a_database(self):
        origin = "1".zfill(32)

        def copy_history(container, role, database, server, path):
            self.assertEqual((container, role, database, server), ("tracearr-db", "tracearr", "tracearr", origin))
            path.write_text("record_id,bitrate_kbps\nsynthetic,8000\n")

        with tempfile.TemporaryDirectory() as work, patch.object(exporter, "find_database", return_value=(None, origin)), \
             patch.object(exporter, "docker", side_effect=AssertionError("Unexpected restoration")), \
             patch.object(exporter, "export_history", side_effect=copy_history) as export:
            output = Path(work) / "fixture.csv"
            exporter.run(Namespace(jellyfin_data=Path(work), server_id=None, output=output, backup=None, container="tracearr-db",
                                   image=None, pg_user="tracearr", pg_database="tracearr"))
            self.assertEqual(output.read_text(), "record_id,bitrate_kbps\nsynthetic,8000\n")
            export.assert_called_once()

    def test_reports_database_error_class_without_copying_private_details(self):
        self.assertEqual(exporter.postgres_error(b"pg_restore: error: unsupported version (1.17) in file header\n"),
                         "This pg_restore is older than the archive format.")
        error = b"pg_restore: error: COPY failed for table private: ERROR: no space left on device\n"
        self.assertEqual(exporter.postgres_error(error + b"CONTEXT: private row with token or title\n"), "The Docker disk is full.")
        self.assertEqual(exporter.postgres_error(b"pg_restore: error: something about a private row\n"),
                         "The database restore failed before a session projection could be exported.")
