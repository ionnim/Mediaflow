#!/bin/sh
set -eu
server_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
if [ "$#" -ne 1 ]; then
    echo "Usage: DOTNET=/path/to/dotnet Server/build.sh /path/to/jellyfin-server" >&2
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
    -p:JellyfinDir="$host_dir" -p:JellyfinAbi="$abi" -p:NuGetAudit=false -p:UseSharedCompilation=false \
    -p:MSBuildProjectExtensionsPath="$server_dir/Mediaflow/obj/restore-$framework" --nologo
python3 - "$server_dir" "$out" "$framework" "$suffix" <<'PY'
from pathlib import Path
import json
import sys
import zipfile

product = Path(sys.argv[1]) / "Mediaflow/bin/Release" / sys.argv[3]
metadata = json.loads((product / "meta.json").read_text())
target = Path(sys.argv[2]) / ("Mediaflow-" + metadata["version"] + sys.argv[4] + ".zip")
tmp = target.with_suffix(".tmp")
notices = sorted((Path(sys.argv[1]) / "Mediaflow/Imports/Notices").glob("*.txt"))
with zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_DEFLATED) as archive:
    for name in ["meta.json", *metadata["assemblies"]]:
        archive.write(product / name, name)
    for notice in notices:
        archive.write(notice, "licenses/" + notice.name)
tmp.replace(target)
if sys.argv[3] == "net10.0":
    windows = target.with_name(target.stem + "-windows.zip")
    tmp = windows.with_suffix(".tmp")
    tools = Path(sys.argv[1]) / "tools"
    with zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for name in ["meta.json", *metadata["assemblies"]]:
            archive.write(product / name, name)
        for notice in notices:
            archive.write(notice, "licenses/" + notice.name)
        archive.write(tools / "Update-Mediaflow.ps1", "Update-Mediaflow.ps1")
        for name in ("export_tracearr_backup.py", "export_tracearr_stats.sql", "import_statistics.py",
                     "transfer_tracearr.py", "import_enhanced.py", "transfer_enhanced_reviews.py", "import_delivery.py", "import_model.py"):
            archive.write(tools / name, "tools/" + name)
        models = Path(sys.argv[1]) / "Mediaflow/Models"
        archive.write(models / "catalog.json", "tools/model-catalog.json")
        for license in sorted(models.glob("*.txt")):
            archive.write(license, "licenses/" + license.name)
        archive.write(Path(sys.argv[1]) / "Mediaflow/Statistics/TracearrBitrateSchema.sql", "tools/TracearrBitrateSchema.sql")
        archive.write(Path(sys.argv[1]) / "Mediaflow/Statistics/TracearrHistorySchema.sql", "tools/TracearrHistorySchema.sql")
        archive.write(Path(sys.argv[1]) / "docs/WindowsUpgrade.md", "README.md")
    tmp.replace(windows)
    print(windows.resolve())
print(target.resolve())
PY
