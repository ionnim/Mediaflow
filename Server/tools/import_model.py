#!/usr/bin/env python3
"""Stream a local, pinned catalog file into an explicitly selected Jellyfin mirror."""
import argparse
import getpass
import hashlib
import http.client
import json
from pathlib import Path
from urllib.parse import urlsplit


def main():
    catalog = json.loads((Path(__file__).resolve().parents[1] / "Mediaflow/Models/catalog.json").read_text())
    assets = {asset["id"]: asset for asset in catalog}
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("server", help="Jellyfin base URL, HTTPS or loopback HTTP")
    parser.add_argument("id", choices=assets)
    parser.add_argument("file", type=Path)
    args = parser.parse_args()
    base = urlsplit(args.server)
    if base.username or base.password or base.query or base.fragment or not base.hostname:
        parser.error("Expected a Jellyfin base URL")
    if base.scheme != "https" and not (base.scheme == "http" and base.hostname in ("localhost", "127.0.0.1", "::1")):
        parser.error("Use HTTPS or loopback HTTP")
    model = assets[args.id]
    with args.file.open("rb") as source:
        if args.file.stat().st_size != model["bytes"]:
            parser.error("File size differs from the pinned catalog")
        digest = hashlib.sha256()
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
        if digest.hexdigest() != model["sha256"]:
            parser.error("Checksum differs from the pinned catalog")
        source.seek(0)
        token = getpass.getpass("Jellyfin administrator session token: ")
        connection = (http.client.HTTPSConnection if base.scheme == "https" else http.client.HTTPConnection)(
            base.hostname, base.port, timeout=300)
        try:
            path = base.path.rstrip("/") + "/Mediaflow/v1/models/" + args.id + "/file"
            connection.request("PUT", path, source, {"X-Emby-Token": token, "Content-Type": "application/octet-stream",
                                                     "Content-Length": str(model["bytes"])})
            response = connection.getresponse()
            if response.status != 204:
                raise SystemExit(f"Mirror returned HTTP {response.status}")
            print(f"Verified {model['name']} ({model['bytes']} bytes)")
        finally:
            connection.close()


if __name__ == "__main__":
    main()
