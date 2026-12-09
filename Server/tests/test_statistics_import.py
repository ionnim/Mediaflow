import csv
import importlib.util
import json
import sqlite3
import tempfile
import unittest
from pathlib import Path

SERVER = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("stats_import", SERVER / "tools/import_statistics.py")
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


class ImportTest(unittest.TestCase):
    def test_tracearr_all_history_preserves_native_and_matures_open_sessions(self):
        origin, viewer, movie, old, partial, orphan, download, library = [f"{n:032x}" for n in range(1, 9)]
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp) / origin
            directory.mkdir()
            target = directory / "mediaflow.db"
            with sqlite3.connect(target) as db:
                db.executescript((SERVER / "Mediaflow/Statistics/StatisticsSchema.sql").read_text())
                db.execute("""INSERT INTO mf_sessions(transport,viewer,item,started,last_seen,state,source,source_zone)
                    VALUES('native',?,?,1,2,'stopped','jellyfin.start','UTC')""", (viewer, movie))
            export = directory / "source.csv"

            def save(rows):
                with export.open("w", newline="") as stream:
                    output = csv.writer(stream)
                    output.writerow(mod.TRACEARR_COLUMNS + ["bitrate_kbps", "record_type", "facts"])
                    output.writerows(rows)

            def session(key, date, stopped, duration, *, bitrate=5000, item=movie, facts=None, owner=viewer):
                return [origin, key, owner, item, date, stopped, duration, "Fixture", "copy", bitrate,
                        "session", json.dumps(facts or {})]

            def downloaded(end, request_count):
                return [origin, download, viewer, movie, "2023-02-01T10:00:00Z", end, None, None, None, None,
                        "download", json.dumps({"request_count": request_count})]

            initial = [session(old, "2022-01-01T10:00:00Z", "2022-01-01T10:05:00Z", 100000),
                       session(partial, "2025-03-01T10:00:00Z", None, 100000, facts={"state": "playing", "progress_ms": 100000}),
                       session(orphan, "2024-01-01T10:00:00Z", "2024-01-01T10:05:00Z", 100000, item="retired-key"),
                       downloaded("2023-02-01T10:00:01Z", 1),
                       [origin, library, None, "old-library", "2023-02-01T12:00:00Z", None, None, None, None, None,
                        "library", '{"item_count": 18}']]
            save(initial)
            changes = {}
            self.assertEqual(mod.migrate("tracearr", export, target, origin, changes=changes), (3, 0, 3))
            self.assertEqual((changes["downloadNew"], changes["libraryNew"], changes["sessionFactsUpdated"]), (1, 1, 3))
            self.assertEqual(mod.migrate("tracearr", export, target, origin, changes=changes), (0, 3, 0))
            self.assertEqual((changes["downloadSame"], changes["librarySame"], changes["sessionFactsUpdated"]), (1, 1, 0))
            with sqlite3.connect(target) as db:
                self.assertEqual(db.execute("SELECT stopped_raw,duration_ms FROM mf_import_history WHERE origin_id=?",
                                            (partial,)).fetchone(), (None, None))
                self.assertEqual(db.execute("SELECT json_extract(facts,'$.provisional_duration_ms') FROM mf_import_tracearr_session WHERE origin_id=?",
                                            (partial,)).fetchone(), (100000,))
                self.assertEqual(db.execute("SELECT item FROM mf_import_history WHERE origin_id=?", (orphan,)).fetchone(), (mod.NO_ID,))

            complete = session(partial, "2025-03-01 10:00:00+00", "2025-03-01T10:05:00Z", 50000, bitrate=4000,
                               facts={"state": "stopped", "progress_ms": 120000})
            save([complete, downloaded("2023-02-01T10:00:03Z", 2)])
            self.assertEqual(mod.migrate("tracearr", export, target, origin, changes=changes), (0, 1, 0))
            self.assertEqual((changes["sessionsUpdated"], changes["downloadUpdated"]), (1, 1))
            self.assertEqual(mod.migrate("tracearr", export, target, origin, changes=changes), (0, 1, 0))
            self.assertEqual((changes["sessionsUpdated"], changes["downloadUpdated"], changes["sessionFactsUpdated"]), (0, 0, 0))

            save(initial)  # Older backup cannot reopen an imported lifecycle or roll back download counters.
            self.assertEqual(mod.migrate("tracearr", export, target, origin, changes=changes), (0, 3, 0))
            self.assertEqual((changes["sessionsUpdated"], changes["downloadUpdated"], changes["sessionFactsUpdated"]), (0, 0, 0))
            with sqlite3.connect(target) as db:
                self.assertEqual(db.execute("SELECT duration_ms FROM mf_import_history WHERE origin_id=?", (partial,)).fetchone(), (50000,))
                self.assertEqual(db.execute("SELECT json_extract(facts,'$.ended_utc_ms') FROM mf_import_tracearr_session WHERE origin_id=?",
                                            (partial,)).fetchone(), (mod.utc_ms("2025-03-01T10:05:00Z"),))
                self.assertEqual(db.execute("SELECT bitrate_kbps FROM mf_import_tracearr_bitrate WHERE origin_id=?", (partial,)).fetchone(), (4000,))
                self.assertEqual(db.execute("SELECT json_extract(facts,'$.request_count') FROM mf_import_tracearr_download").fetchone(), (2,))
                self.assertEqual(db.execute("SELECT count(*) FROM mf_sessions").fetchone(), (1,))
                self.assertEqual(db.execute("SELECT count(*) FROM mf_intervals").fetchone(), (0,))

            new = session("9".zfill(32), "2026-03-01T10:00:00Z", "2026-03-01T10:07:00Z", 20000)
            foreign = downloaded("2023-02-01T10:00:05Z", 3)
            foreign[0] = "10".zfill(32)
            save([new, foreign])
            with self.assertRaisesRegex(ValueError, "Cross-server"):
                mod.migrate("tracearr", export, target, origin)
            with sqlite3.connect(target) as db:
                self.assertEqual(db.execute("SELECT count(*) FROM mf_import_history").fetchone(), (3,))

    def test_tracearr_reimport_backfills_utc_for_legacy_postgres_timestamps(self):
        server, viewer, item, record = [f"{n:032x}" for n in range(1, 5)]
        started = "2022-01-02 03:04:05.1+00"
        stopped = "2022-01-02 03:20:00.12345+00"
        self.assertEqual(mod.utc_ms(started), mod.utc_ms("2022-01-02T03:04:05.100000Z"))
        self.assertEqual(mod.utc_ms(stopped), mod.utc_ms("2022-01-02T03:20:00.123450Z"))
        self.assertIsNone(mod.utc_ms("2022-01-02 03:04:05.1"))
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp) / server
            directory.mkdir()
            database = directory / "mediaflow.db"
            with sqlite3.connect(database) as db:
                db.executescript((SERVER / "Mediaflow/Statistics/StatisticsSchema.sql").read_text())
                db.execute("INSERT INTO mf_import_history VALUES ('tracearr',?,?,?,?,?,NULL,?,60000,'Fixture','copy')",
                           (server, record, viewer, item, started, stopped))
            source = directory / "old.csv"
            with source.open("w", newline="") as handle:
                csv.writer(handle).writerows([mod.TRACEARR_COLUMNS,
                    [server, record, viewer, item, started, stopped, 60000, "Fixture", "copy"]])
            details = {}
            for expected in [1, 0]:
                self.assertEqual(mod.migrate("tracearr", source, database, server, changes=details), (0, 1, 0))
                self.assertEqual(details["sessionsUpdated"], expected)
            with sqlite3.connect(database) as db:
                self.assertEqual(db.execute("SELECT started_raw,started_utc_ms,stopped_raw FROM mf_import_history").fetchall(),
                                 [(started, mod.utc_ms(started), stopped)])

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
