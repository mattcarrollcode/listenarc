#!/usr/bin/env python3
"""Run local pre-merge checks and retain logs and a machine-readable receipt."""
from __future__ import annotations

import argparse
import datetime as dt
import json
from pathlib import Path
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]


def available_iphone(inventory: dict) -> bool:
    return any(device.get("isAvailable") is True and device.get("name", "").startswith("iPhone")
               for runtime, devices in inventory.get("devices", {}).items() if ".iOS-" in runtime
               for device in devices)


def run_check(name: str, command: list[str], output: Path) -> dict:
    log = output / f"{name}.log"
    start = time.monotonic()
    print(f"Running {name}; log: {log}", flush=True)
    try:
        with log.open("w") as handle:
            result = subprocess.run(command, cwd=ROOT, stdout=handle, stderr=subprocess.STDOUT, check=False)
        code = result.returncode
    except OSError as error:
        log.write_text(str(error) + "\n")
        code = 127
    return {"name": name, "status": "passed" if code == 0 else "failed",
            "exit_code": code, "seconds": round(time.monotonic() - start, 2), "log": str(log)}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, help="New or empty directory for this run's receipt and logs")
    parser.add_argument("--without-simulator", action="store_true", help="Explicitly run a partial check; the receipt remains incomplete")
    parser.add_argument("--corpus", action="store_true", help="Include the local corpus audit")
    args = parser.parse_args(argv)
    output = args.output or Path(tempfile.mkdtemp(prefix="listenarc-premerge-"))
    output = output.resolve()
    if output.exists() and any(output.iterdir()):
        parser.error("--output must be empty so previous verification evidence is preserved")
    output.mkdir(parents=True, exist_ok=True)
    identity = subprocess.run([str(ROOT / "scripts/build-number.sh")], cwd=ROOT, capture_output=True, text=True, check=False)
    checks = [run_check("diff", ["git", "diff", "--check"], output)]
    for tier in ["fast", "sdk"] + (["corpus"] if args.corpus else []):
        checks.append(run_check(tier, [str(ROOT / "scripts/verify.sh"), tier], output))
    if args.without_simulator:
        checks.append({"name": "simulator", "status": "skipped", "reason": "Explicit --without-simulator"})
    else:
        try:
            devices = subprocess.run(["xcrun", "simctl", "list", "devices", "available", "-j"],
                                     capture_output=True, text=True, check=True)
            ready = available_iphone(json.loads(devices.stdout))
        except (OSError, ValueError, subprocess.CalledProcessError):
            ready = False
        if ready:
            checks.append(run_check("simulator", [str(ROOT / "scripts/verify.sh"), "simulator"], output))
        else:
            checks.append({"name": "simulator", "status": "blocked",
                           "reason": "Install an iOS simulator runtime and create an iPhone simulator in Xcode"})
    after = subprocess.run([str(ROOT / "scripts/build-number.sh")], cwd=ROOT, capture_output=True, text=True, check=False)
    if identity.returncode or after.returncode or identity.stdout != after.stdout:
        checks.append({"name": "source-stability", "status": "failed",
                       "reason": "Source identity changed during verification or could not be read; rerun on a stable working tree"})
    receipt = {"schema": 1, "finished_at": dt.datetime.now(dt.timezone.utc).isoformat(),
               "source_identity": identity.stdout.strip() if identity.returncode == 0 else None,
               "complete": all(check["status"] == "passed" for check in checks), "checks": checks,
               "device_qualification": "not performed", "signed_or_published": False}
    (output / "receipt.json").write_text(json.dumps(receipt, indent=2) + "\n")
    print(json.dumps(receipt, indent=2))
    return 1 if any(check["status"] in {"failed", "blocked"} for check in checks) or identity.returncode else 0


if __name__ == "__main__":
    raise SystemExit(main())
