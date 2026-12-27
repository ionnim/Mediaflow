#!/usr/bin/env python3
"""Build a public, library-independent CC0 index from Wikidata via QLever.

Run manually when refreshing the bundled data. No Jellyfin or Seerr access.
https://www.wikidata.org/wiki/Wikidata:Licensing
"""
from collections import Counter
import datetime
import gzip
from pathlib import Path
import re
import time
from urllib.parse import urlencode
from urllib.request import Request, urlopen

OUTPUT = Path(__file__).resolve().parents[1] / "Mediaflow/Spotlight/Wikidata.ru.tsv.gz"
PREFIX = ("PREFIX wdt: <http://www.wikidata.org/prop/direct/> "
          "PREFIX rdfs: <http://www.w3.org/2000/01/rdf-schema#> ")
IDS = "SELECT ?w ?tmdb ?imdb WHERE { ?w wdt:P4985 ?tmdb . ?w wdt:P345 ?imdb . } ORDER BY ?w ?tmdb ?imdb"
NAMES = ('SELECT ?w ?ru ?birth WHERE { ?w wdt:P4985 ?t . ?w rdfs:label ?ru . '
         'FILTER(lang(?ru)="ru") OPTIONAL { ?w wdt:P569 ?birth } } ORDER BY ?w ?ru ?birth')


def fetch(query):
    request = Request("https://qlever.dev/api/wikidata?" + urlencode({"query": PREFIX + query}),
                      headers={"Accept": "text/tab-separated-values", "Accept-Encoding": "gzip",
                               "User-Agent": "Mediaflow Jellyfin Spotlight (https://github.com/ionnim/Mediaflow)"})
    with urlopen(request, timeout=90) as response:
        data = response.read()
        if response.headers.get("Content-Encoding") == "gzip":
            data = gzip.decompress(data)
        if not data.endswith(b"\n") or b"!!!!>>#" in data:
            raise ValueError("Incomplete Wikidata result")
        return data.decode().splitlines()


def pages(query, limit):
    body = query[query.index("WHERE"):query.index("ORDER BY")]
    total = int(fetch("SELECT (COUNT(*) AS ?count) " + body)[1])
    header = query.split(" WHERE")[0][7:].replace(" ", "\t")
    for start in range(0, total, limit):
        time.sleep(2)
        lines = fetch(f"{query} LIMIT {limit} OFFSET {start}")
        if lines[0] != header or len(lines) - 1 != min(limit, total - start):
            raise ValueError("Wikidata changed during download")
        yield from lines[1:]


def rows(ids, names):
    # Reject collisions across the complete ID mapping, including people with no RU label.
    by_person = {}
    tmdb_counts, imdb_counts = Counter(), Counter()
    for line in ids:
        person, t, i = line.split("\t")
        if not re.fullmatch(r'"[0-9]+"', t) or not re.fullmatch(r'"nm[0-9]+"', i):
            continue
        tmdb, imdb = int(t[1:-1]), int(i[3:-1])
        tmdb_counts[tmdb] += 1
        imdb_counts[imdb] += 1
        by_person[person] = None if person in by_person else (tmdb, imdb)
    labels = {}
    for line in names:
        person, label, date = line.split("\t")
        pair = by_person.get(person)
        if not pair:
            continue
        tmdb, imdb = pair
        if min(pair) <= 0 or max(pair) > 2**31 - 1 or tmdb_counts[tmdb] != 1 or imdb_counts[imdb] != 1:
            continue
        # A second birth date or label makes this record unsuitable.
        if imdb in labels:
            labels[imdb] = None
            continue
        if date:
            try:
                date = datetime.date.fromisoformat(date[:10]).isoformat()
            except ValueError:
                continue
        if not label.startswith('"') or not label.endswith('"@ru'):
            continue
        name = label[1:-4].replace("\\'", "'").strip()
        if (len(name) <= 160 and re.fullmatch(r"[А-Яа-яЁё .’'‐–\-]+", name)
                and re.search("[А-Яа-яЁё]", name)):
            labels[imdb] = f"{imdb}\t{tmdb}\t{date}\t{name}\n"
    return [labels[i] for i in sorted(labels) if labels[i]]


def build(ids, names):
    records = rows(ids, names)
    if len(records) < 100_000:
        raise ValueError("Incomplete Wikidata index")
    data = gzip.compress("".join(records).encode(), compresslevel=9, mtime=0)
    OUTPUT.write_bytes(data)
    print(f"{len(records)} uniquely identified people")


if __name__ == "__main__":
    build(pages(IDS, 100_000), pages(NAMES, 75_000))
