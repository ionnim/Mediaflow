import argparse
from contextlib import closing, redirect_stdout
import io
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SERVER = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SERVER / "tools"))
import transfer_tracearr


class TracearrTransferTests(unittest.TestCase):
    def setUp(self):
        private = tempfile.TemporaryDirectory()
        self.addCleanup(private.cleanup)
        root = Path(private.name)
        self.server = "00000000000000000000000000000001"
        self.data = root / "Data"
        self.target = self.data / "data" / "mediaflow" / self.server / "mediaflow.db"
        self.target.parent.mkdir(parents=True)
        with closing(sqlite3.connect(self.target)) as db:
            db.executescript((SERVER / "Mediaflow/Statistics/StatisticsSchema.sql").read_text())
        self.args = argparse.Namespace(jellyfin_data=self.data, server_id=None, container="tracearr-db",
                                      pg_user="tracearr", pg_database="tracearr", apply=False, backup_only=False,
                                      backup_dir=root / "Backup", source_csv=None, existing_only=False)

    def export(self, command, *, stdin, stdout, stderr, timeout, empty=False):
        self.assertIn("default_transaction_read_only=on", " ".join(command))
        self.assertIn(f"source_server_id={self.server}", command)
        self.assertIn(b"COPY", stdin.read())
        stdout.write(b"source_server_id,record_id,user_id,item_id,started_at,stopped_at,duration_ms,client,method\n")
        if not empty:
            stdout.write((f"{self.server},00000000000000000000000000000002,00000000000000000000000000000003,"
                          "00000000000000000000000000000004,2026-01-01 11:00:00+00,"
                          "2026-01-01 11:05:00+00,200000,Fixture,DirectPlay\n").encode())
        return subprocess.CompletedProcess(command, 0)

    def imported(self, path):
        with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True)) as db:
            return db.execute("SELECT duration_ms FROM mf_import_history").fetchall()

    def test_preview_runs_repeat_check_and_keeps_original_untouched(self):
        with patch.object(transfer_tracearr.subprocess, "run", side_effect=self.export):
            with redirect_stdout(io.StringIO()) as output:
                transfer_tracearr.run(self.args)
        self.assertIn("1 source sessions, 1 new, 0 already imported", output.getvalue())
        self.assertIn("Session dates (UTC): 2026-01-01 to 2026-01-01, 1 calendar months with sessions", output.getvalue())
        self.assertEqual(self.imported(self.target), [])

    def test_apply_stops_for_running_service_and_saves_preimport_copy(self):
        self.args.apply = True
        with patch.object(transfer_tracearr.subprocess, "run", side_effect=self.export):
            with patch.object(transfer_tracearr, "require_stopped_jellyfin", side_effect=ValueError):
                with redirect_stdout(io.StringIO()), self.assertRaises(ValueError):
                    transfer_tracearr.run(self.args)
            self.assertEqual(self.imported(self.target), [])
            self.assertFalse(self.args.backup_dir.exists())
            with patch.object(transfer_tracearr, "require_stopped_jellyfin"), redirect_stdout(io.StringIO()):
                transfer_tracearr.run(self.args)
                transfer_tracearr.run(self.args)
        self.assertEqual(self.imported(self.target), [(200000,)])
        backups = sorted(self.args.backup_dir.glob("before-tracearr-*/*/mediaflow.db"))
        self.assertEqual(len(backups), 2)
        self.assertEqual(sorted(len(self.imported(p)) for p in backups), [0, 1])

    def test_missing_source_matches_stop_instead_of_reporting_success(self):
        def export(*args, **kwargs):
            return self.export(*args, **kwargs, empty=True)

        with patch.object(transfer_tracearr.subprocess, "run", side_effect=export):
            with self.assertRaisesRegex(transfer_tracearr.TransferError, "No eligible Tracearr sessions"):
                transfer_tracearr.run(self.args)
        self.assertEqual(self.imported(self.target), [])

    def test_plugin_only_backup_reads_sqlite_without_running_an_import(self):
        self.args.backup_only = True
        before = self.target.read_bytes()
        with patch.object(transfer_tracearr, "require_stopped_jellyfin") as stopped, \
             patch.object(transfer_tracearr, "export_history", side_effect=AssertionError("Unexpected Tracearr query")), \
             redirect_stdout(io.StringIO()):
            transfer_tracearr.run(self.args)
        stopped.assert_called_once()
        backups = list(self.args.backup_dir.glob("before-mediaflow-db-*/*/mediaflow.db"))
        self.assertEqual(len(backups), 1)
        self.assertEqual(self.imported(backups[0]), [])
        self.assertEqual(self.target.read_bytes(), before)

    def test_existing_rows_gain_bitrate_from_csv_without_docker(self):
        self.args.apply = True
        with patch.object(transfer_tracearr.subprocess, "run", side_effect=self.export):
            with patch.object(transfer_tracearr, "require_stopped_jellyfin"), redirect_stdout(io.StringIO()):
                transfer_tracearr.run(self.args)

        self.args.source_csv = self.args.backup_dir.parent / "backup-export.csv"
        self.args.existing_only = True
        with io.BytesIO() as data, transfer_tracearr.EXPORT_SQL.open("rb") as sql:
            self.export(["default_transaction_read_only=on", f"source_server_id={self.server}"],
                        stdin=sql, stdout=data, stderr=None, timeout=None)
            header, row = data.getvalue().splitlines()
        unmatched = row.split(b",")
        unmatched[1] = b"00000000000000000000000000000009"
        self.args.source_csv.write_bytes(header + b",bitrate_kbps\n" + row + b",8000\n" + b",".join(unmatched) + b",9000\n")

        with patch.object(transfer_tracearr.subprocess, "run", side_effect=AssertionError("Unexpected Docker access")):
            with patch.object(transfer_tracearr, "require_stopped_jellyfin"), redirect_stdout(io.StringIO()) as output:
                transfer_tracearr.run(self.args)
                transfer_tracearr.run(self.args)
        self.assertIn("Applied: 0 new, 1 already imported. Tracearr bitrates added: 1.", output.getvalue())
        self.assertIn("Applied: 0 new, 1 already imported. Tracearr bitrates added: 0.", output.getvalue())
        self.assertEqual(self.imported(self.target), [(200000,)])
        with closing(sqlite3.connect(self.target)) as db:
            self.assertEqual(db.execute("SELECT bitrate_kbps FROM mf_import_tracearr_bitrate").fetchall(), [(8000,)])
