#!/bin/sh
set -eu
server_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
if [ "$#" -lt 1 ] || [ "$#" -gt 2 ] || { [ "$#" -eq 2 ] && [ "$2" != "--catalog" ]; }; then
    echo "Usage: DOTNET=/path/to/dotnet Server/build.sh /path/to/jellyfin-server [--catalog]" >&2
    exit 2
fi
host_dir=$(CDPATH= cd -- "$1" && pwd)
version=$("$host_dir/jellyfin" --version 2>&1 || true)
case "$version" in
    "Jellyfin.Server 10.11.11.0") abi=10.11.11.0; framework=net9.0; suffix= ;;
    "Jellyfin.Server 12.4.0.0") abi=12.4.0.0; framework=net10.0; suffix=-jellyfin-12.4 ;;
    *) echo "Supported Jellyfin distributions: 10.11.11 and 12.4." >&2; exit 1 ;;
esac
out="$server_dir/../build/Mediaflow-plugin"
mkdir -p "$out"
"${DOTNET:-dotnet}" build "$server_dir/Mediaflow/Mediaflow.csproj" -c Release \
    -p:HarrierBundle="${MEDIAFLOW_HARRIER_BUNDLE:-}" \
    -p:JellyfinDir="$host_dir" -p:JellyfinAbi="$abi" -p:NuGetAudit=false -p:UseSharedCompilation=false \
    -p:MSBuildProjectExtensionsPath="$server_dir/Mediaflow/obj/restore-$framework" --nologo
python3 - "$server_dir" "$out" "$framework" "$suffix" "${2:-}" <<'PY'
from pathlib import Path
import hashlib
import json
import os
import sys
import zipfile

product = Path(sys.argv[1]) / "Mediaflow/bin/Release" / sys.argv[3]
metadata = json.loads((product / "meta.json").read_text())
catalog = sys.argv[5] == "--catalog"
runtime = os.environ.get("MEDIAFLOW_HARRIER_RUNTIME")
if catalog:
    runtime = None
base = "Mediaflow-" + metadata["version"] + sys.argv[4]
if catalog and sys.argv[3] == "net9.0":
    base += "-jellyfin-10.11.11"
variant = "-harrier" if runtime else ""
target = Path(sys.argv[2]) / (base + variant + ".zip")
tmp = target.with_suffix(".tmp")
notices = sorted((Path(sys.argv[1]) / "Mediaflow/Imports/Notices").glob("*.txt"))
with zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_DEFLATED) as archive:
    for name in ["meta.json", metadata["imagePath"], *metadata["assemblies"]]:
        archive.write(product / name, name)
    if catalog:
        archive.write(Path(sys.argv[1]).parent / "LICENSE", "licenses/LICENSE")
    for notice in notices:
        archive.write(notice, "licenses/" + notice.name)
    archive.write(product.parents[2] / "Models/Apache-2.0.txt", "licenses/Apache-2.0.txt")
tmp.replace(target)
if sys.argv[3] == "net10.0" and not catalog:
    windows = target.with_name(base + "-windows" + variant + ".zip")
    tmp = windows.with_suffix(".tmp")
    tools = Path(sys.argv[1]) / "tools"
    with zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for name in ["meta.json", metadata["imagePath"], *metadata["assemblies"]]:
            archive.write(product / name, name)
        for notice in notices:
            archive.write(notice, "licenses/" + notice.name)
        archive.write(product.parents[2] / "Models/Apache-2.0.txt", "licenses/Apache-2.0.txt")
        archive.write(tools / "Update-Mediaflow.ps1", "Update-Mediaflow.ps1")
        if runtime:
            files = sorted(Path(runtime).iterdir())
            required = {"mediaflow-harrier.exe", "ggml.dll", "ggml-base.dll", "ggml-cpu-x64.dll",
                        "llama.dll", "libomp.dll", "LICENSE-LLVM-OpenMP", "LICENSE-llama.cpp"}
            if not required.issubset(p.name for p in files):
                raise ValueError("Incomplete Harrier runtime")
            hashes = {}
            for file in files:
                if file.name not in required and not file.match("ggml-cpu-*.dll"):
                    raise ValueError("Unexpected runtime file")
                hashes[file.name] = hashlib.sha256(file.read_bytes()).hexdigest()
                archive.write(file, "harrier/" + file.name)
            archive.writestr("tools/harrier-sha256.json", json.dumps(hashes, indent=2))
            archive.write(tools / "prepare_harrier.py", "tools/prepare_harrier.py")
            archive.write(Path(sys.argv[1]) / "docs/Index.md", "Index.md")
        for name in ("export_tracearr_backup.py", "export_tracearr_stats.sql", "import_statistics.py",
                     "transfer_tracearr.py", "import_enhanced.py", "transfer_enhanced_reviews.py", "import_delivery.py", "import_model.py"):
            archive.write(tools / name, "tools/" + name)
        models = Path(sys.argv[1]) / "Mediaflow/Models"
        archive.write(models / "catalog.json", "tools/model-catalog.json")
        for license in sorted(models.glob("*.txt")):
            archive.write(license, "licenses/" + license.name)
        archive.write(Path(sys.argv[1]) / "Mediaflow/Statistics/TracearrBitrateSchema.sql", "tools/TracearrBitrateSchema.sql")
        archive.write(Path(sys.argv[1]) / "Mediaflow/Statistics/TracearrHistorySchema.sql", "tools/TracearrHistorySchema.sql")
        instructions = "HarrierWindows.md" if runtime else "WindowsUpgrade.md"
        archive.write(Path(sys.argv[1]) / "docs" / instructions, "README.md")
        archive.write(Path(sys.argv[1]) / "docs/Spotlight.md", "Spotlight.md")
    tmp.replace(windows)
    print(windows.resolve())
print(target.resolve())
PY
