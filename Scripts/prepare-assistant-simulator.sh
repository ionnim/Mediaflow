#!/usr/bin/env bash
# Adds llama.cpp slices missing from the pinned release used by MediaflowAI.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="${MEDIAFLOW_ASSISTANT_BUILD_DIR:-$root/build/assistant-simulator}"
tag="b12939"
commit="0df40737cdbfc607aab2f21a5b75eec6d36be656"
checksum="1c4054d74c44ab9749efe86671a3b61c8cf15507ea21a3c57071fd97e8b106f5"
artifacts="$root/Packages/MediaflowAI/Artifacts"
local_framework="$artifacts/llama.xcframework"
archive="$work/official-$tag.zip"
source_dir="$work/llama-$tag"

case "${1:-}" in
    "") builds=(ios-sim); slices=(ios-arm64_x86_64-simulator) ;;
    --tvos) builds=(tvos-device tvos-sim); slices=(tvos-arm64 tvos-arm64_x86_64-simulator) ;;
    *) echo "Usage: $0 [--tvos]" >&2; exit 2 ;;
esac

has_slices() {
    local framework="$1" slice
    for slice in "${slices[@]}"; do
        [[ -f "$framework/$slice/llama.framework/llama" ]] || return 1
    done
}

if [[ -f "$local_framework/Info.plist" && -f "$artifacts/$tag" ]] && has_slices "$local_framework"; then
    exit 0
fi

mkdir -p "$work" "$artifacts"
if [[ ! -d "$source_dir" ]]; then
    git clone --single-branch --depth 1 --branch "$tag" https://github.com/ggml-org/llama.cpp "$source_dir"
fi
[[ "$(git -C "$source_dir" rev-parse HEAD)" == "$commit" ]]

built="$source_dir/build-apple/llama.xcframework"
if ! has_slices "$built"; then
    command -v cmake >/dev/null || { echo "CMake is needed to compile the llama.cpp slices." >&2; exit 1; }
    (
        cd "$source_dir"
        ./build-xcframework.sh "${builds[@]}"
    )
fi
has_slices "$built"

base="$local_framework"
if [[ ! -f "$base/Info.plist" || ! -f "$artifacts/$tag" ]]; then
    if [[ ! -f "$archive" ]]; then
        curl --fail --location --retry 2 -o "$archive.part" \
            "https://github.com/ggml-org/llama.cpp/releases/download/$tag/llama-$tag-xcframework.zip"
        mv "$archive.part" "$archive"
    fi
    printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c
    base="$work/release-$tag/build-apple/llama.xcframework"
    if [[ ! -f "$base/Info.plist" ]]; then
        unzip -q "$archive" -d "$work/release-$tag"
    fi
fi

frameworks=()
for framework in "$base"/*/llama.framework; do
    if [[ -f "$framework/llama" ]]; then
        frameworks+=(-framework "$framework")
    fi
done
for slice in "${slices[@]}"; do
    if [[ ! -f "$base/$slice/llama.framework/llama" ]]; then
        frameworks+=(-framework "$built/$slice/llama.framework")
    fi
done

staging="$(mktemp -d "$artifacts/.prepare.XXXXXX")"
cleanup() {
    if [[ -d "$staging/previous.xcframework" && ! -d "$local_framework" ]]; then
        mv "$staging/previous.xcframework" "$local_framework"
    fi
    rm -rf "$staging"
}
trap cleanup EXIT
xcodebuild -create-xcframework "${frameworks[@]}" -output "$staging/llama.xcframework"
if [[ -d "$local_framework" ]]; then
    mv "$local_framework" "$staging/previous.xcframework"
fi
mv "$staging/llama.xcframework" "$local_framework"
touch "$artifacts/$tag"
