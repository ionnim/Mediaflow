#!/usr/bin/env python3
"""Build Mediaflow with the optional discrete loopback tap from a local pinned checkout.

python3 Scripts/build-haptics-device.py /path/to/SourcePackages/checkouts/AetherEngine
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
PROJECT = ROOT / "Mediaflow.xcodeproj"
LOCK = PROJECT / "project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
PATCH = ROOT / "Tools/Diagnostics/AetherMultichannel.patch"


def snapshot_checksum(target):
    engine = target / "AetherEngine"
    workspace = target / "Mediaflow.xcworkspace"
    files = [engine / "Package.swift", workspace / "contents.xcworkspacedata",
             workspace / "xcshareddata/swiftpm/Package.resolved"]
    files.extend(sorted(p for p in (engine / "Sources").rglob("*") if p.is_file()))
    digest = hashlib.sha256()
    for path in files:
        digest.update(str(path.relative_to(target)).encode() + b"\0")
        digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def prepare(checkout, directory):
    revision = next(pin["state"]["revision"] for pin in json.loads(LOCK.read_text())["pins"]
                    if pin["identity"] == "aetherengine")
    # Keep the working checkout, project, signing settings and SwiftPM state untouched.
    digest = hashlib.sha256(b"v2" + PATCH.read_bytes() + LOCK.read_bytes()).hexdigest()[:16]
    directory.mkdir(parents=True, exist_ok=True)
    target = directory / digest
    workspace = target / "Mediaflow.xcworkspace"
    if workspace.is_dir():
        if (target / "checksum").read_text() != snapshot_checksum(target):
            raise RuntimeError(f"Local engine or workspace has been modified. Move {target} aside to regenerate.")
        return workspace
    with tempfile.TemporaryDirectory(dir=directory) as tmp:
        stage = Path(tmp) / "snapshot"
        engine = stage / "AetherEngine"
        engine.mkdir(parents=True)
        archive = Path(tmp) / "source.tar"
        subprocess.run(["git", "-C", checkout, "archive", "--format=tar", "-o", archive, revision], check=True)
        subprocess.run(["tar", "-xf", archive, "-C", engine], check=True)
        # A git archive has no .git of its own. Do not let git apply climb
        # into the Mediaflow repository when resolving relative patch paths.
        subprocess.run(["git", "apply", "--whitespace=error", PATCH], cwd=engine, check=True,
                       env={**os.environ, "GIT_CEILING_DIRECTORIES": str(stage)})
        if "case discrete" not in (engine / "Sources/AetherEngine/Audio/Tap/AudioTapTypes.swift").read_text():
            raise RuntimeError("Discrete audio patch was not applied")
        temp_workspace = stage / workspace.name
        lock = temp_workspace / "xcshareddata/swiftpm/Package.resolved"
        lock.parent.mkdir(parents=True)
        shutil.copyfile(LOCK, lock)
        xml = ET.Element("Workspace", version="1.0")
        ET.SubElement(xml, "FileRef", location="group:" + os.path.relpath(PROJECT, target))
        ET.SubElement(xml, "FileRef", location="group:AetherEngine")
        ET.ElementTree(xml).write(temp_workspace / "contents.xcworkspacedata", encoding="utf-8", xml_declaration=True)
        (stage / "checksum").write_text(snapshot_checksum(stage))
        stage.rename(target)
    return workspace


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checkout", type=Path, help="Local AetherEngine repository with the pinned revision")
    parser.add_argument("--prepare-only", action="store_true", help="Prepare the workspace without building")
    parser.add_argument("--source-packages", type=Path,
                        help="Initialise a separate SwiftPM cache from an existing Xcode SourcePackages directory")
    args = parser.parse_args()
    directory = ROOT / "build/playback-haptics/multichannel"
    workspace = prepare(args.checkout.resolve(), directory)
    print(workspace, flush=True)
    if args.prepare_only:
        return
    derived = directory / "device"
    packages = directory / "SourcePackages"
    if args.source_packages and not packages.exists():
        origin = args.source_packages.resolve()
        if not (origin / "workspace-state.json").is_file() or directory.is_relative_to(origin):
            parser.error("Expected an existing Xcode SourcePackages directory outside the build folder")
        # A local override can remove the managed AetherEngine checkout. Give Xcode a
        # private APFS copy so it never rewrites the normal project's package cache.
        with tempfile.TemporaryDirectory(dir=directory) as tmp:
            copy = Path(tmp) / "SourcePackages"
            subprocess.run(["cp", "-cR", origin, copy], check=True)
            copy.rename(packages)
    subprocess.run(["xcodebuild", "-workspace", workspace, "-scheme", "Mediaflow-iOS",
                    "-configuration", "Debug", "-destination", "generic/platform=iOS",
                    "-derivedDataPath", derived, "-clonedSourcePackagesDirPath", packages, "-jobs", "4",
                    "-disableAutomaticPackageResolution", "-skipPackageUpdates",
                    "OTHER_SWIFT_FLAGS=$(inherited) -DMEDIAFLOW_DISCRETE_TAP", "build"], check=True)
    app = derived / "Build/Products/Debug-iphoneos/Mediaflow.app"
    subprocess.run([ROOT / "Scripts/check-app-bundle.sh", app], check=True)
    print(app)


if __name__ == "__main__":
    main()
