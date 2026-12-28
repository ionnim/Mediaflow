"""Exercise the plugin against live Jellyfin, exclusively in live.py's disposable library."""
import base64
import json
import shutil
import time

ROUTE = "/Mediaflow/v1/spotlight"


def seed(root):
    for folder in ("movies", "private"):
        nfo = next((root / folder).glob("Fixture 00*/*.nfo" if folder == "movies" else "*/*.nfo"))
        actor = "Fixture Actor" if folder == "movies" else "Private Actor"
        nfo.write_text(nfo.read_text().replace("</movie>",
            f"<actor><name>{actor}</name><role>Test</role></actor></movie>"))
    directed = next((root / "movies").glob("Fixture 04*/*.nfo"))
    directed.write_text(directed.read_text().replace("</movie>", "<director>Fixture Director</director></movie>"))
    shutil.copyfile(next((root / "movies").glob("*/poster.jpg")), next((root / "private").glob("*")) / "poster.jpg")
    for i, name in [(1, "Крис Эванс"), (2, "Chris Evans"), (6, "Chris Evans Jr"), (7, "Somebody Else")]:
        nfo = next((root / "movies").glob(f"Fixture {i:02}*/*.nfo"))
        nfo.write_text(nfo.read_text().replace("</movie>",
            f"<actor><name>{name}</name><role>Test</role></actor></movie>"))


def stable_page(client, viewer, path=ROUTE):
    # Jellyfin can still be writing metadata immediately after the fixture scan.
    for _ in range(20):
        connection, resp = client.request("GET", path, viewer)
        try:
            if resp.status == 200:
                return json.loads(resp.read())
            assert resp.status == 409, resp.status
        finally:
            connection.close()
        time.sleep(.25)
    raise AssertionError("unstable revision")


def resolve_links(client, viewer, uid, movies, series, allow):
    path = ROUTE + "/resolve?"
    client.call("GET", path + "kind=movie&tmdb=1000", expected=401)
    for query in ("kind=film&tmdb=1000", "kind=movie&imdb=nm1234567", "kind=series&tvdb=0",
                  "kind=movie&tmdb=1000&tmdb=1001", "kind=series&userId=x&tmdb=2000"):
        client.call("GET", path + query, viewer, expected=400)

    def lookup(query):
        answer = stable_page(client, viewer, path + query)
        assert set(answer) == {"schema", "serverId", "userId", "ids"}
        assert answer["schema"] == 1 and answer["userId"] == uid.replace("-", "")
        return answer["ids"]

    assert lookup("kind=movie&tmdb=1000") == [movies[0]]
    assert lookup("kind=movie&tmdb=1000&imdb=tt0000001&tvdb=1") == [movies[0]]
    assert lookup("kind=series&tmdb=2000") == [series[0]]
    assert not lookup("kind=series&tmdb=1000") and not lookup("kind=movie&tmdb=1016")
    allow(["movies", "shows"], blocked_tags=["fixture-parental"])
    assert not lookup("kind=movie&tmdb=1000")
    allow(["shows"])
    assert not lookup("kind=movie&tmdb=1001")
    allow(["movies", "shows"])
    assert lookup("kind=movie&tmdb=1000") == [movies[0]]
    print("Share links: scoped lookup, denied folders, blocked tags and revocation passed.")


