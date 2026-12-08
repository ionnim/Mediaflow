"""Both catalogs must describe the same immutable bytes before the client may use a mirror."""
import json
from pathlib import Path
import re
import unittest


class CatalogContract(unittest.TestCase):
    def test_allowed_files_match_the_apple_client(self):
        server = Path(__file__).resolve().parents[1]
        swift = (server.parent / "Packages/MediaflowAI/Sources/MediaflowAI/AssistantModel.swift").read_text()
        assets = json.loads((server / "Mediaflow/Models/catalog.json").read_text())
        ids = {entry["id"] for entry in assets}
        with_notices = {"qwen", "bonsai", "harrier"}
        self.assertEqual(len(ids), len(assets))
        self.assertTrue(with_notices | {"ministral"} <= ids)
        for entry in assets:
            with self.subTest(model=entry["id"]):
                # Each catalog entry is a Swift switch case. Backend expressions may contain parentheses.
                body = swift.split("case ." + entry["id"] + ":", 1)[1]
                description = re.split(r"\n        (?:case |})", body, maxsplit=1)[0]
                for name in ("name", "format", "repository", "filename", "sha256"):
                    self.assertIn(f'{name}: "{entry[name]}"', description)
                self.assertIn(f'revision: "{entry["version"]}"', description)
                self.assertEqual(entry["bytes"], int(re.search(r"bytes: ([0-9_]+)", description)[1].replace("_", "")))
                self.assertRegex(entry["version"], r"^[0-9a-f]{40}$")
                self.assertRegex(entry["sha256"], r"^[0-9a-f]{64}$")
                self.assertTrue((server / "Mediaflow/Models" / (entry["license"] + ".txt")).is_file())
                if entry["id"] in with_notices:
                    notice = server / "Mediaflow/Models" / (entry["id"] + ".notice.txt")
                    self.assertTrue(notice.read_text().strip())


if __name__ == "__main__":
    unittest.main()
