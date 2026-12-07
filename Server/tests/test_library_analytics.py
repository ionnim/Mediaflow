"""Small deterministic multi-version library; these SQL resources are also executed by the plugin."""
import sqlite3
import unittest
from pathlib import Path

SQL = Path(__file__).resolve().parents[1] / "Mediaflow" / "Statistics"


def resource(name):
    return (SQL / (name + ".sql")).read_text()


class LibraryAnalytics(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        self.db.row_factory = sqlite3.Row
        self.db.execute("PRAGMA foreign_keys=ON")
        self.db.executescript(resource("StatisticsSchema"))
        self.db.executescript(resource("LibraryInventory"))
        self.db.executescript("""
            INSERT INTO mf_snapshots VALUES(100,105,0);
            INSERT INTO mf_catalog_runs VALUES(100,NULL,NULL,NULL);
            INSERT INTO mf_catalog_roots VALUES(100,'main','Main','movies'),(100,'other','Other','movies');
            CREATE TEMP TABLE mf_cat_visible(item TEXT PRIMARY KEY);
            CREATE TEMP TABLE mf_cat_roots(library TEXT PRIMARY KEY);
            INSERT INTO mf_cat_roots VALUES('main');
        """)
        entries = [
            ("m1", "Movie",  None, "main", ["a","b"]),
            ("m2", "Movie",  None, "main", ["a","c"]),
            ("hidden", "Movie", None, "other", ["secret"]),
            ("no-file", "Movie", None, "main", []),
            ("e1", "Episode", "series", "main", ["d"]),
            ("e2", "Episode", "series", "main", ["e"]),
        ]
        for item, kind, series, library, keys in entries:
            self.db.execute("INSERT INTO mf_inventory VALUES(100,?)", (item,))
            self.db.execute("INSERT INTO mf_catalog_items VALUES(100,?,?,?,10,?,NULL,NULL)", (item,item,kind,series))
            self.db.execute("INSERT INTO mf_catalog_membership VALUES(100,?,?)", (item,library))
            self.db.execute("INSERT INTO mf_cat_visible VALUES(?)", (item,))
            self.db.execute("INSERT INTO mf_catalog_genres VALUES(100,?,?)", (item,"hidden genre" if item == "hidden" else "Drama"))
            if kind == "Movie":
                self.db.execute("INSERT INTO mf_catalog_ids VALUES(100,?,'tmdb','123')", (item,))
            for key in keys:
                size = None if key == "d" else 10
                self.db.execute("INSERT INTO mf_files VALUES(100,?,?,?,'h264','aac')",(item,key,size))
                self.db.execute("INSERT INTO mf_catalog_quality VALUES(100,?,?,1280,720,2)",(item,key))
        self.db.executescript(resource("LibraryScope").replace("$snapshot","100"))

    def test_duplicates_storage_and_genres_respect_current_scope(self):
        rows = self.db.execute(resource("LibraryDuplicates"), {"snapshot":100}).fetchall()
        self.assertEqual(len(rows),1)
        self.assertEqual((rows[0]["itemIds"],rows[0]["logicalItems"],rows[0]["distinctFiles"]),("m1,m2",2,3))
        self.assertEqual(self.db.execute("SELECT COUNT(*) FROM mf_cat_files").fetchone()[0],5)
        trend = self.db.execute(resource("LibraryTrend"), {"from":0,"snapshot":100}).fetchone()
        self.assertEqual((trend["versions"],trend["knownSizes"],trend["knownBytes"],trend["itemsWithoutSources"]), (5,4,40,1))
        genres = self.db.execute(resource("LibraryGenres"), {"snapshot":100,"from":0,"until":105,"viewer":None}).fetchall()
        self.assertEqual([(r["genre"],r["catalogFraction"],r["observedStartFraction"]) for r in genres], [("Drama",1,None)])

    def test_complete_series_requires_all_accessible_episodes_and_full_scan(self):
        self.db.executescript("""CREATE TEMP TABLE mf_cat_progress(item TEXT PRIMARY KEY,state TEXT);
            INSERT INTO mf_cat_progress SELECT item,'new' FROM mf_cat_current;
            UPDATE mf_cat_progress SET state='played' WHERE item='e1';
        """)
        def result(capped=0):
            return {r['kind']:r for r in self.db.execute(resource("LibraryCoverage"),{"capped":capped})}
        self.assertEqual(result()["Series"]["inProgress"],1)
        self.assertEqual(result()["Movie"]["notStarted"],3)
        self.db.execute("UPDATE mf_cat_progress SET state='played' WHERE item='e2'")
        self.assertEqual(result()["Series"]["completed"],1)
        self.assertEqual(result(1)["Series"]["unknown"],1)

    def test_unfinished_scans_and_legacy_samples_have_no_detailed_history(self):
        self.db.executescript("""
            INSERT INTO mf_snapshots VALUES(120,NULL,NULL),(125,130,0);
            INSERT INTO mf_catalog_runs VALUES(120,NULL,NULL,NULL);
        """)
        trend = self.db.execute(resource("LibraryTrend"), {"from":0,"snapshot":150}).fetchall()
        self.assertEqual([x["capturedUtcMs"] for x in trend], [100])
