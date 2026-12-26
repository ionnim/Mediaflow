#!/usr/bin/env python3
"""Build the two local Optimizer ZIPs against the matching Jellyfin distributions."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

PLUGIN = Path(__file__).resolve().parents[1]
ROOT = PLUGIN.parents[1]
PROJECT = PLUGIN / "Mediaflow.Optimizer.csproj"
ASSEMBLY = "Mediaflow.Optimizer.Plugin.dll"
TARGETS = {"10.11.11": ("10.11.11.0", "9"), "12.4": ("12.4.0.0", "10")}


def build(host, target, sdk, metadata, work):
    abi, major = TARGETS[target]
    server = host / ("jellyfin.exe" if os.name == "nt" else "jellyfin")
    env = dict(os.environ, DOTNET_CLI_TELEMETRY_OPTOUT="1", DOTNET_NOLOGO="1",
               DOTNET_CLI_HOME=str(work / "home"), NUGET_PACKAGES=str(work / "packages"))
    # Jellyfin 10.11.11 prints its version on stderr and exits with status 1.
    version = subprocess.run([server, "--version"], env=env, text=True,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT).stdout.strip()
    if version != f"Jellyfin.Server {abi}":
        raise ValueError(f"Expected Jellyfin {abi}, got {version}")
    dotnet = shutil.which(sdk)
    if not dotnet:
        raise ValueError(f"Provide --dotnet{major} or install .NET SDK {major}")
    dotnet = Path(dotnet).resolve()
    # Select a matching local SDK even when both SDKs share the same host binary.
    (work / "global.json").write_text(json.dumps({"sdk": {
        "version": major + ".0.100", "rollForward": "disable", "allowPrerelease": False}}))
    subprocess.run([dotnet, "build", PROJECT, "-c", "Release", "--nologo",
                    f"-p:JellyfinDir={host}", f"-p:JellyfinAbi={abi}",
                    "-p:UseSharedCompilation=false", "-p:NuGetAudit=false", "-p:DebugType=None",
                    "-p:Deterministic=true", f"-p:PathMap={ROOT}=/_/src",
                    "--artifacts-path", work / "artifacts", "--output", work / "release"],
                   check=True, env=env, cwd=work)
    product = work / "release"
    expected = {**metadata, "targetAbi": abi}
    if json.loads((product / "meta.json").read_text()) != expected:
        raise ValueError("The package metadata does not match the requested host ABI")
    image = metadata["imagePath"]
    files = {name: product / name for name in ("meta.json", ASSEMBLY, image)}
    files["licenses/LICENSE"] = ROOT / "LICENSE"
    if not files[ASSEMBLY].read_bytes().startswith(b"MZ") or not files[image].read_bytes().startswith(b"\x89PNG"):
        raise ValueError("Missing or invalid plugin DLL or artwork")
    archive = work / f"Mediaflow-Optimizer-{metadata['version']}-jellyfin-{target}.zip"
    with ZipFile(archive, "w") as package:
        for name, path in files.items():
            # Stable timestamps keep checksums unchanged between equivalent builds.
            entry = ZipInfo(name)
            entry.external_attr = 0o100644 << 16
            package.writestr(entry, path.read_bytes(), compress_type=ZIP_DEFLATED)
    with ZipFile(archive) as package:
        if package.testzip() or package.namelist() != list(files):
            raise ValueError("Corrupt or unexpected ZIP content")
    return archive


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--jellyfin10", type=Path, required=True, help="10.11.11 server directory")
    parser.add_argument("--jellyfin12", type=Path, required=True, help="12.4 server directory")
    parser.add_argument("--dotnet9", default="dotnet")
    parser.add_argument("--dotnet10", default="dotnet")
    parser.add_argument("--output", type=Path, default=ROOT / "build/optimizer-010/out")
    args = parser.parse_args()
    meta = json.loads((PLUGIN / "meta.json").read_text())
    version = ET.parse(PROJECT).findtext("./PropertyGroup/Version")
    if not (version == meta["version"] and re.fullmatch(r"\d+(?:\.\d+){3}", version)
            and meta["name"] == "Mediaflow Optimizer" and meta["autoUpdate"] is True
            and meta["assemblies"] == [ASSEMBLY] and meta["imagePath"] == "mediaflow.png"
            and meta["guid"] == "8c73466f-94f2-4c06-a9a1-eb29a96b50d0"):
        raise ValueError("Invalid Optimizer version or identity")
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output) as temp:
        packages = []
        for target, host, sdk in [("10.11.11", args.jellyfin10, args.dotnet9), ("12.4", args.jellyfin12, args.dotnet10)]:
            work = Path(temp) / target
            work.mkdir()
            packages.append(build(host.resolve(), target, sdk, meta, work))
        hashes = Path(temp) / "SHA256SUMS"
        hashes.write_text("".join(f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}\n" for p in packages))
        for p in packages + [hashes]:
            print(p.replace(output / p.name))


if __name__ == "__main__":
    main()
