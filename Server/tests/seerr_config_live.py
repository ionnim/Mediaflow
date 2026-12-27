"""Verify Jellyfin's Mediaflow dashboard page and profile-scoped Seerr discovery."""

import json
import secrets
import time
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
        assert b"mfModelsTab" in html and b"Mediaflow/v1/models/admin" in html and b"mfModelsQuota" in html
        assert b"Seerr" in html and b"Mediaflow/v1/index/status" in html and b"mediaflowRefreshIndex" in html
        assert all(key in html for key in (b"mfDevice", b"mfThreads", b"mfProbe", b"mfEngine", b"mfCudaInstall", b"mfCudaCancel"))
        assert b"mfHarrierUpdate" in html and b"mfHarrierCancel" in html and b"mfHarrierProgress" in html
        assert b'mediaflowSeerrKey' in html and b'type="password"' in html and b'mediaflowRemoveKey' in html
        assert b'geoUpload' in html and b'geoAutomatic' in html and b'geoLicense' in html
        assert b'geoSource' in html and b'db-ip.com' in html and b'maxmind' in html
    finally:
        connection.close()

    index = "/Mediaflow/v1/index"
    for token, code in ((None, 401), (viewer, 403), (api_key, 403)):
        call("GET", index + "/status", token, expected=code)
        call("POST", index + "/harrier/hardware", token, {"mode": "cpu", "threads": 1}, expected=code)
        for action in ("update", "cancel", "probe", "cuda", "cuda/cancel"):
            call("POST", index + "/harrier/" + action, token, expected=code)
    status = call("GET", index + "/status", administrator)
    update = status["update"]
    hardware = status["hardware"]
    assert hardware["mode"] == "auto" and hardware["threads"] == 0
    assert 1 <= hardware["automaticThreads"] <= min(8, hardware["maximumThreads"])
    assert status["cuda"]["bytes"] == 660918521 and status["cuda"]["installedBytes"] == 780272464
    if not status["cuda"]["supported"]:
        call("POST", index + "/harrier/cuda", administrator, expected=409)
    call("POST", index + "/harrier/cuda/cancel", administrator, expected=409)
    if not update["active"]:
        call("POST", index + "/harrier/probe", administrator, expected=409)
    setting = index + "/harrier/hardware"
    for mode, threads in (("cuda", 1), ("auto", -1), ("gpu", hardware["maximumThreads"] + 1)):
        call("POST", setting, administrator, {"mode": mode, "threads": threads}, expected=400)
    call("POST", setting, administrator, {"mode": "cpu", "threads": 1}, expected=204)
    assert call("GET", index + "/status", administrator)["hardware"]["mode"] == "cpu"
    assert update["model"] == "Microsoft Harrier 0.6B" and update["bytes"] == 1198183680
    assert not update["busy"]
    call("POST", index + "/harrier/cancel", administrator, expected=409)
    if not update["supported"]:
        call("POST", index + "/harrier/update", administrator, expected=409)

    geo = "/Mediaflow/v1/statistics/admin/geoip"
    for token, code in ((None, 401), (viewer, 403), (api_key, 403)):
        call("GET", geo, token, expected=code)
        call("GET", "/Mediaflow/v1/statistics/admin/map?includeTargets=true", token, expected=code)
        for path in ("/update", "/remove", "/settings"):
            call("POST", geo + path, token, {}, expected=code)
        connection, response = client.request("POST", geo + "/upload", token, b"invalid",
                                              {"Content-Type": "application/octet-stream"})
        try:
            assert response.status == code
        finally:
            connection.close()
    def idle():
        for _ in range(100):
            state = call("GET", geo, administrator)
            if not state["busy"] and state["checkedUtc"]:
                return state
            time.sleep(.1)
        raise AssertionError("The isolated server did not finish its GeoIP check")

    # The fixture blocks outbound HTTP. A clean install tries DB-IP without credentials.
    initial = idle()
    assert initial["source"] == "dbip" and not initial["hasKey"] and initial["automatic"]
    assert not initial["ready"] and initial["result"] == "network" and initial["nextUtc"]
    call("POST", geo + "/update", administrator, expected=202)
    assert idle()["result"] == "network"
    call("POST", geo + "/settings", administrator, {"source": "other"}, expected=400)
    call("POST", geo + "/settings", administrator, {"automatic": True}, expected=400)
    geo_key = secrets.token_urlsafe(32)
    call("POST", geo + "/settings", administrator, {"account": "42", "licenseKey": geo_key}, 204)
    saved = call("GET", geo, administrator)
    assert saved["source"] == "maxmind" and saved["hasKey"] and not saved["automatic"] and geo_key not in json.dumps(saved)
    call("POST", geo + "/settings", administrator, {"removeKey": True}, 409)
    call("POST", geo + "/settings", administrator, {"revision": saved["revision"], "account": "43"}, 400)
    call("POST", geo + "/settings", administrator, {"revision": saved["revision"], "source": "dbip", "automatic": True}, 204)
    switched = idle()
    assert switched["source"] == "dbip" and switched["hasKey"] and switched["result"] == "network"
    call("POST", geo + "/settings", administrator, {"revision": switched["revision"], "source": "off", "removeKey": True}, 204)
    assert not call("GET", geo, administrator)["hasKey"]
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
    disabled = call("GET", geo, administrator)
    assert disabled["source"] == "off" and not disabled["automatic"] and not disabled["nextUtc"]
    call("POST", geo + "/update?revision=" + str(disabled["revision"]), administrator, expected=400)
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
    # Model settings must leave the saved Seerr key and the separate index worker alone.
    mirror = "/Mediaflow/v1/models/admin"
    config = {"enabled": True, "quotaBytes": original_config["ModelQuotaBytes"]}
    for token, code in ((None, 401), (viewer, 403), (api_key, 403)):
        call("GET", mirror, token, expected=code)
        for action in ("/settings", "/bonsai/download", "/bonsai/cancel", "/bonsai/remove"):
            call("POST", mirror + action, token, config, code)
    state = call("GET", mirror, administrator)
    assert state["enabled"] and state["quotaBytes"] == config["quotaBytes"]
    assert [m["id"] for m in state["models"]] == ["qwen", "bonsai", "gemmaLite", "ministral"]
    assert state["models"][2]["bytes"] == 2_481_831_936
    assert all(m["state"] == "available" for m in state["models"])
    for model in ("harrier", "other"):
        for action in ("download", "cancel", "remove"):
            call("POST", f"{mirror}/{model}/{action}", administrator, expected=404)
    call("POST", mirror + "/settings", administrator, {"enabled": True, "quotaBytes": 0}, 400)
    call("POST", mirror + "/settings", administrator, {"enabled": True, "quotaBytes": 1}, 204)
    call("POST", mirror + "/bonsai/download", administrator, expected=507)
    call("POST", mirror + "/settings", administrator, {"enabled": False, "quotaBytes": 8_000_000_000}, 204)
    call("POST", mirror + "/bonsai/download", administrator, expected=404)
    assert "models" not in call("GET", "/Mediaflow/v1/capabilities", viewer)["features"]
    assert ET.parse(config_path).findtext("ModelQuotaBytes") == "8000000000"
    call("POST", mirror + "/settings", administrator, config, 204)
    assert "models" in call("GET", "/Mediaflow/v1/capabilities", viewer)["features"]
    assert check_key(True) == original
    print("Model dashboard: admin access, four files, quota, opt-in and Seerr isolation verified.", flush=True)
    restart()
    restored = call("GET", index + "/status", administrator)["hardware"]
    assert restored["mode"] == "cpu" and restored["threads"] == 1
    call("POST", setting, administrator, {"mode": "auto", "threads": 0}, expected=204)
    print("Index dashboard: accelerator permissions, settings validation and persistence verified.", flush=True)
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
