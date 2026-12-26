#!/usr/bin/env python3
"""Generate or independently check the two Optimizer catalogs and all release files."""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import xml.etree.ElementTree as ET
from zipfile import ZipFile

PLUGIN = Path(__file__).resolve().parents[1]
ROOT = PLUGIN.parents[1]
OUT = ROOT / "build/optimizer-010/out"
REPOSITORY = "ionnim/Mediaflow"
PROJECT = "https://github.com/" + REPOSITORY
PREFIX = "jellyfin-optimizer-v"
GUID = "8c73466f-94f2-4c06-a9a1-eb29a96b50d0"
ASSEMBLY = "Mediaflow.Optimizer.Plugin.dll"
LOGO = ROOT / "Server/Mediaflow/mediaflow.png"
TARGETS = {"10.11.11": ("10.11.11.0", "manifest-10.11.json"), "12.4": ("12.4.0.0", "manifest.json")}


def version_number(version):
    if not re.fullmatch(r"(?:0|[1-9]\d*)(?:\.(?:0|[1-9]\d*)){3}", version, re.ASCII):
        raise ValueError("Expected a four-part version")
    numbers = tuple(map(int, version.split(".")))
    if max(numbers) >= 65535:
        raise ValueError("Assembly version component out of range")
    return numbers


def metadata():
    meta = json.loads((PLUGIN / "meta.json").read_bytes())
    version_number(meta["version"])
    project = ET.parse(PLUGIN / "Mediaflow.Optimizer.csproj")
    if (meta["version"] != project.findtext("./PropertyGroup/Version") or meta["guid"] != GUID
            or meta["name"] != "Mediaflow Optimizer" or meta["autoUpdate"] is not True
            or meta["assemblies"] != [ASSEMBLY] or meta["imagePath"] != LOGO.name):
        raise ValueError("Optimizer version, identity or automatic updates changed")
    title, _, changes = Path(__file__).with_name("notes.md").read_text(encoding="utf-8").partition("\n")
    if title != "# " + meta["version"] or not changes.strip():
        raise ValueError("Update release/notes.md for this version")
    return meta, changes.strip()


def package_name(version, target):
    return f"Mediaflow-Optimizer-{version}-jellyfin-{target}.zip"


def names(version):
    return sorted([LOGO.name, *(name for _, name in TARGETS.values()),
                   *(package_name(version, target) for target in TARGETS)])


def manifest(directory, target, meta, changes, timestamp):
    abi, _ = TARGETS[target]
    version = meta["version"]
    phase = datetime.fromisoformat(timestamp.replace("Z", "+00:00"))
    if phase.tzinfo is None:
        raise ValueError("Missing timezone for release")
    base = f"{PROJECT}/releases/download/{PREFIX}{version}"
    archive = directory / package_name(version, target)
    with ZipFile(archive) as package:
        expected = {"meta.json", LOGO.name, ASSEMBLY, "licenses/LICENSE"}
        if (set(package.namelist()) != expected or len(package.namelist()) != len(expected)
                or any(info.file_size > 32*1024*1024 for info in package.infolist()) or package.testzip()
                or json.loads(package.read("meta.json")) != {**meta, "targetAbi": abi}
                or not package.read(ASSEMBLY).startswith(b"MZ") or package.read(LOGO.name) != LOGO.read_bytes()
                or package.read("licenses/LICENSE") != (ROOT / "LICENSE").read_bytes()):
            raise ValueError(f"Incorrect content in {archive.name}")
    plugin = {k: meta[k] for k in ("guid", "name", "owner", "category", "overview", "description")}
    plugin["imageUrl"] = f"{base}/{LOGO.name}"
    plugin["versions"] = [{
        "version": version, "targetAbi": abi, "timestamp": timestamp, "changelog": changes,
        "sourceUrl": f"{base}/{archive.name}",
        "checksum": hashlib.md5(archive.read_bytes(), usedforsecurity=False).hexdigest(),
    }]
    return [plugin]


def sums(directory, version):
    return "".join(f"{hashlib.sha256((directory/name).read_bytes()).hexdigest()}  {name}\n"
                   for name in names(version))


def verify(directory, meta, changes):
    files = [*names(meta["version"]), "SHA256SUMS"]
    if sorted(p.name for p in directory.iterdir()) != sorted(files) or any(
            (directory/name).is_symlink() or not (directory/name).is_file() for name in files):
        raise ValueError("Missing or unexpected release files")
    if (directory / "SHA256SUMS").read_text() != sums(directory, meta["version"]):
        raise ValueError("Invalid SHA256SUMS")
    if (directory / LOGO.name).read_bytes() != LOGO.read_bytes():
        raise ValueError("Incorrect artwork")
    timestamps = set()
    for target, (_, name) in TARGETS.items():
        data = json.loads((directory / name).read_bytes())
        timestamp = data[0]["versions"][0]["timestamp"]
        timestamps.add(timestamp)
        if data != manifest(directory, target, meta, changes, timestamp):
            raise ValueError(f"Invalid manifest for Jellyfin {target}")
    if len(timestamps) != 1:
        raise ValueError("The catalogs refer to different builds")


def prepare(directory, meta, changes):
    # CI sets SOURCE_DATE_EPOCH from the source commit to make a retry reproducible.
    timestamp = datetime.fromtimestamp(int(os.environ["SOURCE_DATE_EPOCH"]), timezone.utc) \
        if "SOURCE_DATE_EPOCH" in os.environ else datetime.now(timezone.utc)
    shutil.copyfile(LOGO, directory / LOGO.name)
    for target, (_, name) in TARGETS.items():
        data = manifest(directory, target, meta, changes, timestamp.isoformat(timespec="seconds").replace("+00:00", "Z"))
        (directory / name).write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    (directory / "SHA256SUMS").write_text(sums(directory, meta["version"]))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=OUT)
    parser.add_argument("--verify", action="store_true", help="Only check the existing assets")
    args = parser.parse_args()
    metadata_row, notes = metadata()
    if not args.verify:
        prepare(args.output, metadata_row, notes)
    verify(args.output, metadata_row, notes)
    print("Verified Optimizer", metadata_row["version"], "for both Jellyfin ABIs")
