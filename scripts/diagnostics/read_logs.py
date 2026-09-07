#!/usr/bin/env python3
"""Read explicitly exported ListenArc diagnostics offline. Never extracts files."""
from __future__ import annotations

import argparse
from datetime import datetime
from collections import Counter, defaultdict
import hashlib
import json
import math
from pathlib import PurePosixPath
import stat
import sys
import zipfile
import io
from pathlib import Path

MAX_ARCHIVE = 32 * 1024 * 1024
MAX_MEMBER = 3 * 1024 * 1024
MAX_RECORD = 300 * 1024


class InvalidArchive(ValueError):
    pass


def decode(data: bytes):
    if len(data) > MAX_MEMBER:
        raise InvalidArchive("JSON size limit exceeded")
    try:
        value = json.loads(data, parse_constant=lambda x: (_ for _ in ()).throw(ValueError(x)))
    except (ValueError, RecursionError, UnicodeError) as exc:
        raise InvalidArchive(f"Invalid JSON: {exc}") from exc

    def check(item, depth=0):
        if depth > 24:
            raise InvalidArchive("JSON nesting limit exceeded")
        if isinstance(item, dict):
            for child in item.values():
                check(child, depth + 1)
        elif isinstance(item, list):
            for child in item:
                check(child, depth + 1)
    check(value)
    return value


def load(path):
    if isinstance(path, (str, Path)) and Path(path).is_dir():
        # Same decoder and inventory validation as ZIP; never extract or follow
        # symlinks. Bound the directory before allocating its in-memory archive.
        root = Path(path)
        if root.is_symlink():
            raise InvalidArchive("Symlink directory")
        files, total = [], 0
        for index, member in enumerate(root.rglob("*")):
            if index >= 2048:
                raise InvalidArchive("Directory entry limit exceeded")
            if member.is_symlink():
                raise InvalidArchive("Symlink member")
            if member.is_file():
                size = member.stat().st_size
                total += size
                files.append(member)
                if size > MAX_MEMBER or total > MAX_ARCHIVE or len(files) > 2048:
                    raise InvalidArchive("Directory size/entry limit exceeded")
        buffer = io.BytesIO()
        with zipfile.ZipFile(buffer, "w") as archive:
            for member in files:
                archive.writestr(member.relative_to(root).as_posix(), member.read_bytes())
        buffer.seek(0)
        return load(buffer)
    warnings, events, training = [], [], []
    payloads = {}
    with zipfile.ZipFile(path) as archive:
        infos = archive.infolist()
        if len(infos) > 2048 or sum(i.file_size for i in infos) > MAX_ARCHIVE:
            raise InvalidArchive("Archive size/entry limit exceeded")
        names = set()
        for info in infos:
            name = PurePosixPath(info.filename)
            if (info.filename in names or name.is_absolute() or ".." in name.parts
                    or "\\" in info.filename or ":" in info.filename
                    or stat.S_ISLNK(info.external_attr >> 16)
                    or info.file_size > MAX_MEMBER or info.flag_bits & 1):
                raise InvalidArchive(f"Unsafe archive entry: {info.filename!r}")
            names.add(info.filename)
        if "manifest.json" not in names:
            raise InvalidArchive("Missing manifest")
        manifest = decode(archive.read("manifest.json"))
        if not isinstance(manifest, dict) or not isinstance(manifest.get("files"), dict):
            raise InvalidArchive("Invalid manifest")
        if manifest.get("schema") != 1:
            warnings.append("Unknown manifest schema; results are diagnostic only")
        if names - {"manifest.json"} != set(manifest["files"]):
            raise InvalidArchive("Manifest inventory mismatch")
        for name, expected in manifest["files"].items():
            data = archive.read(name)
            if hashlib.sha256(data).hexdigest() != expected:
                raise InvalidArchive(f"Hash mismatch: {name}")
            if name.startswith("events/") and name.endswith(".jsonl"):
                for index, line in enumerate(data.splitlines(), 1):
                    if len(line) > 16384:
                        raise InvalidArchive("Oversized event")
                    try:
                        event = decode(line)
                    except InvalidArchive:
                        warnings.append(f"Invalid record {name}:{index}")
                        continue
                    if not isinstance(event, dict) or not isinstance(event.get("event"), str):
                        warnings.append(f"Unknown event shape {name}:{index}")
                        continue
                    if event.get("schema") != 1:
                        warnings.append(f"Unknown event schema {name}:{index}")
                    events.append(event)
            elif name.startswith("training/context/"):
                if len(data) > MAX_RECORD:
                    raise InvalidArchive("Oversized training context")
                record = decode(data)
                if not isinstance(record, dict):
                    raise InvalidArchive("Invalid training record")
                training.append(record)
            elif name.startswith("training/payload/"):
                payloads[PurePosixPath(name).name] = decode(data)
        if manifest.get("eventCount") != len(events):
            warnings.append("Event count differs from manifest")
        if manifest.get("trainingCount") != len(training):
            warnings.append("Training count differs from manifest")
    for record in training:
        if reference := record.get("contextReference"):
            payload = payloads.get(reference)
            if isinstance(payload, dict):
                record["transcript"] = payload.get("transcript", [])
                record["predictions"] = payload.get("predictions", [])
            else:
                record["contextMissing"] = True
                warnings.append(f"Missing training context for {record.get('id')}")
    events.sort(key=lambda e: (str(e.get("timestamp", "")), str(e.get("launch", "")), e.get("sequence", 0)))
    return manifest, events, training, warnings


