"""Run pinned Harrier on generated text. Only generated documents are passed to either executable."""
import argparse
import hashlib
import json
from pathlib import Path
import math
import resource
import struct
import subprocess
import tempfile
import time

DOCUMENTS = [
    "Lantern Lake | Main genre: Drama | 2024 | A hopeful village builds a community library.",
    "Storm Run | Main genre: Adventure | 2020 | Two travelers retrace a mountain route.",
    "Вечер дома | Main genre: Comedy | 2019 | Уютная история о друзьях в деревне.",
    "La ruta corta | Main genre: Thriller | 2022 | Una travesía de suspense.",
] * 6


def verified_digest(model):
    catalog = Path(__file__).resolve().parents[1] / "Mediaflow/Models/catalog.json"
    harrier = next(row for row in json.loads(catalog.read_text()) if row["id"] == "harrier")
    if model.stat().st_size != harrier["bytes"]:
        raise ValueError("Select the pinned Harrier catalog model")
    with model.open("rb") as stream:
        digest = hashlib.sha256()
        while block := stream.read(1024 * 1024):
            digest.update(block)
    if digest.hexdigest() != harrier["sha256"]:
        raise ValueError("Harrier SHA mismatch")
    return digest.hexdigest()


def benchmark(worker, model, reference=None):
    verified_digest(model)
    with tempfile.TemporaryDirectory() as path:
        raw = Path(path) / "vectors"
        elapsed_start = time.monotonic()
        usage_start = resource.getrusage(resource.RUSAGE_CHILDREN)
        with raw.open("wb") as target:
            subprocess.run([worker, model], input=("\n".join(DOCUMENTS) + "\n").encode(), stdout=target,
                           check=True, timeout=180)
        used = resource.getrusage(resource.RUSAGE_CHILDREN)
        elapsed = time.monotonic() - elapsed_start
        vectors = raw.read_bytes()
        assert len(vectors) == len(DOCUMENTS) * 640 * 4
        print(f"documents={len(DOCUMENTS)} seconds={elapsed:.3f} userCPU={used.ru_utime-usage_start.ru_utime:.3f} "
              f"systemCPU={used.ru_stime-usage_start.ru_stime:.3f} maxRSS_native_units={used.ru_maxrss}")
        if reference:
            other = reference.read_bytes()
            assert len(other) == len(vectors)
            def read(data):
                return list(struct.iter_unpack("<640f", data))
            scores = [sum(a*b for a, b in zip(x,y)) / math.sqrt(sum(a*a for a in x) * sum(b*b for b in y))
                      for x,y in zip(read(vectors),read(other))]
            print(f"minimum cosine vs client={min(scores):.9f}")
            assert min(scores) > .999


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--worker", type=Path, required=True)
    parser.add_argument("--model", type=Path, required=True)
    parser.add_argument("--reference", type=Path, help="F32LE output for the same documents from the Apple client indexer")
    args = parser.parse_args()
    benchmark(args.worker, args.model, args.reference)
