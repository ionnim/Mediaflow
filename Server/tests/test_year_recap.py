"""Calendar, retention and authorization scope for the annual statistics SQL."""
from datetime import datetime, timezone
import unittest

import test_playback_analytics as analytics

DAY = 86_400_000


def utc(year, month=1, day=1):
    return int(datetime(year, month, day, tzinfo=timezone.utc).timestamp() * 1000)


class YearRecapTests(unittest.TestCase):
    def setUp(self):
        fixture = analytics.PlaybackAnalyticsTests()
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        self.db = fixture.db
        self.fixture = fixture
        self.db.execute("CREATE TEMP TABLE mf_year_media(item TEXT PRIMARY KEY,kind TEXT)")
        self.start, self.end = utc(2024), utc(2025)
        self.args = fixture.args
        self.args.update({"from": self.start, "until": self.end, "yearStart": self.start, "personal": "mine"})

    def stage(self):
        self.fixture.stage()
        self.db.execute("DROP TABLE IF EXISTS temp.mf_year_collection")
        self.db.execute("CREATE TEMP TABLE mf_year_collection AS " + analytics.source("PlaybackCollectionSpans")
                        + " SELECT * FROM collection_spans", self.args)

    def visit(self, item, start, *, viewer="mine", kind="movie", visible=True, **details):
        if visible:
            self.db.execute("INSERT OR IGNORE INTO mf_year_media VALUES (?,?)", (item, kind))
        return self.fixture.visit(viewer, item, start, visible=visible, **details)

    def test_leap_year_clips_edges_and_unions_simultaneous_devices(self):
        self.visit("crosses-in", self.start - 4000)
        self.visit("overlaps", self.start + 2000)
        self.visit("overlaps", self.start + 2500)
        self.visit("crosses-out", self.end - 8000, kind="episode")
        self.visit("next-year", self.end)
        self.visit("other-user", self.start + 50000, viewer="someone-else")
        self.visit("no-metadata-or-access", self.start + 50000, visible=False)
        self.db.executemany("INSERT INTO mf_collection_windows VALUES (?,?)",
                            [(self.start - DAY, self.start + 200 * DAY), (self.start + 100 * DAY, self.end + DAY)])
        self.stage()
        months = self.fixture.query("YearRecapTimeline")
        self.assertEqual(len(months), 12)
        self.assertEqual(sum(m["coveredMs"] for m in months), 366 * DAY)
        self.assertEqual((months[0]["activeMs"], months[-1]["activeMs"]), (12500, 8000))
        self.assertEqual(sum(m["activeDays"] for m in months), 2)
        facts, = self.fixture.query("YearRecapFacts")
        self.assertEqual(facts, dict(observedViews=4, sessions=4, confirmedViews=4, completedViews=2, movies=2, episodes=1))

    def test_midnights_leap_day_and_month_boundary(self):
        march = utc(2024, 3)
        self.visit("long", march - 2 * DAY - 1, q=2 * DAY + 1, runtime=2 * DAY + 1)
        self.visit("overlap", march - 2000)
        self.db.execute("INSERT INTO mf_collection_windows VALUES (?,?)", (march - 2 * DAY - 1, march))
        self.stage()
        months = self.fixture.query("YearRecapTimeline")
        # The long gap counts as unknown. Only the ten-second visit contributes active time.
        self.assertEqual([(m["activeMs"], m["activeDays"], m["unknownMs"], m["coveredMs"]) for m in months[1:3]],
                         [(2000, 1, 2 * DAY + 1, 2 * DAY + 1), (8000, 1, 0, 0)])

    def test_jan_boundary_splits_watch_duration_between_calendar_years(self):
        self.visit("crosses", self.end - 4000)
        self.stage()
        self.assertEqual(self.fixture.query("YearRecapTimeline")[-1]["activeMs"], 4000)
        self.args.update({"from": self.end, "yearStart": self.end, "until": self.end + DAY})
        self.stage()
        first, = self.fixture.query("YearRecapTimeline")
        self.assertEqual((first["month"], first["activeMs"], first["activeDays"]), (1, 6000, 1))

    def test_partial_coverage_retention_and_playback_gaps(self):
        march, april, may = utc(2024, 3), utc(2024, 4), utc(2024, 5)
        retained = march + DAY
        self.db.execute("INSERT INTO mf_retention VALUES (1,?)", (retained,))
        self.db.executemany("INSERT INTO mf_collection_windows VALUES (?,?)",
                            [(self.start, april - DAY), (april + DAY, may)])
        self.args.update({"from": retained, "until": may + 6000})
        self.visit("removed-by-retention", march)
        self.visit("confirmed", retained + 2000)
        incomplete = self.visit("old-without-positions", april + DAY + 2000)
        self.db.execute("UPDATE mf_intervals SET position_end=NULL WHERE session=?", (incomplete,))
        self.stage()
        months = self.fixture.query("YearRecapTimeline")
        self.assertEqual([m["coveredMs"] for m in months], [0, 0, 29 * DAY, 29 * DAY, 0])
        self.assertEqual([(m["activeMs"], m["unknownMs"]) for m in months], [(0, 0), (0, 0), (10000, 0), (0, 10000), (0, 0)])
        self.assertEqual(self.fixture.query("YearRecapFacts")[0]["confirmedViews"], 1)

    def test_rewatch_requires_distinct_confirmed_viewings(self):
        start = self.start + DAY
        first = self.visit("movie", start, q=5000)
        self.visit("movie", start + 8000, p=5000, q=10000, chain=first)
        self.visit("movie", start + 9500)  # Simultaneous playing is part of the same viewing run.
        self.visit("movie", start + 23000, q=1000)
        self.visit("removed", start + 34000, visible=False)
        self.visit("removed", start + 45000, visible=False)
        self.stage()
        self.assertEqual(self.fixture.query("YearRecapRewatch"), [])
        self.visit("movie", start + 60000)
        self.stage()
        self.assertEqual(self.fixture.query("YearRecapRewatch"), [dict(item="movie", viewings=2)])

    def test_tracearr_uses_viewing_dates_before_the_first_collection_window(self):
        self.db.executescript(analytics.source("TracearrBitrateSchema") + analytics.source("TracearrHistorySchema"))
        december = utc(2024, 12, 6)
        self.args.update({"origin": "here", "from": december})
        self.db.execute("INSERT INTO mf_collection_windows VALUES (?,?)", (december, self.end))
        self.visit("movie", december)
        self.db.execute("INSERT INTO mf_visible VALUES ('episode')")
        self.db.execute("INSERT INTO mf_year_media VALUES ('episode','episode')")

        def add(key, stamp, item="movie", viewer="mine", origin="here", source="tracearr", stop="stop"):
            self.db.execute("INSERT INTO mf_import_history VALUES (?,?,?,?,?,NULL,?,?,60000,NULL,NULL)",
                            (source, origin, key, viewer, item, stamp, stop))

        add("jan", self.start)
        add("may", utc(2024, 5))
        add("nov", utc(2024, 11), "episode", stop=None)
        add("same-playback", december)
        self.db.execute("""INSERT INTO mf_import_tracearr_session VALUES
                         ('tracearr','here','same-playback','{"session_key":"transport"}')""")
        add("previous", self.start - 1)
        add("next", self.end)
        add("unknown", None)
        add("missing", december, item="hidden")
        add("other-user", december, viewer="someone-else")
        add("other-server", december, origin="elsewhere")
        add("other-source", december, source="playbackReporting")
        self.stage()
        self.assertEqual(self.fixture.query("YearRecapTracearr"), [
            dict(sessions=3, sessionsWithDuration=2, reportedWatchMs=120000, movies=1, episodes=1)])
        self.assertEqual(self.fixture.query("YearRecapFacts")[0]["sessions"], 1)
        self.args["includeNative"] = True
        starts = [tuple(row) for row in self.db.execute(analytics.source("YearRecapStarts"), self.args)]
        self.assertEqual(starts, [(self.start // DAY, "movie", 1, 0), (utc(2024, 5) // DAY, "movie", 1, 0),
                                  (utc(2024, 11) // DAY, "episode", 1, 0), (december // DAY, "movie", 1, 1)])

    def test_native_starts_require_a_second_inside_the_year_and_a_visible_item(self):
        self.db.executescript(analytics.source("TracearrBitrateSchema") + analytics.source("TracearrHistorySchema"))
        self.args.update({"origin": "here", "includeNative": True})
        self.visit("last-second", self.end - 1000)
        self.visit("last-second", self.end - 2000)
        self.visit("too-short", self.end - 999)
        self.visit("started-last-year", self.start - 10)
        self.visit("other-user", self.start, viewer="someone-else")
        self.visit("missing", self.start, visible=False)
        starts = [tuple(row) for row in self.db.execute(analytics.source("YearRecapStarts"), self.args)]
        self.assertEqual(starts, [(self.end // DAY - 1, "last-second", 2, 2)])
        self.args["includeNative"] = False
        self.assertEqual(self.fixture.query("YearRecapStarts"), [])

    def test_import_only_has_no_native_year_totals(self):
        self.db.execute("""
            INSERT INTO mf_import_history VALUES
            ('tracearr','fixture','one','mine','title',NULL,?,NULL,360000000,'client','DirectPlay')
            """, (self.start + DAY,))
        self.stage()
        self.assertEqual(self.fixture.query("YearRecapFacts")[0]["sessions"], 0)
        self.assertEqual(sum(m["activeMs"] + m["coveredMs"] for m in self.fixture.query("YearRecapTimeline")), 0)


if __name__ == "__main__":
    unittest.main()
