#!/usr/bin/env python3
"""Publish verified release assets first, then switch both public feeds in one Git commit."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

from catalog import PROJECT, ROOT, TARGETS, check_version, metadata, package_name, verify_package, version_number

REPOSITORY = "ionnim/Mediaflow"
FEED = "jellyfin-repository"
PREFIX = "jellyfin-v"
INSTALL = f"{PROJECT}/tree/jellyfin-plugin#installation"


def gh(*arguments, body=None):
    command = ["gh", *arguments]
    if body is not None:
        command += ["--input", "-"]
    return subprocess.check_output(command, input=json.dumps(body) if body else None, text=True).strip()


def api(path, body=None, method="GET"):
    return json.loads(gh("api", "--method", method, f"repos/{REPOSITORY}/{path}", body=body))


def release_state(version, commit):
    pages = json.loads(gh("api", "--paginate", "--slurp", f"repos/{REPOSITORY}/releases?per_page=100"))
    previous = ["0.6.11.0"]
    same = None
    for release in (item for page in pages for item in page):
        tag = release["tag_name"]
        if not tag.startswith(PREFIX):
            continue
        if tag == PREFIX + version:
            if release["target_commitish"] != commit:
                raise ValueError(f"{tag} already belongs to another commit. Increase the version.")
            same = release
        elif not release["draft"]:
            previous.append(tag[len(PREFIX):])
    check_version(version, max(previous, key=version_number))
    return same


def publish_release(directory, version, changes, commit, existing):
    tag = PREFIX + version
    if existing and not existing["draft"]:
        return
    args = ["--repo", REPOSITORY]
    if not existing:
        notes = (f"[Installation · Установка]({INSTALL})\n\n{changes}\n\n"
                 "Choose the repository URL for your Jellyfin version in the installation guide. "
                 "The ZIPs are also available for manual installation. SHA256SUMS covers the packages, "
                 "catalogs and logo.\n\n"
                 "Выберите ссылку репозитория для своей версии Jellyfin в инструкции. "
                 "ZIP-архивы подходят и для ручной установки. Контрольные суммы находятся в SHA256SUMS.")
        gh("release", "create", tag, *args, "--target", commit, "--draft", "--title",
           f"Mediaflow for Jellyfin {version}", "--notes", notes)
    gh("release", "upload", tag, *args, "--clobber", *map(str, sorted(directory.iterdir())))
    gh("release", "edit", tag, *args, "--draft=false")


def fetch_verified(directory, meta, changes):
    version = meta["version"]
    base = f"{PROJECT}/releases/download/{PREFIX}{version}"
    names = ["mediaflow.png", *(filename for _, filename in TARGETS.values()),
             *(package_name(version, target) for target in TARGETS)]
    for name in [*names, "SHA256SUMS"]:
        subprocess.run(["curl", "--fail", "--silent", "--show-error", "--location",
                        "--proto", "=https", "--retry", "4", "--retry-all-errors", "--max-time", "90",
                        f"{base}/{name}", "-o", directory / name], check=True)
    expected = "".join(f"{hashlib.sha256((directory / name).read_bytes()).hexdigest()}  {name}\n"
                       for name in sorted(names))
    if (directory / "SHA256SUMS").read_text() != expected:
        raise ValueError("Published asset checksum mismatch")
    if (directory / "mediaflow.png").read_bytes() != (ROOT / "Server/Mediaflow/mediaflow.png").read_bytes():
        raise ValueError("Published artwork mismatch")
    for target, (abi, filename) in TARGETS.items():
        name = package_name(version, target)
        content = verify_package(directory / name, meta, abi)
        plugin, = json.loads((directory / filename).read_text())
        entry, = plugin["versions"]
        if (plugin["guid"] != meta["guid"] or plugin["imageUrl"] != f"{base}/mediaflow.png"
                or entry["version"] != version or entry["targetAbi"] != abi or entry["changelog"] != changes
                or entry["sourceUrl"] != f"{base}/{name}"
                or entry["checksum"] != hashlib.md5(content, usedforsecurity=False).hexdigest()):
            raise ValueError(f"Incorrect published manifest for Jellyfin {target}")


def advance_feeds(directory, version):
    refs = api(f"git/matching-refs/heads/{FEED}")
    parent = next((ref["object"]["sha"] for ref in refs if ref["ref"] == "refs/heads/" + FEED), None)
    files = {filename: (directory / filename).read_text() for _, filename in TARGETS.values()}
    files["README.md"] = (f"# Mediaflow for Jellyfin {version}\n\n[Installation · Установка]({INSTALL})"
                          f" · [GitHub Release]({PROJECT}/releases/tag/{PREFIX}{version})\n")
    if parent:
        previous = json.loads(gh("api", "-H", "Accept: application/vnd.github.raw+json",
                                 f"repos/{REPOSITORY}/contents/manifest.json?ref={parent}"))
        current = previous[0]["versions"][0]["version"]
        if current == version:
            return
        check_version(version, current)
    tree = api("git/trees", {"tree": [
        {"path": path, "type": "blob", "mode": "100644", "content": content}
        for path, content in files.items()]}, "POST")
    commit = api("git/commits", {"message": f"Publish Jellyfin repository {version}", "tree": tree["sha"],
                                 "parents": [parent] if parent else []}, "POST")
    if parent:
        api(f"git/refs/heads/{FEED}", {"sha": commit["sha"], "force": False}, "PATCH")
    else:
        api("git/refs", {"ref": f"refs/heads/{FEED}", "sha": commit["sha"]}, "POST")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    if os.environ.get("GITHUB_REPOSITORY") != REPOSITORY or os.environ.get("GITHUB_REF") != "refs/heads/jellyfin-plugin":
        raise RuntimeError("Run from the jellyfin-plugin workflow in ionnim/Mediaflow")
    commit = os.environ["GITHUB_SHA"]
    meta, changes = metadata()
    version = meta["version"]
    existing = release_state(version, commit)
    if args.check:
        print(f"Checked version {version} against published plugin releases.")
        return
    publish_release(ROOT / "build/jellyfin-release", version, changes, commit, existing)
    with tempfile.TemporaryDirectory() as tmp:
        fetch_verified(Path(tmp), meta, changes)
        advance_feeds(Path(tmp), version)
    print(f"Published {PROJECT}/releases/tag/{PREFIX}{version}")


if __name__ == "__main__":
    main()
