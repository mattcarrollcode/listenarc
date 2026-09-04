"""Behavior-neutral helpers for inspecting and writing research artifacts.

Hash encodings are part of the scientific record.  Generic file hashing and
the historical V3 tree encoding live here, but callers must opt into a named
tree algorithm rather than relying on an unversioned default.
"""

from __future__ import annotations

import hashlib
import json
import os
import uuid
from pathlib import Path
from typing import Any


def read_json(path: str | os.PathLike[str]) -> Any:
    """Read one UTF-8 JSON artifact."""

    return json.loads(Path(path).read_text(encoding="utf-8"))


def file_sha256(path: str | os.PathLike[str]) -> str:
    digest = hashlib.sha256()
    with Path(path).open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def directory_size(path: str | os.PathLike[str]) -> int:
    """Return bytes occupied by a file or all regular files below a directory."""

    value = Path(path)
    if value.is_file():
        return value.stat().st_size
    if not value.exists():
        return 0
    return sum(item.stat().st_size for item in value.rglob("*") if item.is_file())


def tree_sha256_v3(path: str | os.PathLike[str]) -> str:
    """Return the historical V3 release-tree digest without changing its encoding."""

    value = Path(path)
    if value.is_file():
        return file_sha256(value)
    digest = hashlib.sha256()
    for item in sorted(
        (child for child in value.rglob("*") if child.is_file()),
        key=lambda child: str(child.relative_to(value)),
    ):
        digest.update(str(item.relative_to(value)).encode("utf-8"))
        digest.update(b"\0")
        digest.update(file_sha256(item).encode("ascii"))
        digest.update(b"\n")
    return digest.hexdigest()


def _temporary_sibling(path: Path) -> Path:
    return path.with_name(f".{path.name}.{uuid.uuid4().hex}.part")


def atomic_write_bytes(
    path: str | os.PathLike[str],
    data: bytes,
    *,
    overwrite: bool = True,
) -> Path:
    """Stage complete bytes beside ``path`` and publish them atomically.

    ``overwrite=False`` uses a hard-link publish so concurrent one-shot writers
    cannot replace each other.  Both modes leave an existing destination
    untouched when staging or publication fails.
    """

    destination = Path(path)
    destination.parent.mkdir(parents=True, exist_ok=True)
    temporary = _temporary_sibling(destination)
    descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o666)
    try:
        with os.fdopen(descriptor, "wb") as handle:
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        if overwrite:
            os.replace(temporary, destination)
        else:
            os.link(temporary, destination)
            temporary.unlink()
    except Exception:
        try:
            temporary.unlink()
        except FileNotFoundError:
            pass
        raise
    return destination


def atomic_write_text(
    path: str | os.PathLike[str],
    text: str,
    *,
    encoding: str = "utf-8",
    overwrite: bool = True,
) -> Path:
    return atomic_write_bytes(path, text.encode(encoding), overwrite=overwrite)


def atomic_write_json(
    path: str | os.PathLike[str],
    payload: Any,
    *,
    ensure_ascii: bool = True,
    indent: int | None = 2,
    sort_keys: bool = True,
    default: Any = None,
    overwrite: bool = True,
) -> Path:
    encoded = json.dumps(
        payload,
        ensure_ascii=ensure_ascii,
        indent=indent,
        sort_keys=sort_keys,
        default=default,
    ) + "\n"
    return atomic_write_text(path, encoded, overwrite=overwrite)
