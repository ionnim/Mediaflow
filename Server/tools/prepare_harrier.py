"""Fetch or import the pinned Harrier model. Test the Windows worker before restarting Jellyfin."""
import argparse
from contextlib import ExitStack
import hashlib
import json
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
from urllib.parse import quote
from urllib.request import build_opener

from import_model import HttpsRedirects, verify

TOOLS = Path(__file__).resolve().parent
RUNTIME = "b12939-v1"
EXE = "mediaflow-harrier.exe"


def asset():
    path = TOOLS / "model-catalog.json"
    if not path.is_file():
        path = TOOLS.parent / "Mediaflow/Models/catalog.json"
    return next(row for row in json.loads(path.read_text(encoding="utf-8")) if row["id"] == "harrier")


def verified(path, model):
    if not path or not path.is_file():
        return False
    try:
        with path.open("rb") as source:
            verify(model, source)
        return True
    except ValueError:
        return False


def provision(model, target, local=None, mirror=None):
    if verified(target, model):
        return target
    if not target.exists() and verified(mirror, model):
        return mirror
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=target.parent) as work:
        staged = Path(work) / "model.partial"
        with ExitStack() as stack:
            if local:
                source = stack.enter_context(local.open("rb"))
            else:
                print(f'Downloading {model["name"]} ({model["bytes"]} bytes) from Hugging Face...', flush=True)
                url = f'https://huggingface.co/{model["repository"]}/resolve/{model["version"]}/{quote(model["filename"])}'
                source = stack.enter_context(build_opener(HttpsRedirects()).open(url, timeout=120))
            with staged.open("wb") as file:
                verify(model, source, file)
        staged.replace(target)
    return target


def check_runtime(path, manifest):
    if EXE not in manifest or {p.name for p in path.iterdir()} != set(manifest):
        raise ValueError("Unexpected runtime contents. Extract the package into an empty folder.")
    for name, digest in manifest.items():
        file = path / name
        if file.is_symlink() or not file.is_file() or hashlib.sha256(file.read_bytes()).hexdigest() != digest:
            raise ValueError("Harrier runtime checksum mismatch")


def probe(worker, model):
    for arguments in ([], ["--query"]):
        result = subprocess.run([worker, model, *arguments], cwd=worker.parent, timeout=90,
                                input="Приключения в горах\n".encode(), capture_output=True)
        if result.returncode or len(result.stdout) != 4 * 640:
            raise ValueError(f"Harrier test failed ({result.returncode}). Check Windows x64 and Microsoft Visual C++ "
                             "Redistributable x64: https://aka.ms/vs/17/release/vc_redist.x64.exe")
        if not .995 <= sum(x*x for x in struct.unpack("<640f", result.stdout)) <= 1.005:
            raise ValueError("Harrier did not return a unit vector")


def install(root, local, mirror):
    model = asset()
    manifest = json.loads((TOOLS / "harrier-sha256.json").read_text(encoding="utf-8"))
    source = TOOLS.parent / "harrier"
    check_runtime(source, manifest)
    root.mkdir(parents=True, exist_ok=True)
    runtime = root / RUNTIME
    if runtime.exists():
        check_runtime(runtime, manifest)
    weights = provision(model, root / (model["sha256"] + ".gguf"), local,
                        mirror / model["sha256"] if mirror else None)
    if runtime.exists():
        probe(runtime / EXE, weights)
    else:
        with tempfile.TemporaryDirectory(dir=root) as work:
            staged = Path(work) / RUNTIME
            shutil.copytree(source, staged)
            check_runtime(staged, manifest)
            probe(staged / EXE, weights)
            staged.rename(runtime)
    print("Harrier verified. Document and search probes returned 640 normalized floats.")


def main():
    if sys.version_info < (3, 9):
        sys.exit("Install Python 3.9 or later for Mediaflow.")
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--install", type=Path)
    mode.add_argument("--download-dir", type=Path)
    parser.add_argument("--model", type=Path)
    parser.add_argument("--mirror", type=Path)
    args = parser.parse_args()
    if args.download_dir:
        model = asset()
        print("Verified", provision(model, args.download_dir / model["filename"], args.model))
    else:
        install(args.install.resolve(), args.model, args.mirror)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"Harrier: {error}", file=sys.stderr)
        sys.exit(1)
