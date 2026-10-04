import importlib.util
from pathlib import Path
import sys

import pytest


SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
spec = importlib.util.spec_from_file_location("asc_metadata", SCRIPTS / "asc_metadata.py")
metadata = importlib.util.module_from_spec(spec)
spec.loader.exec_module(metadata)


@pytest.mark.parametrize("missing", ["empty_set", "missing_file", "empty_file"])
def test_screenshot_inputs_are_checked_before_any_remote_mutation(monkeypatch, tmp_path, missing):
    valid = tmp_path / "valid.png"
    valid.write_bytes(b"fixture")
    other = tmp_path / "other.png"
    if missing == "empty_file":
        other.touch()
    files = [] if missing == "empty_set" else [other]
    monkeypatch.setattr(metadata, "SCREENSHOT_SETS", {"PHONE": [valid], "WATCH": files})
    monkeypatch.setattr(metadata.testflight, "request", lambda *a, **k: pytest.fail("unexpected API request"))
    with pytest.raises(ValueError, match="Missing or empty"):
        metadata.screenshots(metadata.Session(apply=True), "localization")


def test_session_uses_the_paginated_resource_reader(monkeypatch):
    monkeypatch.setattr(metadata.testflight, "resource_data", lambda path: [{"id": "last-page"}])
    assert metadata.Session(apply=False).get("apps/a/betaGroups") == [{"id": "last-page"}]
