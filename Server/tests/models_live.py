"""Exercise the fixture mirror with optional, unmodified catalog files."""

import hashlib
import json
from pathlib import Path


CATALOG_DIRECTORY = Path(__file__).resolve().parents[1] / "Mediaflow/Models"
CATALOG = {model["id"]: model for model in json.loads((CATALOG_DIRECTORY / "catalog.json").read_text())}
BASE = "/Mediaflow/v1/models"


def files_from_arguments(arguments):
    files = {}
    for argument in arguments:
        candidate, separator, path = argument.partition("=")
        model_id, filename = (candidate, path) if separator else ("harrier", argument)
        if model_id not in CATALOG:
            raise ValueError("Unknown model ID in --model")
        file = Path(filename).expanduser().resolve()
        if model_id in files or not file.is_file() or file.stat().st_size != CATALOG[model_id]["bytes"]:
            raise ValueError(f"Expected a single catalog-sized model file for {model_id}")
        files[model_id] = file
    return files


def quota_for(files):
    return max(400_000_000, sum(CATALOG[model_id]["bytes"] for model_id in files))


def request_status(client, method, path, status, token=None, body=None, headers=None):
    connection, result = client.request(method, path, token, body, headers)
    try:
        assert result.status == status, (method, path, result.status, status)
        return result.read() if method == "GET" and status == 200 else result.headers
    finally:
        connection.close()


def file_headers(asset):
    return {"Content-Length": str(asset["bytes"]), "Content-Type": "application/octet-stream"}


class Altered:
    """Change one byte while keeping the original size and bounded RAM."""

    def __init__(self, stream):
        self.stream = stream
        self.first = True

    def read(self, size):
        block = self.stream.read(size)
        if block and self.first:
            self.first = False
            return bytes([block[0] ^ 1]) + block[1:]
        return block


def verify_ranges(client, token, asset):
    model_id = asset["id"]
    route = f"{BASE}/{model_id}/file"
    lease = client.call("POST", f"{BASE}/{model_id}/lease", token)
    assert lease["schemaVersion"] == 1 and lease["model"] == asset
    authorization = {"Authorization": "Bearer " + lease["key"]}
    size = asset["bytes"]
    etag = '"' + asset["sha256"] + '"'
    headers = request_status(client, "HEAD", route, 200, headers=authorization)
    assert headers["ETag"] == etag and headers["Content-Length"] == str(size)
    assert headers["Link"] == f'<{BASE}/{model_id}/license>; rel="license"'
    unrelated = next(candidate for candidate in CATALOG if candidate != model_id)
    request_status(client, "GET", f"{BASE}/{unrelated}/file", 401, headers=authorization)
    request_status(client, "GET", route, 401, headers={"Authorization": "Bearer invalid"})
    digest = hashlib.sha256()
    for start, end in [(0, 100000), (100001, None)]:
        byte_range = f"bytes={start}-{end if end is not None else ''}"
        connection, result = client.request("GET", route, headers={**authorization, "Range": byte_range, "If-Range": etag})
        try:
            last = size - 1 if end is None else end
            assert result.status == 206 and result.getheader("Content-Range") == f"bytes {start}-{last}/{size}"
            assert result.getheader("ETag") == etag
            while block := result.read(256 * 1024):
                digest.update(block)
        finally:
            connection.close()
    assert digest.hexdigest() == asset["sha256"]
    print(f"Model {model_id}: {size} bytes, two HTTP ranges, SHA-256 verified.", flush=True)


def run(client, admin, viewer, files):
    call = client.call

    def manifest():
        value = call("GET", BASE, viewer)
        assert value["schemaVersion"] == 1
        return {asset["id"]: asset for asset in value["models"]}

    call("GET", BASE, expected=401)
    assert manifest() == {}
    call("PUT", BASE + "/unknown/file", admin, b"example", 404)
    for model_id, asset in CATALOG.items():
        route = f"{BASE}/{model_id}"
        call("POST", route + "/lease", viewer, expected=404)
        call("GET", route + "/file", expected=401)
        call("PUT", route + "/file", viewer, b"example", 403)
        call("PUT", route + "/file", admin, b"example", 422)
        license_bytes = request_status(client, "GET", route + "/license", 200, viewer)
        expected = (CATALOG_DIRECTORY / (asset["license"] + ".txt")).read_text()
        notice = CATALOG_DIRECTORY / f"{model_id}.notice.txt"
        if notice.exists():
            expected = notice.read_text() + "\n\n" + expected
        assert license_bytes.decode().splitlines() == expected.splitlines()

    installed = {}
    for model_id, path in files.items():
        asset = CATALOG[model_id]
        route = f"{BASE}/{model_id}/file"
        with path.open("rb") as source:
            request_status(client, "PUT", route, 422, admin, Altered(source), file_headers(asset))
        assert manifest() == installed
        with path.open("rb") as source:
            request_status(client, "PUT", route, 204, admin, source, file_headers(asset))
        installed[model_id] = asset
        assert manifest() == installed
        verify_ranges(client, viewer, asset)
        if model_id != "harrier":
            admin_route = f"{BASE}/admin/{model_id}"
            call("POST", admin_route + "/download", admin, expected=204)
            call("POST", admin_route + "/remove", admin, expected=204)
            assert model_id not in manifest()
            call("POST", f"{BASE}/{model_id}/lease", viewer, expected=404)
            with path.open("rb") as source:
                request_status(client, "PUT", route, 204, admin, source, file_headers(asset))

    remaining = quota_for(files) - sum(asset["bytes"] for asset in installed.values())
    for model_id, asset in CATALOG.items():
        if model_id not in installed and asset["bytes"] > remaining:
            # A request without an uploaded body must receive the quota error immediately.
            request_status(client, "PUT", f"{BASE}/{model_id}/file", 507, admin, headers=file_headers(asset))
    print(f"Model catalog: {len(CATALOG)} IDs, license texts, access checks and quota verified.", flush=True)
