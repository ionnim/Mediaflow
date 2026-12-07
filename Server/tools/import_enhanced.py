"""Import a top-level Enhanced reviews.json copy into this server's offline plugin database."""
import argparse
import datetime as dt
import hashlib
import json
import re
import sqlite3
import uuid
from contextlib import closing
from pathlib import Path


class IncompleteReviewImport(Exception):
    def __init__(self, counts):
        super().__init__("Some legacy reviews could not be imported without losing information.")
        self.counts = counts


def identifier(value):
    return uuid.UUID(value).hex


def timestamp(value):
    # Jellyfin serializes up to seven fractional digits. Python 3.9 accepts six.
    normalized = re.sub(r"\.(\d+)(?=Z$|[+-]\d{2}:\d{2}$)",
                        lambda match: "." + match[1][:6].ljust(6, "0"), value)
    date = dt.datetime.fromisoformat(normalized.replace("Z", "+00:00"))
    if date.tzinfo is None:
        raise ValueError("An explicit UTC offset is required on each date.")
    return int(date.timestamp() * 1000)


def load_json(path, limit):
    if path.stat().st_size > limit:
        raise ValueError("Input exceeds the offline importer size limit.")
    def unique(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise ValueError("Duplicate JSON key.")
            result[key] = value
        return result
    return json.loads(path.read_bytes(), object_pairs_hook=unique)


def import_copy(db_path, export_path, mapping_path, apply=False, require_complete=False):
    mapping = load_json(mapping_path, 32 << 20)
    server = identifier(mapping["serverId"])
    if identifier(db_path.parent.name) != server or db_path.name != "mediaflow.db" or not db_path.is_file():
        raise ValueError("Select the matching server directory and existing plugin database.")
    source = load_json(export_path, 64 << 20)["Reviews"]
    users = {identifier(value) for value in mapping["verifiedUserIds"]}
    items = {key: identifier(value) for key, value in mapping["verifiedItems"].items()}
    # Exposure must be explicit, including when a source has disabled its feed, made it own-only
    # or suppressed the review panel. Hidden/disabled/deleted accounts are filtered live by Jellyfin.
    audience = mapping.get("audience", "own")
    if audience not in ("own", "shared"):
        raise ValueError("Unknown audience.")
    shared = int(audience == "shared")
    in_feed = int(shared and mapping.get("sharedFeed") is True)
    stats = dict(copied=0, duplicate=0, unmapped=0, conflict=0)
    database_uri = db_path.resolve().as_uri() + "?mode=rw"
    with closing(sqlite3.connect(database_uri, uri=True, timeout=15)) as db, db:
        db.execute("BEGIN IMMEDIATE")
        for key, row in source.items():
            author = identifier(row["UserId"])
            kind, tmdb = row["MediaType"], row["TmdbId"]
            if key != f"{row['UserId']}:{kind}:{tmdb}":
                raise ValueError("Source key/fields mismatch.")
            title = items.get(f"{kind}:{tmdb}")
            if author not in users or not title or kind not in ("movie", "tv") or not tmdb.isascii() or not tmdb.isdigit():
                stats["unmapped"] += 1
                continue
            content, rating = row["Content"], row["Rating"]
            if not isinstance(content, str) or (rating is not None and
                    (type(rating) not in (int, float) or not (0.5 <= rating <= 5) or (rating * 2) % 1)):
                raise ValueError("Invalid source review.")
            created, updated = row["CreatedAt"], row["UpdatedAt"]
            timestamp(created)
            ms = timestamp(updated)
            digest = hashlib.sha256(json.dumps([title, author, content, rating, created, updated, shared, in_feed],
                ensure_ascii=False, separators=(",", ":")).encode()).hexdigest()
            previous = db.execute("SELECT digest FROM mf_review_imports WHERE server_id=? AND source_key=?",
                                  (server, key)).fetchone()
            if previous:
                stats["duplicate" if previous[0] == digest else "conflict"] += 1
                continue
            change = db.execute("""
                INSERT INTO mf_reviews(item_id, author_id, content, rating, created_at, updated_at, updated_ms,
                                       revision, shared, in_feed, source) VALUES(?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(item_id,author_id) DO NOTHING""",
                (title, author, content, rating, created, updated, ms, uuid.uuid4().hex,
                 shared, in_feed, "jellyfinEnhanced"))
            if not change.rowcount:
                stats["conflict"] += 1
                continue
            db.execute("INSERT INTO mf_review_imports VALUES (?,?,?)", (server, key, digest))
            stats["copied"] += 1
        if require_complete and (stats["unmapped"] or stats["conflict"]):
            raise IncompleteReviewImport(stats)
        if not apply:
            db.rollback()
    return stats


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("database", type=Path)
    parser.add_argument("export", type=Path)
    parser.add_argument("mapping", type=Path)
    parser.add_argument("--apply", action="store_true", help="commit the single transaction, default is a dry run")
    args = parser.parse_args()
    print(json.dumps(import_copy(args.database, args.export, args.mapping, args.apply)))
