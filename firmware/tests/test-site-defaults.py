"""Exercise unconfigured and invalid site inputs without network access."""
import re
import runpy
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

REPO = Path(__file__).resolve().parents[2]
ROOT = REPO / "firmware/etc/f50pro-local"
BIN = ROOT / "files/opt/mu300/bin"

# Site-specific deny lists stay outside the export. Apply structural
# checks to every source file including this test itself.
PRIVATE_PATTERN = re.compile(
    r"(?:[0-9a-f]{2}[:-]){5}[0-9a-f]{2}|"
    r"/(?:Users|home)/[\w.-]+/|\b[\w-]+\.(?:home\.arpa|ts\.net)\b|"
    r"\b(?:192\.168|10\.\d{1,3}|172\.(?:1[6-9]|2\d|3[01]))\.\d{1,3}\.\d{1,3}(?![\d/])|"
    r"-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY|\b[\w.-]+@[\w.-]+\.(?:com|net|org)\b",
    re.IGNORECASE,
)


class SiteTests(unittest.TestCase):
    def test_no_target(self):
        with patch.object(Path, "read_text", side_effect=FileNotFoundError), patch("subprocess.run") as proc:
            check = runpy.run_path(str(BIN / "f50pro-homecheck"))
            report = check["report"]()
            self.assertEqual(report["reason"], "unconfigured")
            self.assertEqual(report["services"]["reason"], "skipped")
            proc.assert_not_called()

    def test_bad_camera_account(self):
        probe = runpy.run_path(str(BIN / "f50pro-camera"))["probe"]
        with tempfile.TemporaryDirectory() as tmp, patch("subprocess.Popen") as proc:
            base = Path(tmp)
            (base / "host").write_text("192.0.2.10")
            (base / "user").write_text("-invalid")
            with patch.dict(probe.__globals__, BASE=base):
                self.assertFalse(probe("first")["ok"])
                self.assertFalse(probe("unknown")["ok"])
            proc.assert_not_called()

    def test_empty_seed(self):
        seed = (ROOT / "apply-companion.sh").read_text()
        self.assertIn('if [ ! -e /etc/f50app/devices.json ]; then', seed)
        self.assertIn("printf '{}\\n' > /etc/f50app/devices.json", seed)

    def test_fixture_policy(self):
        self.assertRegex(':'.join(['aa'] * 6), PRIVATE_PATTERN)
        self.assertRegex(str(Path('/') / 'home' / 'test' / 'fixture'), PRIVATE_PATTERN)
        self.assertRegex('test.' + 'home.' + 'arpa', PRIVATE_PATTERN)
        self.assertNotRegex('web.example.test', PRIVATE_PATTERN)

    def test_no_private_identifiers(self):
        hits = []
        for p in REPO.rglob("*"):
            if ".git" in p.parts or not p.is_file():
                continue
            try:
                text = p.read_text(encoding="utf-8")
            except (UnicodeDecodeError, OSError):
                continue
            # This single negative DNS fixture intentionally returns a private IP.
            if p == REPO / "firmware/tests/test-dns.sh":
                text = text.replace("private) echo 'Name: test';echo 'Address: 192."
                                    "168.0.9';;", "", 1)
            m = PRIVATE_PATTERN.search(text)
            if m:
                hits.append(str(p.relative_to(REPO)))
        self.assertEqual(hits, [], f"private identifiers found: {hits}")


if __name__ == "__main__":
    unittest.main()
