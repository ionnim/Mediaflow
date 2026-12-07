"""Call after the playback fixture has recorded at least two profiles."""
from urllib.parse import urlencode

BASE = "/Mediaflow/v1/statistics/"


def run(call, admin, viewer, allow):
    def read(role, report, token, **query):
        url = BASE + role + "/analytics/" + report
        return call("GET", url + ("?" + urlencode(query) if query else ""), token)
    for report in ("activity", "patterns", "outcomes", "compatibility", "quality", "titles", "marathons", "users"):
        call("GET", BASE + "admin/analytics/" + report, viewer, expected=403)
        server = read("admin", report, admin)
        assert server["timeZone"] == "UTC" and server["rulesVersion"] == 1
        if report == "users":
            call("GET", BASE + "self/analytics/users", viewer, expected=404)
            rows = server["rows"]
            assert len(rows) >= 2 and all(r["activeProfileMs"] <= r["activeStreamMs"] for r in rows)
            chosen = next(r for r in rows if r.get("name"))
            own = read("admin", report, admin, sort="traffic", search=chosen["name"])["rows"]
            assert chosen["userId"] in {r["userId"] for r in own}
            first = read("admin",report,admin,limit=1)
            second = read("admin",report,admin,limit=1,offset=first["nextOffset"])
            assert first["rows"][0]["userId"] != second["rows"][0]["userId"]
            continue
        personal = read("self",report,viewer)
        assert all("userId" not in r for r in personal["rows"])
        if report == "outcomes":
            row = personal["rows"][0]
            assert row["observedViews"] == row["partial"] + row["completed"] + row["unknown"] + row["startOnly"]
        elif report == "activity":
            assert any(r["peakConcurrentStreams"] >= 1 for r in personal["rows"])
        elif report == "compatibility":
            assert any(r["directPlaySessions"] > 0 and r["sessions"] >= r["directPlaySessions"] for r in personal["rows"])
        elif report == "quality":
            assert any(r.get("sourceVideoCodec") and r["sessions"] > 0 for r in server["rows"])
        elif report == "titles":
            assert any(r["uniqueViewers"] >= 2 and r["activeStreamMs"] > 0 for r in server["rows"])
            assert all(r["uniqueViewers"] == 1 for r in personal["rows"])
    call("GET", BASE + "self/analytics/titles?limit=0", viewer, expected=400)
    allow(["shows"])
    try:
        assert not read("self", "titles", viewer)["rows"]
        assert not read("self", "compatibility", viewer)["rows"]
    finally:
        allow(["movies","shows"])
    assert read("self","titles",viewer)["rows"]
    print("Playback analytics: role scopes, content visibility, activity, codec sample sizes, rankings and pagination passed.",flush=True)


