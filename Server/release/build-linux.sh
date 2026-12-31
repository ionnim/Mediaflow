#!/usr/bin/env bash
# Build against the exact self-contained server assemblies used by the catalog smoke tests.
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
cd "$repo"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
version=$(python3 -B Server/release/catalog.py)
declare -A servers
bash Server/release/build-harrier.sh "$scratch/harrier"
export MEDIAFLOW_HARRIER_BUNDLE="$scratch/harrier/runtime.zip"

build_target() {
    local target=$1 sdk=$2 checksum=$3
    local work="$scratch/$target"
    local archive="jellyfin_${target}-amd64.tar.gz"
    mkdir -p "$work"
    curl -fsSL --retry 3 "https://repo.jellyfin.org/files/server/linux/stable/v$target/amd64/$archive" -o "$work/$archive"
    printf '%s  %s\n' "$checksum" "$work/$archive" | sha256sum --check
    tar -xzf "$work/$archive" -C "$work"
    local binary
    binary=$(find "$work" -name jellyfin -type f -print -quit)
    test -x "$binary"
    servers[$target]=$binary
    (
        cd "$work"
        printf '{"sdk":{"version":"%s","rollForward":"disable"}}\n' "$sdk" > global.json
        sh "$repo/Server/build.sh" "$(dirname "$binary")" --catalog
    )
}

build_target 10.11.11 9.0.100 9f7f194a7e37777cfde0d107c088fc47e81c7904440046ac0ceb7a289546cf79
build_target 12.4 10.0.100 e835e224571ac9186eed1d2239eeb0e972ab31eb61ade44594289afc94c15875
# Run against the same pinned .NET 10 SDK with a temporary database and a simulated Seerr.
(
    cd "$scratch/12.4"
    dotnet run --project "$repo/Server/tests/SeerrQueue/SeerrQueue.csproj" --configuration Release
    dotnet run --project "$repo/Server/tests/SpotlightNames/SpotlightNames.csproj" --configuration Release
    dotnet run --project "$repo/Server/tests/GeoIP/GeoIP.csproj" --configuration Release
)
python3 -B Server/release/catalog.py --packages build/Mediaflow-plugin
for target in 10.11.11 12.4; do
    manifest=manifest.json
    if [[ $target == 10.11.11 ]]; then
        manifest=manifest-10.11.json
    fi
    plugin="$scratch/plugin-$target"
    unzip -q "build/jellyfin-release/Mediaflow-$version-jellyfin-$target.zip" -d "$plugin"
    python3 -B Server/tests/live.py --area reviews --jellyfin "${servers[$target]}" \
        --ffmpeg "$(command -v ffmpeg)" --plugin "$plugin/Mediaflow.Plugin.dll"
    python3 -B Server/tests/live.py --area catalog --jellyfin "${servers[$target]}" \
        --ffmpeg "$(command -v ffmpeg)" --plugin "$plugin/Mediaflow.Plugin.dll" \
        --repository "build/jellyfin-release/$manifest"
    python3 -B Server/tests/live.py --area spotlight --jellyfin "${servers[$target]}" \
        --ffmpeg "$(command -v ffmpeg)" --plugin "$plugin/Mediaflow.Plugin.dll"
    python3 -B Server/tests/live.py --area seerr-config --jellyfin "${servers[$target]}" \
        --ffmpeg "$(command -v ffmpeg)" --plugin "$plugin/Mediaflow.Plugin.dll"
    python3 -B Server/tests/live.py --area statistics-map --jellyfin "${servers[$target]}" \
        --ffmpeg "$(command -v ffmpeg)" --plugin "$plugin/Mediaflow.Plugin.dll"
    for area in statistics-v1 statistics-kinopoisk statistics-year; do
        python3 -B Server/tests/live.py --area "$area" --jellyfin "${servers[$target]}" \
            --ffmpeg "$(command -v ffmpeg)" --plugin "$plugin/Mediaflow.Plugin.dll"
    done
done
