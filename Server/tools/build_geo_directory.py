#!/usr/bin/env python3
"""Build a read-only local map from licensed CSV network areas, with an optional VPN overlay."""
import argparse
import contextlib
import csv
import ipaddress
from itertools import chain
import math
import os
from pathlib import Path
import sqlite3
import tempfile


SCHEMA = """
PRAGMA user_version=1;
CREATE TABLE geo(kind TEXT NOT NULL,family INTEGER NOT NULL,base BLOB NOT NULL,edge BLOB NOT NULL,
    name TEXT,lat REAL,lon REAL,radius INTEGER,PRIMARY KEY(kind,family,base)) WITHOUT ROWID;
"""


def csv_rows(source):
    reader = csv.DictReader(source)
    if reader.fieldnames != ["network", "kind", "region", "latitude", "longitude", "radius_km"]:
        raise ValueError("Unexpected columns")
    yield from reader


def city_rows(directory, locale, db):
    # Stage names on disk so a complete vendor catalog need not fit in the importer process.
    db.execute("PRAGMA temp_store=FILE")
    db.execute("CREATE TEMP TABLE cities(id TEXT PRIMARY KEY, label TEXT) WITHOUT ROWID")
    directory = Path(directory)
    if not locale.isalnum() and locale not in {"pt-BR", "zh-CN"}:
        raise ValueError("Invalid locale")
    locations, = directory.glob("*-City-Locations-" + locale + ".csv")
    prefix = locations.name.split("-Locations-")[0]
    with locations.open(newline="", encoding="utf-8-sig") as file:
        for row in csv.DictReader(file):
            name = row["city_name"] or row["subdivision_1_name"]
            if name:
                region = ", ".join(filter(None, (name, row["country_iso_code"])))
                db.execute("INSERT INTO cities VALUES(?,?)", (row["geoname_id"], region))
    for family in ("IPv4", "IPv6"):
        with (directory / f"{prefix}-Blocks-{family}.csv").open(newline="", encoding="utf-8-sig") as file:
            for block in csv.DictReader(file):
                if not all(block[k] for k in ("geoname_id", "latitude", "longitude", "accuracy_radius")):
                    continue
                label = db.execute("SELECT label FROM cities WHERE id=?", (block["geoname_id"],)).fetchone()
                if label:
                    yield dict(network=block["network"], kind="region", region=label[0], latitude=block["latitude"],
                        longitude=block["longitude"], radius_km=block["accuracy_radius"])


def build(source, target, *, locale="en", overlay=None):
    fd, filename = tempfile.mkstemp(prefix=".geo-", dir=target.parent)
    os.close(fd)
    try:
        with contextlib.closing(sqlite3.connect(filename)) as db:
            db.executescript(SCHEMA)
            regions = city_rows(source, locale, db) if isinstance(source, Path) else csv_rows(source)
            for row in chain(regions, csv_rows(overlay) if overlay else ()):
                net = ipaddress.ip_network(row["network"], strict=True)
                kind = row["kind"]
                if kind not in {"region", "vpn"}:
                    raise ValueError("Unknown observation type")
                location = [None] * 4
                if kind == "region":
                    label = row["region"].strip()
                    lat, lon, radius = (float(row[key]) for key in ["latitude", "longitude", "radius_km"])
                    if not (0 < len(label) <= 100 and label.isprintable() and -90 <= lat <= 90 and
                            -180 <= lon <= 180 and 0 < radius <= 20000):
                        raise ValueError("Invalid area geometry or name")
                    # Preserve the input radius after shifting its centre to the public 0.1-degree grid.
                    location = [label, round(lat, 1), round(lon, 1), max(25, math.ceil(radius) + 8)]
                db.execute("INSERT INTO geo VALUES(?,?,?,?,?,?,?,?)", (kind, net.version,
                    net.network_address.packed, net.broadcast_address.packed, *location))
            previous = None
            for kind, family, base, edge in db.execute("SELECT kind,family,base,edge FROM geo ORDER BY kind,family,base"):
                if previous and previous[:2] == (kind, family) and base <= previous[2]:
                    raise ValueError("Overlapping network ranges within the same layer")
                previous = (kind, family, edge)
            db.commit()
        os.replace(filename, target)
    finally:
        if os.path.exists(filename):
            os.unlink(filename)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("csv", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--locale", default="en", help="Location-name locale for an extracted MaxMind City CSV distribution")
    parser.add_argument("--overlay", type=Path, help="Local CSV with separate VPN networks")
    args = parser.parse_args()
    with contextlib.ExitStack() as stack:
        def opened(path):
            return stack.enter_context(path.open(newline="", encoding="utf-8-sig"))
        build(args.csv if args.csv.is_dir() else opened(args.csv), args.output,
            locale=args.locale, overlay=opened(args.overlay) if args.overlay else None)
