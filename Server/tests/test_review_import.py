import json
import sqlite3
import sys
import tempfile
import unittest
import uuid
from pathlib import Path

SERVER = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SERVER / "tools"))
from import_enhanced import IncompleteReviewImport, import_copy


class ImportReviews(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        server, self.author, self.item = [uuid.UUID(int=i).hex for i in (1, 2, 3)]
        root = Path(self.temp.name)
        (root / server).mkdir()
        self.db = root / server / "mediaflow.db"
        self.export = root / "reviews.json"
        self.mapping = root / "mapping.json"
        self.mapping.write_text(json.dumps({"serverId": server, "verifiedItems": {"movie:123": self.item},
            "verifiedUserIds": [self.author]}))
        with sqlite3.connect(self.db) as db:
            db.executescript((SERVER / "Mediaflow/Reviews/reviews.sql").read_text())
        self.first = dict(UserId=self.author, Content="  Café • 映画  ", Rating=3.5, MediaType="movie",
                          TmdbId="123", CreatedAt="2024-06-30T00:01:00+03:00", UpdatedAt="2025-07-31T23:15:03.1234567Z")
        self.key = self.author + ":movie:123"
        self.export.write_text(json.dumps({"Reviews": {self.key: self.first}}))

    def apply(self, commit=True):
        return import_copy(self.db, self.export, self.mapping, apply=commit)

    def test_roundtrip_idempotence_visibility_and_delete(self):
        self.assertEqual(self.apply(False)["copied"], 1)
        self.assertEqual(self.apply()["copied"], 1)
        self.assertEqual(self.apply()["duplicate"], 1)
        with sqlite3.connect(self.db) as db:
            row = db.execute("SELECT item_id,author_id,content,rating,created_at,updated_at,shared,in_feed,source FROM mf_reviews").fetchone()
            self.assertEqual(row,(self.item,self.author,self.first["Content"],3.5,self.first["CreatedAt"],
                                  self.first["UpdatedAt"],0,0,"jellyfinEnhanced"))
            db.execute("DELETE FROM mf_reviews")
        self.assertEqual(self.apply()["duplicate"],1)
        with sqlite3.connect(self.db) as db:
            self.assertEqual(db.execute("SELECT COUNT(*) FROM mf_reviews").fetchone()[0],0)

    def test_conflict_after_source_edit_and_unmapped(self):
        self.apply()
        self.first["Rating"] = 5
        from_tv = dict(self.first, MediaType="tv", TmdbId="123:1")
        self.export.write_text(json.dumps({"Reviews": {self.key: self.first,self.author+":tv:123:1":from_tv}}))
        result = self.apply()
        self.assertEqual((result["conflict"],result["unmapped"]),(1,1))
        with sqlite3.connect(self.db) as db:
            self.assertEqual(db.execute("SELECT rating FROM mf_reviews").fetchone()[0],3.5)

    def test_invalid_export_rolls_back_whole_batch(self):
        self.export.write_text(json.dumps({"Reviews": {self.key: self.first, "invalid": self.first}}))
        with self.assertRaises(ValueError):
            self.apply()
        with sqlite3.connect(self.db) as db:
            self.assertEqual(db.execute("SELECT COUNT(*) FROM mf_reviews").fetchone()[0],0)

    def test_strict_import_rolls_back_when_any_title_is_unmapped(self):
        unmapped = dict(self.first, TmdbId="456")
        self.export.write_text(json.dumps({"Reviews": {self.key: self.first, self.author + ":movie:456": unmapped}}))
        with self.assertRaises(IncompleteReviewImport) as failed:
            import_copy(self.db, self.export, self.mapping, apply=True, require_complete=True)
        self.assertEqual(failed.exception.counts["unmapped"], 1)
        with sqlite3.connect(self.db) as db:
            self.assertEqual(db.execute("SELECT COUNT(*) FROM mf_reviews").fetchone()[0], 0)
            self.assertEqual(db.execute("SELECT COUNT(*) FROM mf_review_imports").fetchone()[0], 0)

if __name__ == "__main__":
    unittest.main()