def run_marathon(client, admin, viewer, allow, root, ffmpeg):
    """Build a four-second video and let Jellyfin identify three numbered episodes."""
    import os
    from pathlib import Path
    import subprocess
    import time
    from statistics_v1_live import FixturePlayback, poll

    show = Path(root) / "shows" / "Fixture Marathon (2022)"
    season = show / "Season 01"
    season.mkdir(parents=True)
    (show / "tvshow.nfo").write_text("<tvshow><title>Fixture Marathon</title><year>2022</year></tvshow>")
    pattern = Path(root) / "marathon-pattern.mp4"
    subprocess.run([ffmpeg, "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i", "color=s=128x72:r=10",
                    "-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono", "-t", "4", "-c:v", "libx264",
                    "-c:a", "aac", str(pattern)], check=True)
    for episode in range(1, 4):
        filename = season / f"Fixture Marathon S01E{episode:02d}.mp4"
        os.link(pattern, filename)
        filename.with_suffix(".nfo").write_text(f"<episodedetails><title>Fixture Episode {episode}</title>"
                                                f"<season>1</season><episode>{episode}</episode></episodedetails>")
    call = client.call
    call("POST", "/Library/Refresh", admin, expected=204)

    def indexed():
        rows = call("GET", "/Items?Recursive=true&IncludeItemTypes=Episode", viewer)["Items"]
        ours = sorted((e for e in rows if e.get("SeriesName") == "Fixture Marathon" and e.get("IndexNumber") in (1, 2, 3)),
                      key=lambda e: e["IndexNumber"])
        return ours if len(ours) == 3 and all(e.get("RunTimeTicks") for e in ours) else None
    episodes = poll(indexed, "three indexed episodes with known runtime", timeout=90)
    for index, episode in enumerate(episodes):
        duration = episode["RunTimeTicks"] / 10_000_000
        # The first episode is stopped midway, then explicitly resumed under a new play key.
        position = 0
        for finish in ([1.6, duration - 0.05] if index == 0 else [duration - 0.05]):
            fixture = FixturePlayback(client, viewer, episode["Id"].replace("-", "").lower())
            fixture.report(position)
            time.sleep(finish - position)
            fixture.report(finish, "Stopped")
            position = finish

    mine = BASE + "self/analytics/"
    marathon = poll(lambda: next(iter(call("GET", mine + "marathons", viewer)["rows"]), None),
                    "three completed episodes in one observed marathon")
    assert (marathon["firstEpisode"], marathon["lastEpisode"], marathon["episodes"]) == (1, 3, 3)
    assert "userId" not in marathon
    series = episodes[0]["SeriesId"].replace("-", "").lower()
    assert marathon["seriesId"] == series
    first = episodes[0]["Id"].replace("-", "").lower()
    title = next(r for r in call("GET", mine + "titles", viewer)["rows"] if r["itemId"] == first)
    assert (title["sessions"], title["observedViews"], title["completed"]) == (2, 1, 1)
    assert title["activeStreamMs"] >= 3600 and title["bitrateCoveredMs"] > 0
    verify_edition_provenance(client, viewer, first)
    allow(["movies"])
    try:
        assert not call("GET", mine + "marathons", viewer)["rows"]
    finally:
        allow(["movies", "shows"])
    print("Three actual Jellyfin episodes formed a marathon. Two sessions resumed one completed view; rights removal hid the series.", flush=True)


def verify_edition_provenance(client, viewer, item):
    """A subsequent report can retain a previous NowPlayingItem while changing its edition."""
    import uuid
    from statistics_v1_live import FixturePlayback, poll

    fixture = FixturePlayback(client, viewer, item)
    fixture.report(0)
    route = BASE + "self/history"

    def row(predicate):
        return poll(lambda: next((r for r in client.call("GET", route, viewer)["rows"]
                                  if r["itemId"] == item and predicate(r)), None), "selected edition observation")

    active = row(lambda r: r["state"] == "playing" and r["positionMs"] == 0)
    assert active["runtimeMs"] > 0 and active["sourceVideoCodec"] and active["advertisedBitrate"] > 0
    session = active["sessionId"]
    missing = uuid.uuid4().hex
    client.call("POST", "/Sessions/Playing/Progress", viewer,
                {"ItemId": item, "PlaySessionId": fixture.key, "MediaSourceId": missing, "PositionTicks": 1_000_000,
                 "PlayMethod": "DirectPlay", "AudioStreamIndex": 1, "CanSeek": True}, expected=204)
    unmatched = row(lambda r: r["sessionId"] == session and r.get("mediaSourceId") == missing)
    assert all(unmatched.get(field) is None for field in ("runtimeMs","sourceVideoCodec","selectedAudioCodec","advertisedBitrate"))
    # Jellyfin normalizes an omitted ending source to the main item ID even after a different edition.
    client.call("POST", "/Sessions/Playing/Stopped", viewer,
                {"ItemId": item, "PlaySessionId": fixture.key, "PositionTicks": 2_000_000}, expected=204)
    stopped = row(lambda r: r["sessionId"] == session and r["state"] == "stopped")
    assert all(stopped.get(field) is None for field in ("mediaSourceId","runtimeMs","sourceVideoCodec","selectedAudioCodec"))
    print("Selected edition supplied source codec, runtime and bitrate; unresolved edition and conflicting stop remained unknown.", flush=True)