def effective_labels(records):
    """Conservative projection: ambiguous/missing/reverted evidence is quarantined."""
    grouped = defaultdict(list)
    quarantine, labels, seen = [], [], set()
    identifiers = Counter(row.get("id") for row in records if isinstance(row.get("id"), str))
    for row in records:
        identifier = row.get("id")
        if not isinstance(identifier, str) or identifiers[identifier] > 1:
            quarantine.append({"id": identifier, "reason": "duplicate_or_missing_id"})
            continue
        seen.add(identifier)
        try:
            start, end, duration = (row[k] for k in ("start", "end", "duration"))
            valid = all(isinstance(x, (int, float)) and not isinstance(x, bool) and math.isfinite(x)
                        for x in (start, end, duration)) and 0 <= start <= end <= duration
        except KeyError:
            valid = False
        if not valid or not row.get("subject") or not row.get("episode"):
            quarantine.append({"id": identifier, "reason": "invalid_span_or_identity"})
            continue
        grouped[(row["episode"], row["subject"])].append(row)
    for _, values in grouped.items():
        values.sort(key=lambda r: (r.get("timestamp", ""), r.get("sequence", 0)))
        latest = values[-1]
        if len(values) > 1 and (values[-1].get("timestamp"), values[-1].get("sequence", 0)) == (values[-2].get("timestamp"), values[-2].get("sequence", 0)):
            quarantine.append({"id": latest["id"], "reason": "ambiguous_order"})
        elif latest.get("action") in ("revert", "delete", "undo"):
            continue
        elif (latest.get("schema") != 1 or latest.get("action") == "legacy_snapshot"
              or latest.get("review") not in ("missed_ad", "not_an_ad", "adjusted", "confirmed")
              or latest.get("contextMissing", True) or latest.get("truncated", True)
              or latest.get("contextMissingReason") == "timebase_unverified"
              or not latest.get("transcriptRevision") or not latest.get("transcript")):
            quarantine.append({"id": latest["id"], "reason": "unreviewed_or_incomplete_context"})
        else:
            context_valid = True
            for span in latest.get("transcript", []) + latest.get("predictions", []):
                if not isinstance(span, dict):
                    context_valid = False
                    break
                a, b = span.get("start"), span.get("end")
                if not all(isinstance(x, (int, float)) and math.isfinite(x) for x in (a, b)) or not 0 <= a <= b:
                    context_valid = False
                    break
            if not context_valid:
                quarantine.append({"id": latest["id"], "reason": "invalid_context_span"})
                continue
            labels.append(latest)
    return {"scope": "captured_history_only_not_current_library_truth", "labels": labels, "quarantine": quarantine}


