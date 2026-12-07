"""Run offline against the SQL embedded in the native plugin. No private data."""
import sqlite3
import unittest
from pathlib import Path

SQL = Path(__file__).resolve().parents[1] / "Mediaflow" / "Statistics"


class StatisticsTest(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.db.execute("PRAGMA foreign_keys=ON")
        self.db.executescript((SQL / "StatisticsSchema.sql").read_text())
        self.db.execute("CREATE TEMP TABLE mf_visible(item TEXT PRIMARY KEY)")
        self.db.execute("INSERT INTO mf_visible VALUES ('public')")

    def session(self, user, item="public"):
        cur = self.db.execute("""INSERT INTO mf_sessions(transport,viewer,item,started,last_seen,state,source,source_zone)
                                 VALUES ('synthetic',?,?,0,0,'stopped','test','UTC')""", (user, item))
        return cur.lastrowid

    def event(self, session, at, pos=None, paused=False, kind="progress", bps=8000):
        self.db.execute((SQL / "AppendInterval.sql").read_text(),
                        dict(id=session, at=at, position=pos, source="1"))
        self.db.execute("""INSERT INTO mf_events(session,stamp,kind,paused,position_ms,runtime_ms,source_id,bitrate)
                           VALUES (?,?,?,?,?,1200000,'1',?)""", (session, at, kind, int(paused), pos, bps))

    def test_seek_pause_gap_restart_and_bitrate(self):
        s = self.session("one")
        for t, pos, paused in [(0, 0, False), (10000, 10000, True), (20000, 95000, False),
                               (25000, 195000, False), (60000, 230000, False)]:
            self.event(s, t, pos, paused)
        rows = list(self.db.execute("SELECT kind,finish-start,position_start,position_end FROM mf_intervals ORDER BY start"))
        self.assertEqual(rows, [("active", 10000, 0, 10000), ("paused", 10000, None, None),
                                ("unknown", 5000, None, None), ("unknown", 35000, None, None)])
        s2 = self.session("one")
        self.event(s2, 65000, None, kind="poll")
        self.event(s2, 70000, 200000)
        self.assertEqual(self.db.execute("SELECT kind FROM mf_intervals WHERE session=?", (s2,)).fetchone()[0], "unknown")
        size = self.db.execute("""SELECT sum((finish-start)*bitrate/8000.0) FROM mf_intervals JOIN mf_events ON id=event
                                  WHERE mf_intervals.kind='active'""").fetchone()[0]
        self.assertEqual(size, 10000)

    def test_competing_devices_period_tie_and_permissions(self):
        for viewer, item, start, end in [("me","public",0,160000), ("me","public",40000,120000),
                                         ("other","public",1000,161000), ("third","public",90000,120000),
                                         ("hidden","private",0,240000)]:
            s = self.session(viewer, item)
            for t in range(start, end, 10000):
                self.event(s, t, t-start)
            self.event(s, end, end-start)
        def board():
            return list(self.db.execute((SQL / "Leaderboard.sql").read_text(), {"from": 20000, "until": 151000, "viewer": "me"}))
        self.assertEqual(sorted(board()), sorted([(1, 2/60, 1), (1, 2/60, 0), (3, 0.0, 0)]))
        self.db.execute("DELETE FROM mf_visible")
        self.assertEqual(board(), [])

    def test_leaderboard_omits_old_intervals_without_confirmed_position(self):
        session = self.session("legacy")
        self.event(session, 0, None)
        event = self.db.execute("SELECT id FROM mf_events WHERE session=?", (session,)).fetchone()[0]
        self.db.execute("INSERT INTO mf_intervals VALUES(?,?,?,'active',?,NULL,NULL)",
                        (session, 0, 100000, event))
        rows = self.db.execute((SQL / "Leaderboard.sql").read_text(),
                               {"from": 0, "until": 110000, "viewer": "legacy"})
        self.assertEqual(list(rows), [])

    def test_stationary_and_missing_positions_are_not_active(self):
        s = self.session("one")
        for at, position in [(0, 0), (5000, 0), (10000, None), (15000, 15000), (20000, 20000)]:
            self.event(s, at, position)
        self.assertEqual(
            list(self.db.execute("SELECT kind FROM mf_intervals WHERE session=? ORDER BY start", (s,))),
            [("unknown",), ("unknown",), ("unknown",), ("active",)],
        )

    def test_history_totals_union_and_acl_before_aggregation(self):
        self.db.create_function("mf_stats_fold", 1, lambda s: (s or "").upper(), deterministic=True)
        self.db.execute("CREATE TEMP TABLE mf_history_items(item TEXT PRIMARY KEY, title TEXT, item_type TEXT)")
        self.db.execute("INSERT INTO mf_history_items VALUES ('public','Фильм','Movie')")
        self.db.execute("CREATE TEMP TABLE mf_history_users(viewer TEXT PRIMARY KEY, name TEXT)")
        for viewer, item, start, end in [("me", "public", 0, 20000), ("me", "public", 10000, 30000),
                                         ("other", "public", 15000, 25000), ("other", "private", 0, 30000)]:
            session = self.session(viewer, item)
            self.db.execute("UPDATE mf_sessions SET started=?,last_seen=?,source='jellyfin.start' WHERE id=?",
                            (start, end, session))
            self.event(session, start, 0)
            self.event(session, end, end-start)
        stage, index = (SQL / "StageHistory.sql").read_text().strip().split(";\n")
        aggregate = (SQL / "AggregateHistory.sql").read_text()

        def result(personal, search):
            self.db.execute("DROP TABLE IF EXISTS temp.mf_history_page")
            bounds = {"from": 5000, "until": 26000}
            self.db.execute(stage, bounds | {"personal": personal, "search": search,
                                             "filterViewer": None, "filterClient": None, "filterMethod": None})
            self.db.execute(index)
            return self.db.execute(aggregate, bounds).fetchone()

        self.assertEqual(result(None, "ФИЛЬМ"), (3, 31000))
        self.assertEqual(result("me", "ФИЛЬМ"), (2, 21000))
        self.assertEqual(result("me", "ЧУЖАЯ ЗАПИСЬ"), (0, 0))


if __name__ == "__main__":
    unittest.main()
