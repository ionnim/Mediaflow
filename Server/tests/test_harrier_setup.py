"""Exercise the Windows package preparation logic with small, offline fixtures."""
import hashlib
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import prepare_harrier as setup


class HarrierSetup(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.data = b"fixture"
        self.model = {"bytes": len(self.data), "sha256": hashlib.sha256(self.data).hexdigest()}
        self.source = self.root / "source"
        self.source.write_bytes(self.data)
        self.target = self.root / "installed.gguf"

    def test_bad_offline_copy_never_published(self):
        self.target.write_bytes(b"old")
        for data in (b"partial file", b"bad", b"corrupt"):
            self.source.write_bytes(data)
            with self.assertRaises(ValueError):
                setup.provision(self.model, self.target, self.source)
            self.assertEqual(self.target.read_bytes(), b"old")
            self.assertEqual(len(list(self.root.iterdir())), 2)

    def test_reuses_installed_file_or_mirror_without_download(self):
        self.assertEqual(setup.provision(self.model, self.target, mirror=self.source), self.source)
        self.assertFalse(self.target.exists())
        self.assertEqual(setup.provision(self.model, self.target, self.source), self.target)
        self.source.unlink()
        self.assertEqual(setup.provision(self.model, self.target), self.target)

    def test_rejects_runtime_additions_and_tampering(self):
        runtime = self.root / "bin"
        runtime.mkdir()
        worker = runtime / setup.EXE
        worker.write_bytes(self.data)
        manifest = {setup.EXE: self.model["sha256"]}
        setup.check_runtime(runtime, manifest)
        worker.write_bytes(b"changed")
        with self.assertRaises(ValueError):
            setup.check_runtime(runtime, manifest)
        worker.write_bytes(self.data)
        (runtime / "other.dll").touch()
        with self.assertRaises(ValueError):
            setup.check_runtime(runtime, manifest)

    @patch.object(subprocess, "run")
    def test_probe_checks_both_modes_length_exit_status_and_norm(self, run):
        frame = struct.pack("<f", 1) + bytes(639 * 4)
        for data, code in ((frame[:100], 0), (frame, 1), (bytes(2560), 0), (frame + b"\r", 0)):
            run.return_value = subprocess.CompletedProcess([], code, stdout=data)
            with self.assertRaises(ValueError):
                setup.probe(self.source, self.target)
        run.reset_mock()
        run.return_value = subprocess.CompletedProcess([], 0, stdout=frame)
        setup.probe(self.source, self.target)
        self.assertEqual(run.call_count, 2)
        self.assertEqual(run.call_args.args[0][-1], "--query")