def summary(manifest, events, warnings):
    failures = [e for e in events if e.get("outcome") in ("failed", "refused", "canceled")]
    opened = {}
    for event in events:
        key = (event.get("launch"), event.get("operation"), event.get("event"))
        # Nested milestones inherit a parent's operation but do not own its
        # lifetime. Only documented spans are candidates for missing ends.
        name = event.get("event", "")
        span = name.startswith("stage.") or name in ("speech.session", "feed.fetch_operation", "discovery.operation") or name[:1].isupper()
        if event.get("operation") and span:
            if event.get("outcome") == "started": opened[key] = event
            elif event.get("outcome") in ("ended", "succeeded", "failed", "canceled"): opened.pop(key, None)
    submitted, launches = {}, []
    for event in events:
        fields = event.get("fields") or {}
        identifier = fields.get("identifier")
        if event["event"] == "scheduler.submit" and event.get("outcome") == "succeeded":
            submitted[identifier] = event
        if event["event"] == "scheduler.launch":
            request = submitted.pop(identifier, None)
            delay = None
            if request:
                try:
                    delay = (datetime.fromisoformat(event["timestamp"].replace("Z", "+00:00"))
                             - datetime.fromisoformat(request["timestamp"].replace("Z", "+00:00"))).total_seconds()
                except (KeyError, TypeError, ValueError): pass
            launches.append({"identifier": identifier, "seconds_since_last_observed_acceptance": delay,
                             "correlation": "identifier_and_order_inference" if request else "submission_not_observed"})
    incidents, regressions = {}, []
    offsets = {}
    for event in events:
        fields = event.get("fields") or {}
        key = (event.get("launch"), event.get("episode"), event.get("operation"))
        if event.get("event") == "speech.audio_open":
            try: offsets[key] = float(fields.get("resume_seconds", 0))
            except (ValueError, TypeError): pass
        if event.get("event") == "speech.progress" and key in offsets:
            try:
                if float(fields.get("audio_seconds", 0)) + 0.1 < offsets[key]:
                    regressions.append({"event_id": event.get("id"), "episode": event.get("episode"), "resume_seconds": offsets[key], "reported_seconds": fields.get("audio_seconds")})
            except (ValueError, TypeError): pass
        error = event.get("error")
        if error:
            failure_key = fields.get("failure_id") or (*key, json.dumps(error, sort_keys=True))
            incidents.setdefault(failure_key, event)
    gpu = [e for e in incidents.values() if "BackgroundExecutionNotPermitted" in json.dumps(e.get("error", {}))]
    return {"events": len(events), "event_types": dict(Counter(e["event"] for e in events)),
            "unique_error_incidents": list(incidents.values()), "gpu_denials": gpu,
            "resume_time_regressions": regressions,
            "failures": failures, "open_operations_not_proven_crashes": list(opened.values()),
            "scheduler_launches": launches, "accepted_without_observed_launch": list(submitted.values()),
            "dropped": manifest.get("dropped"), "limitations": manifest.get("limitations", []),
            "warnings": warnings}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive")
    parser.add_argument("command", choices=("validate", "summary", "timeline", "labels"))
    parser.add_argument("--episode")
    parser.add_argument("--operation")
    args = parser.parse_args(argv)
    try:
        manifest, events, training, warnings = load(args.archive)
        if args.command == "validate":
            output = {"valid": True, "events": len(events), "training": len(training), "warnings": warnings}
        elif args.command == "labels": output = effective_labels(training)
        elif args.command == "timeline":
            output = [e for e in events if (not args.episode or e.get("episode") == args.episode)
                      and (not args.operation or e.get("operation") == args.operation)]
        else: output = summary(manifest, events, warnings)
        print(json.dumps(output, indent=2, ensure_ascii=True))
        return 0
    except (OSError, ValueError, KeyError, TypeError, zipfile.BadZipFile, RuntimeError) as exc:
        print(f"Invalid diagnostic archive: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
