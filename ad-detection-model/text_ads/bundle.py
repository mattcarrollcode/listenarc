"""Source bundle for the Runpod volume: a ``git archive`` plus a hash receipt.

Standard library only, so the Pod can verify the bundle before installing
anything. The Pod never receives ``.git`` or GitHub credentials.

    python -m text_ads.bundle create --commit <sha> --out <dir>      # laptop
    python -m text_ads.bundle verify --receipt <dir>/SOURCE-RECEIPT.json \
        --root /workspace/listenarc [--archive <dir>/source.tar.gz]  # Pod
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import subprocess
import tarfile

REPOSITORY = Path(__file__).resolve().parents[2]
SUBTREE = "ad-detection-model"
RECEIPT_NAME = "SOURCE-RECEIPT.json"


def _sha256_stream(stream) -> str:
    digest = hashlib.sha256()
    for block in iter(lambda: stream.read(1024 * 1024), b""):
        digest.update(block)
    return digest.hexdigest()


def _sha256(path: Path) -> str:
    with path.open("rb") as handle:
        return _sha256_stream(handle)


def create(commit: str, out: Path) -> dict:
    resolved = subprocess.run(["git", "rev-parse", "--verify", f"{commit}^{{commit}}"], cwd=REPOSITORY,
                              text=True, capture_output=True, check=True).stdout.strip()
    out = Path(out).resolve()  # git runs from the repository root
    out.mkdir(parents=True, exist_ok=True)
    archive = out / "source.tar.gz"
    if archive.exists():
        raise FileExistsError(archive)
    subprocess.run(["git", "archive", "--format=tar.gz", "-o", str(archive), resolved, SUBTREE],
                   cwd=REPOSITORY, check=True)
    files = {}
    with tarfile.open(archive, "r:gz") as source:
        for member in source:
            if member.isfile():
                with source.extractfile(member) as reader:
                    files[member.name] = _sha256_stream(reader)
            elif not member.isdir():
                raise ValueError(f"unexpected non-regular archive member: {member.name}")
    receipt = {"kind": "listenarc-source-bundle-v1", "commit": resolved,
               "archive": archive.name, "archive_sha256": _sha256(archive),
               "subtree": SUBTREE, "files": files}
    (out / RECEIPT_NAME).write_text(json.dumps(receipt, indent=2, sort_keys=True) + "\n")
    return receipt


def verify(receipt_path: Path, root: Path, archive: Path | None = None) -> dict:
    receipt = json.loads(Path(receipt_path).read_text())
    if receipt.get("kind") != "listenarc-source-bundle-v1" or len(receipt.get("commit", "")) != 40:
        raise ValueError("not a source bundle receipt")
    if archive is not None and _sha256(Path(archive)) != receipt["archive_sha256"]:
        raise ValueError("source archive hash mismatch")
    root = Path(root).resolve()
    for name, expected in receipt["files"].items():
        relative = PurePosixPath(name)
        if relative.is_absolute() or ".." in relative.parts:
            raise ValueError(f"unsafe receipt path: {name}")
        path = root.joinpath(*relative.parts)
        if (not path.resolve().is_relative_to(root)
                or any(parent.is_symlink() for parent in (path, *path.parents) if parent != root and root in parent.parents)
                or not path.is_file() or _sha256(path) != expected):
            raise ValueError(f"source file missing or changed: {name}")
    return receipt


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    make = commands.add_parser("create")
    make.add_argument("--commit", required=True)
    make.add_argument("--out", type=Path, required=True)
    check = commands.add_parser("verify")
    check.add_argument("--receipt", type=Path, required=True)
    check.add_argument("--root", type=Path, required=True)
    check.add_argument("--archive", type=Path)
    args = parser.parse_args()
    if args.command == "create":
        receipt = create(args.commit, args.out)
        print(f"{args.out / 'source.tar.gz'}  commit {receipt['commit']}  "
              f"sha256 {receipt['archive_sha256']}  files {len(receipt['files'])}")
    else:
        receipt = verify(args.receipt, args.root, args.archive)
        print(f"Verified {len(receipt['files'])} files at commit {receipt['commit']}")


if __name__ == "__main__":
    main()
