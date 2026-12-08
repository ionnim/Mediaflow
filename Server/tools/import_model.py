#!/usr/bin/env python3
"""Import a pinned model into an explicitly selected Jellyfin mirror."""
import argparse
from contextlib import ExitStack
import getpass
import hashlib
import http.client
import json
from pathlib import Path
import tempfile
from urllib.parse import quote, urlsplit
from urllib.request import HTTPRedirectHandler, build_opener
from uuid import uuid4


class HttpsRedirects(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if urlsplit(newurl).scheme != "https":
            raise ValueError("Pinned model redirected away from HTTPS")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def verify(model, source, copy_to=None):
    digest = hashlib.sha256()
    size = 0
    while block := source.read(1024 * 1024):
        size += len(block)
        if size > model["bytes"]:
            raise ValueError("File size differs from the pinned catalog")
        digest.update(block)
        if copy_to is not None:
            copy_to.write(block)
    if size != model["bytes"]:
        raise ValueError("File size differs from the pinned catalog")
    if digest.hexdigest() != model["sha256"]:
        raise ValueError("Checksum differs from the pinned catalog")


def authenticate(connection, base_path, username, auth):
    password = getpass.getpass("Jellyfin administrator password: ")
    connection.request("POST", base_path + "/Users/AuthenticateByName",
                       json.dumps({"Username": username, "Pw": password}).encode(),
                       {"Authorization": auth, "Content-Type": "application/json"})
    response = connection.getresponse()
    if response.status != 200:
        raise ValueError(f"Jellyfin sign-in returned HTTP {response.status}")
    return {"Authorization": auth + ', Token="' + json.load(response)["AccessToken"] + '"'}


def logout(connection, base_path, authorization):
    try:
        connection.request("POST", base_path + "/Sessions/Logout", headers=authorization)
        connection.getresponse().read()
    except (OSError, http.client.HTTPException):
        pass


def check_mirror(connection, base_path, authorization):
    for path in ("/Users/Me", "/Mediaflow/v1/capabilities"):
        connection.request("GET", base_path + path, headers=authorization)
        response = connection.getresponse()
        if response.status != 200:
            raise ValueError(f"Jellyfin verification returned HTTP {response.status}")
        info = json.load(response)
        if path == "/Users/Me" and not (info.get("Policy") or {}).get("IsAdministrator"):
            raise ValueError("An administrator Jellyfin session is required")
        if path.endswith("/capabilities") and "models" not in info.get("features", []):
            raise ValueError("The Mediaflow model mirror is disabled")


def main():
    directory = Path(__file__).resolve().parent
    bundled = directory / "model-catalog.json"
    catalog_path = bundled if bundled.is_file() else directory.parent / "Mediaflow/Models/catalog.json"
    catalog = json.loads(catalog_path.read_text(encoding="utf-8"))
    assets = {asset["id"]: asset for asset in catalog}
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("server", help="Jellyfin base URL, HTTPS or loopback HTTP")
    parser.add_argument("id", choices=assets)
    parser.add_argument("file", type=Path, nargs="?")
    parser.add_argument("--download", action="store_true", help="Download the exact catalog revision for this import")
    parser.add_argument("--download-dir", type=Path, help="Use this existing directory for the temporary download")
    parser.add_argument("--username", help="Sign in to Jellyfin with a hidden password prompt")
    args = parser.parse_args()
    if args.download == (args.file is not None) or (args.download_dir and not args.download):
        parser.error("Choose a local file or --download; --download-dir requires --download")
    base = urlsplit(args.server)
    if base.username or base.password or base.query or base.fragment or not base.hostname:
        parser.error("Expected a Jellyfin base URL")
    if base.scheme != "https" and not (base.scheme == "http" and base.hostname in ("localhost", "127.0.0.1", "::1")):
        parser.error("Use HTTPS or loopback HTTP")
    model = assets[args.id]
    try:
        with ExitStack() as stack:
            if not args.download:
                source = stack.enter_context(args.file.open("rb"))
                if args.file.stat().st_size != model["bytes"]:
                    raise ValueError("File size differs from the pinned catalog")
                verify(model, source)
            base_path = base.path.rstrip("/")
            connection = (http.client.HTTPSConnection if base.scheme == "https" else http.client.HTTPConnection)(
                base.hostname, base.port, timeout=300)
            stack.callback(connection.close)
            auth = f'MediaBrowser Client="Mediaflow Model Import", Device="Local operator", DeviceId="{uuid4().hex}", Version="1"'
            if args.username:
                authorization = authenticate(connection, base_path, args.username, auth)
                stack.callback(logout, connection, base_path, authorization)
            else:
                token = getpass.getpass("Jellyfin administrator session token: ")
                authorization = {"Authorization": auth + f', Token="{token}"'}
            check_mirror(connection, base_path, authorization)
            if args.download:
                connection.close()
                source = stack.enter_context(tempfile.TemporaryFile(dir=args.download_dir))
                url = f'https://huggingface.co/{model["repository"]}/resolve/{model["version"]}/{quote(model["filename"])}'
                print(f'Downloading {model["name"]} ({model["bytes"]} bytes) from its pinned source.', flush=True)
                with build_opener(HttpsRedirects()).open(url, timeout=120) as download:
                    verify(model, download, source)
            source.seek(0)
            connection.request("PUT", base_path + "/Mediaflow/v1/models/" + args.id + "/file", source,
                               {**authorization, "Content-Type": "application/octet-stream", "Content-Length": str(model["bytes"])})
            response = connection.getresponse()
            response.read()
            if response.status != 204:
                raise ValueError(f"Mirror returned HTTP {response.status}")
            print(f"Verified {model['name']} ({model['bytes']} bytes)")
    except ValueError as exc:
        parser.exit(1, f"{exc}\n")
    except (OSError, http.client.HTTPException) as exc:
        parser.exit(1, f"Model import failed ({type(exc).__name__})\n")


if __name__ == "__main__":
    main()
