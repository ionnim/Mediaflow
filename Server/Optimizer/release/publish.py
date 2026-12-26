#!/usr/bin/env python3
"""Publish Optimizer assets, verify public downloads, then atomically advance both catalogs."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

from catalog import GUID, OUT, PREFIX, PROJECT, REPOSITORY, TARGETS, metadata, names, verify, version_number

BRANCH = "jellyfin-optimizer"
FEED = "jellyfin-optimizer-repository"
INSTALL = f"{PROJECT}/tree/{BRANCH}"


def gh(*arguments, body=None):
    command = ["gh", *arguments]
    if body is not None:
        command.extend(["--input", "-"])
    return subprocess.check_output(command, input=json.dumps(body) if body is not None else None, text=True)


def api(path, body=None, method="GET"):
    return json.loads(gh("api", "--method", method, f"repos/{REPOSITORY}/{path}", body=body))


def ref(name):
    refs = api(f"git/matching-refs/{name}")
    return next((r["object"]["sha"] for r in refs if r["ref"] == "refs/" + name), None)


def release_state(version, commit):
    pages = json.loads(gh("api", "--paginate", "--slurp", f"repos/{REPOSITORY}/releases?per_page=100"))
    same = None
    for release in (item for page in pages for item in page):
        tag = release["tag_name"]
        if not tag.startswith(PREFIX):
            continue
        if tag == PREFIX + version:
            if same or release["target_commitish"] != commit:
                raise ValueError(f"{tag} already belongs to a different release")
            same = release
        elif not release["draft"] and version_number(tag[len(PREFIX):]) >= version_number(version):
            raise ValueError(f"Increase the Optimizer version above {tag}")
    tagged = ref(f"tags/{PREFIX}{version}")
    if tagged and (not same or tagged != commit):
        raise ValueError("Existing tag is not owned by this release")
    return same


def feed_state(version):
    parent = ref("heads/" + FEED)
    if not parent:
        return None, {}
    existing = {}
    versions = set()
    for abi, name in TARGETS.values():
        existing[name] = gh("api", "-H", "Accept: application/vnd.github.raw+json",
                            f"repos/{REPOSITORY}/contents/{name}?ref={parent}")
        plugin, = json.loads(existing[name])
        entry, = plugin["versions"]
        if plugin["guid"] != GUID or entry["targetAbi"] != abi:
            raise ValueError(f"Unexpected feed identity or ABI in {name}")
        versions.add(entry["version"])
    if len(versions) != 1 or version_number(versions.pop()) > version_number(version):
        raise ValueError("The live Optimizer catalogs are inconsistent or newer")
    return parent, existing


def publish_release(version, changes, commit, existing):
    tag = PREFIX + version
    if existing and not existing["draft"]:
        return
    draft = existing or api("releases", {
        "tag_name": tag, "target_commitish": commit, "draft": True,
        "name": f"Mediaflow Optimizer {version}",
        "body": f"[Installation · Установка]({INSTALL})\n\n{changes}",
    }, "POST")
    # A retry can complete a partial draft, never overwrite a release or replace assets.
    missing = set(names(version) + ["SHA256SUMS"])
    for asset in draft["assets"]:
        name = asset["name"]
        if name not in missing or asset.get("digest") != "sha256:" + hashlib.sha256((OUT / name).read_bytes()).hexdigest():
            raise ValueError(f"Unexpected existing draft asset: {name}")
        missing.remove(name)
    if missing:
        gh("release", "upload", tag, "--repo", REPOSITORY, *(str(OUT / name) for name in sorted(missing)))
    api(f"releases/{draft['id']}", {"draft": False, "make_latest": "false"}, "PATCH")


def download(url, destination):
    subprocess.run(["curl", "--disable", "--fail", "--silent", "--show-error", "--location",
                    "--proto", "=https", "--retry", "5", "--retry-all-errors", "--max-time", "90",
                    "--max-filesize", str(32 * 1024 * 1024), url, "-o", destination], check=True)


def advance_feeds(directory, version):
    parent, current = feed_state(version)
    files = {name: (directory / name).read_text(encoding="utf-8") for _, name in TARGETS.values()}
    if parent and json.loads(current["manifest.json"])[0]["versions"][0]["version"] == version:
        if any(json.loads(current[name]) != json.loads(content) for name, content in files.items()):
            raise ValueError("The previously published version has different manifests")
        return parent
    files["README.md"] = (f"# Mediaflow Optimizer {version}\n\n[Installation · Установка]({INSTALL})"
                          f" · [GitHub Release]({PROJECT}/releases/tag/{PREFIX}{version})\n")
    tree = {"tree": [{"path": name, "type": "blob", "mode": "100644", "content": content}
                     for name, content in files.items()]}
    if parent:
        tree["base_tree"] = api(f"git/commits/{parent}")["tree"]["sha"]
    new_tree = api("git/trees", tree, "POST")
    commit = api("git/commits", {"message": f"Publish Optimizer catalogs {version}",
                                 "tree": new_tree["sha"], "parents": [parent] if parent else []}, "POST")
    if parent:
        api(f"git/refs/heads/{FEED}", {"sha": commit["sha"], "force": False}, "PATCH")
    else:
        api("git/refs", {"ref": f"refs/heads/{FEED}", "sha": commit["sha"]}, "POST")
    return commit["sha"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    if (os.environ.get("GITHUB_REPOSITORY") != REPOSITORY or os.environ.get("GITHUB_REF") != f"refs/heads/{BRANCH}"
            or os.environ.get("GITHUB_EVENT_NAME") != "push"):
        raise RuntimeError("Only the Optimizer release workflow may publish")
    commit = os.environ["GITHUB_SHA"]
    meta, changes = metadata()
    version = meta["version"]
    existing = release_state(version, commit)
    feed_state(version)
    if args.check:
        print(f"Checked Optimizer {version} against the published releases and both feeds")
        return
    verify(OUT, meta, changes)
    publish_release(version, changes, commit, existing)
    if ref(f"tags/{PREFIX}{version}") != commit:
        raise ValueError("The published tag does not match the tested commit")
    with tempfile.TemporaryDirectory() as work:
        path = Path(work)
        for name in names(version) + ["SHA256SUMS"]:
            download(f"{PROJECT}/releases/download/{PREFIX}{version}/{name}", path / name)
        verify(path, meta, changes)
        if (not existing or existing["draft"]) and (path / "SHA256SUMS").read_bytes() != (OUT / "SHA256SUMS").read_bytes():
            raise ValueError("GitHub downloads differ from the tested files")
        head = advance_feeds(path, version)
        for _, name in TARGETS.values():
            download(f"https://raw.githubusercontent.com/{REPOSITORY}/{FEED}/{name}?revision={head}", path / name)
        verify(path, meta, changes)
    print(f"Published {PROJECT}/releases/tag/{PREFIX}{version}")


if __name__ == "__main__":
    main()
