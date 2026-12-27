"""Install the release via Jellyfin's own catalog, then verify the restarted server."""
from contextlib import ExitStack, contextmanager
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import stat
import sys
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
            if self.path.endswith(".zip"):
                print(f"Test repository served {len(body)} ZIP bytes.", flush=True)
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


def locked_restarts(call, admin, viewer, previous, meta, plugin_path, restart):
    """Keep the original DLLs in a disposable server while Jellyfin deletes their manifest."""
    assert previous["autoUpdate"]
    old = plugin_path.parent / ("Mediaflow_" + previous["version"])
    current = plugin_path / "meta.json"
    expected = hashlib.sha256((plugin_path / "Mediaflow.Plugin.dll").read_bytes()).digest()

    def check_active():
        active = [p["Version"] for p in call("GET", "/Plugins", admin)
                  if UUID(p["Id"]) == UUID(meta["guid"]) and p["Status"] == "Active"]
        assert active == [meta["version"]], active
        assert call("GET", "/Mediaflow/v1/capabilities", viewer)["apiVersion"] == 1
        assert json.loads(current.read_text())["autoUpdate"] is True
        assert hashlib.sha256((plugin_path / "Mediaflow.Plugin.dll").read_bytes()).digest() == expected

    with ExitStack() as locks:
        def lock():
            for name in previous["assemblies"]:
                dll = old / name
                assert dll.is_file() and not dll.is_symlink()
                if sys.platform == "win32":
                    # The Windows CRT opens without FILE_SHARE_DELETE.
                    locks.enter_context(dll.open("rb"))
                elif sys.platform == "darwin":
                    locks.callback(os.chflags, dll, dll.stat().st_flags)
                    os.chflags(dll, stat.UF_IMMUTABLE)
                else:
                    raise RuntimeError("Run the DLL lock test on Windows or macOS")
        def simulate_legacy_cleanup():
            # A server upgrading with a pending deletion from the pre-fix host
            # can lose its manifest during this very startup.
            file = old / "meta.json"
            legacy = json.loads(file.read_text())
            legacy["status"] = "Deleted"
            file.write_text(json.dumps(legacy))

        for attempt, prepare in enumerate((lock, None, simulate_legacy_cleanup), start=1):
            restart(prepare, upgrade=False)
            check_active()
            retired = json.loads((old / "meta.json").read_text())
            assert UUID(retired["guid"]) == UUID(meta["guid"])
            assert retired["version"] == previous["version"] and retired["status"] == "Disabled"
            assert all((old / name).is_file() for name in previous["assemblies"])
            if attempt == 3:
                assert retired["autoUpdate"] is False
            print(f"Locked cleanup {attempt}: {meta['version']} active, older DLLs isolated.", flush=True)
    restart(upgrade=False)
    check_active()
    assert not old.exists()
    print("Unlock: Jellyfin removed the previous folder and kept auto-update enabled.", flush=True)


def scheduled_upgrade(call, admin, previous, plugin_path, wait):
    task, = [t for t in call("GET", "/ScheduledTasks", admin) if t.get("Key") == "PluginUpdates"]
    path = "/ScheduledTasks/" + task["Id"]
    installed = plugin_path / "meta.json"
    prior = plugin_path.parent / ("Mediaflow_" + previous["version"]) / "meta.json"

    def idle():
        state = call("GET", path, admin)
        return state if state["State"] == "Idle" else None

    # Jellyfin also schedules this task at startup. A run already in flight
    # may have captured the default repositories before our fixture was ready.
    for attempt in range(2):
        state = wait(idle)
        if installed.is_file():
            return
        before = state.get("LastExecutionResult")
        previous_meta = json.loads(prior.read_bytes())
        plugins = [(p["Version"], p["Status"]) for p in call("GET", "/Plugins", admin)
                   if UUID(p["Id"]) == UUID(previous["guid"])]
        print(f"Before PluginUpdates {attempt + 1}: {plugins}, autoUpdate={previous_meta.get('autoUpdate')}", flush=True)
        assert plugins == [(previous["version"], "Active")] and previous_meta["autoUpdate"]
        call("POST", "/ScheduledTasks/Running/" + task["Id"], admin, expected=204)
        def finished():
            status = idle()
            return status if status and (installed.is_file() or status.get("LastExecutionResult") != before) else None
        result = wait(finished)
        print("PluginUpdates finished:", (result.get("LastExecutionResult") or {}).get("Status"), flush=True)
        if installed.is_file():
            return
    raise AssertionError("PluginUpdates completed without installing the requested package")


