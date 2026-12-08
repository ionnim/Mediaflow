import contextlib
from io import StringIO
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest

SERVER = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SERVER / "tools"))
import build_geo_directory as geo
import import_delivery as meter


class DeliveryTests(unittest.TestCase):
    def test_follow_reopen_rotation_concurrent_append_and_truncate(self):
        with tempfile.TemporaryDirectory() as t:
            data = Path(t)
            path = data / "counter.log"
            dbpath = data / "server.db"
            lines = [f"v1 {i:032x} {n} 206 1 0.001\n".encode() for i, n in enumerate((7, 11, 13, 17), 1)]
            with contextlib.closing(sqlite3.connect(dbpath)) as db:
                db.executescript((SERVER / "Mediaflow/Statistics/DeliverySchema.sql").read_text())
                db.executemany("""INSERT INTO mf_delivery_receipts(receipt,stamp,viewer,item,kind,origin_status)
                    VALUES(?,1,'fixture','item','download',206)""", [(f"{i:032x}",) for i in range(1,5)])
                db.commit()
                path.write_bytes(lines[0] + lines[1][:-1])
                self.assertEqual(meter.follow_once(db, path)["recorded"], 1)
            with contextlib.closing(sqlite3.connect(dbpath)) as db:
                rotated = path.with_suffix(".log.1")
                path.rename(rotated)
                path.write_bytes(lines[2])
                with rotated.open("ab") as old_worker:
                    old_worker.write(b"\n")
                self.assertEqual(meter.follow_once(db, path)["recorded"], 2)
                self.assertFalse(any(meter.follow_once(db, path).values()))
                path.write_bytes(lines[3])  # Same length, reused inode, different anchor.
                self.assertEqual(meter.follow_once(db, path)["recorded"], 1)
                with path.open("ab") as worker:
                    worker.write(lines[0] + lines[0].replace(b" 7 ", b" 77 "))
                result = meter.follow_once(db, path)
                self.assertEqual((result["recorded"], result["repeated"], result["conflict"]), (0,1,1))
                self.assertEqual(db.execute("SELECT sum(measured_bytes) FROM mf_delivery_receipts").fetchone()[0], 48)
                # Bookmarks move only after all counter updates succeed.
                with path.open("ab") as worker:
                    worker.write(lines[2])
                db.execute("PRAGMA query_only=ON")
                with self.assertRaises(sqlite3.OperationalError):
                    meter.follow_once(db, path)
                db.execute("PRAGMA query_only=OFF")
                self.assertEqual(meter.follow_once(db, path)["repeated"], 1)

    def test_caddy_rotation_keeps_zero_bytes_and_unknown_completion(self):
        with tempfile.TemporaryDirectory() as t, contextlib.closing(sqlite3.connect(":memory:")) as db:
            db.executescript((SERVER / "Mediaflow/Statistics/DeliverySchema.sql").read_text())
            receipt = "1" * 32
            db.execute("""INSERT INTO mf_delivery_receipts(receipt,stamp,viewer,item,kind,origin_status)
                VALUES(?,1,'fixture','item','download',206)""", (receipt,))
            db.commit()
            path = Path(t) / "delivery.jsonl"
            rotated = path.with_name("delivery-2026-12-06T16-30-10.123-size.jsonl")
            rotated.write_text(f'{{"mediaflow_receipt":"{receipt}","status":206,"size":0,"duration":0.012}}\n')
            path.write_text('{"status":200,"size":4,"duration":0.01}\n')
            totals = meter.follow_once(db, path, "caddy")
            self.assertEqual((totals["recorded"], totals["ignored"]), (1, 1))
            self.assertEqual(db.execute("SELECT measured_bytes,response_completed,elapsed_ms FROM mf_delivery_receipts")
                             .fetchone(), (0, None, 12))
            self.assertFalse(any(meter.follow_once(db, path, "caddy").values()))

    def test_follow_remembers_a_counter_that_arrives_before_the_receipt(self):
        with tempfile.TemporaryDirectory() as t:
            path = Path(t) / "delivery.jsonl"
            database = path.with_suffix(".db")
            receipt = "a" * 32
            counter = f'{{"mediaflow_receipt":"{receipt}","status":206,"size":32,"duration":0.01}}\n'
            path.write_text(counter)
            with contextlib.closing(sqlite3.connect(database)) as db:
                db.executescript((SERVER / "Mediaflow/Statistics/DeliverySchema.sql").read_text())
                self.assertEqual(meter.follow_once(db, path, "caddy")["deferred"], 1)
                self.assertFalse(any(meter.follow_once(db, path, "caddy").values()))
            path.unlink()
            with contextlib.closing(sqlite3.connect(database)) as db:
                with db:
                    db.execute("""INSERT INTO mf_delivery_receipts(receipt,stamp,viewer,item,kind,origin_status)
                        VALUES(?,1,'fixture','item','video',206)""", (receipt,))
                self.assertEqual(meter.follow_once(db, path, "caddy")["recorded"], 1)
                path.write_text(counter)
                self.assertEqual(meter.follow_once(db, path, "caddy")["repeated"], 1)
                self.assertEqual(db.execute("SELECT measured_bytes,response_completed FROM mf_delivery_receipts").fetchone(),
                                 (32, None))

    def test_city_csv_ipv4_ipv6_and_vpn_overlay(self):
        with tempfile.TemporaryDirectory() as t:
            path = Path(t)
            (path/"GeoLite2-City-Locations-en.csv").write_text(
                "geoname_id,city_name,subdivision_1_name,country_iso_code\n42,Fixture City,Region,XX\n")
            for family, network in [("IPv4","203.0.113.0/24"), ("IPv6","2001:db8::/32")]:
                (path/f"GeoLite2-City-Blocks-{family}.csv").write_text(
                    "network,geoname_id,latitude,longitude,accuracy_radius\n" + network + ",42,52.4,1.3,25\n")
            target = path / "areas.db"
            overlay = StringIO("network,kind,region,latitude,longitude,radius_km\n203.0.113.0/28,vpn,,,,\n")
            geo.build(path, target, overlay=overlay)
            with contextlib.closing(sqlite3.connect(target)) as db:
                self.assertEqual(db.execute("SELECT kind,count(*) FROM geo GROUP BY kind ORDER BY kind").fetchall(),
                    [("region",2),("vpn",1)])
                self.assertEqual(db.execute("SELECT DISTINCT name FROM geo WHERE kind='region'").fetchall(), [("Fixture City, XX",)])

    def test_geographical_layers_and_atomic_validation(self):
        csv = ("network,kind,region,latitude,longitude,radius_km\n"
               "203.0.113.0/24,region,Fixture,48.1234,11.8789,30\n"
               "203.0.113.64/26,vpn,,,,\n"
               "2001:db8::/32,region,Fixture IPv6,0.12,0.28,5\n")
        with tempfile.TemporaryDirectory() as t:
            target = Path(t) / "geo.db"
            geo.build(StringIO(csv), target)
            with contextlib.closing(sqlite3.connect(target)) as db:
                self.assertEqual(db.execute("SELECT lat,lon,radius FROM geo WHERE family=4 AND kind='region'").fetchone(),
                    (48.1,11.9,38))
                self.assertEqual(db.execute("SELECT length(base),radius FROM geo WHERE family=6").fetchone(), (16,25))
            before = target.read_bytes()
            with self.assertRaisesRegex(ValueError, "Overlapping"):
                geo.build(StringIO(csv + "203.0.113.128/25,region,Overlap,0,0,1\n"), target)
            self.assertEqual(target.read_bytes(), before)


if __name__ == "__main__":
    unittest.main()
