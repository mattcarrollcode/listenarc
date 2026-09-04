"""Shared path resolution rules for command-line model tooling."""

from __future__ import annotations

import os
from pathlib import Path


def project_root(value: str | os.PathLike[str] = ".") -> Path:
    return Path(value).resolve()


def resolve_path(root: str | os.PathLike[str], value: str | os.PathLike[str]) -> Path:
    path = Path(value)
    return path if path.is_absolute() else (Path(root) / path).resolve()


def display_path(path: str | os.PathLike[str], root: str | os.PathLike[str]) -> str:
    """Use a stable POSIX relative path when possible, otherwise an absolute path."""

    resolved = Path(path).resolve()
    try:
        return resolved.relative_to(Path(root).resolve()).as_posix()
    except ValueError:
        return str(resolved)
