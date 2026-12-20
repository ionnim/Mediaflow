"""Verify Jellyfin's Mediaflow dashboard page and profile-scoped Seerr discovery."""

import json
import secrets
import xml.etree.ElementTree as ET


PLUGIN_ID = "61d43891-8aa9-4225-ba91-a091eace7262"
CONFIGURATION = f"/Plugins/{PLUGIN_ID}/Configuration"
DISCOVERY = "/Mediaflow/v1/seerr"
DASHBOARD = "/web/ConfigurationPage?name=Mediaflow"
FIXTURE_URL = "https://seerr.example.invalid:8443/requests"


def run(client, administrator, viewer, restart, config_path):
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
        assert b'mediaflowSeerrKey' in html and b'type="password"' in html and b'mediaflowRemoveKey' in html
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
    assert stored["SeerrApiKeyStatus"] == "none"
    first, replacement = secrets.token_urlsafe(34), secrets.token_urlsafe(34)

    def check_key(present):
        config = call("GET", CONFIGURATION, administrator)
        assert config["SeerrApiKeyStatus"] == ("saved" if present else "none")
        assert not {"SeerrApiKey", "ProtectedSeerrApiKey"} & config.keys()
        assert config["EnableModelMirror"] is True
        assert config["ModelQuotaBytes"] == original_config["ModelQuotaBytes"]
        xml = config_path.read_bytes()
        serialized = ET.tostring(ET.fromstring(xml), encoding="unicode")
        for value in (first, replacement):
            assert value not in serialized and value not in json.dumps(config)
        protected = ET.fromstring(xml).findtext("ProtectedSeerrApiKey")
        assert bool(protected) == present
        if protected:
            assert protected not in json.dumps(config)
        for token in (viewer, administrator):
            caps = call("GET", "/Mediaflow/v1/capabilities", token)
            assert ("seerrRequestQueueV1" in caps["features"]) == present
            assert all(value not in json.dumps(caps) for value in (first, replacement))
            read_route(FIXTURE_URL, token)
        return protected

    check_key(False)
    call("POST", CONFIGURATION, viewer, {**stored, "SeerrApiKey": first}, expected=403)
    call("POST", CONFIGURATION, administrator, {**stored, "SeerrApiKey": "a\nb"}, expected=400)
    check_key(False)
    call("POST", CONFIGURATION, administrator, {**stored, "SeerrApiKey": first}, expected=204)
    original = check_key(True)
    restart()
    assert check_key(True) == original
    call("POST", CONFIGURATION, administrator, {**stored, "SeerrApiKey": "", "ProtectedSeerrApiKey": "ignored"}, expected=204)
    assert check_key(True) == original
    call("POST", CONFIGURATION, administrator, {**stored, "SeerrUrl": FIXTURE_URL + "/changed"}, expected=400)
    assert check_key(True) == original
    call("POST", CONFIGURATION, administrator, {**stored, "SeerrApiKey": replacement}, expected=204)
    assert check_key(True) != original
    call("POST", CONFIGURATION, viewer, {**stored, "RemoveSeerrApiKey": True}, expected=403)
    check_key(True)
    call("POST", CONFIGURATION, administrator, {**stored, "RemoveSeerrApiKey": True}, expected=204)
    check_key(False)
    restart()
    check_key(False)
    call("POST", CONFIGURATION, administrator, {**stored, "SeerrUrl": ""}, expected=204)
    read_route(None)
    restart()
    read_route(None)
    print("Seerr dashboard, permissions, URL binding, protected key, restart, replacement and removal passed.",
          flush=True)
