"""Audit and transfer Jellyfin Enhanced reviews on the Jellyfin host."""

import argparse
import json
import sqlite3
import sys
import tempfile
import xml.etree.ElementTree as ET
from collections import Counter, defaultdict
from contextlib import closing
from pathlib import Path

from import_enhanced import IncompleteReviewImport, identifier, import_copy, load_json


class TransferError(Exception):
    """An explanation that can be shared without the contents of any review."""


def open_read_only(path):
    return sqlite3.connect(path.resolve(strict=True).as_uri() + "?mode=ro", uri=True, timeout=15)


def backup_database(source, destination):
    with closing(open_read_only(source)) as live, closing(sqlite3.connect(destination)) as copy:
        live.backup(copy)
        if copy.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
            raise TransferError("The Mediaflow backup did not pass SQLite quick_check.")


def enhanced_visibility(configuration):
    root = ET.parse(configuration).getroot()
    fields = {child.tag.split("}")[-1]: child.text for child in root}

    def enabled(key, default=False):
        value = fields.get(key, str(default)).strip().lower()
        if value not in ("true", "false"):
            raise TransferError("The Enhanced configuration has an invalid visibility setting.")
        return value == "true"

    shared = enabled("ShowUserReviews")
    shared_feed = (shared and enabled("ActivityFeedEnabled")
                   and enabled("ActivityFeedShowReviewed", True)
                   and not enabled("ActivityFeedOwnOnlyForNonAdmins"))
    return shared, shared_feed


def source_title(review):
    kind = review["MediaType"]
    tmdb = review["TmdbId"]
    if kind in ("movie", "tv") and isinstance(tmdb, str) and tmdb.isascii() and tmdb.isdigit():
        return kind + ":" + tmdb
    return None


def catalog_mapping(catalog, reviews):
    keys = [source_title(review) for review in reviews]
    tmdb_ids = sorted({key.split(":")[1] for key in keys if key})
    candidates = defaultdict(set)
    with closing(open_read_only(catalog)) as db:
        authors = {identifier(row[0]) for row in db.execute("SELECT Id FROM Users")}
        for start in range(0, len(tmdb_ids), 400):
            batch = tmdb_ids[start:start + 400]
            placeholders = ",".join("?" for _ in batch)
            rows = db.execute(f"""
                SELECT item.Id, item.Type, provider.ProviderValue
                FROM BaseItemProviders AS provider
                JOIN BaseItems AS item ON item.Id = provider.ItemId
                WHERE provider.ProviderId = 'Tmdb' COLLATE NOCASE
                AND provider.ProviderValue IN ({placeholders})
                """, batch)
            for item_id, item_type, tmdb in rows:
                kind = {"Movie": "movie", "Series": "tv"}.get(item_type.rsplit(".", 1)[-1])
                if kind:
                    candidates[kind + ":" + tmdb].add(identifier(item_id))

    verified = {key: next(iter(matches)) for key, matches in candidates.items() if len(matches) == 1}
    issues = Counter()
    for row, key in zip(reviews, keys):
        if identifier(row["UserId"]) not in authors:
            issues["missing_author"] += 1
        elif key is None:
            issues["season_episode_or_unsupported_title"] += 1
        elif key not in candidates:
            issues["missing_title"] += 1
        elif key not in verified:
            issues["ambiguous_title"] += 1
    used_authors = sorted({identifier(row["UserId"]) for row in reviews} & authors)
    return used_authors, verified, dict(issues)


def verify_records(database, reviews, mapping):
    counts = dict(matching=0, changed=0, missing=0)
    with closing(open_read_only(database)) as db:
        for review in reviews:
            author = identifier(review["UserId"])
            item = mapping["verifiedItems"][source_title(review)]
            stored = db.execute("""
                SELECT content,rating,created_at,updated_at,shared,in_feed
                FROM mf_reviews WHERE item_id=? AND author_id=?
                """, (item, author)).fetchone()
            expected = (review["Content"], review["Rating"], review["CreatedAt"], review["UpdatedAt"],
                        int(mapping["audience"] == "shared"), int(mapping["sharedFeed"]))
            counts["missing" if stored is None else "matching" if stored == expected else "changed"] += 1
    return counts


