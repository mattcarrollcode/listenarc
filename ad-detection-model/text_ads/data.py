"""Read the immutable, manifest-listed text corpus for supervised ad detection.

Only :class:`Catalog` can supply fitting episodes. Human32 is read here solely
for input-identity leakage checks; its annotations are never opened.
"""

from dataclasses import dataclass
import hashlib
import json
import math
from pathlib import Path
from typing import Any

import corpus


ROLES = ("train", "selection", "calibration")


def _hash(path: Path) -> str:
    return corpus.sha256(path)


def _checked_file(base: Path, descriptor: dict, expected_prefix: str) -> Path:
    path = corpus.safe_path(base, descriptor["path"])
    if not Path(descriptor["path"]).parts[0] == expected_prefix:
        raise ValueError(f"unexpected input location: {path}")
    if _hash(path) != descriptor["sha256"]:
        raise ValueError(f"file hash changed: {path}")
    return path


@dataclass(frozen=True)
class Word:
    id: str
    index: int
    text: str
    char_start: int
    char_end: int
    start: float
    end: float
    ad: int
    ad_start: int
    ad_end: int


@dataclass(frozen=True)
class Episode:
    episode_id: str
    role: str
    text: str
    words: tuple[Word, ...]
    duration_seconds: float


class Catalog:
    """Fixed 1,000 member corpus; verify before any labels enter a fitting API.

    ``root`` contains ``text-corpus-v1`` and ``human32``. The expected counts
    are overrideable only for isolated tests. Production callers use defaults.
    """

    def __init__(self, root: Path, *, expected_episodes: int = 1000,
                 expected_shows: int = 399, expected_benchmark: int = 32,
                 verify: bool = True):
        self.root = Path(root).resolve()
        self.base = self.root / "text-corpus-v1"
        self.benchmark_base = self.root / "human32"
        if verify:
            result = corpus.validate_training(self.root, expected_episodes=expected_episodes,
                                     expected_shows=expected_shows,
                                     expected_benchmark=expected_benchmark)
            if not result["ok"]:
                raise ValueError(f"corpus validation failed: {result['errors'][:5]}")
        self.manifest = corpus.read_json(corpus.safe_path(self.base, "manifest.json"))
        self.benchmark = corpus.read_json(corpus.safe_path(self.benchmark_base, "manifest.json"))
        if (self.manifest.get("kind") != "listenarc_text_corpus" or
                self.manifest.get("training_sources") != ["this_manifest_only"] or
                self.benchmark.get("kind") != "listenarc_human32_benchmark" or
                self.benchmark.get("training_allowed") is not False or
                self.benchmark.get("calibration_allowed") is not False):
            raise ValueError("unexpected corpus or benchmark policy")
        rows = self.manifest["records"]
        if len(rows) != expected_episodes or len({r["episode_id"] for r in rows}) != expected_episodes:
            raise ValueError("incomplete or duplicate corpus membership")
        if len(self.benchmark["records"]) != expected_benchmark:
            raise ValueError("incorrect benchmark membership")
        self.rows = {r["episode_id"]: r for r in rows}
        self.benchmark_rows = {r["episode_id"]: r for r in self.benchmark["records"]}
        self.roles = self._read_roles()
        self.manifest_sha256 = _hash(self.base / "manifest.json")
        self.inventory_sha256 = _hash(self.base / "SHA256SUMS.json")
        self.benchmark_manifest_sha256 = _hash(self.benchmark_base / "manifest.json")

    def _read_roles(self) -> dict[str, str]:
        path = corpus.safe_path(self.base, "provenance/full-1000-v3-roles.jsonl")
        inventory = corpus.read_json(corpus.safe_path(self.base, "SHA256SUMS.json"))
        relative = path.relative_to(self.base).as_posix()
        if inventory.get(relative) != _hash(path):
            raise ValueError("frozen role file hash mismatch")
        roles = {}
        shows = {}
        counts = {role: 0 for role in ROLES}
        for line in path.read_text(encoding="utf-8").splitlines():
            raw = json.loads(line)
            eid, role = raw["episode_id"], raw["split"]
            if eid in roles or eid not in self.rows or role not in ROLES:
                raise ValueError("invalid frozen role membership")
            row = self.rows[eid]
            # This file freezes membership only. Its collection-time identity
            # fields contain known placeholders; use current manifest metadata.
            show = corpus.normalize_show(row["show"])
            if show in shows and shows[show] != role:
                raise ValueError(f"show crosses roles: {show}")
            shows[show] = role
            roles[eid] = role
            counts[role] += 1
        if set(roles) != set(self.rows) or (len(roles) == 1000 and counts !=
                                          {"train": 800, "selection": 100, "calibration": 100}):
            raise ValueError(f"wrong frozen role counts or membership: {counts}")
        return roles

    def _payload(self, episode_id: str) -> tuple[dict, dict]:
        if episode_id not in self.rows:
            raise ValueError("episode is not a curated training/development member")
        row = self.rows[episode_id]
        transcript = corpus.read_json(_checked_file(self.base, row["files"]["transcript"], "transcripts"))
        annotation = corpus.read_json(_checked_file(self.base, row["files"]["annotation"], "annotations"))
        if (transcript["episode_id"] != episode_id or annotation["episode_id"] != episode_id or
                transcript.get("status") != "complete" or annotation.get("complete") is not True or
                corpus.transcript_identity(transcript) != row["transcript_content_sha256"]):
            raise ValueError("incomplete or mismatched episode payload")
        for key, expected in (("transcript_sha256", row["transcript_content_sha256"]),
                              ("transcript_file_sha256", row["files"]["transcript"]["sha256"])):
            if key in annotation and annotation[key] != expected:
                raise ValueError(f"annotation {key} mismatch")
        return transcript, annotation

    def eligibility(self, episode_id: str) -> dict[str, Any]:
        """Report all known reasons; preserve historical binding caveats."""
        try:
            transcript, annotation = self._payload(episode_id)
        except (ValueError, KeyError, TypeError, IndexError) as exc:
            row = self.rows[episode_id]
            return {"episode_id": episode_id, "role": self.roles[episode_id],
                    "eligible": False, "reasons": ["invalid_payload"],
                    "warnings": [str(exc), *row.get("quality_flags", [])],
                    "quality_flags": row.get("quality_flags", [])}
        return self._eligibility_from_payload(episode_id, transcript, annotation)

    def _eligibility_from_payload(self, episode_id: str, transcript: dict,
                                  annotation: dict) -> dict[str, Any]:
        """Validate an already hash-checked pair during a single audit scan."""
        row = self.rows[episode_id]
        reasons = []
        warnings = []
        if row.get("quality_flags"):
            reasons.append("asr_quality_flag")
            warnings.extend(row["quality_flags"])
        try:
            if not isinstance(annotation.get("ads"), list):
                raise ValueError("missing ad spans")
            if not transcript.get("text", "").strip():
                reasons.append("empty_transcript_text")
            duration = transcript["duration_seconds"]
            if not isinstance(duration, (float, int)) or not math.isfinite(duration) or duration <= 0:
                reasons.append("invalid_duration")
            word_rows = [w for segment in transcript["segments"] for w in segment["words"]]
            if not word_rows:
                reasons.append("no_asr_words")
            ids = [w["id"] for w in word_rows]
            if len(set(ids)) != len(ids):
                reasons.append("duplicate_word_id")
            previous_start = -1.0
            for word in word_rows:
                if not isinstance(word.get("text"), str) or not word["text"].strip():
                    reasons.append("empty_word")
                corpus.interval(word["start"], word["end"], duration)
                if word["start"] < previous_start:
                    reasons.append("unordered_word_times")
                previous_start = word["start"]
            positions = {word_id: n for n, word_id in enumerate(ids)}
            last_end = -1
            for span in annotation["ads"]:
                first = positions[span["first_word_id"]]
                last = positions[span["last_word_id"]]
                if not last_end < first <= last:
                    reasons.append("invalid_ad_span")
                last_end = last
            if word_rows and duration > 0:
                covered = sum(max(0.0, w["end"] - w["start"]) for w in word_rows)
                if covered <= 0:
                    reasons.append("zero_asr_coverage")
                warnings.append(f"asr_word_duration_ratio={covered / duration:.5f}")
            if "transcript_sha256" not in annotation or "transcript_file_sha256" not in annotation:
                warnings.append("historical_missing_transcript_binding")
            for slot in ("primary", "independent"):
                expected = annotation.get("source_review_sha256", {}).get(slot)
                expected = expected or annotation.get(f"{slot}_review_sha256")
                actual = row["files"][f"{slot}_review"]["sha256"]
                if expected is None:
                    warnings.append(f"historical_missing_{slot}_review_binding")
                elif expected != actual:
                    reasons.append("historical_review_hash_mismatch")
        except (ValueError, KeyError, TypeError, IndexError) as exc:
            reasons.append("invalid_payload")
            warnings.append(str(exc))
        return {"episode_id": episode_id, "role": self.roles[episode_id],
                "eligible": not reasons, "reasons": sorted(set(reasons)),
                "warnings": warnings, "quality_flags": row.get("quality_flags", [])}

    def eligibility_report(self) -> list[dict[str, Any]]:
        return [self.eligibility(eid) for eid in sorted(self.rows)]

    def episode(self, episode_id: str, *, role: str) -> Episode:
        if role not in ROLES or self.roles.get(episode_id) != role:
            raise ValueError("episode role mismatch or benchmark offered to fitting API")
        status = self.eligibility(episode_id)
        if not status["eligible"]:
            raise ValueError(f"episode excluded: {status['reasons']}")
        transcript, annotation = self._payload(episode_id)
        raw_words = [word for segment in transcript["segments"] for word in segment["words"]]
        positions = {word["id"]: index for index, word in enumerate(raw_words)}
        ad = [0] * len(raw_words)
        starts = [0] * len(raw_words)
        ends = [0] * len(raw_words)
        for span in annotation["ads"]:
            first, last = positions[span["first_word_id"]], positions[span["last_word_id"]]
            ad[first:last + 1] = [1] * (last + 1 - first)
            starts[first] = 1
            ends[last] = 1
        parts = []
        words = []
        offset = 0
        for i, raw in enumerate(raw_words):
            piece = raw["text"]
            if i:
                parts.append(" ")
                offset += 1
            begin = offset
            parts.append(piece)
            offset += len(piece)
            words.append(Word(raw["id"], i, piece, begin, offset, raw["start"], raw["end"],
                              ad[i], starts[i], ends[i]))
        return Episode(episode_id, role, "".join(parts), tuple(words), transcript["duration_seconds"])


def normalized_text_hash(text: str) -> str:
    return hashlib.sha256(" ".join(text.casefold().split()).encode("utf-8")).hexdigest()
