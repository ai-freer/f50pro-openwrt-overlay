"""Validate the actual export, without a Git checkout, network or private resources."""
import hashlib
import json
from pathlib import Path
import re
import struct
import unittest
import zlib

ROOT = Path(__file__).resolve().parents[2]
REPORT = json.loads((ROOT / "PROVENANCE.json").read_text(encoding="utf-8"))
FILES = REPORT["files"]
EXPECTED = {
    "LICENSE": "ffcca38841adb694b6f380647e15f17c446a4d1656fed51a1e2041d064c94cc8",
    "NOTICE": "84735b7a0d054b0badb90b388004e93e7bf1b2f0fa395eb8a17fa741aad75e84",
    "LICENSES/MIT-dikeckaan.txt": "27f276ceb52f141a9632e0ca13841f829e2a5342b6e6133dd3833358cda84fd7",
    "LICENSES/MIT-33333s.txt": "6d4e95be929ed48e42560e2e41218b6b663726da84725e43f637043ae70f729d",
    "LICENSES/LicenseRef-MITNC-1.0.txt": "a49286ea9fe886de7681c6a58ea3b84e50855db2addc4020a7fd31a2875eb33c",
}


def sha(path):
    return hashlib.sha256((ROOT / path).read_bytes()).hexdigest()


class Notices(unittest.TestCase):
    def test_terms_and_attribution(self):
        for name, expected in EXPECTED.items():
            self.assertEqual(sha(name), expected, name)
        required = (ROOT / "NOTICE").read_text().splitlines()[0]
        self.assertTrue(required.startswith("Required Notice: Copyright"))
        self.assertIn(required, (ROOT / "THIRD_PARTY_NOTICES.md").read_text().splitlines())
        for name in ("README.md", "THIRD_PARTY_NOTICES.md"):
            text = (ROOT / name).read_text()
            for path in re.findall(r"\]\(([^)]+)\)", text):
                if not path.startswith("https://"):
                    self.assertTrue((ROOT / path).is_file(), path)
        license_text = (ROOT / "LICENSES/LicenseRef-MITNC-1.0.txt").read_bytes()
        frozen = license_text.replace(b"2026 F50 Pro Source contributors", b"2026 The Shop", 1)
        self.assertEqual(hashlib.sha256(frozen).hexdigest(), REPORT["sources"]["mitnc"]["template_sha256"])

    def test_full_tree(self):
        actual = set()
        for p in ROOT.rglob("*"):
            rel = p.relative_to(ROOT)
            if rel.parts[0] == ".git" or "__pycache__" in rel.parts:
                continue
            self.assertFalse(p.is_symlink(), str(rel))
            if p.is_file() and p.name != ".DS_Store":
                actual.add(rel.as_posix())
        self.assertEqual(actual, set(FILES))
        self.assertEqual(len(set(REPORT["sources"])), 4)
        for name, item in FILES.items():
            self.assertTrue(item["scope"], name)
            self.assertLessEqual(set(item["sources"]), set(REPORT["sources"]), name)
            if name != "PROVENANCE.json":
                self.assertEqual(sha(name), item["sha256"], name)

    def test_modified_files(self):
        modified = [v for v in FILES.values() if "image_path" in v]
        self.assertEqual(len(modified), 14)
        for entry in modified:
            self.assertIn("kit", entry["sources"])
            self.assertIn("mitnc", entry["sources"])
            self.assertRegex(entry["base_sha256"], r"^[a-f0-9]{64}$")
            self.assertNotEqual(entry["sha256"], entry["base_sha256"])
            self.assertTrue(entry["changes"])
        prefix = "firmware/etc/f50pro-local/files/"
        self.assertIn("native", FILES[prefix + "usr/sbin/u30pro-usb"]["sources"])
        self.assertIn("framework", FILES[prefix + "usr/share/ucode/mu300/dash.uc"]["sources"])
        self.assertIn("kit", FILES[prefix + "www/luci-static/resources/view/mu300/simple.js"]["sources"])

    def test_icon_assets(self):
        svg = (ROOT / "artwork/signal.svg").read_text()
        self.assertNotRegex(svg.lower(), r"href=|<image|<text|<script|@import|@font")
        for size in (180, 192, 512):
            name = f"firmware/etc/f50pro-local/files/www/luci-static/f50app/icon-{size}.png"
            data = (ROOT / name).read_bytes()
            self.assertEqual(data[:8], b"\x89PNG\r\n\x1a\n")
            self.assertEqual(struct.unpack(">II", data[16:24]), (size, size))
            pos = 8
            while pos < len(data):
                end = pos + 8 + int.from_bytes(data[pos:pos + 4], "big")
                kind = data[pos + 4:pos + 8]
                self.assertIn(kind, {b"IHDR", b"IDAT", b"IEND", b"bKGD"})
                self.assertEqual(zlib.crc32(data[pos + 4:end]), int.from_bytes(data[end:end + 4], "big"))
                pos = end + 4
                if kind == b"IEND":
                    break
            self.assertEqual(kind, b"IEND")
            self.assertEqual(pos, len(data))


if __name__ == "__main__":
    unittest.main()
