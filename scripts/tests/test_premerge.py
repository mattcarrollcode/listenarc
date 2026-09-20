import importlib.util
from pathlib import Path
from unittest.mock import patch
import subprocess
import tempfile

SPEC = importlib.util.spec_from_file_location("premerge", Path(__file__).resolve().parents[1] / "premerge.py")
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


def test_runtime_inventory_requires_available_iphone():
    assert not MODULE.available_iphone({"devices": {}})
    assert not MODULE.available_iphone({"devices": {"watchOS-27": [{"name": "iPhone", "isAvailable": True}]}})
    assert MODULE.available_iphone({"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-27-0": [{"name": "iPhone 17", "isAvailable": True}]}})


def test_failure_retains_log_and_nonzero_receipt():
    with tempfile.TemporaryDirectory() as directory:
        with patch.object(MODULE.subprocess, "run", return_value=subprocess.CompletedProcess([], 9)):
            result = MODULE.run_check("failure", ["fixture"], Path(directory))
        assert result["status"] == "failed"
        assert result["exit_code"] == 9
        assert Path(result["log"]).exists()
