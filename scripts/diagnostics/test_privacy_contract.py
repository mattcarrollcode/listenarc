"""Source-level regression checks for the app-owned telemetry boundary."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "app/ListenArc"


class PrivacyContractTests(unittest.TestCase):
    def test_recorder_has_no_network_or_automatic_sharing_transport(self):
        for path in (APP / "Sources/Diagnostics").glob("*.swift"):
            source = path.read_text()
            for forbidden in ("URLSession(", "URLSession.shared", "NWConnection(", "CloudKit", "CKContainer(", "UIActivityViewController("):
                self.assertNotIn(forbidden, source, str(path))

    def test_no_app_owned_console_bypass(self):
        for path in APP.rglob("*.swift"):
            source = path.read_text()
            self.assertIsNone(re.search(r"\b(?:NSLog|print)\s*\(", source), str(path))
            self.assertIsNone(re.search(r"\b(?:logger|log)\.(?:info|error|debug)\s*\(", source), str(path))

    def test_offline_reader_has_no_network_dependency(self):
        source = (Path(__file__).with_name("read_logs.py")).read_text()
        for forbidden in ("import requests", "import socket", "import urllib", "extractall("):
            self.assertNotIn(forbidden, source)


if __name__ == "__main__": unittest.main()