def report_upgrade_failure(root):
    # Only emit fixed event names and exception types from the disposable host.
    events = (r'Loaded plugin: "Mediaflow"|Failed to load assembly|Unable to delete|Skipping disabled plugin|'
              r"Error updating|Error downloading|Package installation failed|checksums didn't match|"
              r"Refusing to install package|accessing the plugin manifest|\b[A-Za-z]+Exception\b")
    for log in (root / "logs").glob("*.log"):
        matches = re.findall(events, log.read_text(encoding="utf-8", errors="replace"))
        print("Jellyfin upgrade diagnostics:", matches[-30:], flush=True)


def run(client, admin, viewer, source, meta, plugin_path, previous, restart, wait, *, locked_upgrade=False):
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
            try:
                scheduled_upgrade(call, admin, previous, plugin_path, wait)
            except Exception:
                report_upgrade_failure(plugin_path.parents[2])
                raise
            method = "scheduled upgrade"
        else:
            call("POST", route, admin, expected=204)
            method = "manual upgrade" if previous else "clean install"
        if locked_upgrade:
            locked_restarts(call, admin, viewer, previous, meta, plugin_path, restart)
        else:
            restart(upgrade=False)
        active, = [p for p in call("GET", "/Plugins", admin)
                   if UUID(p["Id"]) == UUID(guid) and p["Version"] == version]
        assert active["Status"] == "Active", active["Status"]
        assert original_config == config.read_bytes()
        installed = json.loads((plugin_path / "meta.json").read_text())
        assert installed["autoUpdate"] and installed["targetAbi"] == meta["targetAbi"]
        assert call("GET", "/Mediaflow/v1/capabilities", viewer)["apiVersion"] == 1
        if locked_upgrade:
            import subprocess
            def ready_for_install():
                status = call("GET", "/Mediaflow/v1/index/status", admin)
                return status if status["worker"] != "checking" else None
            status = wait(ready_for_install)
            assert status["worker"] == "missingModel" and status["update"]["supported"], status
            assert not status["update"]["busy"] and not status["update"]["current"]
            [worker] = plugin_path.parents[1].joinpath("data", "mediaflow").glob("*/harrier/win-x64-*/mediaflow-harrier.exe")
            assert (worker.parent / "mediaflow-vulkan.dll").is_file()
            assert not (worker.parent / "ggml-cuda.dll").exists()
            assert status["cuda"]["supported"] and status["hardware"]["mode"] == "auto"
            subprocess.run([worker, "--check"], cwd=worker.parent, check=True, timeout=30)
            missing = subprocess.run([worker, "missing.gguf", "--index", "cuda", "2"],
                                     cwd=worker.parent, timeout=30, capture_output=True)
            assert missing.returncode == 10 and not missing.stdout
            # live.py blocks external traffic. Exercise the real administrator action
            # and the plugin's own CPU check without fetching weights in release CI.
            call("POST", "/Mediaflow/v1/index/harrier/update", admin, expected=202)
            def finished():
                state = call("GET", "/Mediaflow/v1/index/status", admin)
                return state if not state["update"]["busy"] else None
            failed = wait(finished)
            assert failed["update"]["phase"] == "network" and not failed["update"]["current"], failed
            assert not list(worker.parent.parent.glob("*.partial"))
            print("Verified bundled Harrier CPU backend and offline recovery on Windows.", flush=True)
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
