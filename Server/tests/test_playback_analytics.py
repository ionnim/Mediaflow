"""Exercise the plugin's embedded SQL, with synthetic native events only."""
import sqlite3
import unittest
from pathlib import Path

SQL = Path(__file__).resolve().parents[1] / "Mediaflow/Statistics"
HOUR = 3600000


def source(name):
    return (SQL / (name + ".sql")).read_text()


class PlaybackAnalyticsTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        self.db.row_factory = sqlite3.Row
        self.db.execute("PRAGMA foreign_keys=ON")
        self.db.executescript(source("StatisticsSchema") + source("PlaybackSchema"))
        self.db.executescript("CREATE TEMP TABLE mf_visible(item TEXT PRIMARY KEY);"
                              "CREATE TEMP TABLE mf_pa_series(id TEXT PRIMARY KEY);"
                              "INSERT INTO mf_pa_series VALUES('series');"
                              "CREATE TEMP TABLE mf_pa_names(id TEXT PRIMARY KEY,name TEXT);")
        self.db.create_function("mf_analytics_fold", 1, lambda s: (s or "").upper())
        self.args = {"from": 0, "until": 20*HOUR, "personal": None, "limit": 100, "offset": 0, "byUser": 0, "search": ""}

    def query(self, name, suffix=""):
        return [dict(row) for row in self.db.execute(source(name) + suffix, self.args)]

    def stage(self):
        for name in ("PlaybackStage", "PlaybackViews"):
            for statement in source(name).split(";"):
                if statement.strip():
                    self.db.execute(statement, self.args)

    def visit(self, viewer, item, start, p=0, q=10000, runtime=10000,
              chain=None, visible=True, edition="edition", mode="DirectPlay", episode=None):
        if visible:
            self.db.execute("INSERT OR IGNORE INTO mf_visible VALUES(?)", (item,))
        self.db.executemany("INSERT OR IGNORE INTO mf_pa_names VALUES(?,?)", [(item,item), (viewer,viewer)])
        end = start+q-p
        session = self.db.execute("""INSERT INTO mf_sessions
            (transport,viewer,item,started,last_seen,state,source,source_zone,client,device_type)
            VALUES('transport',?,?,?,?,'stopped','jellyfin.start','UTC','player','tv')""", (viewer,item,start,end)).lastrowid
        self.db.execute("INSERT INTO mf_playback_views VALUES (?,?,?,?,?,?)",
                        (session,chain or session,"series" if episode else None,1 if episode else None,episode,None))
        for at,kind,position in [(start,"start",p),(end,"stop",q)]:
            self.db.execute(source("AppendInterval"), dict(id=session,at=at,position=position,source=edition))
            self.db.execute("""INSERT INTO mf_events
                (session,stamp,kind,paused,position_ms,runtime_ms,source_id,method,bitrate,video,audio,audio_index)
                VALUES(?,?,?,0,?,?,?, ?,8000,'hevc','aac',1)""", (session,at,kind,position,runtime,edition,mode))
        return session

    def test_scoped_hours_and_sparse_concurrency(self):
        self.visit("first","a",HOUR-6000)
        self.visit("first","b",HOUR-2000)
        self.visit("second","a",HOUR+4000)
        self.visit("second","closed",HOUR,visible=False)
        self.stage()
        self.assertEqual([(r["sessionStarts"],r["activeStreamMs"],r["peakConcurrentStreams"]) for r in
                          self.query("PlaybackActivity"," SELECT * FROM buckets ORDER BY hourUtcMs")],
                         [(2,8000,2),(1,22000,2)])
        self.args["byUser"] = 1
        users = {r["subject"]: r for r in self.query("PlaybackRanking")}
        self.assertEqual((users["first"]["activeStreamMs"], users["first"]["activeProfileMs"]), (20000,14000))
        self.assertEqual(users["first"]["estimatedBytes"],20000)
        self.args.update(personal="second",byUser=0)
        self.stage()
        titles = self.query("PlaybackRanking")
        self.assertEqual([(r["subject"],r["completed"],r["uniqueViewers"]) for r in titles],[("a",1,1)])

    def test_resumed_coverage_overlaps_editions_replays_and_period(self):
        first=self.visit("u","movie",1000,0,5000)
        self.visit("u","movie",15000,4000,9500,chain=first)
        self.visit("u","movie",25000,0,1000,edition="other",chain=first)
        self.visit("u","movie",35000,0,1000)
        self.stage()
        r=self.query("PlaybackRanking")[0]
        self.assertEqual((r["observedViews"],r["sessions"],r["completed"],r["partial"]),(2,4,1,1))
        self.args.update({"from":3000,"until":4000})
        self.stage()
        r=self.query("PlaybackRanking")[0]
        self.assertEqual((r["completed"],r["partial"],r["activeStreamMs"]),(0,1,1000))
        self.assertAlmostEqual(self.db.execute("SELECT fraction FROM mf_pa_views").fetchone()[0],0.1)

    def test_resumption_requires_exact_predecessor_edition_position_stop_and_time(self):
        p=self.visit("u","movie",1000,0,5000)
        q=self.visit("u","movie",10000,5000,8000)
        args=dict(id=q,at=10000,transport="transport",viewer="u",item="movie",source="edition",runtime=10000,position=5000)
        def find(**changes):
            row=self.db.execute(source("FindResumedView"), args | changes).fetchone()
            return None if row is None else row[0]
        self.assertEqual(find(),p)
        self.assertIsNone(find(source="other"))
        self.assertIsNone(find(position=0))
        self.assertIsNone(find(position=8500))
        self.assertIsNone(find(viewer="other"))
        self.assertIsNone(find(at=7*HOUR))
        self.db.execute("UPDATE mf_sessions SET state='signalLost' WHERE id=?",(p,))
        self.assertIsNone(find())

    def test_marathons_require_distinct_complete_sequential_authorized_episodes(self):
        for i in range(3):
            self.visit("one",f"e{i}",10000+i*20000,episode=i+1)
        self.visit("other","e3",130000,0,1000,episode=4)
        self.stage()
        r=self.query("PlaybackMarathons")
        self.assertEqual([(v["userId"],v["firstEpisode"],v["lastEpisode"],v["episodes"]) for v in r],
                         [("one",1,3,3)])
        self.db.execute("DELETE FROM mf_pa_series")
        self.assertFalse(self.query("PlaybackMarathons"))

    def test_matrix_counts_sessions_once_and_keeps_unknown_fields(self):
        p=self.visit("u","a",1000)
        self.visit("u","a",90000,mode="Transcode")
        self.visit("u","closed",1000,visible=False)
        for t in (1250,1500,1750):
            self.db.execute("""INSERT INTO mf_events(session,stamp,kind,method,video,audio,audio_index)
                               VALUES(?,?,'progress','DirectPlay','hevc','aac',1)""", (p,t))
        self.stage()
        row=self.query("PlaybackCompatibility")[0]
        self.assertEqual((row["sessions"],row["directPlayFraction"],row["transcodeSessions"]),(2,0.5,1))
        detail=self.query("PlaybackQuality")
        self.assertEqual({r["method"]:r["sessions"] for r in detail},{"DirectPlay":1,"Transcode":1})
        self.assertTrue(all(r["outputVideoCodec"] is None for r in detail))

    def test_quality_keeps_changed_modes_and_transcoder_output(self):
        s = self.visit("u", "movie", 1000)
        event = self.db.execute("""INSERT INTO mf_events(session,stamp,kind,method,video,audio,audio_index,transcode_reasons)
            VALUES(?,2000,'progress','Transcode','hevc','aac',1,'VideoCodecNotSupported')""", (s,)).lastrowid
        self.db.execute("INSERT INTO mf_playback_details(event,output_video,output_height) VALUES(?,'h264',720)", (event,))
        self.stage()
        matrix = self.query("PlaybackCompatibility")[0]
        self.assertEqual((matrix["sessions"],matrix["transcodeSessions"],matrix["directPlayFraction"]),(1,1,0))
        transcode = next(row for row in self.query("PlaybackQuality") if row["method"] == "Transcode")
        self.assertEqual((transcode["sourceVideoCodec"],transcode["outputVideoCodec"],transcode["outputHeight"],
                          transcode["transcodeReasons"]), ("hevc","h264",720,"VideoCodecNotSupported"))

    def test_old_non_positional_interval_and_long_gap_do_not_accrue_hours(self):
        self.visit("u", "movie", 1000)
        self.db.execute("UPDATE mf_intervals SET position_end=NULL")
        self.stage()
        self.assertEqual(self.query("PlaybackRanking")[0]["activeStreamMs"], 0)
        self.args.update({"from":3000, "until":4000})
        self.stage()
        self.assertFalse(self.query("PlaybackRanking"))


if __name__ == "__main__":
    unittest.main()
