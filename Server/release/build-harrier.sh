#!/usr/bin/env bash
# Build the CPU/Vulkan Windows x64 helper once for both Jellyfin ABIs. The model
# itself is never part of the release and is downloaded only by an administrator.
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
work=$1
mkdir -p "$work/headers" "$work/llvm"
cd "$work"
fetch() {
    curl -fsSL --retry 3 "$1" -o "$2"
    printf '%s  %s\n' "$3" "$2" | sha256sum --check
}
fetch https://github.com/mstorsjo/llvm-mingw/releases/download/20261215/llvm-mingw-20261215-ucrt-ubuntu-22.04-x86_64.tar.xz \
    llvm.tar.xz 7f4e94c4c3a22644d55d161c15c3c0cb4aae2373a83af87e460bb8c0af7058be
fetch https://codeload.github.com/ggml-org/llama.cpp/tar.gz/refs/tags/b12939 \
    source.tar.gz 600d7b658eb97a6a32ee0130233ee27df29aa15b146d5d14b598f36e0df455af
fetch https://github.com/ggml-org/llama.cpp/releases/download/b12939/llama-b12939-bin-win-vulkan-x64.zip \
    win.zip c12b1deb323c3ec7158d6c16184fcd701b7da2ec5ad1c7d929c50931d3c14edf
tar -xf llvm.tar.xz --strip-components=1 -C llvm
tar -xzf source.tar.gz -C headers --strip-components=1 \
    llama.cpp-b12939/include llama.cpp-b12939/ggml/include llama.cpp-b12939/LICENSE
cp headers/ggml/include/*.h headers/include/
python3 -B "$repo/Server/worker/build-windows.py" win.zip headers/LICENSE runtime \
    --compiler "$PWD/llvm/bin/x86_64-w64-mingw32-clang++" --headers headers/include --bundle runtime.zip