def run(client, admin, viewer, uid, movies, series, hidden, allow, root, version):
    call = client.call
    assert "spotlight" in call("GET", "/Mediaflow/v1/capabilities", viewer)["features"]
    call("GET", ROUTE, expected=401)
    call("GET", ROUTE + "?limit=121", viewer, expected=400)
    call("POST", ROUTE + "/images", body={}, expected=401)

    def read(since=None):
        path = ROUTE if not since else ROUTE + "?since=" + since
        for _ in range(20):
            connection, resp = client.request("GET", path, viewer)
            try:
                if resp.status == 200:
                    result = json.loads(resp.read())
                    assert result["pluginVersion"] == version
                    assert result["imageBatchLimit"] == 96
                    return result
                assert resp.status == 409, resp.status
            finally:
                connection.close()
            time.sleep(.25)
        raise AssertionError("unstable revision")

    def images(revision, ids):
        conn, resp = client.request("POST", ROUTE + "/images", viewer, {"revision": revision, "ids": ids})
        try:
            assert resp.status == 200, resp.status
            assert "no-store" in resp.getheader("Cache-Control", "")
            raw = resp.read()
            assert raw[:4] == b"MFS1"
            raw = raw[4:]
            frames = []
            for key in ids:
                assert raw[:32].decode() == key
                size = int.from_bytes(raw[32:36], "big")
                assert size <= 65536
                frames.append(raw[36:36+size])
                raw = raw[36+size:]
            assert not raw
            return frames
        finally:
            conn.close()

    # Let the fixture's initial scheduled scan and image extraction complete.
    time.sleep(3)
    full = read()
    rows = {r["Id"]: r for r in full["items"]}
    assert full["userId"] == uid.replace("-", "") and full["baseline"] is None
    assert full["changeCount"] == full["total"] == len(rows) == 17 and set(rows) == set(movies + series)
    assert rows[series[0]]["Type"] == "Series" and not any("UserData" in r or "Path" in r for r in rows.values())
    actor, = rows[movies[0]]["People"]
    assert actor["Name"] == "Fixture Actor" and actor["Type"] == "Actor"
    assert rows[movies[0]]["ImageTags"]["Primary"]
    rev = full["revision"]
    split_route = ROUTE + "?separatePeople=true"
    split_page = stable_page(client, viewer, split_route)
    assert split_page["schema"] == 2 and split_page["baseline"] is None
    assert split_page["total"] == len(split_page["items"]) + len(split_page["people"])
    assert all("People" not in row for row in split_page["items"])
    assert len({p["Id"] for p in split_page["people"]}) == len(split_page["people"])
    assert all(p["Name"] != "Private Actor" for p in split_page["people"])
    director, = [p for p in split_page["people"] if p["Name"] == "Fixture Director"]
    assert director["Type"] == "Director" and director["Director"]
    for entry in (actor, director):
        direct = call("GET", ROUTE + "/person?id=" + entry["Id"], viewer)
        assert direct["id"] == entry["Id"] and direct["name"] == entry["Name"]
        assert direct["userId"] == uid.replace("-", "") and direct["serverId"] == full["serverId"]
    assert stable_page(client, viewer, split_route + "&since=" + split_page["revision"])["changeCount"] == 0
    assert stable_page(client, viewer, split_route + "&since=" + rev)["baseline"] is None
    photo = base64.b64encode(next((root / "movies").glob("*/poster.jpg")).read_bytes())
    conn, response = client.request("POST", "/Items/" + actor["Id"] + "/Images/Primary",
                                    admin, photo, {"Content-Type": "image/jpeg"})
    try:
        assert response.status == 204, response.status
    finally:
        conn.close()
    time.sleep(1)
    changed = read(rev)
    assert changed["baseline"] == rev and changed["changeCount"] == 1, changed["changeCount"]
    assert changed["items"][0]["People"][0]["PrimaryImageTag"]
    photo_delta = stable_page(client, viewer, split_route + "&since=" + split_page["revision"])
    assert photo_delta["changeCount"] == 1 and photo_delta["items"] == []
    assert photo_delta["people"][0]["Id"] == actor["Id"] and photo_delta["people"][0]["PrimaryImageTag"]
    assert images(photo_delta["revision"], [actor["Id"]])[0].startswith(b"\xff\xd8")
    rev = changed["revision"]
    same = read(rev)
    assert same["changeCount"] == 0 and not same["items"] and same["revision"] == rev
    page = call("GET", ROUTE + "?limit=3", viewer)
    second = call("GET", ROUTE + "?limit=3&offset=3&revision=" + rev, viewer)
    assert page["pluginVersion"] == second["pluginVersion"] == version
    print("Spotlight plugin version on full, unchanged and subsequent pages:", version)
    assert len(set(r["Id"] for r in page["items"] + second["items"])) == 6
    call("GET", ROUTE + "?offset=3&revision=" + "0"*64, viewer, expected=409)
    private_actor = next(r for r in call("GET", ROUTE, admin)["items"] if r["Id"] == hidden)["People"][0]["Id"]
    frames = images(rev, [movies[0], actor["Id"], hidden, private_actor, movies[2]])
    for jpg in frames[:2]:
        assert jpg.startswith(b"\xff\xd8") and jpg.endswith(b"\xff\xd9"), len(jpg)
    assert frames[2:] == [b"", b"", b""]
    call("POST", ROUTE + "/images", viewer, {"revision": rev, "ids": movies * 2}, 400)
    test_ids = [f"{i:032x}" for i in range(1, 98)]
    assert images(rev, test_ids[:96]) == [b""] * 96
    call("POST", ROUTE + "/images", viewer, {"revision": rev, "ids": test_ids}, 400)
    call("POST", ROUTE + "/images", admin, {"revision": rev, "ids": movies[:1]}, 409)

    def update_person(i, tmdb, imdb="nm0262635", birthday="1981-06-12"):
        person_id = rows[movies[i]]["People"][0]["Id"]
        person = call("GET", "/Items/" + person_id, admin)
        person["ProviderIds"] = {"Tmdb": str(tmdb), "Imdb": imdb}
        person["PremiereDate"] = birthday + "T00:00:00.0000000Z"
        call("POST", "/Items/" + person_id, admin, person, 204)

    def grouped(since):
        diff = read(since)
        assert diff["baseline"] == since and diff["changeCount"] == 2, diff["changeCount"]
        assert {i["Id"] for i in diff["items"]} == {movies[1], movies[2]}
        return diff["revision"], [i["People"][0] for i in diff["items"]]

    update_person(1, 10001)
    update_person(2, 10002)
    update_person(6, 10003, birthday="1990-01-01")
    update_person(7, 10004)
    rev, pair = grouped(rev)
    assert {p["SpotlightIdentity"]["group"] for p in pair} == {rows[movies[1]]["People"][0]["Id"]}
    assert {p["SpotlightIdentity"]["tmdb"] for p in pair} == {"10001", "10002"}
    assert {p["SpotlightIdentity"]["birth"] for p in pair} == {"1981-06-12"}
    assert all("SpotlightIdentity" not in p for row in read()["items"] if row["Id"] in (movies[6], movies[7])
               for p in row["People"])
    assert read(rev)["changeCount"] == 0
    update_person(2, 10001, imdb="nm0999999")
    rev, split = grouped(rev)
    assert all("SpotlightIdentity" not in p for p in split)
    update_person(2, 10001)
    rev, joined = grouped(rev)
    assert len({p["SpotlightIdentity"]["group"] for p in joined}) == 1
    print("Spotlight people: bilingual aliases, IMDb conflict, wrong birthday/name and regrouped deltas passed.")

    single = call("GET", "/Items/" + movies[3], admin)
    single["OriginalTitle"] = "Example Original"
    call("POST", "/Items/" + movies[3], admin, single, 204)
    updated = read(rev)
    assert updated["changeCount"] == 1 and updated["items"][0]["OriginalTitle"] == "Example Original"
    rev = updated["revision"]
    call("DELETE", "/Items/" + movies[5], admin, expected=204)
    removed = read(rev)
    assert removed["removed"] == [movies[5]] and removed["items"] == []
    allow(["shows"])
    call("GET", ROUTE + "?offset=3&revision=" + rev, viewer, expected=409)
    call("POST", ROUTE + "/images", viewer, {"revision": removed["revision"], "ids": [movies[0]]}, 409)
    for entry in (actor, director):
        call("GET", ROUTE + "/person?id=" + entry["Id"], viewer, expected=404)
    narrowed = read(removed["revision"])
    assert narrowed["baseline"] is None and [r["Id"] for r in narrowed["items"]] == series
    print("Spotlight: complete catalog, 0 unchanged, 1 photo update, 1 title update, 1 removal, "
          "2 JPEGs in one batch, hidden content refused, paging and policy invalidation passed.")
