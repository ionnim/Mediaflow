"""Measure request-to-ready time on one iOS simulator using the production client, a loopback fixture and empty index caches."""
import argparse
import base64
from collections import Counter
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import hashlib
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import threading
from urllib.parse import urlsplit, parse_qs

from index_worker_benchmark import DOCUMENTS, verified_digest


def run(args):
    expected = verified_digest(args.model)
    vectors = subprocess.run([args.worker, args.model], input=("\n".join(DOCUMENTS)+"\n").encode(),
                             capture_output=True, check=True, timeout=180).stdout
    assert len(vectors) == len(DOCUMENTS) * 2560
    rows = []
    for i, text in enumerate(DOCUMENTS):
        title, genre, year, plot = text.split(" | ")
        item = {"Id": f"{i+1:032x}", "Name": title, "Type":"Movie", "Genres":[genre.removeprefix("Main genre: ")],
                "ProductionYear":int(year), "Overview":plot, "UserData":{"Played":False}}
        rows.append({"item": item, "moods": [], "vector": base64.b64encode(vectors[i*2560:(i+1)*2560]).decode()})
    # This fixture has one viewer and one immutable generation. The app reuses
    # its snapshot only after the server confirms the viewer's validation value.
    validation = hashlib.sha256(json.dumps(rows, sort_keys=True).encode()).hexdigest()
    bodies = Counter()
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt, *values):
            pass
        def do_GET(self):
            path, query = urlsplit(self.path).path, parse_qs(urlsplit(self.path).query)
            if path == "/weights":
                self.send_response(200)
                self.send_header("Content-Length", str(args.model.stat().st_size))
                self.end_headers()
                with args.model.open("rb") as f: shutil.copyfileobj(f, self.wfile, length=256*1024)
                return
            status, body = 200, {}
            if path == "/local/Mediaflow/v1/capabilities": status, body = 404, {}
            elif path.endswith("/Items") and path.startswith("/local/"): body = {"Items":[r["item"] for r in rows]}
            elif path == "/plugin/Mediaflow/v1/capabilities": body = {"apiVersion":1,"features":["index"]}
            elif path == "/plugin/Mediaflow/v1/index":
                full = query.get("vectors") == ["true"]
                unchanged = query.get("validation") == [validation]
                body = {"schema":1,"moodSchema":2,"revision":"fixture1","serverId":"fixture-server","userId":"fixture-viewer",
                        "model":"harrier","sha256":expected,"dimensions":640,"normalization":"movie-text-v1/eos-last-causal/l2-f32le",
                        "validation":validation, "unchanged":unchanged,
                        "rows":rows if full else [dict(r,vector=None) for r in rows]}
                if unchanged:
                    body["rows"] = []
                    path = "/warm/index"
            else: status = 404
            data = json.dumps(body, separators=(",", ":"), ensure_ascii=False).encode()
            bodies[path.split("/")[1]] += len(data)
            self.send_response(status)
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Type","application/json")
            self.send_header("Content-Length",str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    with ThreadingHTTPServer(("127.0.0.1",0),Handler) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        plan = plistlib.loads(args.plan.read_bytes())
        target = plan["MediaflowMobileTests"]
        target.setdefault("EnvironmentVariables", {})["MEDIAFLOW_INDEX_BENCH_PORT"] = str(server.server_port)
        try:
            # __TESTROOT__ in the original plan resolves relative paths to built products.
            with tempfile.NamedTemporaryFile(dir=args.plan.parent,suffix=".xctestrun") as f, tempfile.TemporaryDirectory() as output:
                plistlib.dump(plan, f)
                f.flush()
                run = subprocess.run(["xcodebuild","test-without-building","-xctestrun",f.name,
                    "-destination","id="+args.device,"-parallel-testing-enabled","NO",
                    "-resultBundlePath",str(Path(output)/"cold.xcresult"),
                    "-only-testing:MediaflowMobileTests/MobileMovieRecommendationsTests"],
                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=480)
            matching = [l for l in run.stdout.splitlines() if "Mediaflow cold index HTTP local=" in l]
            if run.returncode or not matching:
                raise RuntimeError("\n".join(l for l in run.stdout.splitlines()
                    if any(w in l.lower() for w in ("test failed", "error:", "skipped", "caught error", "issue at", "coldindexover", "test run with")))[-2500:])
            print(matching[-1])
            print(f"cold HTTP response bodies: local={bodies['local']} B, server={bodies['plugin']} B; warm={bodies['warm']} B")
        finally:
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    for key in ("worker", "model", "plan"):
        p.add_argument("--"+key, required=True,type=lambda s: Path(s).resolve(strict=True))
    p.add_argument("--device", required=True, help="Available iOS simulator UDID")
    run(p.parse_args())
