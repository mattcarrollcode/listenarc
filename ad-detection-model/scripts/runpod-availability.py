#!/usr/bin/env python3
"""Rank S3-capable Runpod data centers by how often a usable GPU is in stock.

Availability changes second to second, so this samples Runpod's GraphQL
availability every ``--interval`` seconds for ``--minutes`` and reports, per
data center, how often at least one allowed GPU type (A40, RTX 6000 Ada, L40,
A100) had Secure Cloud stock. Read-only; creates nothing and spends nothing.

    python3 scripts/runpod-availability.py --minutes 60

The API key comes from RUNPOD_API_KEY or .secrets/runpod-api-key.txt (git-ignored).
"""

from __future__ import annotations

import argparse
from collections import defaultdict
import json
import os
from pathlib import Path
import time
import urllib.request

# Data centers whose network volumes support the S3-compatible API
# (docs.runpod.io/storage/s3-api, September 2026).
S3_DATA_CENTERS = ("EU-CZ-1", "EU-RO-1", "EUR-IS-1", "EUR-NO-1", "US-CA-2", "US-GA-2", "US-IL-1",
                   "US-KS-2", "US-MD-1", "US-MO-1", "US-MO-2", "US-NC-1", "US-NC-2", "US-NE-1", "US-WA-1")
# Preference order from docs/plans/archive/AD-DETECTION-MODERNBERT-POD-3-TRAIN.md §1.
ALLOWED = ("A40", "RTX 6000 Ada", "L40", "A100")
QUERY = """query Availability($input: GpuAvailabilityInput) {
  dataCenters { id name storageSupport
    gpuAvailability(input: $input) { gpuTypeId displayName stockStatus } } }"""
SCORE = {"High": 3, "Medium": 2, "Low": 1}


def api_key() -> str:
    key = os.environ.get("RUNPOD_API_KEY")
    if not key:
        path = Path(__file__).resolve().parents[2] / ".secrets" / "runpod-api-key.txt"
        key = path.read_text().strip() if path.is_file() else ""
    if not key:
        raise SystemExit("Set RUNPOD_API_KEY or create .secrets/runpod-api-key.txt")
    return key


def allowed_type(name: str) -> str | None:
    """Match display names like 'A40', 'RTX 6000 Ada', 'L40', 'A100 SXM' (not L40S, MIG)."""
    if "MIG" in name or "L40S" in name:
        return None
    return next((token for token in ALLOWED if token in name), None)


def sample(key: str) -> dict[str, dict[str, str]]:
    body = json.dumps({"query": QUERY, "variables": {"input": {
        "gpuCount": 1, "minDisk": 30, "minMemoryInGb": 32, "minVcpuCount": 8, "secureCloud": True}}})
    request = urllib.request.Request("https://api.runpod.io/graphql", data=body.encode(),
                                     headers={"Content-Type": "application/json", "User-Agent": "listenarc-availability/1",
                                              "Authorization": f"Bearer {key}"})
    with urllib.request.urlopen(request, timeout=30) as response:
        payload = json.load(response)
    if payload.get("errors"):
        raise RuntimeError(payload["errors"])
    result = {}
    for center in payload["data"]["dataCenters"]:
        if center["id"] not in S3_DATA_CENTERS:
            continue
        stock = {}
        for gpu in center.get("gpuAvailability") or []:
            kind = allowed_type(gpu.get("displayName") or gpu.get("gpuTypeId") or "")
            status = gpu.get("stockStatus")
            if kind and status in SCORE and SCORE[status] > SCORE.get(stock.get(kind), 0):
                stock[kind] = status
        result[center["id"]] = stock
    return result


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--minutes", type=float, default=60)
    parser.add_argument("--interval", type=float, default=60)
    parser.add_argument("--log", type=Path, help="append each raw sample as a JSON line")
    args = parser.parse_args()
    key = api_key()
    samples = 0
    any_stock = defaultdict(int)
    a40 = defaultdict(int)
    by_type = defaultdict(lambda: defaultdict(int))
    deadline = time.monotonic() + args.minutes * 60
    while True:
        try:
            current = sample(key)
        except Exception as error:  # transient API/network failure: skip this sample
            print(f"sample failed: {type(error).__name__}: {error}", flush=True)
        else:
            samples += 1
            for center in S3_DATA_CENTERS:
                stock = current.get(center, {})
                any_stock[center] += bool(stock)
                a40[center] += "A40" in stock
                for kind in stock:
                    by_type[center][kind] += 1
            if args.log:
                with args.log.open("a") as handle:
                    handle.write(json.dumps({"time": time.time(), "stock": current}) + "\n")
            print(f"sample {samples}: " + ", ".join(f"{c}={'/'.join(sorted(s)) or '-'}"
                                                   for c, s in sorted(current.items()) if s), flush=True)
        if time.monotonic() + args.interval > deadline:
            break
        time.sleep(args.interval)
    if not samples:
        raise SystemExit("no successful samples")
    print(f"\n{samples} samples. Share of samples with stock (Secure Cloud, 1 GPU):")
    print(f"{'data center':12} {'any allowed':>11} {'A40':>6}  per type")
    for center in sorted(S3_DATA_CENTERS, key=lambda c: (-any_stock[c], -a40[c], c)):
        types = ", ".join(f"{kind} {count / samples:.0%}" for kind, count in
                          sorted(by_type[center].items(), key=lambda item: ALLOWED.index(item[0])))
        print(f"{center:12} {any_stock[center] / samples:>11.0%} {a40[center] / samples:>6.0%}  {types or '-'}")


if __name__ == "__main__":
    main()
