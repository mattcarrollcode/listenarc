"""Frozen role membership and input-only leakage audit.

The benchmark's transcript may be inspected for leakage. Its manual labels are
never opened by this module. An audit is derived data, not a rewritten split.
"""

from collections import defaultdict
import hashlib
import heapq
import re

from .data import Catalog, ROLES, normalized_text_hash
import corpus


def _words(text):
    return re.findall(r"\w+", text.casefold())


def _minhash(text):
    """Bottom-k signature from at most 5,000 evenly spaced 9-token phrases."""
    tokens = _words(text)
    if len(tokens) < 9:
        return ()
    smallest = []
    selected = set()
    stride = max(1, (len(tokens) - 8 + 4999) // 5000)
    for i in range(0, len(tokens) - 8, stride):
        value = int.from_bytes(hashlib.blake2b(
            " ".join(tokens[i:i + 9]).encode(), digest_size=8).digest(), "big")
        if value in selected:
            continue
        if len(smallest) < 16:
            heapq.heappush(smallest, -value)
            selected.add(value)
        elif value < -smallest[0]:
            selected.remove(-heapq.heapreplace(smallest, -value))
            selected.add(value)
    return tuple(sorted(selected))


def _text(transcript, benchmark=False):
    if benchmark:
        return " ".join(word["t"] for segment in transcript["segments"]
                        for word in segment["words"])
    return " ".join(word["text"] for segment in transcript["segments"]
                    for word in segment["words"])


def _enclosure(row):
    return row.get("source_metadata", {}).get("enclosure_url")


def _creative_signature(tokens):
    if len(tokens) < 12:
        return (int.from_bytes(hashlib.blake2b(" ".join(tokens).encode(),
                                               digest_size=8).digest(), "big"),) if tokens else ()
    values = []
    for i in range(0, len(tokens) - 11, max(1, (len(tokens) - 11 + 99) // 100)):
        values.append(int.from_bytes(hashlib.blake2b(
            " ".join(tokens[i:i + 12]).encode(), digest_size=8).digest(), "big"))
    return tuple(sorted(set(values))[:8])


def audit(catalog: Catalog, *, min_shared_shingles: int = 12) -> dict:
    """Audit all 1,000 plus 32 input identities; return deterministic exclusions.

    Cross-role exact identities are fatal for all but one existing-role member.
    The retained member is chosen by fixed role priority (calibration, selection,
    train) and then episode ID. Near matches are reported and excluded with the
    same policy. Benchmark matches exclude the corpus copy. No role is reshuffled.
    """
    if not 1 <= min_shared_shingles <= 16:
        raise ValueError("min_shared_shingles must be 1..16")
    items = []
    eligibility = []
    creatives = []
    for eid in sorted(catalog.rows):
        row = catalog.rows[eid]
        transcript, annotation = catalog._payload(eid)
        eligibility.append(catalog._eligibility_from_payload(eid, transcript, annotation))
        raw_words = [word for segment in transcript["segments"] for word in segment["words"]]
        positions = {word["id"]: i for i, word in enumerate(raw_words)}
        for span_index, span in enumerate(annotation["ads"]):
            begin, end = positions[span["first_word_id"]], positions[span["last_word_id"]]
            tokens = _words("".join(word["text"] for word in raw_words[begin:end + 1]))
            creatives.append({"episode_id": eid, "role": catalog.roles[eid],
                              "span_index": span_index, "signature": _creative_signature(tokens)})
        text = _text(transcript)
        items.append({"episode_id": eid, "role": catalog.roles[eid],
                      "guid": row.get("episode_guid"), "audio": row.get("audio_sha256"),
                      "transcript": row.get("transcript_content_sha256"),
                      "enclosure": _enclosure(row), "show": corpus.normalize_show(row["show"]),
                      "text_hash": normalized_text_hash(text), "minhash": _minhash(text)})
    for eid in sorted(catalog.benchmark_rows):
        row = catalog.benchmark_rows[eid]
        path = catalog.benchmark_base / row["files"]["transcript"]["path"]
        if corpus.sha256(path) != row["files"]["transcript"]["sha256"]:
            raise ValueError("benchmark input hash changed")
        text = _text(corpus.read_json(path), benchmark=True)
        items.append({"episode_id": eid, "role": "benchmark", "guid": row.get("episode_guid"),
                      "audio": row.get("audio_sha256"), "transcript": None,
                      "enclosure": None, "show": corpus.normalize_show(row["show"]),
                      "text_hash": normalized_text_hash(text), "minhash": _minhash(text)})
    order = {"benchmark": 0, "calibration": 1, "selection": 2, "train": 3}
    by_id = {item["episode_id"]: item for item in items}
    overlaps = []
    excluded = defaultdict(set)
    seen = set()

    def conflict(a, b, reason):
        if a["role"] == b["role"] and a["role"] != "benchmark":
            # Same-role repeats do not contaminate another development role.
            return
        key = tuple(sorted((a["episode_id"], b["episode_id"]))) + (reason,)
        if key in seen:
            return
        seen.add(key)
        winner, loser = sorted((a, b), key=lambda x: (order[x["role"]], x["episode_id"]))
        if loser["role"] != "benchmark":
            excluded[loser["episode_id"]].add(reason)
        overlaps.append({"first": a["episode_id"], "second": b["episode_id"],
                         "roles": [a["role"], b["role"]], "reason": reason,
                         "retained": winner["episode_id"]})

    for field in ("guid", "audio", "transcript", "enclosure", "text_hash"):
        groups = defaultdict(list)
        for item in items:
            if item[field]:
                groups[item[field]].append(item)
        for group in groups.values():
            if len(group) > 1:
                for i, a in enumerate(group):
                    for b in group[i + 1:]:
                        conflict(a, b, field)
    # Candidate generation is subquadratic for the 1,032 input transcripts.
    buckets = defaultdict(list)
    for item in items:
        for value in item["minhash"]:
            buckets[value].append(item)
    candidate_pairs = set()
    for group in buckets.values():
        for i, a in enumerate(group):
            for b in group[i + 1:]:
                if a["role"] != b["role"]:
                    candidate_pairs.add(tuple(sorted((a["episode_id"], b["episode_id"]))))
    for first, second in sorted(candidate_pairs):
        a, b = by_id[first], by_id[second]
        if len(set(a["minhash"]) & set(b["minhash"])) >= min_shared_shingles:
            conflict(a, b, "near_duplicate_transcript")
    creative_buckets = defaultdict(list)
    for index, creative in enumerate(creatives):
        for value in creative["signature"]:
            creative_buckets[value].append(index)
    creative_pairs = set()
    for group in creative_buckets.values():
        for i, first in enumerate(group):
            for second in group[i + 1:]:
                if creatives[first]["role"] != creatives[second]["role"]:
                    creative_pairs.add((first, second))
    creative_matches = []
    for first, second in sorted(creative_pairs):
        a, b = creatives[first], creatives[second]
        shared = len(set(a["signature"]) & set(b["signature"]))
        if shared >= min(4, len(a["signature"]), len(b["signature"])):
            creative_matches.append({"first": a["episode_id"], "first_span_index": a["span_index"],
                                     "second": b["episode_id"], "second_span_index": b["span_index"],
                                     "roles": [a["role"], b["role"]], "shared_shingles": shared})
    for status in eligibility:
        excluded[status["episode_id"]].update(status["reasons"])
    roles = {role: [] for role in ROLES}
    for eid, role in catalog.roles.items():
        if not excluded[eid]:
            roles[role].append(eid)
    return {"corpus_manifest_sha256": catalog.manifest_sha256,
            "benchmark_manifest_sha256": catalog.benchmark_manifest_sha256,
            "frozen_roles": {role: sorted(eid for eid, r in catalog.roles.items() if r == role)
                             for role in ROLES},
            "eligible_roles": {role: sorted(ids) for role, ids in roles.items()},
            "excluded": {eid: sorted(reasons) for eid, reasons in sorted(excluded.items()) if reasons},
            "eligibility": eligibility, "overlaps": sorted(overlaps,
                key=lambda x: (x["first"], x["second"], x["reason"])),
            "cross_role_repeated_creatives": {
                "count": len(creative_matches), "sample": creative_matches[:100],
                "method": "bottom-8 sampled 12-token ad-text shingles; shared >=4; short exact"},
            "near_duplicate_method": f"bottom-16 from <=5000 evenly spaced 9-token shingles, shared >= {min_shared_shingles}"}


def require_role(audit_result: dict, episode_id: str, role: str) -> None:
    """Fitting entry points call this before loading any episode payload."""
    if role not in ROLES or episode_id not in audit_result["eligible_roles"][role]:
        raise ValueError("episode is excluded or belongs to another role/benchmark")
