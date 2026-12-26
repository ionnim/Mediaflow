#!/usr/bin/env python3
"""Build the two Jellyfin feeds from the exact ZIPs attached to one GitHub release."""
import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import re
import shutil
import xml.etree.ElementTree as ET
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[2]
PLUGIN = ROOT / "Server/Mediaflow"
NOTES = Path(__file__).with_name("notes.md")
PROJECT = "https://github.com/ionnim/Mediaflow"
GUID = "61d43891-8aa9-4225-ba91-a091eace7262"
# Jellyfin treats targetAbi as a lower bound. Keep the two runtime lines separate.
TARGETS = {
    "12.4": ("12.4.0.0", "manifest.json"),
    "10.11.11": ("10.11.11.0", "manifest-10.11.json"),
}


def version_number(value):
    if not re.fullmatch(r"(?:0|[1-9]\d*)(?:\.(?:0|[1-9]\d*)){3}", value):
        raise ValueError(f"Expected a four-part plugin version, got {value!r}")
    parts = tuple(map(int, value.split(".")))
    if max(parts) >= 65535:
        raise ValueError("Assembly version component out of range")
    return parts


def metadata():
    meta = json.loads((PLUGIN / "meta.json").read_text())
    project = ET.parse(PLUGIN / "Mediaflow.csproj")
    version_number(meta["version"])
    if project.findtext("./PropertyGroup/Version") != meta["version"]:
        raise ValueError("The project version must match meta.json")
    if meta["guid"] != GUID or meta["name"] != "Mediaflow" or meta["autoUpdate"] is not True:
        raise ValueError("Plugin identity or automatic updates changed")
    if meta["imagePath"] != "mediaflow.png" or not (PLUGIN / "mediaflow.png").is_file():
        raise ValueError("Missing plugin artwork")
    title, _, changes = NOTES.read_text().partition("\n")
    if title != "# " + meta["version"] or not changes.strip():
        raise ValueError("Write the release notes for this version in Server/release/notes.md")
    return meta, changes.strip()


def check_version(version, previous):
    if version_number(version) <= version_number(previous):
        raise ValueError(f"Increase the plugin version above {previous} before publishing")


def package_name(version, target):
    return f"Mediaflow-{version}-jellyfin-{target}.zip"


def verify_package(path, meta, abi):
    with ZipFile(path) as package:
        expected = {"meta.json", "mediaflow.png", "Mediaflow.Plugin.dll", "HtmlAgilityPack.dll",
                    "MaxMind.Db.dll", "licenses/MaxMind.Db.txt", "licenses/Apache-2.0.txt",
                    "licenses/HtmlAgilityPack.txt", "licenses/KinopoiskRatesExporter.txt", "licenses/LICENSE"}
        if set(package.namelist()) != expected or len(package.namelist()) != len(expected) or package.testzip():
            raise ValueError(f"Unexpected files or damaged package in {path.name}")
        if json.loads(package.read("meta.json")) != {**meta, "targetAbi": abi}:
            raise ValueError(f"Incorrect version or target ABI in {path.name}")
        if package.read("mediaflow.png") != (PLUGIN / "mediaflow.png").read_bytes():
            raise ValueError(f"Incorrect plugin artwork in {path.name}")
        for assembly in meta["assemblies"]:
            if not package.read(assembly).startswith(b"MZ"):
                raise ValueError(f"Missing assembly {assembly}")
    return path.read_bytes()


def prepare(packages, output):
    meta, changes = metadata()
    version = meta["version"]
    base = f"{PROJECT}/releases/download/jellyfin-v{version}"
    timestamp = datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")
    output.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(PLUGIN / "mediaflow.png", output / "mediaflow.png")
    for target, (abi, filename) in TARGETS.items():
        name = package_name(version, target)
        content = verify_package(packages / name, meta, abi)
        (output / name).write_bytes(content)
        plugin = {k: meta[k] for k in ("guid", "name", "owner", "category", "overview", "description")}
        plugin["imageUrl"] = base + "/mediaflow.png"
        plugin["versions"] = [{
            "version": version,
            "changelog": changes,
            "targetAbi": abi,
            "sourceUrl": f"{base}/{name}",
            "checksum": hashlib.md5(content, usedforsecurity=False).hexdigest(),
            "timestamp": timestamp,
        }]
        (output / filename).write_text(json.dumps([plugin], ensure_ascii=False, indent=2) + "\n")
    files = sorted([output / "mediaflow.png", *output.glob("*.zip"), *output.glob("manifest*.json")])
    (output / "SHA256SUMS").write_text("".join(
        f"{hashlib.sha256(file.read_bytes()).hexdigest()}  {file.name}\n" for file in files))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--previous", help="Latest published plugin version")
    parser.add_argument("--packages", type=Path, help="Directory containing both catalog packages")
    parser.add_argument("--output", type=Path, default=ROOT / "build/jellyfin-release")
    args = parser.parse_args()
    meta, _ = metadata()
    if args.previous:
        check_version(meta["version"], args.previous)
    if args.packages:
        prepare(args.packages, args.output)
    print(meta["version"])


if __name__ == "__main__":
    main()
