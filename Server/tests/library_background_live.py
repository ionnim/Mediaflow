"""Exercise the queued library reports on the disposable Jellyfin host."""
import json
import time

BASE = "/Mediaflow/v1/statistics"
SUMMARY = BASE + "/admin/library/analytics?summaryOnly=true&background=true"
SERVER = BASE + "/admin/library/coverage?background=true"
PERSONAL = BASE + "/self/library/coverage?coverageOnly=true&background=true"


def run(client, admin, viewer, allow):
    call = client.call
    for token in (admin, viewer):
        features = call("GET", BASE + "/capabilities?featuresOnly=true", token)["features"]
        assert "libraryBackground" in features
    call("GET", PERSONAL, expected=401)
    for path in (SUMMARY, SERVER):
        call("GET", path, viewer, expected=403)
    call("GET", BASE + "/admin/library/analytics?background=true", admin, expected=400)
    call("GET", PERSONAL + "&from=1", viewer, expected=400)

    def report(path, token):
        # A first response must acknowledge the job even on a tiny 18-item fixture.
        # Subsequent requests may see either the same pending job or its result.
        start = time.monotonic()
        first = True
        while time.monotonic() - start < 30:
            conn, response = client.request("GET", path, token)
            try:
                assert response.status in (200, 202), response.status
                if first:
                    assert response.status == 202, "Expected a new scoped background job"
                first = False
                body = json.loads(response.read())
                if response.status == 200:
                    assert body["status"] == "available"
                    return body
                assert body == {"status": "pending", "retryAfterSeconds": 3}
                assert response.getheader("Retry-After") == "3"
            finally:
                conn.close()
            time.sleep(.1)
        raise AssertionError("Library job did not finish in the test window")

    def counts(body):
        return {r["kind"]: r["denominator"] for r in body["coverage"]}

    summary = report(SUMMARY, admin)
    assert summary == call("GET", SUMMARY, admin)
    assert summary == call("GET", SUMMARY.removesuffix("&background=true"), admin)
    server = report(SERVER, admin)
    assert counts(server) == {"Movie": 17, "Series": 1}
    assert server["progressSource"] == "jellyfinEnabledProfiles"
    assert server == call("GET", SERVER, admin)
    for path in (SUMMARY, SERVER):
        call("GET", path, viewer, expected=403)

    own = report(PERSONAL, viewer)
    assert counts(own) == {"Movie": 16, "Series": 1}
    assert own["progressSource"] == "jellyfinCurrentUserData"
    assert not {"libraries", "quality", "totals", "profiles"}.intersection(own)
    assert own == call("GET", PERSONAL, viewer)
    assert counts(report(PERSONAL, admin)) == {"Movie": 17, "Series": 1}
    try:
        # Revoking access must also invalidate the shared visible-ID cache.
        allow(["private"])
        assert counts(report(PERSONAL, viewer)) == {"Movie": 1, "Series": 0}
        report(SERVER, admin)
        allow(["movies", "shows"], ["fixture-parental"])
        assert counts(report(PERSONAL, viewer)) == {"Movie": 15, "Series": 1}
    finally:
        allow(["movies", "shows"])
    assert counts(report(PERSONAL, viewer)) == {"Movie": 16, "Series": 1}
    print("Library background: polling, warm hits, separate profiles, admin ACL, folders and tags passed.", flush=True)
