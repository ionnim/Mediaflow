"""Install the release via Jellyfin's own catalog, then verify the restarted server."""
from contextlib import contextmanager
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
from threading import Thread
from urllib.parse import urlencode, urlsplit
from uuid import UUID


@contextmanager
def repository_url(source):
    if source.startswith("https://"):
        assert source.startswith("https://raw.githubusercontent.com/ionnim/Mediaflow/jellyfin-repository/")
        yield source
        return

    manifest = Path(source)
    entry, = json.loads(manifest.read_text())
    payloads = {}

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path not in payloads:
                self.send_error(404)
                return
            body = payloads[self.path]
            self.send_response(200)
            self.send_header("Content-Type", "application/json" if self.path.endswith(".json") else "application/octet-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        base = f"http://127.0.0.1:{server.server_port}"
        version = entry["versions"][0]
        for obj, key in [(entry, "imageUrl"), (version, "sourceUrl")]:
            filename = Path(urlsplit(obj[key]).path).name
            payloads["/" + filename] = (manifest.parent / filename).read_bytes()
            obj[key] = base + "/" + filename
        payloads["/manifest.json"] = json.dumps([entry]).encode()
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield base + "/manifest.json"
        finally:
            server.shutdown()
            thread.join()


def run(client, admin, viewer, source, meta, plugin_path, previous, restart, wait):
    call = client.call
    guid = meta["guid"]
    version = meta["version"]
    config = plugin_path.parent / "configurations/Mediaflow.Plugin.xml"
    original_config = config.read_bytes()
    with repository_url(source) as url:
        repo = {"Name": "Mediaflow", "Url": url, "Enabled": True}
        call("POST", "/Repositories", admin, [repo], expected=204)
        package = call("GET", "/Packages/Mediaflow?assemblyGuid=" + guid, admin)
        assert UUID(package["guid"]) == UUID(guid)
        latest = package["versions"][0]
        assert latest["version"] == version and latest["targetAbi"] == meta["targetAbi"]
        assert package["imageUrl"].endswith("/mediaflow.png")
        query = urlencode(dict(assemblyGuid=guid, version=version, repositoryUrl=url))
        route = "/Packages/Installed/Mediaflow?" + query
        call("POST", route, viewer, expected=403)
        if previous and previous["autoUpdate"]:
            task, = [t for t in call("GET", "/ScheduledTasks", admin) if t.get("Key") == "PluginUpdates"]
            call("POST", "/ScheduledTasks/Running/" + task["Id"], admin, expected=204)
            wait(lambda: (plugin_path / "meta.json").is_file() and
                 call("GET", "/ScheduledTasks/" + task["Id"], admin)["State"] == "Idle")
            method = "scheduled upgrade"
        else:
            call("POST", route, admin, expected=204)
            method = "manual upgrade" if previous else "clean install"
        restart(upgrade=False)
        active, = [p for p in call("GET", "/Plugins", admin)
                   if UUID(p["Id"]) == UUID(guid) and p["Version"] == version]
        assert active["Status"] == "Active", active["Status"]
        assert original_config == config.read_bytes()
        installed = json.loads((plugin_path / "meta.json").read_text())
        assert installed["autoUpdate"] and installed["targetAbi"] == meta["targetAbi"]
        assert call("GET", "/Mediaflow/v1/capabilities", viewer)["apiVersion"] == 1
        connection, image = client.request("GET", f"/Plugins/{guid}/{version}/Image", admin)
        try:
            assert image.status == 200 and image.getheader("Content-Type").startswith("image/png")
            content = image.read()
            assert content == (Path(__file__).parents[1] / "Mediaflow/mediaflow.png").read_bytes()
        finally:
            connection.close()
        dll = (plugin_path / "Mediaflow.Plugin.dll").read_bytes()
        print(f"Catalog {method}: {version} active after restart, configuration preserved, "
              f"auto-update enabled, logo {len(content)} bytes, DLL SHA-256 {hashlib.sha256(dll).hexdigest()}.",
              flush=True)
