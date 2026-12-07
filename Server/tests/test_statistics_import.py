import csv
import importlib.util
import sqlite3
import tempfile
import unittest
from pathlib import Path

SERVER = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("stats_import", SERVER / "tools/import_statistics.py")
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


class ImportTest(unittest.TestCase):
    def test_both_projections_repeat_conflict_and_unknown_dates(self):
        origin, viewer, item, trace = [str(n).zfill(32) for n in range(1, 5)]
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp) / origin
            directory.mkdir()
            target = directory / "mediaflow.db"
            with sqlite3.connect(target) as db:
                db.executescript((SERVER / "Mediaflow/Statistics/StatisticsSchema.sql").read_text())
            backup = directory / "playback.sqlite"
            with sqlite3.connect(backup) as db:
                db.execute("CREATE TABLE PlaybackActivity(UserId,ItemId,DateCreated,PlayDuration,ClientName,PlaybackMethod)")
                db.execute("INSERT INTO PlaybackActivity VALUES(?,?,'2026-03-29 01:45:00',60,'Fixture','DirectPlay')", (viewer, item))
            for expected in [(1, 0, 0), (0, 1, 0)]:
                self.assertEqual(mod.migrate("playbackReporting", backup, target, origin), expected)
            with sqlite3.connect(backup) as db:
                db.execute("UPDATE PlaybackActivity SET PlayDuration=70")
            with self.assertRaises(ValueError):
                mod.migrate("playbackReporting", backup, target, origin)
            export = directory / "source.csv"
            with export.open("w", newline="") as stream:
                out = csv.writer(stream)
                out.writerow("source_server_id record_id user_id item_id started_at stopped_at duration_ms client method".split())
                out.writerow([origin, trace, viewer, item, "2026-01-01T10:00:00Z", "2026-01-01T10:10:00Z", 150000, "Fixture", "copy"])
            for expected in [(1, 0, 0), (0, 1, 0)]:
                self.assertEqual(mod.migrate("tracearr", export, target, origin), expected)
            with sqlite3.connect(target) as db:
                self.assertEqual(list(db.execute("SELECT duration_ms,started_utc_ms IS NULL FROM mf_import_history ORDER BY source")),
                                 [(60000, 1), (150000, 0)])
                self.assertEqual(db.execute("SELECT count(*) FROM mf_intervals").fetchone()[0], 0)

            def tracearr_export(bitrate, include_new=False):
                original = [origin, trace, viewer, item, "2026-01-01T10:00:00Z", "2026-01-01T10:10:00Z", 150000, "Fixture", "copy"]
                with export.open("w", newline="") as stream:
                    out = csv.writer(stream)
                    out.writerow("source_server_id record_id user_id item_id started_at stopped_at duration_ms client method bitrate_kbps".split())
                    if include_new:
                        another = original.copy()
                        another[1] = "5".zfill(32)
                        out.writerow([*another, 4000])
                    out.writerow([*original, bitrate])

            for bitrate, added in [(0, 0), (8000, 1), (8000, 0), (None, 0)]:
                tracearr_export(bitrate)
                self.assertEqual(mod.migrate("tracearr", export, target, origin), (0, 1, added))
            tracearr_export(9000, include_new=True)
            with self.assertRaisesRegex(ValueError, "Conflicting Tracearr bitrate"):
                mod.migrate("tracearr", export, target, origin)
            with sqlite3.connect(target) as db:
                self.assertEqual(db.execute("SELECT count(*) FROM mf_import_history").fetchone(), (2,))
                self.assertEqual(db.execute("SELECT origin_id,bitrate_kbps FROM mf_import_tracearr_bitrate").fetchall(), [(trace, 8000)])


if __name__ == "__main__":
    unittest.main()
