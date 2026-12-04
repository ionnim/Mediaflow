#!/usr/bin/env bash
# Adds an iOS Simulator slice to the upstream llama.cpp XCFramework used by MediaflowAI.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="${MEDIAFLOW_ASSISTANT_BUILD_DIR:-$root/build/assistant-simulator}"
tag="b12939"
commit="0df40737cdbfc607aab2f21a5b75eec6d36be656"
checksum="1c4054d74c44ab9749efe86671a3b61c8cf15507ea21a3c57071fd97e8b106f5"
artifacts="$root/Packages/MediaflowAI/Artifacts"
archive="$work/official-$tag.zip"
source_dir="$work/llama-$tag"

if [[ -f "$artifacts/llama.xcframework/Info.plist" && -f "$artifacts/$tag" ]]; then
    exit 0
fi

command -v cmake >/dev/null || { echo "CMake is needed to compile the iOS Simulator slice." >&2; exit 1; }
mkdir -p "$work" "$artifacts"
if [[ ! -f "$archive" ]]; then
    curl --fail --location --retry 2 -o "$archive.part" \
        "https://github.com/ggml-org/llama.cpp/releases/download/$tag/llama-$tag-xcframework.zip"
    mv "$archive.part" "$archive"
fi
printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c
if [[ ! -d "$source_dir" ]]; then
    git clone --single-branch --depth 1 --branch "$tag" https://github.com/ggml-org/llama.cpp "$source_dir"
fi
[[ "$(git -C "$source_dir" rev-parse HEAD)" == "$commit" ]]

official="$work/release-$tag/build-apple/llama.xcframework"
if [[ ! -f "$official/Info.plist" ]]; then
    unzip -q "$archive" -d "$work/release-$tag"
fi
(
    cd "$source_dir"
    ./build-xcframework.sh ios-sim
)
simulator=$(find "$source_dir/build-apple/llama.xcframework" -path '*/ios-*-simulator/llama.framework' -print -quit)
[[ -n "$simulator" ]]

staging="$(mktemp -d "$artifacts/.prepare.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
xcodebuild -create-xcframework \
    -framework "$official/ios-arm64/llama.framework" \
    -framework "$official/macos-arm64_x86_64/llama.framework" \
    -framework "$simulator" \
    -output "$staging/llama.xcframework"
if [[ -d "$artifacts/llama.xcframework" ]]; then
    mv "$artifacts/llama.xcframework" "$staging/previous.xcframework"
fi
mv "$staging/llama.xcframework" "$artifacts/llama.xcframework"
touch "$artifacts/$tag"
