"""Thin import of the frozen lexical-v3 single source of truth."""

from __future__ import annotations

import importlib.util
from pathlib import Path

_SOURCE = Path(__file__).resolve().parents[2] / "scripts" / "lexical_detector.py"
_SPEC = importlib.util.spec_from_file_location("dop_lexical_v3", _SOURCE)
if _SPEC is None or _SPEC.loader is None:
    raise ImportError(f"cannot load lexical-v3 from {_SOURCE}")
_MODULE = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(_MODULE)

detect = _MODULE.detect
VERSION = _MODULE.VERSION

__all__ = ["VERSION", "detect"]
