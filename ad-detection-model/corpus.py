"""Read-only, standard-library validation of the curated text corpus.

Run ``python corpus.py [--root DATA_DIRECTORY]``. stdout is one JSON object;
exit 0 means intact (possibly with historical provenance warnings), 1 means
corruption or an invalid package. No legacy pipeline imports are required.
File hashes bind bytes; transcript identity binds canonical semantic JSON.
The manifest hashes in the summary should be pinned outside the package:
internal checksums alone cannot detect coordinated replacement of all files.
"""

import argparse
from collections import Counter
import hashlib
import json
import math
from pathlib import Path
import re


def sha256(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def transcript_identity(transcript):
    body = {key: transcript[key] for key in ("episode_id", "audio_sha256", "segments")}
    return hashlib.sha256(json.dumps(
        body, ensure_ascii=False, sort_keys=True, separators=(",", ":"),
        allow_nan=False).encode("utf-8")).hexdigest()


def normalize_show(value):
    return " ".join(re.findall(r"[a-z0-9]+", value.casefold()))


def _object_pairs(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON key: {key}")
        result[key] = value
    return result


def read_json(path):
    def reject(value):
        raise ValueError(f"nonfinite JSON value: {value}")
    return json.loads(Path(path).read_text(encoding="utf-8"),
                      object_pairs_hook=_object_pairs, parse_constant=reject)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def safe_path(base, relative):
    require(not base.is_symlink(), "symlink package root")
    require(isinstance(relative, str) and bool(relative), "invalid file path")
    path = Path(relative)
    require(not path.is_absolute() and ".." not in path.parts, "unsafe file path")
    current = base
    for part in path.parts:
        current = current / part
        require(not current.is_symlink(), "symlink in file path")
    require(current.resolve().is_relative_to(base.resolve()), "file escapes package")
    require(current.is_file(), f"missing file: {relative}")
    return current


def interval(start, end, duration):
    require(all(isinstance(v, (int, float)) and not isinstance(v, bool)
                and math.isfinite(v) for v in (start, end, duration)), "invalid time")
    require(0 <= start <= end <= duration, "time outside duration or reversed")


def absent_reference_audio(base, relative):
    path = Path(relative)
    require(not path.is_absolute() and ".." not in path.parts and bool(path.parts)
            and path.parts[0] == "reference-audio", "unsafe optional audio path")
    current = base
    for part in path.parts:
        current = current / part
        require(not current.is_symlink(), "symlink in optional audio path")
    return not current.exists()


class Validator:
    def __init__(self):
        self.provenance = {}
        self.result = {"ok": False, "errors": [], "warnings": [],
                       "counts": {}, "manifest_sha256": {}, "files_checked": 0}

    def warning(self, code, context, message):
        self.result["warnings"].append({"code": code, "context": context, "message": message})

    def attempt(self, context, operation):
        try:
            return operation()
        except (OSError, ValueError, KeyError, TypeError, AttributeError, IndexError) as error:
            self.result["errors"].append({"context": context, "message": str(error)})
            return None

    def file(self, base, descriptor):
        path = safe_path(base, descriptor["path"])
        expected = descriptor["sha256"]
        require(isinstance(expected, str) and re.fullmatch(r"[0-9a-f]{64}", expected),
                "invalid SHA-256")
        require(sha256(path) == expected, f"file SHA-256 mismatch: {descriptor['path']}")
        self.result["files_checked"] += 1
        return path

    def manifest(self, base, kind, expected):
        path = safe_path(base, "manifest.json")
        data = read_json(path)
        self.result["manifest_sha256"][kind] = sha256(path)
        require(data["schema_version"] == 1 and data["kind"] == kind, "invalid manifest schema/kind")
        records = data["records"]
        require(isinstance(records, list), "records must be a list")
        require(data["expected_episodes"] == expected and len(records) == expected,
                f"expected {expected} episodes")
        ids = [row["episode_id"] for row in records]
        require(all(isinstance(eid, str) and eid for eid in ids), "invalid episode identity")
        require(len(set(ids)) == expected, "duplicate episode identity")
        self.result["counts"][kind] = len(records)
        return data

    def files(self, base, row, required):
        descriptors = row["files"]
        require(isinstance(descriptors, dict) and required <= descriptors.keys(),
                "missing required file roles: " + ", ".join(sorted(required - descriptors.keys())))
        paths = {}
        for role, value in descriptors.items():
            if role == "reference_audio" and absent_reference_audio(base, value["path"]):
                # Only the specific declared benchmark audio is optional.
                self.warning("reference_audio_missing", row["episode_id"], value["path"])
            else:
                paths[role] = self.file(base, value)
        return paths

    def inventory(self, base, manifest, *, benchmark=False):
        inventory_path = safe_path(base, "SHA256SUMS.json")
        inventory = read_json(inventory_path)
        require(isinstance(inventory, dict) and "manifest.json" in inventory, "invalid inventory")
        optional = {row["files"]["reference_audio"]["path"] for row in manifest["records"]
                    if benchmark and "reference_audio" in row["files"]}
        for relative, expected in inventory.items():
            if relative in optional and absent_reference_audio(base, relative):
                continue
            self.file(base, {"path": relative, "sha256": expected})
        actual = {path.relative_to(base).as_posix() for path in base.rglob("*")
                  if path.is_file() or path.is_symlink()}
        require(actual - {"SHA256SUMS.json"} <= inventory.keys(), "uninventoried package files")
        for row in manifest["records"]:
            for role, value in row["files"].items():
                require(inventory.get(value["path"]) == value["sha256"],
                        f"manifest/inventory conflict: {role} for {row['episode_id']}")
        self.result["manifest_sha256"][base.name + "/SHA256SUMS.json"] = sha256(inventory_path)
        self.result["counts"][base.name + "_inventory"] = len(inventory)
        if not benchmark:
            mapping = read_json(safe_path(base, "provenance/file-map.json"))
            require(isinstance(mapping, list), "file-map must be a list")
            originals = set()
            for entry in mapping:
                require(entry["original_path"] not in originals, "duplicate provenance original path")
                originals.add(entry["original_path"])
                require(inventory.get(entry["path"]) == entry["sha256"], "file-map/inventory conflict")
                self.provenance[entry["original_path"]] = entry
            self.result["counts"]["provenance_mappings"] = len(mapping)

    def training_row(self, base, row):
        eid = row["episode_id"]
        paths = self.files(base, row, {"transcript", "annotation", "primary_review",
                                     "independent_review", "asr_job", "audio_deletion_receipt"})
        transcript = read_json(paths["transcript"])
        require(transcript["episode_id"] == eid and transcript["status"] == "complete",
                "incomplete or wrong transcript")
        require(transcript["audio_sha256"] == row["audio_sha256"], "transcript audio identity mismatch")
        identity = transcript_identity(transcript)
        require(identity == transcript["transcript_sha256"] == row["transcript_content_sha256"],
                "transcript semantic identity mismatch")
        words = [word for segment in transcript["segments"] for word in segment["words"]]
        positions = {word["id"]: index for index, word in enumerate(words)}
        require(len(positions) == len(words) and bool(words), "empty or duplicate word IDs")
        for word in words:
            require(isinstance(word["id"], str) and word["id"].startswith(eid + ":"), "foreign word ID")
            interval(word["start"], word["end"], transcript["duration_seconds"])
        annotation = read_json(paths["annotation"])
        require(annotation["episode_id"] == eid and annotation["complete"] is True,
                "incomplete or wrong final annotation")
        require(isinstance(annotation["ads"], list), "ads must be a list")
        previous_end = -1
        for ad in annotation["ads"]:
            start, end = positions[ad["first_word_id"]], positions[ad["last_word_id"]]
            require(previous_end < start <= end, "reversed, overlapping or unordered ad word spans")
            previous_end = end
        for field, expected in (("transcript_sha256", identity),
                                ("transcript_file_sha256", row["files"]["transcript"]["sha256"])):
            if field not in annotation:
                self.warning("historical_missing_binding", eid, f"final omits {field}")
            else:
                require(annotation[field] == expected, f"final {field} mismatch")
        for slot in ("primary", "independent"):
            review = read_json(paths[slot + "_review"])
            require(review["episode_id"] == eid and review["complete"] is True,
                    f"incomplete or wrong {slot} review")
            expected = annotation.get("source_review_sha256", {}).get(slot)
            expected = expected or annotation.get(slot + "_review_sha256")
            actual = row["files"][slot + "_review"]["sha256"]
            if expected is None:
                self.warning("historical_missing_binding", eid, f"final omits {slot} review hash")
            elif expected != actual:
                self.warning("historical_review_hash_mismatch", eid,
                             f"{slot}: recorded={expected}, preserved={actual}")
        if annotation.get("training_accepted") is not True:
            self.result["counts"]["finals_not_training_accepted"] = self.result["counts"].get(
                "finals_not_training_accepted", 0) + 1
        job = read_json(paths["asr_job"])
        require(job["episode_id"] == eid and job["status"] == "complete", "invalid ASR job")
        require(job["audio_sha256"] == row["audio_sha256"] and job["transcript_sha256"] == identity,
                "ASR job identity mismatch")
        if job.get("harness_output_path"):
            output = self.provenance.get(job["harness_output_path"])
            require(output is not None, "ASR output missing from provenance file-map")
            require(output["sha256"] == transcript["harness_output_sha256"], "raw ASR output hash mismatch")
            raw = Path(job["harness_output_path"])
            receipt_entry = self.provenance.get(str(raw.with_suffix(".receipt.json")))
            require(receipt_entry is not None, "raw ASR receipt missing from file-map")
            raw_receipt = read_json(safe_path(base, receipt_entry["path"]))
            for field, suffix in (("harness_output_sha256", ".json"),
                                  ("metrics_sha256", ".metrics.json"),
                                  ("state_sha256", ".state.json")):
                entry = self.provenance.get(str(raw.with_suffix(suffix)))
                require(entry is not None and raw_receipt[field] == entry["sha256"],
                        f"raw ASR receipt {field} mismatch")
        receipt = read_json(paths["audio_deletion_receipt"])
        require(receipt["episode_id"] == eid and receipt["status"] == "deleted", "invalid deletion receipt")
        for key, expected in (("audio_sha256", row["audio_sha256"]),
                              ("transcript_sha256", identity),
                              ("transcript_file_sha256", row["files"]["transcript"]["sha256"]),
                              ("apple_job_file_sha256", row["files"]["asr_job"]["sha256"])):
            require(receipt[key] == expected, f"deletion receipt {key} mismatch")
        if row.get("quality_flags"):
            self.warning("quality_flags", eid, "; ".join(row["quality_flags"]))

    def recovery(self, base, expected):
        originals = base / "originals"
        report = read_json(safe_path(originals, "preservation-report.json"))
        require(report["kind"] == "human32_recovery_copy" and report["count"] == expected,
                "invalid preservation report")
        require(len(report["files"]) == 1 + 2 * expected, "incomplete recovery inventory")
        for relative, checksum in report["files"].items():
            self.file(originals, {"path": relative, "sha256": checksum})
        manifest_path = safe_path(originals, "human32-test-manifest.json")
        require(sha256(manifest_path) == report["manifest_sha256"], "original manifest hash mismatch")
        original = read_json(manifest_path)
        require(original["training_allowed"] is False and original["calibration_allowed"] is False
                and original["future_use"] == "test_only" and original["pristine_holdout"] is False,
                "original benchmark restrictions changed")
        rows = original["records"]
        rows = list(rows.values()) if isinstance(rows, dict) else rows
        require(len(rows) == expected and len({r["episode_id"] for r in rows}) == expected,
                "invalid original benchmark membership")
        return {row["episode_id"]: row for row in rows}

    def benchmark_row(self, base, row, original):
        paths = self.files(base, row, {"source_record", "annotation", "transcript"})
        if "reference_audio" not in row["files"]:
            self.warning("reference_audio_missing", row["episode_id"], "no reference_audio descriptor")
        eid = row["episode_id"]
        require(row["show"] == original["show"] and row.get("episode_guid") == original.get("episode_guid"),
                "benchmark identity changed")
        require(row["audio_sha256"] == original["audio_sha256"], "benchmark audio identity changed")
        for role, field in (("source_record", "source_sha256"), ("annotation", "review_sha256"),
                            ("transcript", "transcript_sha256"), ("reference_audio", "audio_sha256")):
            if role == "reference_audio" and role not in row["files"]:
                continue
            require(row["files"][role]["sha256"] == original[field], f"original {role} binding mismatch")
        source = read_json(paths["source_record"])
        annotation = read_json(paths["annotation"])
        require(source["id"] == eid and annotation["episode_id"] == eid, "benchmark ID mismatch")
        require(annotation["complete"] is True and annotation["audio_reviewed"] is True,
                "manual review is incomplete")
        for field, expected in (("source_record_sha256", original["source_sha256"]),
                                ("audio_sha256", original["audio_sha256"]),
                                ("transcript_sha256", original["transcript_sha256"])):
            require(annotation[field] == expected, f"manual review {field} mismatch")
        for key in ("audio", "transcript"):
            require(source[key]["sha256"] == original[key + "_sha256"], "source media hash mismatch")
        for span in annotation["spans"]:
            interval(span["start"], span["end"], row["duration_seconds"])


def validate(root, *, expected_episodes=1000, expected_shows=399, expected_benchmark=32):
    """Validate without writing. Count overrides support small isolated fixtures."""
    return _validate(root, expected_episodes=expected_episodes, expected_shows=expected_shows,
                     expected_benchmark=expected_benchmark, training_scope=False)


def validate_training(root, *, expected_episodes=1000, expected_shows=399, expected_benchmark=32):
    """Validate all training bytes, but only benchmark manifest and transcript inputs.

    Benchmark inventory, recovery copies, manual labels, source records and audio
    are deliberately outside this scope, even when present on disk.
    A tracked archive containing manual labels stays compressed and unused;
    cloud restores need only human32/manifest.json and human32/transcripts/*.
    """
    return _validate(root, expected_episodes=expected_episodes, expected_shows=expected_shows,
                     expected_benchmark=expected_benchmark, training_scope=True)


def _validate(root, *, expected_episodes, expected_shows, expected_benchmark, training_scope):
    root = Path(root).resolve()
    validator = Validator()
    training_base, human_base = root / "text-corpus-v1", root / "human32"
    training = validator.attempt("training manifest", lambda: validator.manifest(
        training_base, "listenarc_text_corpus", expected_episodes))
    human = validator.attempt("benchmark manifest", lambda: validator.manifest(
        human_base, "listenarc_human32_benchmark", expected_benchmark))
    originals = None
    if not training_scope:
        originals = validator.attempt("benchmark recovery", lambda: validator.recovery(human_base, expected_benchmark))
    if training:
        validator.attempt("training inventory", lambda: validator.inventory(training_base, training))
        def training_policy():
            require(training["training_sources"] == ["this_manifest_only"], "invalid training sources")
            shows = {normalize_show(r["show"]) for r in training["records"]}
            require(training["expected_shows"] == expected_shows and len(shows) == expected_shows,
                    "unexpected show count")
            for field in ("episode_guid", "audio_sha256", "transcript_content_sha256"):
                values = [r[field] for r in training["records"]]
                require(all(values) and len(set(values)) == len(values), f"missing/duplicate {field}")
        validator.attempt("training identities", training_policy)
        for row in training["records"]:
            validator.attempt(row["episode_id"], lambda row=row: validator.training_row(training_base, row))
    if human:
        if training_scope:
            def benchmark_input(row):
                descriptor = row["files"]["transcript"]
                require(Path(descriptor["path"]).parts[0] == "transcripts",
                        "unexpected benchmark transcript location")
                transcript = read_json(validator.file(human_base, descriptor))
                require(isinstance(transcript, dict) and isinstance(transcript.get("segments"), list),
                        "invalid benchmark transcript")
            for row in human["records"]:
                validator.attempt(row["episode_id"], lambda row=row: benchmark_input(row))
        else:
            validator.attempt("benchmark inventory", lambda: validator.inventory(human_base, human, benchmark=True))
        validator.attempt("benchmark policy", lambda: require(
            human["training_allowed"] is False and human["calibration_allowed"] is False
            and human["historically_exposed"] is True and human["label_authority"] == "user_manual_reviews",
            "benchmark policy changed"))
        if originals:
            validator.attempt("benchmark membership", lambda: require(
                set(originals) == {r["episode_id"] for r in human["records"]}, "benchmark membership changed"))
            for row in human["records"]:
                validator.attempt(row["episode_id"], lambda row=row: validator.benchmark_row(
                    human_base, row, originals[row["episode_id"]]))
    reserved_rows = human["records"] if training_scope and human else list((originals or {}).values())
    if training and reserved_rows:
        def disjoint():
            for field in ("episode_id", "episode_guid", "show", "audio_sha256", "transcript_sha256",
                          "feed_url", "enclosure_url", "collection_id"):
                reserved = {r.get(field) or (r["files"]["transcript"]["sha256"]
                            if field == "transcript_sha256" and training_scope else None)
                            for r in reserved_rows} - {None, ""}
                candidates = set()
                for row in training["records"]:
                    metadata = row.get("source_metadata", {})
                    value = row.get("transcript_content_sha256" if field == "transcript_sha256" else field)
                    value = value or metadata.get(field)
                    if value:
                        candidates.add(value)
                    if field == "feed_url":
                        candidates.update(metadata[k] for k in ("canonical_feed_url", "requested_feed_url")
                                          if metadata.get(k))
                if field == "show":
                    reserved, candidates = ({normalize_show(v) for v in values}
                                            for values in (reserved, candidates))
                require(not reserved & candidates, f"benchmark/training overlap: {field}")
        validator.attempt("benchmark isolation", disjoint)
    result = validator.result
    result["warning_counts"] = dict(Counter(w["code"] for w in result["warnings"]))
    result["ok"] = not result["errors"]
    return result


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parent / "data")
    args = parser.parse_args(argv)
    summary = validate(args.root)
    print(json.dumps(summary, ensure_ascii=False, sort_keys=True, allow_nan=False))
    return 0 if summary["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
