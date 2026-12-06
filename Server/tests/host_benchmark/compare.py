"""Compare the same C++ encoder in a disposable Jellyfin process and a child process (macOS/Linux)."""
import argparse
import contextlib
import hashlib
import http.client
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import statistics
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from index_worker_benchmark import DOCUMENTS


def measure(args, mode, root):
    cache, config, data = [root / n for n in ("cache", "config", "data")]
    cache.mkdir(parents=True)
    config.mkdir()
    folder = data / "plugins" / "HostBenchmark_1.0.0.0"
    folder.mkdir(parents=True)
    shutil.copyfile(args.plugin, folder / "HostBenchmark.dll")
    with contextlib.closing(socket.socket()) as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    (config / "network.xml").write_text(f"<NetworkConfiguration><InternalHttpPort>{port}</InternalHttpPort>"
        "<LocalNetworkAddresses><string>127.0.0.1</string></LocalNetworkAddresses>"
        "<EnableIPv6>false</EnableIPv6><AutoDiscovery>false</AutoDiscovery>"
        "<EnableRemoteAccess>false</EnableRemoteAccess></NetworkConfiguration>")
    (cache / "fixture.txt").write_text("\n".join(DOCUMENTS) + "\n")
    env = dict(os.environ, XDG_DATA_HOME=str(root), XDG_CONFIG_HOME=str(config),
               MEDIAFLOW_PROBE_MODE=mode, MEDIAFLOW_PROBE_BRIDGE=str(args.bridge),
               MEDIAFLOW_HARRIER_WORKER=str(args.worker), MEDIAFLOW_HARRIER_MODEL=str(args.model),
               HTTP_PROXY="http://127.0.0.1:1", HTTPS_PROXY="http://127.0.0.1:1", NO_PROXY="127.0.0.1")
    logfile = root / "synthetic-host.log"
    hostout = logfile.open("wb")
    process = subprocess.Popen([args.jellyfin, "--datadir", data, "--configdir", config, "--cachedir", cache,
        "--logdir", root/"logs", "--ffmpeg", args.ffmpeg, "--nowebclient"], env=env, cwd=root,
        stdout=hostout, stderr=hostout)
    def sample():
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=15)
        try:
            t = time.monotonic()
            conn.request("GET", "/System/Info/Public", headers={"Accept": "application/json",
                "Authorization": 'MediaBrowser Client="Fixture", Device="Probe", DeviceId="cpu", Version="1"'})
            response = conn.getresponse()
            raw = response.read()
            if response.status != 200 or not raw:
                raise OSError(f"Local host replied HTTP {response.status}, {len(raw)} bytes")
            payload = {k.lower(): v for k,v in json.loads(raw).items()}
            assert payload["version"] == "10.11.11"
            ms = (time.monotonic() - t) * 1000
        finally:
            conn.close()
        rss = int(subprocess.check_output(["ps", "-o", "rss=", "-p", str(process.pid)])) / 1024
        return ms, rss
    try:
        until = time.monotonic() + 40
        while True:
            try:
                sample()
                if (cache / "probe-ready").is_file(): break
                if time.monotonic() > until: raise RuntimeError("Probe service did not start")
                time.sleep(.1)
            except OSError:
                if process.poll() is not None or time.monotonic() > until:
                    raise RuntimeError("Isolated Jellyfin did not become ready")
                time.sleep(.1)
        time.sleep(2)
        baseline = [sample() for _ in range(20)]
        t = time.monotonic()
        (cache / "begin").touch()
        heavy = []
        while not (cache / "end").is_file():
            assert process.poll() is None and time.monotonic() - t < 180
            heavy.append(sample())
            time.sleep(.05)
        seconds = time.monotonic() - t
        assert (cache / "end").read_text() == "0"
        vectors = (cache / "vectors.bin").read_bytes()
        assert len(vectors) == len(DOCUMENTS)*640*4
        median = statistics.median
        print(f"{mode}: {seconds:.2f}s, host RSS idle median={median(r for _,r in baseline):.1f} "
              f"busy peak={max(r for _,r in heavy):.1f} MiB, /System/Info/Public idle p50="
              f"{median(d for d,_ in baseline):.2f} busy p50={median(d for d,_ in heavy):.2f} "
              f"busy p95={statistics.quantiles([d for d,_ in heavy], n=20)[18]:.2f} ms n={len(heavy)}", flush=True)
        return hashlib.sha256(vectors).digest()
    except BaseException:
        hostout.flush()
        for line in logfile.read_text(errors="replace").splitlines():
            if any(k in line for k in ("[ERR]", "[FTL]", "Exception:", "Unhandled exception", "failed to bind")):
                print(line[:512], file=sys.stderr)
        raise
    finally:
        hostout.close()
        if process.poll() is None:
            process.send_signal(signal.SIGTERM)
            try:
                process.wait(10)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("plugin", "worker", "bridge", "model", "jellyfin", "ffmpeg"):
        parser.add_argument("--"+name, type=lambda s: Path(s).resolve(strict=True), required=True)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="mediaflow-inference-benchmark-") as root:
        assert measure(args, "in-process", Path(root)/"inproc") == measure(args, "worker", Path(root)/"worker")