def transfer(jellyfin_data, backup_dir, apply):
    jellyfin_data = jellyfin_data.resolve(strict=True)
    data = jellyfin_data / "data"
    targets = list((data / "mediaflow").glob("*/mediaflow.db"))
    if len(targets) != 1:
        raise TransferError("Expected a single initialized Mediaflow database in this Jellyfin directory.")
    target = targets[0]
    server = identifier(target.parent.name)
    config_directory = jellyfin_data / "plugins" / "configurations"
    enhanced = config_directory / "Jellyfin.Plugin.JellyfinEnhanced"
    original = enhanced / "reviews.json"
    if original.stat().st_size > 64 << 20:
        raise TransferError("The Enhanced export exceeds the review importer's size limit.")
    original_contents = original.read_bytes()
    shared, shared_feed = enhanced_visibility(config_directory / "Jellyfin.Plugin.JellyfinEnhanced.xml")

    with tempfile.TemporaryDirectory(prefix="mediaflow-review-check-") as temporary:
        work = Path(temporary)
        export = work / "reviews.json"
        export.write_bytes(original_contents)
        reviews = list(load_json(export, 64 << 20)["Reviews"].values())
        if not reviews:
            raise TransferError("The Enhanced review file contains no records.")

        authors, titles, issues = catalog_mapping(data / "jellyfin.db", reviews)
        document = dict(serverId=server, verifiedUserIds=authors, verifiedItems=titles,
                        audience="shared" if shared else "own", sharedFeed=shared_feed)
        mapping = work / "mapping.json"
        mapping.write_text(json.dumps(document), encoding="utf-8")

        copy_dir = work / server
        copy_dir.mkdir()
        copy = copy_dir / "mediaflow.db"
        backup_database(target, copy)
        checked = import_copy(copy, export, mapping)
        summary = dict(source_total=len(reviews),
                       source_with_rating=sum(row["Rating"] is not None for row in reviews),
                       source_with_text=sum(bool(row["Content"].strip()) for row in reviews),
                       ready=checked["copied"], already_imported=checked["duplicate"],
                       unmapped=checked["unmapped"], conflicts=checked["conflict"],
                       unresolved=issues, shared_on_titles=shared, shared_in_feed=shared_feed)
        print("Audit: " + json.dumps(summary), flush=True)
        if checked["unmapped"] or checked["conflict"]:
            return 2
        if not apply:
            return 0

        if checked["copied"]:
            backup_dir = backup_dir.resolve()
            if backup_dir == jellyfin_data or jellyfin_data in backup_dir.parents:
                raise TransferError("Choose a backup directory outside Jellyfin's data directory.")
            backup_dir.mkdir(parents=True, exist_ok=True)
            saved = Path(tempfile.mkdtemp(prefix="before-mediaflow-reviews-", dir=backup_dir)) / server
            saved.mkdir()
            backup_database(target, saved / "mediaflow.db")
            if original.read_bytes() != original_contents:
                raise TransferError("The Enhanced review file changed during the audit. Rerun the command.")
            try:
                applied = import_copy(target, export, mapping, apply=True, require_complete=True)
            except IncompleteReviewImport as error:
                print("Rolled back: " + json.dumps(error.counts))
                return 2
            print("Applied: " + json.dumps(applied))
            print("Backup directory: " + str(saved.parent))
        else:
            print("Applied: no new reviews")

        final = verify_records(target, reviews, document)
        final["enhanced_changed_during_transfer"] = original.read_bytes() != original_contents
        print("Verified: " + json.dumps(final))
        return 3 if final["missing"] or final["changed"] or final["enhanced_changed_during_transfer"] else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--jellyfin-data", type=Path, required=True)
    parser.add_argument("--backup-dir", type=Path)
    parser.add_argument("--apply", action="store_true", help="apply only after a complete audit and a backup")
    args = parser.parse_args()
    if args.apply and not args.backup_dir:
        parser.error("--apply requires --backup-dir")
    try:
        return transfer(args.jellyfin_data, args.backup_dir, args.apply)
    except TransferError as error:
        print(str(error), file=sys.stderr)
    except (OSError, ValueError, KeyError, TypeError, AttributeError, sqlite3.Error, ET.ParseError) as error:
        print(f"Transfer could not continue ({type(error).__name__}). Check the Jellyfin data path, "
              "the Enhanced configuration and the SQLite schema.", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
