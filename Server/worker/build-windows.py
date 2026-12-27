"""Build the x64 CPU/Vulkan worker using LLVM-MinGW and the official llama-b12939-bin-win-vulkan-x64.zip."""
import argparse
import hashlib
from pathlib import Path
import subprocess
import zipfile

ARCHIVE = 'c12b1deb323c3ec7158d6c16184fcd701b7da2ec5ad1c7d929c50931d3c14edf'
here = Path(__file__).resolve().parent
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("archive", type=Path)
parser.add_argument("license", type=Path)
parser.add_argument("output", type=Path)
parser.add_argument("--bundle", type=Path)
parser.add_argument("--compiler", default="x86_64-w64-mingw32-clang++")
parser.add_argument("--headers", type=Path, default=here.parents[1] /
                    "Packages/MediaflowAI/Artifacts/llama.xcframework/macos-arm64_x86_64/llama.framework/Headers")
args = parser.parse_args()
if hashlib.sha256(args.archive.read_bytes()).hexdigest() != ARCHIVE:
    parser.error("Unexpected llama.cpp runtime archive")
out = args.output
out.mkdir(parents=True, exist_ok=True)
if args.bundle and any(out.iterdir()):
    parser.error("Use a new empty directory for the bundled runtime")
direct = ["llama.dll", "ggml.dll", "ggml-base.dll"]
with zipfile.ZipFile(args.archive) as archive:
    (out / "mediaflow-vulkan.dll").write_bytes(archive.read("ggml-vulkan.dll"))
    for member in archive.namelist():
        name = Path(member).name
        if name in direct + ["libomp.dll", "LICENSE-LLVM-OpenMP"] or (name.startswith("ggml-cpu-") and name.endswith(".dll")):
            (out / name).write_bytes(archive.read(member))
(out / "LICENSE-llama.cpp").write_bytes(args.license.read_bytes())
subprocess.run([args.compiler, "-O2", "-std=c++20", "-static", "-s", "-Wl,--no-insert-timestamp", "-municode", "-I", args.headers,
                here / "harrier.cpp", *(out / file for file in direct), "-o", out / "mediaflow-harrier.exe"], check=True)
if args.bundle:
    with zipfile.ZipFile(args.bundle, "w") as bundle:
        for path in sorted(out.iterdir()):
            bundle.writestr(zipfile.ZipInfo(path.name), path.read_bytes(), compress_type=zipfile.ZIP_DEFLATED)
