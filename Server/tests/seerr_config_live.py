"""Verify Jellyfin's Mediaflow dashboard page and profile-scoped Seerr discovery."""

import json


PLUGIN_ID = "61d43891-8aa9-4225-ba91-a091eace7262"
CONFIGURATION = f"/Plugins/{PLUGIN_ID}/Configuration"
DISCOVERY = "/Mediaflow/v1/seerr"
DASHBOARD = "/web/ConfigurationPage?name=Mediaflow"
FIXTURE_URL = "https://seerr.example.invalid:8443/requests"


def run(client, administrator, viewer, restart):
    call = client.call

    def read_route(expected_url, token=viewer):
        connection, response = client.request("GET", DISCOVERY, token)
        try:
            assert response.status == 200
            directives = response.getheader("Cache-Control", "").lower().replace(" ", "").split(",")
            assert {"private", "no-store"} <= set(directives)
            assert json.loads(response.read()) == {"url": expected_url}
        finally:
            connection.close()

    call("GET", DISCOVERY, expected=401)
    call("POST", "/Auth/Keys?app=mediaflow-seerr-fixture", administrator, expected=204)
    api_key = next(row["AccessToken"] for row in call("GET", "/Auth/Keys", administrator)["Items"]
                   if row["AppName"] == "mediaflow-seerr-fixture")
    call("GET", DISCOVERY, api_key, expected=403)
    read_route(None)
    read_route(None, administrator)

    call("GET", CONFIGURATION, viewer, expected=403)
    call("POST", CONFIGURATION, viewer, {"SeerrUrl": FIXTURE_URL}, expected=403)
    read_route(None)
    pages = call("GET", "/web/ConfigurationPages", administrator)
    assert any(page["Name"] == "Mediaflow" for page in pages)
    connection, response = client.request("GET", DASHBOARD, administrator)
    try:
        assert response.status == 200
        assert "text/html" in response.getheader("Content-Type", "")
        html = response.read()
        assert b"Seerr" in html and b"Mediaflow/v1/index/status" in html and b"mediaflowRefreshIndex" in html
    finally:
        connection.close()

    original_config = call("GET", CONFIGURATION, administrator)
    assert original_config["EnableModelMirror"] is True
    call("POST", CONFIGURATION, administrator, {**original_config, "SeerrUrl": f" {FIXTURE_URL}/ "}, expected=204)
    read_route(FIXTURE_URL)
    read_route(FIXTURE_URL, administrator)
    assert call("GET", CONFIGURATION, administrator)["SeerrUrl"] == FIXTURE_URL

    unsafe_values = (
        "http://seerr.example.invalid/",
        "//seerr.example.invalid/",
        "https://fixture-name:fixture-value@seerr.example.invalid/",
        f"{FIXTURE_URL}?example=value",
        f"{FIXTURE_URL}#example",
        "https://seerr.example.invalid/requests\\other",
        f"{FIXTURE_URL}/%2fother",
        f"{FIXTURE_URL}/%252fother",
    )
    for unsafe in unsafe_values:
        call("POST", CONFIGURATION, administrator, {**original_config, "SeerrUrl": unsafe}, expected=400)
        read_route(FIXTURE_URL)

    restart()
    read_route(FIXTURE_URL)
    stored = call("GET", CONFIGURATION, administrator)
    assert stored["EnableModelMirror"] is True
    assert stored["ModelQuotaBytes"] == original_config["ModelQuotaBytes"]
    call("POST", CONFIGURATION, administrator, {**stored, "SeerrUrl": ""}, expected=204)
    read_route(None)
    restart()
    read_route(None)
    print("Seerr: dashboard, permissions, HTTPS URL validation, no-store viewer discovery, persistence and clearing passed.",
          flush=True)
