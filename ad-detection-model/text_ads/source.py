"""Source identity for receipts, with or without a git checkout.

Cloud Pods receive a ``git archive`` plus ``SOURCE-RECEIPT.json`` (see
``bundle.py``) instead of a clone, so they have no ``.git`` directory.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess

PACKAGE = Path(__file__).resolve().parents[1]
RECEIPT_NAME = "SOURCE-RECEIPT.json"


def source_receipt_path() -> Path | None:
    configured = os.environ.get("LISTENARC_SOURCE_RECEIPT")
    candidates = [Path(configured)] if configured else [PACKAGE / RECEIPT_NAME, PACKAGE.parent / RECEIPT_NAME]
    return next((path for path in candidates if path.is_file()), None)


def source_commit() -> str:
    """Commit recorded by the bundle receipt, else the local git HEAD."""
    receipt = source_receipt_path()
    if receipt is not None:
        commit = json.loads(receipt.read_text()).get("commit")
        if not isinstance(commit, str) or len(commit) != 40:
            raise ValueError(f"invalid commit in {receipt}")
        return commit
    return subprocess.run(["git", "rev-parse", "HEAD"], cwd=PACKAGE, text=True,
                          capture_output=True, check=True).stdout.strip()
